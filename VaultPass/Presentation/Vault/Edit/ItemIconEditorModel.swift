import SwiftUI
import Combine
import os.log

// MARK: - Availability

/// Whether the icon of an item may be changed here, and if not, why.
nonisolated enum ItemIconAvailability: Equatable, Sendable {
    case editable
    /// Shown, but not changeable; the reason is the tooltip and the VoiceOver hint.
    case disabled(String)
    /// The Icon feature is switched off in Settings > Custom Fields: no editor at all.
    case hidden

    static let offlineReason = "Offline — connect and sync to change the icon."
    static let trashedReason = "Restore this item from the trash to change its icon."

    /// For the detail header, where the icon is changed and saved without the edit sheet.
    static func forItem(_ item: VaultItem, collections: [OrgCollection], readOnly: Bool,
                        configuration: FieldIntegrationSettings) -> Self {
        guard configuration[.icon].isEnabled else { return .hidden }
        if item.isDeleted { return .disabled(trashedReason) }
        if !item.canEdit(in: collections) { return .disabled(ItemPermissions.readOnlyReason) }
        if readOnly { return .disabled(offlineReason) }
        return .editable
    }

    /// For the edit sheet, which only opens for items the user may edit.
    static func forDraft(readOnly: Bool, configuration: FieldIntegrationSettings) -> Self {
        guard configuration[.icon].isEnabled else { return .hidden }
        return readOnly ? .disabled(offlineReason) : .editable
    }
}

// MARK: - Errors and progress

/// Why an icon change failed, in words the user can act on.
nonisolated enum ItemIconEditError: LocalizedError, Equatable, Sendable {
    case unavailable(String)
    case image(AttachmentIconService.IconError)
    case premiumRequired
    case offline
    case readOnly
    case locked
    case invalidURL
    case urlUnreachable(String)
    case invalidSymbol
    case serverRefused
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): reason
        case .image(let error): error.errorDescription
        case .premiumRequired:
            "Uploaded icons are stored as attachments, which need a premium account on this server. Choose a symbol or a web image instead."
        case .offline: "You're offline or the vault is read-only. Connect and sync, then try again."
        case .readOnly: "This item is in a read-only collection, so its icon can't be changed."
        case .locked: "The vault locked. Unlock it and try again."
        case .invalidURL: "Enter an HTTPS image address, such as https://example.com/icon.png."
        case .urlUnreachable(let reason): reason
        case .invalidSymbol: "That symbol doesn't exist. Choose one from the list."
        case .serverRefused:
            "The server didn't accept the icon. It may not allow attachments; choose a symbol or a web image instead."
        case .saveFailed(let reason): reason
        }
    }

    private static let offlineCodes: Set<URLError.Code> = [
        .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost,
        .cannotFindHost, .dnsLookupFailed
    ]

    /// Maps Domain and Foundation errors. Data-layer HTTP errors (for example a server that
    /// switched attachments off) arrive untyped here and become `serverRefused`.
    static func from(_ error: any Error) -> ItemIconEditError {
        switch error {
        case let error as ItemIconEditError: return error
        case let error as AttachmentIconService.IconError: return .image(error)
        case let error as AttachmentError:
            if case .premiumRequired = error { return .premiumRequired }
            return .serverRefused
        case is VaultAccessError: return .offline
        case let error as VaultError:
            switch error {
            case .readOnlyItem, .readOnlyCollection: return .readOnly
            case .vaultLocked: return .locked
            default: return .saveFailed(error.localizedDescription)
            }
        case let error as URLError where offlineCodes.contains(error.code): return .offline
        case let error as MetadataIconError: return .urlUnreachable(error.localizedDescription)
        default: return .serverRefused
        }
    }
}

/// Steps of a change, shown as an indeterminate progress label (the upload use case reports
/// no byte progress for a few hundred kilobytes).
nonisolated enum ItemIconStage: Equatable, Sendable {
    case idle, preparing, uploading, saving

    var label: String {
        switch self {
        case .idle: ""
        case .preparing: "Preparing image…"
        case .uploading: "Encrypting and uploading…"
        case .saving: "Saving…"
        }
    }
}

nonisolated struct ItemIconSnapshot: Equatable, Sendable {
    let value: String
    let pendingImage: Data?
}

