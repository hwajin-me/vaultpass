import Combine
import SwiftUI
#if os(macOS)
import AppKit
#endif
import OSLog
import UniformTypeIdentifiers

// MARK: - Matching

/// Suggests which existing login an imported Google Authenticator account belongs to.
nonisolated enum AuthenticatorImportMatching {

    nonisolated struct Candidate: Equatable, Identifiable {
        let id: String
        let name: String
        let username: String?
        let hasCode: Bool
        let score: Int
    }

    /// Editable, non-deleted logins whose name or website matches the issuer, or whose username
    /// matches the account; best match first. Read-only collection items are never offered.
    ///
    /// Security: master-password re-prompt logins are never offered either. Writing their code
    /// from here would skip the verification their editor requires; the user adds the code in
    /// that login's editor (which can scan the same export) after verifying.
    static func candidates(for account: AuthenticatorMigrationAccount, in items: [VaultItem],
                           canEdit: (VaultItem) -> Bool) -> [Candidate] {
        let issuer = normalized(account.issuer)
        let user = account.account?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
        var result: [Candidate] = []
        for item in items where !item.isDeleted && item.reprompt == 0 {
            guard case .login(let login) = item.content else { continue }
            var score = 0
            if !issuer.isEmpty {
                let name = normalized(item.name)
                let hosts = login.uris.compactMap { URL(string: $0.uri)?.host?.lowercased() }
                if name == issuer { score += 3 }
                else if name.contains(issuer) || hosts.contains(where: { $0.replacingOccurrences(of: ".", with: "").contains(issuer) }) {
                    score += 2
                }
            }
            if !user.isEmpty, login.username?.lowercased() == user { score += 2 }
            guard score > 0, canEdit(item) else { continue }
            result.append(Candidate(id: item.id, name: item.name, username: login.username,
                                    hasCode: !(login.totp ?? "").isEmpty, score: score))
        }
        return result.sorted { $0.score != $1.score ? $0.score > $1.score : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Editable logins whose name or username contains the text, by name; at most `limit`.
    static func search(_ text: String, in items: [VaultItem], canEdit: (VaultItem) -> Bool, limit: Int = 20) -> [Candidate] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        var result: [Candidate] = []
        for item in items where !item.isDeleted && item.reprompt == 0 {
            guard case .login(let login) = item.content,
                  item.name.localizedStandardContains(query) || login.username?.localizedStandardContains(query) == true,
                  canEdit(item) else { continue }
            result.append(Candidate(id: item.id, name: item.name, username: login.username,
                                    hasCode: !(login.totp ?? "").isEmpty, score: 0))
        }
        return Array(result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.prefix(limit))
    }

    private static func normalized(_ text: String?) -> String {
        (text ?? "").lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

// MARK: - View model

/// Imports accounts from Google Authenticator exports into logins.
///
/// Security: the parsed accounts hold shared secrets. They live only in `entries`, are never
/// logged, and are dropped on cancel, after import and on lock. Existing codes are replaced only
/// when the user ticks "Replace existing code" for that account.
@MainActor
final class AuthenticatorImportViewModel: ObservableObject {

    enum Destination: Hashable {
        case newLogin
        case existing(String)
    }

    struct Entry: Identifiable, Equatable {
        let account: AuthenticatorMigrationAccount
        var isSelected = true
        var destination: Destination = .newLogin
        var candidates: [AuthenticatorImportMatching.Candidate] = []
        var replaceExisting = false
        /// Finds a login the automatic matching did not suggest.
        var search = ""
        var id: String { account.uri }

        var target: AuthenticatorImportMatching.Candidate? {
            guard case .existing(let id) = destination else { return nil }
            return candidates.first { $0.id == id }
        }
        /// Selected, and not about to overwrite a code the user did not agree to replace.
        var willImport: Bool { isSelected && (target?.hasCode != true || replaceExisting) }
    }

    @Published var entries: [Entry] = []
    @Published private(set) var message: String?
    @Published private(set) var messageIsError = false
    @Published private(set) var isWorking = false
    @Published private(set) var partsLabel: String?
    @Published private(set) var skippedSummary: String?

    /// Opened by a setup link from another app: one website's code, not an export to collect.
    @Published private(set) var isSetupLink = false

    private let create: any CreateVaultItemUseCase
    private let edit: any EditVaultItemUseCase
    private let logger = Logger(subsystem: "com.vaultpass", category: "AuthenticatorImport")
    private var parts: Set<Int32> = []
    private var batchSize: Int32 = 0
    private var skippedCounterBased = 0
    private var skippedUnsupported = 0
    private var lockObserver: NSObjectProtocol?
    /// Bumped by `clear()` (cancel, close, lock). Detection or saving that finishes later
    /// compares it and drops its result, so cleared secrets never come back.
    private(set) var generation = 0

    init(create: any CreateVaultItemUseCase, edit: any EditVaultItemUseCase) {
        self.create = create
        self.edit = edit
        lockObserver = NotificationCenter.default.addObserver(forName: .vaultDidLock, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.clear() }
        }
    }

    isolated deinit {
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }
    }

    var selectedCount: Int { entries.filter(\.willImport).count }

    /// Logins offered as destinations, and the collection policy deciding which are editable.
    /// Set by the sheet when it appears.
    var items: [VaultItem] = []
    var canEdit: (VaultItem) -> Bool = { _ in true }

    func fail(_ text: String, acquiredAt: Int? = nil) {
        guard acquiredAt == nil || acquiredAt == generation else { return }
        show(text, error: true)
    }

    /// Finds export QR codes in an image. The image is dropped after detection.
    /// - Parameter acquiredAt: `generation` read when a drop or capture began; a cancel or lock
    ///   since then makes the late image be ignored.
    func scan(_ imageData: Data, detector: (any OneTimeCodeQRDetecting)?, acquiredAt: Int? = nil) async {
        guard acquiredAt == nil || acquiredAt == generation else { return }
        guard let detector else { return fail(OneTimeCodeQRError.unreadableImage.localizedDescription) }
        let started = generation
        do {
            let payloads = try await detector.qrPayloads(in: imageData)
            guard started == generation else { return }
            add(payloads: payloads)
        } catch let error as OneTimeCodeQRError {
            guard started == generation else { return }
            fail(error.localizedDescription)
        } catch {
            guard started == generation else { return }
            logger.error("Export QR detection failed: \(String(describing: type(of: error)), privacy: .public)")
            fail(OneTimeCodeQRError.unreadableImage.localizedDescription)
        }
    }

    /// Adds the code of a setup link another app opened (`OneTimeCodeLinkInbox`).
    func add(setupLink: String) {
        if AuthenticatorMigration.isMigrationLink(setupLink) { return add(payloads: [setupLink]) }
        if entries.isEmpty { isSetupLink = true }
        do {
            for setup in try OneTimeCodeQR.setups(from: [setupLink])
            where !entries.contains(where: { $0.account.uri == setup.uri }) {
                append(AuthenticatorMigrationAccount(id: entries.count, issuer: setup.issuer,
                                                     account: setup.account, uri: setup.uri))
            }
            message = nil
        } catch {
            // The message names the kind of problem, never the link.
            show(error.localizedDescription, error: true)
        }
    }

    /// Right after unlocking, a link can arrive before the items do. Accounts without any
    /// suggestion are matched again when the items change; a choice already made is kept.
    func matchAgain() {
        let waiting = entries.filter { $0.candidates.isEmpty && $0.destination == .newLogin }
        for entry in waiting {
            guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { continue }
            let candidates = AuthenticatorImportMatching.candidates(for: entry.account, in: items, canEdit: canEdit)
            entries[index].candidates = candidates
            if let best = candidates.first, candidates.dropFirst().first?.score != best.score {
                entries[index].destination = .existing(best.id)
            }
        }
    }

    private func append(_ account: AuthenticatorMigrationAccount) {
        let candidates = AuthenticatorImportMatching.candidates(for: account, in: items, canEdit: canEdit)
        var entry = Entry(account: account, candidates: candidates)
        // Suggest the best match only when it is unambiguous.
        if let best = candidates.first, candidates.dropFirst().first?.score != best.score {
            entry.destination = .existing(best.id)
        }
        entries.append(entry)
    }

    /// Adds the logins matching the typed text to the choices of one account.
    func search(_ text: String, entryID: Entry.ID) {
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else { return }
        let found = AuthenticatorImportMatching.search(text, in: items, canEdit: canEdit)
        var candidates = AuthenticatorImportMatching.candidates(for: entries[index].account, in: items, canEdit: canEdit)
        // The current choice stays in the list, or the picker would show nothing selected.
        if let target = entries[index].target, !candidates.contains(where: { $0.id == target.id }) { candidates.append(target) }
        candidates += found.filter { hit in !candidates.contains { $0.id == hit.id } }
        entries[index].candidates = candidates
        if let first = found.first { entries[index].destination = .existing(first.id) }
        entries[index].replaceExisting = false
    }

    /// Adds the accounts of every export link among `payloads` (QR texts or pasted text).
    func add(payloads: [String]) {
        let links = payloads.filter(AuthenticatorMigration.isMigrationLink)
        guard !links.isEmpty else {
            show("No Google Authenticator export was found. In Authenticator, choose Transfer Accounts, then Export Accounts.", error: true)
            return
        }
        var added = 0
        for link in links {
            do {
                let batch = try AuthenticatorMigration.parse(link)
                if batch.batchSize > 1 {
                    batchSize = batch.batchSize
                    parts.insert(batch.batchIndex)
                }
                skippedCounterBased += batch.skippedCounterBased
                skippedUnsupported += batch.skippedUnsupported
                for account in batch.accounts where !entries.contains(where: { $0.account.uri == account.uri }) {
                    append(account)
                    added += 1
                }
            } catch let error as AuthenticatorMigrationError {
                show(error.localizedDescription, error: true)
                return
            } catch {
                logger.error("Export parsing failed: \(String(describing: type(of: error)), privacy: .public)")
                show(AuthenticatorMigrationError.invalidData.localizedDescription, error: true)
                return
            }
        }
        updateSummaries()
        if added == 0, entries.isEmpty {
            show(OneTimeCodeQRError.migrationExport.localizedDescription, error: true)
        } else if let partsLabel, Int32(parts.count) < batchSize {
            show("\(partsLabel). Add the remaining QR codes to import every account.", error: false)
        } else {
            message = nil
        }
    }

    /// Saves the chosen accounts. Returns the number imported.
    @discardableResult
    func importSelected(readOnly: Bool) async -> Int {
        guard !readOnly else {
            show(VaultAccessError.readOnly.localizedDescription, error: true)
            return 0
        }
        guard !isWorking else { return 0 }
        let started = generation
        isWorking = true
        defer { isWorking = false }
        var imported = 0
        var failed = 0
        var importedIDs: Set<String> = []
        for entry in entries where entry.willImport {
            guard started == generation else { break }
            do {
                switch entry.destination {
                case .newLogin:
                    var draft = DraftVaultItem.blank(type: .login)
                    draft.name = entry.account.issuer ?? entry.account.account ?? "One-Time Code"
                    if case .login(var login) = draft.content {
                        login.username = entry.account.account
                        login.totp = entry.account.uri
                        login.uris = []
                        draft.content = .login(login)
                    }
                    _ = try await create.execute(draft: draft)
                case .existing(let id):
                    // Re-checked at save time: the item may have changed since it was offered.
                    guard let item = items.first(where: { $0.id == id }), item.reprompt == 0, canEdit(item)
                    else { failed += 1; continue }
                    var draft = DraftVaultItem(item)
                    guard case .login(var login) = draft.content else { failed += 1; continue }
                    login.totp = entry.account.uri
                    draft.content = .login(login)
                    _ = try await edit.execute(draft: draft)
                }
                imported += 1
                importedIDs.insert(entry.id)
            } catch {
                failed += 1
                // Only the type: the error text could name the item.
                logger.error("Import of one account failed: \(String(describing: type(of: error)), privacy: .public)")
            }
        }
        // Cancelled or locked meanwhile: everything was already cleared; report nothing.
        guard started == generation else { return imported }
        // Imported secrets leave memory; failed ones stay so the user can retry.
        entries.removeAll { importedIDs.contains($0.id) }
        if failed > 0 {
            show("\(imported) imported, \(failed) could not be saved. Try again.", error: true)
        } else {
            show(imported == 1 ? "1 account imported." : "\(imported) accounts imported.", error: false)
        }
        return imported
    }

    /// Drops every secret. Called on cancel, close and lock.
    func clear() {
        generation &+= 1
        entries = []
        isSetupLink = false
        parts = []
        batchSize = 0
        skippedCounterBased = 0
        skippedUnsupported = 0
        partsLabel = nil
        skippedSummary = nil
        message = nil
    }

    private func updateSummaries() {
        partsLabel = batchSize > 1 ? "\(parts.count) of \(batchSize) parts added" : nil
        var summary = AuthenticatorMigrationBatch()
        summary.skippedCounterBased = skippedCounterBased
        summary.skippedUnsupported = skippedUnsupported
        skippedSummary = summary.skippedSummary
    }

    private func show(_ text: String, error: Bool) {
        message = text
        messageIsError = error
    }
}

// MARK: - Sheet

/// File > Import Google Authenticator Export… and the Codes screen. Lists the accounts with
/// checkboxes, suggests a matching login, and asks before replacing an existing code.
struct AuthenticatorImportSheet: View {
    @ObservedObject var model: AuthenticatorImportViewModel
    let items: [VaultItem]
    /// Changes with `items`; compared instead of the whole vault on every body update.
    let itemsRevision: Int
    let readOnly: Bool
    let canEdit: (VaultItem) -> Bool
    var onImported: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @Environment(\.oneTimeCodeQRDetector) private var detector
    @State private var pastedLink = ""
    @State private var isDropTargeted = false

    private let logger = Logger(subsystem: "com.vaultpass", category: "AuthenticatorImport")

    var body: some View {
        NavigationStack {
            Form {
                if !model.isSetupLink {
                    Section {
                        sources
                    } footer: {
                        Text("In Google Authenticator, choose Transfer Accounts > Export Accounts, then add each QR code here by image, screen capture or drag and drop.")
                    }
                }
                if let message = model.message {
                    InlineNotice(message: message, isError: model.messageIsError)
                }
                if readOnly {
                    InlineNotice(message: VaultAccessError.readOnly.localizedDescription, isError: true)
                }
                if !model.entries.isEmpty {
                    Section {
                        ForEach(model.entries) { entry in entryRow(binding(for: entry)) }
                    } header: {
                        Text(model.isSetupLink ? "Account" : "Accounts")
                    } footer: {
                        VStack(alignment: .leading) {
                            Text("Logins that ask for your master password are not offered here; add their code in the login's editor.")
                            if let parts = model.partsLabel { Text(parts) }
                            if let skipped = model.skippedSummary { Text(skipped) }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(model.isSetupLink ? "Set Up Verification Code" : "Import Google Authenticator Export")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.clear(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.isSetupLink ? "Add Code" : model.selectedCount > 0 ? "Import \(model.selectedCount)" : "Import") {
                        Task {
                            let count = await model.importSelected(readOnly: readOnly)
                            if count > 0 { onImported() }
                            if model.entries.isEmpty, !model.messageIsError { dismiss() }
                        }
                    }
                    .disabled(model.selectedCount == 0 || model.isWorking || readOnly)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: ControlMetrics.editorMinWidth, idealWidth: ControlMetrics.editorIdealWidth,
               minHeight: ControlMetrics.editorMinHeight)
        #endif
        .onAppear { model.items = items; model.canEdit = canEdit; model.matchAgain() }
        .onChange(of: itemsRevision) { _, _ in model.items = items; model.matchAgain() }
        .onDisappear { model.clear(); pastedLink = "" }
        #if os(macOS)
        .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted, perform: drop)
        #endif
    }

    @ViewBuilder
    private var sources: some View {
        #if os(macOS)
        HStack {
            Button("Choose Image…", systemImage: "photo") {
                switch OneTimeCodeImageSource.chooseFile() {
                case .success(let data)?: Task { await model.scan(data, detector: detector) }
                case .failure(let error)?: model.fail(error.localizedDescription)
                case nil: break
                }
            }
            Button("Paste", systemImage: "doc.on.clipboard", action: paste)
            Button("Capture from Screen…", systemImage: "rectangle.dashed", action: captureScreen)
        }
        .disabled(model.isWorking || detector == nil)
        #else
        // iPhone and iPad open this sheet for setup links; an export link can still be pasted.
        Button("Paste Export Link", systemImage: "doc.on.clipboard", action: paste)
            .disabled(model.isWorking)
        #endif
        TextField("Export link", text: $pastedLink, prompt: Text("otpauth-migration://…"))
            .onSubmit(addLink)
            .accessibilityHint("Paste the text of an export QR code, then press Return")
    }

    /// Looked up by ID, not index: Cancel, import and lock empty `entries` while the rows are
    /// still on screen, and an index binding then read past the end (a crash on iPhone).
    private func binding(for entry: AuthenticatorImportViewModel.Entry) -> Binding<AuthenticatorImportViewModel.Entry> {
        Binding(get: { [model] in model.entries.first { $0.id == entry.id } ?? entry },
                set: { [model] value in
                    if let index = model.entries.firstIndex(where: { $0.id == entry.id }) { model.entries[index] = value }
                })
    }

    @ViewBuilder
    private func entryRow(_ entry: Binding<AuthenticatorImportViewModel.Entry>) -> some View {
        let value = entry.wrappedValue
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            Toggle(isOn: entry.isSelected) {
                Text(value.account.title).font(Typography.fieldValue)
            }
            if value.isSelected {
                if model.isSetupLink {
                    TextField("Find a Login", text: entry.search, prompt: Text("Name or username"))
                        .onChange(of: value.search) { _, text in model.search(text, entryID: value.id) }
                }
                Picker("Save to", selection: entry.destination) {
                    Text("New Login").tag(AuthenticatorImportViewModel.Destination.newLogin)
                    ForEach(value.candidates) { candidate in
                        Text(candidate.username.map { "\(candidate.name) (\($0))" } ?? candidate.name)
                            .tag(AuthenticatorImportViewModel.Destination.existing(candidate.id))
                    }
                }
                if value.target?.hasCode == true {
                    Toggle("Replace existing code", isOn: entry.replaceExisting)
                        .help("This login already has a one-time code. It is kept unless you choose to replace it.")
                }
            }
        }
        .padding(.vertical, Spacing.rowVertical)
    }

    private func addLink() {
        let link = pastedLink
        pastedLink = ""
        model.add(payloads: [link])
    }

    #if os(iOS)
    private func paste() {
        if let text = UIPasteboard.general.string, AuthenticatorMigration.isMigrationLink(text) {
            model.add(payloads: [text])
        } else {
            model.add(payloads: [])
        }
    }
    #else
    private func paste() {
        if let text = NSPasteboard.general.string(forType: .string), AuthenticatorMigration.isMigrationLink(text) {
            model.add(payloads: [text])
        } else if let image = OneTimeCodeImageSource.pastedImage() {
            Task { await model.scan(image, detector: detector) }
        } else {
            model.add(payloads: [])
        }
    }

    private func captureScreen() {
        let model = self.model
        let detector = self.detector
        let logger = self.logger
        let started = model.generation
        Task {
            // Kept alive by this task until the picker returns.
            let capture = ScreenQRCapture()
            do {
                if let data = try await capture.pickAndCapture() { await model.scan(data, detector: detector, acquiredAt: started) }
            } catch {
                logger.error("Screen capture failed: \(String(describing: type(of: error)), privacy: .public)")
                model.fail(OneTimeCodeQRError.unreadableImage.localizedDescription, acquiredAt: started)
            }
        }
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        let model = self.model
        let detector = self.detector
        let started = model.generation
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    switch OneTimeCodeImageSource.read(url) {
                    case .success(let data): await model.scan(data, detector: detector, acquiredAt: started)
                    case .failure(let error): model.fail(error.localizedDescription, acquiredAt: started)
                    }
                }
            }
            return true
        }
        provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
            Task { @MainActor in
                if let data { await model.scan(data, detector: detector, acquiredAt: started) }
                else { model.fail(OneTimeCodeQRError.unreadableImage.localizedDescription, acquiredAt: started) }
            }
        }
        return true
    }
    #endif
}

#if DEBUG
#Preview("Authenticator Import View") {
    CanvasPreview { data in
        AuthenticatorImportSheet(model: .init(create: data.container.createVaultItemUseCase, edit: data.container.editVaultItemUseCase), items: data.items, itemsRevision: 1, readOnly: false, canEdit: { _ in true })
    }
}
#endif