nonisolated enum ItemIconChange: Sendable {
    /// A processed icon (`AttachmentIconService.process`), uploaded as an attachment.
    case image(Data)
    /// `sf:<name>`, an HTTPS URL, or "" to go back to the website or type icon.
    case value(String)
    /// Undo: the icon before the last change.
    case restore(ItemIconSnapshot)
}

// MARK: - Committers

/// Where an icon change goes: the open edit sheet's draft, or straight to the saved item.
@MainActor
protocol ItemIconCommitting: AnyObject {
    /// The stored icon value (`attachment:<id>`, `sf:<name>`, an HTTPS URL or "").
    var value: String { get }
    /// An image chosen for an item that is not created yet.
    var pendingImage: Data? { get }
    /// The item whose attachments hold an uploaded icon, for the preview.
    var item: VaultItem? { get }
    func canRestore(_ snapshot: ItemIconSnapshot) -> Bool
    /// Applies the change; returns a notice to show (for example a deferred cleanup).
    func commit(_ change: ItemIconChange, stage: (ItemIconStage) -> Void) async throws -> String?
}

/// Writes into the edit sheet's draft. Uploads of an existing item go through the sheet's
/// `IconAttachmentTransaction`, so Save keeps the chosen one and deletes the rest, and
/// Cancel or a failed save deletes them all; nothing reaches the item before Save.
@MainActor
final class DraftIconCommitter: ItemIconCommitting {
    private let fields: () -> [DraftCustomField]
    private let setFields: ([DraftCustomField]) -> Void
    private let readPendingImage: () -> Data?
    private let setPendingImage: (Data?) -> Void
    private let itemID: String
    private let isCreating: Bool
    private let transaction: IconAttachmentTransaction
    private let service: AttachmentIconService
    let item: VaultItem?

    init(fields: @escaping () -> [DraftCustomField], setFields: @escaping ([DraftCustomField]) -> Void,
         pendingImage: @escaping () -> Data?, setPendingImage: @escaping (Data?) -> Void,
         itemID: String, isCreating: Bool, transaction: IconAttachmentTransaction, item: VaultItem?,
         service: AttachmentIconService = .shared) {
        self.fields = fields
        self.setFields = setFields
        self.readPendingImage = pendingImage
        self.setPendingImage = setPendingImage
        self.itemID = itemID
        self.isCreating = isCreating
        self.transaction = transaction
        self.item = item
        self.service = service
    }

    /// The form's current values. A `Binding` kept beyond the render it came from can go on
    /// returning the value of that render: the editor then showed the old icon, and writing the
    /// new one put back every custom field as it was when the form opened. The view keeps this
    /// up to date instead (`DraftItemIconControl`).
    @MainActor
    final class FormValues {
        var fields: [DraftCustomField]
        var pendingIconData: Data?
        init(fields: [DraftCustomField], pendingIconData: Data?) {
            self.fields = fields
            self.pendingIconData = pendingIconData
        }
    }

    convenience init(values: FormValues, fields: Binding<[DraftCustomField]>, pendingIconData: Binding<Data?>, itemID: String,
                     isCreating: Bool, transaction: IconAttachmentTransaction, item: VaultItem?) {
        self.init(fields: { values.fields },
                  setFields: { values.fields = $0; fields.wrappedValue = $0 },
                  pendingImage: { values.pendingIconData },
                  setPendingImage: { values.pendingIconData = $0; pendingIconData.wrappedValue = $0 },
                  itemID: itemID, isCreating: isCreating, transaction: transaction, item: item)
    }

    var value: String {
        ItemMetadata.storedValue(.icon, in: fields(), configuration: FieldIntegrations.current)
    }

    var pendingImage: Data? { readPendingImage() }

    /// Nothing is deleted before Save, so every earlier state can come back.
    func canRestore(_ snapshot: ItemIconSnapshot) -> Bool { true }

    func commit(_ change: ItemIconChange, stage: (ItemIconStage) -> Void) async throws -> String? {
        switch change {
        case .image(let data) where isCreating:
            // The item has no ID yet; `ItemEditViewModel.save` uploads after creating it.
            setPendingImage(data)
            write("")
        case .image(let data):
            stage(.uploading)
            let newValue = try await transaction.replace(itemID: itemID, data: data)
            if let item, case .attachment(let id) = ItemMetadata.parseIcon(newValue) {
                service.prime(item: item, id: id, data: data)
            }
            setPendingImage(nil)
            write(newValue)
        case .value(let newValue):
            setPendingImage(nil)
            write(newValue)
        case .restore(let snapshot):
            setPendingImage(snapshot.pendingImage)
            write(snapshot.value)
        }
        return nil
    }

    private func write(_ newValue: String) {
        let configuration = FieldIntegrations.current
        var updated = fields()
        ItemMetadata.set(configuration.icon.fieldName, value: newValue, in: &updated, configuration: configuration)
        setFields(updated)
    }
}

/// Saves the icon straight away (detail header, context menu), through the same
/// `ItemEditViewModel` save path as the edit sheet, so permissions, revision checks,
/// the upload transaction and the list refresh (`onSaveSuccess`) behave identically:
///
/// - Upload first; a failed upload leaves the item untouched.
/// - Then save the item with the new value. A failed save deletes the new upload (the
///   transaction's rollback) and the old icon stays.
/// - After the save, the replaced attachment is deleted; if that fails it is queued in
///   `PendingIconCleanup` and the returned notice says so. No moment leaves the item
///   pointing at a deleted attachment.
@MainActor
final class ImmediateIconCommitter: ItemIconCommitting {
    private(set) var current: VaultItem
    private let service: AttachmentIconService
    private let makeEditViewModel: (VaultItem) -> ItemEditViewModel
    private let logger = Logger(subsystem: "com.vaultpass", category: "ItemIconEditor")

    init(item: VaultItem, service: AttachmentIconService = .shared,
         makeEditViewModel: @escaping (VaultItem) -> ItemEditViewModel) {
        self.current = item
        self.service = service
        self.makeEditViewModel = makeEditViewModel
    }

    var item: VaultItem? { current }
    var value: String {
        ItemMetadata.storedValue(.icon, in: current.metadataFields, configuration: FieldIntegrations.current) ?? ""
    }
    var pendingImage: Data? { nil }

    /// Follows a newer copy of the same item (sync, edit sheet), so the next save is not
    /// refused as a revision conflict.
    func refresh(_ item: VaultItem) {
        guard item.id == current.id else { return }
        current = item
    }

    /// An uploaded icon is deleted once it is replaced, so it cannot come back.
    func canRestore(_ snapshot: ItemIconSnapshot) -> Bool {
        guard snapshot.pendingImage == nil else { return false }
        if case .attachment = ItemMetadata.parseIcon(snapshot.value) { return false }
        return true
    }

    func commit(_ change: ItemIconChange, stage: (ItemIconStage) -> Void) async throws -> String? {
        let viewModel = makeEditViewModel(current)
        let newValue: String
        var uploaded: (id: String, data: Data)?
        switch change {
        case .image(let data):
            stage(.uploading)
            newValue = try await viewModel.iconTransaction.replace(itemID: current.id, data: data)
            if case .attachment(let id) = ItemMetadata.parseIcon(newValue) { uploaded = (id, data) }
        case .value(let value):
            newValue = value
        case .restore(let snapshot):
            newValue = snapshot.value
        }
        let configuration = FieldIntegrations.current
        var fields = viewModel.draft.metadataFields
        ItemMetadata.set(configuration.icon.fieldName, value: newValue, in: &fields, configuration: configuration)
        viewModel.draft.metadataFields = fields

        stage(.saving)
        let outcome = SaveOutcome()
        let refreshLists = viewModel.onSaveSuccess
        viewModel.onSaveSuccess = { [service] saved in
            // Cache first, so the list and detail redraw with the new icon, not the fallback.
            if let uploaded { service.prime(item: saved, id: uploaded.id, data: uploaded.data) }
            outcome.item = saved
            refreshLists?(saved)
        }
        viewModel.save()
        guard viewModel.isSaving else {
            // Refused before any request (validation); delete the unused upload.
            await viewModel.iconTransaction.discard(itemID: current.id)
            logger.error("Icon change refused before saving")
            throw ItemIconEditError.saveFailed(viewModel.saveError ?? "The item can't be saved. Open Edit to fix it.")
        }
        await Self.waitForSave(viewModel)
        guard let saved = outcome.item else {
            logger.error("Icon change save failed")
            throw ItemIconEditError.saveFailed(viewModel.saveError ?? "The icon could not be saved. Try again.")
        }
        current = saved
        return viewModel.savedNotice
    }

    private final class SaveOutcome {
        var item: VaultItem?
    }

    private final class SubscriptionBox {
        var token: AnyCancellable?
    }

    /// `ItemEditViewModel.save()` runs in its own task and reports through `isSaving`.
    private static func waitForSave(_ viewModel: ItemEditViewModel) async {
        guard viewModel.isSaving else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let box = SubscriptionBox()
            // `$isSaving` replays the current value first, so an already finished save
            // resumes at once; `first` makes sure the continuation resumes exactly once.
            box.token = viewModel.$isSaving.first(where: { !$0 }).sink { _ in
                continuation.resume()
                box.token = nil
            }
        }
    }
}

// MARK: - Editor model

/// State of one icon editor popover. Every action checks availability first, runs one at a
/// time, keeps the old icon on failure and shows a typed error.
@Observable
@MainActor
final class ItemIconEditorModel {
    private(set) var stage: ItemIconStage = .idle
    private(set) var error: ItemIconEditError?
    private(set) var notice: String?
    /// The image just chosen, shown before the item (or its cache) has it.
    private(set) var localPreview: PlatformImage?
    private(set) var availability: ItemIconAvailability
    var urlText = ""
    var symbolQuery = ""
    let fallbackSymbol: String

    @ObservationIgnored private let committer: any ItemIconCommitting
    @ObservationIgnored private var undoSnapshot: ItemIconSnapshot?
    @ObservationIgnored private let process: @Sendable (Data) async throws -> Data
    @ObservationIgnored private let readFile: @Sendable (URL) async throws -> Data
    @ObservationIgnored private let verifyURL: @MainActor (URL) async throws -> Void
    /// Bumped after every change so views that read `value` through the committer redraw.
    private var revision = 0
    private(set) var canUndo = false
    private let logger = Logger(subsystem: "com.vaultpass", category: "ItemIconEditor")

    init(committer: any ItemIconCommitting, availability: ItemIconAvailability, fallbackSymbol: String,
         process: @escaping @Sendable (Data) async throws -> Data = { try await AttachmentIconService.processOffMain($0) },
         readFile: @escaping @Sendable (URL) async throws -> Data = { try await AttachmentIconService.importFile($0) },
         verifyURL: (@MainActor (URL) async throws -> Void)? = nil) {
        self.committer = committer
        self.availability = availability
        self.fallbackSymbol = fallbackSymbol
        self.process = process
        self.readFile = readFile
        self.verifyURL = verifyURL ?? { _ = try await AttachmentIconService.shared.loadImage(url: $0) }
    }

    var isBusy: Bool { stage != .idle }
    var value: String { _ = revision; return committer.value }
    var pendingImage: Data? { _ = revision; return committer.pendingImage }
    var previewItem: VaultItem? { _ = revision; return committer.item }
    var hasCustomIcon: Bool { !value.isEmpty || pendingImage != nil }
    var symbolGroups: [ItemIconSymbols.Group] { ItemIconSymbols.groups(matching: symbolQuery) }

    func update(availability: ItemIconAvailability) { self.availability = availability }

    /// Call after the committer followed a newer copy of the item, so the popover redraws.
    func committerChanged() { revision += 1 }

    /// What the icon is now, for the popover and VoiceOver.
    var summary: String {
        if pendingImage != nil { return "New image, uploaded when you save" }
        switch ItemMetadata.parseIcon(value) {
        case .attachment: return "Uploaded image"
        case .symbol(let name): return "Symbol: \(name)"
        case .url(let url): return "Web image from \(url.host ?? "the web")"
        case nil: return "Default: website icon or item type"
        }
    }

    /// `summary` as a short title for the edit form's icon row.
    var summaryTitle: String {
        if pendingImage != nil { return "New image" }
        switch ItemMetadata.parseIcon(value) {
        case .attachment: return "Uploaded image"
        case .symbol: return "Symbol"
        case .url: return "Web image"
        case nil: return "Automatic"
        }
    }

    /// The line under `summaryTitle`; nil when the title says it all.
    var summaryDetail: String? {
        if pendingImage != nil { return "Uploaded when you save" }
        switch ItemMetadata.parseIcon(value) {
        case .attachment: return nil
        case .symbol(let name): return name
        case .url(let url): return url.host ?? url.absoluteString
        case nil: return "Website icon or item type"
        }
    }

    // MARK: Actions

    /// File picker result. The security scope is held only while reading.
    func importFile(_ result: Result<URL, any Error>) async {
        guard begin() else { return }
        defer { finish() }
        do {
            let url = try result.get()
            stage = .preparing
            let access = url.startAccessingSecurityScopedResource()
            let data: Data
            do {
                data = try await readFile(url)
                if access { url.stopAccessingSecurityScopedResource() }
            } catch {
                if access { url.stopAccessingSecurityScopedResource() }
                throw error
            }
            try await applyImage(data)
        } catch { fail(error) }
    }

    /// Pasted or dropped image bytes.
    func importData(_ data: Data) async {
        guard begin() else { return }
        defer { finish() }
        do {
            stage = .preparing
            try await applyImage(try await process(data))
        } catch { fail(error) }
    }

    /// A picture from the photo library. `load` runs only when the editor is free.
    func importPhoto(_ load: () async throws -> Data?) async {
        guard begin() else { return }
        defer { finish() }
        do {
            stage = .preparing
            guard let data = try await load() else { throw AttachmentIconService.IconError.invalidImage }
            try await applyImage(try await process(data))
        } catch { fail(error) }
    }

    func useURL() async {
        guard begin() else { return }
        defer { finish() }
        let text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard case .url(let url) = ItemMetadata.parseIcon(text) else { return fail(ItemIconEditError.invalidURL) }
        do {
            stage = .preparing
            // Refuses addresses that can never load (private networks, not an image) now,
            // instead of saving an icon that silently falls back.
            try await verifyURL(url)
            try await apply(.value(text))
            localPreview = nil
            urlText = ""
        } catch let error as MetadataIconError {
            fail(ItemIconEditError.urlUnreachable(error.localizedDescription))
        } catch { fail(error) }
    }

    func chooseSymbol(_ name: String) async {
        guard begin() else { return }
        defer { finish() }
        guard ItemIconSymbols.isValid(name) else { return fail(ItemIconEditError.invalidSymbol) }
        do {
            try await apply(.value("sf:" + name))
            localPreview = nil
        } catch { fail(error) }
    }

    func remove() async {
        guard begin() else { return }
        defer { finish() }
        do {
            try await apply(.value(""))
            localPreview = nil
        } catch { fail(error) }
    }

    func undo() async {
        guard let snapshot = undoSnapshot, begin() else { return }
        defer { finish() }
        do {
            try await apply(.restore(snapshot))
            localPreview = snapshot.pendingImage.flatMap(PlatformImage.init(data:))
            undoSnapshot = nil
            canUndo = false
        } catch { fail(error) }
    }

    func dismissError() { error = nil }

    // MARK: Internals

    private func begin() -> Bool {
        guard !isBusy else { return false }
        if case .editable = availability {
            error = nil
            notice = nil
            return true
        }
        if case .disabled(let reason) = availability { error = .unavailable(reason) }
        return false
    }

    private func finish() {
        stage = .idle
        revision += 1
    }

    private func applyImage(_ icon: Data) async throws {
        try await apply(.image(icon))
        localPreview = PlatformImage(data: icon)
    }

    private func apply(_ change: ItemIconChange) async throws {
        let before = ItemIconSnapshot(value: committer.value, pendingImage: committer.pendingImage)
        notice = try await committer.commit(change) { stage = $0 }
        let after = ItemIconSnapshot(value: committer.value, pendingImage: committer.pendingImage)
        undoSnapshot = before != after && committer.canRestore(before) ? before : nil
        canUndo = undoSnapshot != nil
    }

    private func fail(_ failure: any Error) {
        if failure is CancellationError { return }
        error = ItemIconEditError.from(failure)
        // Only the error kind: never item names, URLs or file names.
        logger.error("Icon change failed: \(String(describing: type(of: failure)), privacy: .public)")
    }
}

// MARK: - Symbols

/// A curated, searchable set of SF Symbols that read well as item icons. Any other valid
/// symbol name can be typed into the search field and chosen too.
enum ItemIconSymbols {
    struct Group: Identifiable, Equatable {
        let title: String
        let names: [String]
        var id: String { title }
    }

    private static let curatedGroups: [Group] = [
        Group(title: "Security", names: [
            "key.fill", "lock.fill", "lock.shield.fill", "shield.fill", "checkmark.seal.fill",
            "person.badge.key.fill", "signature"]),
        Group(title: "People & Places", names: [
            "person.fill", "person.crop.circle.fill", "person.2.fill", "house.fill", "building.2.fill",
            "building.columns.fill", "briefcase.fill", "graduationcap.fill", "map.fill", "location.fill"]),
        Group(title: "Money & Shopping", names: [
            "creditcard.fill", "banknote.fill", "dollarsign.circle.fill", "bitcoinsign.circle.fill",
            "wallet.pass.fill", "cart.fill", "bag.fill", "gift.fill", "tag.fill", "chart.line.uptrend.xyaxis"]),
        Group(title: "Communication", names: [
            "envelope.fill", "phone.fill", "message.fill", "bubble.left.fill", "bell.fill", "calendar", "clock.fill"]),
        Group(title: "Devices & Internet", names: [
            "globe", "network", "wifi", "cloud.fill", "server.rack", "desktopcomputer", "laptopcomputer", "iphone",
            "cpu.fill", "externaldrive.fill", "printer.fill", "terminal.fill",
            "chevron.left.forwardslash.chevron.right"]),
        Group(title: "Media & Leisure", names: [
            "gamecontroller.fill", "tv.fill", "music.note", "film.fill", "camera.fill", "photo.fill", "book.fill",
            "cup.and.saucer.fill", "fork.knife", "dumbbell.fill", "sportscourt.fill"]),
        Group(title: "Health & Travel", names: [
            "heart.fill", "cross.case.fill", "pills.fill", "stethoscope", "pawprint.fill", "leaf.fill", "car.fill",
            "airplane", "tram.fill", "bicycle"]),
        Group(title: "Objects & Symbols", names: [
            "folder.fill", "doc.fill", "doc.text.fill", "bookmark.fill", "wrench.and.screwdriver.fill", "hammer.fill",
            "star.fill", "bolt.fill", "flame.fill", "flag.fill", "crown.fill", "sparkles"]),
    ]
    static let curated = curatedGroups.flatMap(\.names)

    /// The groups with the names this system can draw.
    static let groups: [Group] = curatedGroups.compactMap { group in
        let names = group.names.filter { isValid($0) }
        return names.isEmpty ? nil : Group(title: group.title, names: names)
    }

    /// What the picker shows: the groups, or one group of matches while searching.
    static func groups(matching query: String) -> [Group] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return groups }
        let names = matching(query)
        return names.isEmpty ? [] : [Group(title: "Results", names: names)]
    }

    /// The curated names this system can draw.
    static let available: [String] = curated.filter { Self.isValid($0) }

    static func isValid(_ name: String) -> Bool {
        !name.isEmpty && !name.contains(where: \.isWhitespace)
            && PlatformImage.hasSystemSymbol(name)
    }

    /// Every word of the query must appear in the name ("lock shield" finds lock.shield.fill).
    /// A complete symbol name that is not curated is offered first.
    static func matching(_ query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return available }
        let words = trimmed.split(whereSeparator: { $0 == " " || $0 == "." }).map(String.init)
        let matches = available.filter { name in words.allSatisfy { name.contains($0) } }
        if !available.contains(trimmed), isValid(trimmed) { return [trimmed] + matches }
        return matches
    }

    /// VoiceOver name: "lock.shield.fill" reads as "lock shield".
    static func spokenName(_ name: String) -> String {
        name.split(separator: ".").filter { $0 != "fill" && $0 != "circle" }.joined(separator: " ")
    }
}

// MARK: - Menu commands

/// Lets menus outside the detail pane (list row context menu, menu bar) ask the selected
/// item's header to open its icon editor or remove its icon, which saves through the
/// header's own editor so progress, errors and undo show in one place.
@Observable
@MainActor
final class ItemIconCommands {
    static let shared = ItemIconCommands()

    nonisolated enum Action: Equatable, Sendable { case change, remove }

    nonisolated struct Request: Equatable, Sendable {
        let id = UUID()
        let itemID: String
        let action: Action
    }

    private(set) var pending: Request?

    func request(_ action: Action, itemID: String) {
        pending = Request(itemID: itemID, action: action)
    }

    /// Returns and clears the request if it is for this item.
    func take(for itemID: String) -> Action? {
        guard let pending, pending.itemID == itemID else { return nil }
        self.pending = nil
        return pending.action
    }
}
