import Combine
import Foundation
import SwiftUI

/// Every import and export route behind one entry point: receiving through macOS from any
/// app (Apple Passwords today, 1Password when its Mac app offers it), a 1Password .1pux file,
/// Bitwarden and browser export files, sending to another app, exporting the vault to a file,
/// and the transfer history kept on this Mac.
@MainActor
final class CredentialExchangeViewModel: ObservableObject {
    enum Mode { case hub, importing, exporting, onePassword, history, appleSync, vaultFile, vaultExport }

    enum ExportFilter: String, CaseIterable, Identifiable {
        case all, changed, neverSent
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: "All items"
            case .changed: "Changed since last transfer"
            case .neverSent: "Never sent"
            }
        }
    }

    enum TagHandling: String, CaseIterable, Identifiable {
        case field, folder
        var id: String { rawValue }
        var title: String { self == .field ? "Keep as a Tags field" : "Use the first tag as folder" }
    }

    @Published var isPresented = false
    @Published private(set) var mode = Mode.hub
    @Published private(set) var preview: CredentialImportPreview? {
        didSet {
            updateReviewRows()
            duplicates = (preview?.entries ?? []).filter { $0.isDuplicate && $0.prior == nil }
            canOverwriteDuplicates = duplicates.contains { duplicateOverwrite($0) != nil }
            canReplaceDuplicates = duplicates.contains { duplicateReplacement($0) != nil }
        }
    }
    /// Kept, not computed: the review reads it on every render, with up to 10,000 entries.
    private(set) var duplicates: [CredentialImportEntry] = []
    /// The running or finished import, shown instead of the review; nil during the review.
    @Published private(set) var progress: CredentialImportProgress?
    /// What the last import did, shown at home after the sheet closed.
    @Published var completion: CredentialImportCompletion?
    /// Held until the sheet is gone: an alert asked for while a sheet closes is dropped by SwiftUI.
    private var pendingCompletion: CredentialImportCompletion?
    /// Sent when an import is over and the app should show its first screen again.
    let importFinished = PassthroughSubject<Void, Never>()
    private var stopRequested = false
    /// App-layer services the item preview needs; nil leaves only the list of values.
    var previewServices: CredentialImportPreviewServices?
    @Published private(set) var reviewRows: [CredentialImportEntry] = []
    private var reviewSort = [ImportReviewComparator(key: .name)]
    func sortReview(_ order: [ImportReviewComparator]) { reviewSort = order; updateReviewRows() }
    private func updateReviewRows() { reviewRows = (preview?.entries ?? []).sorted(using: reviewSort) }
    /// Chosen action per entry ID; see `options(for:)`.
    @Published var actions: [String: CredentialImportAction] = [:]
    @Published var recreateSourceFolders = false
    @Published var tagHandling = TagHandling.field
    @Published private(set) var destination: CredentialExchangeDestination?
    @Published var destinationConfirmed = false
    /// The unencrypted file just read (.1pux, plain JSON or CSV), so the user can be offered to
    /// move it to the Trash.
    @Published private(set) var importedFile: URL?
    @Published private(set) var fileTrashed = false
    /// Moves `importedFile` to the Trash through the use case that read it.
    private var trashImportedFile: (@MainActor (URL) async throws -> Void)?

    // Vault file import: a protected file asks for its password before the review.
    @Published private(set) var pendingVaultFile: URL?
    @Published private(set) var filePasswordNeeded = false
    @Published private(set) var filePasswordError: String?

    // Vault export: format, file password, warning for plain text, then the master password.
    @Published var vaultExportFormat = VaultExportFormat.passwordProtectedJSON {
        didSet {
            guard vaultExportFormat != oldValue else { return }
            plainExportConfirmed = false
            needsMasterPassword = false
            exportPasswordError = nil
            wipeExportPassword()
        }
    }
    @Published var confirmingPlainExport = false
    @Published private(set) var exportPasswordError: String?
    private var plainExportConfirmed = false
    /// The checked file password, held from the check until the export ends.
    private var exportFilePassword: Data?
    /// Shows the save panel. Set by the App layer, which owns AppKit; nil hides the export.
    var chooseExportDestination: (@MainActor (String) -> URL?)?
    /// Set when the selection adds passkeys to existing logins and the user has not confirmed.
    @Published var confirmingPasskeyMerge = false
    private var passkeyMergeConfirmed = false

    @Published private(set) var exportItems: [VaultItem] = []
    /// Shown when the selection contains master-password re-prompt items and the password has
    /// not been entered for this export.
    @Published private(set) var needsMasterPassword = false
    @Published private(set) var masterPasswordError: String?
    /// Valid for one export only; cleared when it ends or the sheet closes.
    private var repromptVerified = false
    @Published private(set) var exportStatus: [String: CredentialTransferStatus] = [:]
    @Published var exportFilter = ExportFilter.all { didSet { preselectForFilter() } }
    @Published var exportSearch = ""
    @Published private(set) var history: [CredentialTransferRecord] = []
    /// Shown when the history cannot be read or written; transfers still work without it.
    @Published private(set) var historyNotice: String?

    @Published private(set) var folders: [Folder] = []
    @Published var selection = Set<String>()
    @Published var folderID: String?
    @Published private(set) var organizations: [Organization] = []
    @Published private(set) var collections: [OrgCollection] = []
    @Published var organizationID: String?
    @Published var collectionIDs = Set<String>()
    @Published private(set) var busy = false
    @Published private(set) var completed = 0
    @Published private(set) var total = 0
    @Published private(set) var message: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var readOnly = true
    /// Why importing and sending are unavailable; nil while they are allowed. Kept apart from
    /// `readOnly` so the guidance names the real cause instead of always asking to unlock.
    @Published private(set) var accessBlock: AccessBlock? = .checking

    enum AccessBlock: Equatable {
        /// Access has not been read yet; no guidance until it is known.
        case checking
        case locked
        /// No account is signed in.
        case noAccount
        /// Unlocked, but the vault is an offline, read-only snapshot (or is being refreshed).
        case offline
    }

    /// Guidance for the hub when transfers are blocked, derived from `accessBlock`.
    var accessNotice: String? {
        switch accessBlock {
        case nil, .checking?: nil
        case .locked?: "Unlock your vault to import or send credentials."
        case .noAccount?: "Sign in to an account to import or send credentials."
        case .offline?: "This vault is offline and read-only. Connect and sync to import or send credentials."
        }
    }

    private let vault: any VaultRepository
    private let importer: any ImportCredentialsUseCase
    private let exporter: any ExportCredentialsUseCase
    private let create: any CreateVaultItemUseCase
    private let onePassword: (any ImportOnePasswordFileUseCase)?
    private let historyStore: (any CredentialTransferHistoryStore)?
    private let currentDestination: @MainActor () -> CredentialExchangeDestination?
    private let availability: @MainActor () -> String?
    private let merger: (any CredentialImportPasskeyMerging)?
    private let uploader: (any UploadAttachmentUseCase)?
    /// VaultPass IDs of the items imported from the open review, by source item ID.
    private var importedItemIDs: [String: String] = [:]
    private let verifyPassword: (@MainActor (Data) async throws -> Void)?
    private let vaultFiles: (any ImportVaultFileUseCase)?
    private let vaultExport: (any ExportVaultFileUseCase)?
    private var operation: Task<Void, Never>?
    var onImportCompleted: (() -> Void)?
    /// The guided two-way sync; nil where it is not offered.
    let appleSync: AppleSyncViewModel?

    init(vault: any VaultRepository, importer: any ImportCredentialsUseCase,
         exporter: any ExportCredentialsUseCase, create: any CreateVaultItemUseCase,
         onePassword: (any ImportOnePasswordFileUseCase)? = nil,
         history: (any CredentialTransferHistoryStore)? = nil,
         destination: @escaping @MainActor () -> CredentialExchangeDestination? = { nil },
         availability: @escaping @MainActor () -> String? = { nil },
         merger: (any CredentialImportPasskeyMerging)? = nil,
         uploader: (any UploadAttachmentUseCase)? = nil,
         verifyPassword: (@MainActor (Data) async throws -> Void)? = nil,
         appleSync: AppleSyncViewModel? = nil,
         vaultFiles: (any ImportVaultFileUseCase)? = nil,
         vaultExport: (any ExportVaultFileUseCase)? = nil) {
        self.appleSync = appleSync
        self.vaultFiles = vaultFiles
        self.vaultExport = vaultExport
        self.vault = vault
        self.importer = importer
        self.exporter = exporter
        self.create = create
        self.onePassword = onePassword
        self.historyStore = history
        self.currentDestination = destination
        self.availability = availability
        // The vault repository adds passkeys to existing logins when it can.
        self.merger = merger ?? (vault as? any CredentialImportPasskeyMerging)
        self.verifyPassword = verifyPassword
        self.uploader = uploader
    }

    var canReadOnePasswordFiles: Bool { onePassword != nil }
    var canImportVaultFiles: Bool { vaultFiles != nil }
    /// An export always re-checks the master password and needs a save panel.
    var canExportVault: Bool { vaultExport != nil && verifyPassword != nil && chooseExportDestination != nil }
    var keepsHistory: Bool { historyStore != nil }
    var canAddPasskeysToExisting: Bool { merger != nil }
    /// Nil when this build can take part in credential transfers. Checked once: it reads the
    /// app's own signature, which does not change while it runs.
    lazy var availabilityProblem: String? = availability()

    var canProceed: Bool {
        guard !busy, !readOnly, !selection.isEmpty else { return false }
        switch mode {
        case .exporting:
            return selection.count <= CredentialExchangeLimits.maximumExportItems
        case .importing:
            // The destination is only for new items; an overwritten one stays where it is.
            let hasDestination = organizationID == nil || !collectionIDs.isEmpty
                || !selection.contains { (actions[$0] ?? .create) == .create }
            return preview != nil && hasDestination
                && (destination == nil || destinationConfirmed)
        case .hub, .onePassword, .history, .appleSync, .vaultFile, .vaultExport:
            return false
        }
    }

    // MARK: - Export review

    var exportSummary: String {
        Self.exportSummary(items: exportItems.filter { selection.contains($0.id) && !$0.isDeleted })
    }

    static func exportSummary(items: [VaultItem]) -> String {
        var logins = 0, cards = 0, notes = 0, identities = 0, keys = 0, passkeys = 0
        for item in items where !item.isDeleted {
            switch item.content {
            case .login(let login): logins += 1; passkeys += login.passkeys.count
            case .card: cards += 1
            case .secureNote: notes += 1
            case .identity: identities += 1
            case .sshKey: keys += 1
            }
        }
        let attachments = items.filter { !$0.isDeleted }.reduce(0) { $0 + $1.attachments.count }
        let unreadable = items.filter { !$0.isDeleted && $0.hasUnreadableFields }.count
        let warning = unreadable == 0 ? "" : " Warning: \(unreadable) selected items have fields that could not be decrypted; those fields are exported empty."
        return "Exports: \(logins) logins, \(cards) cards, \(notes) secure notes, \(identities) identities, \(keys) SSH keys and \(passkeys) passkeys. Skips: \(attachments) attachments. Anything that cannot be converted is listed after the export." + warning
    }

    /// National identification numbers (resident registration, My Number, a US SSN…) are sent
    /// like any other value, so the review says so before anything leaves VaultPass.
    static func containsNationalNumber(_ item: VaultItem) -> Bool {
        let fields: [CustomField]
        switch item.content {
        case .identity(let identity):
            if identity.ssn?.isEmpty == false { return true }
            fields = identity.customFields
        case .login(let login): fields = login.customFields
        case .card(let card): fields = card.customFields
        case .secureNote(let note): fields = note.customFields
        case .sshKey(let key): fields = key.customFields
        }
        return fields.contains { ItemTemplate.isNationalNumberField($0.name) && $0.value?.isEmpty == false }
    }

    var nationalNumberNotice: String? {
        let count = exportItems.filter { selection.contains($0.id) && Self.containsNationalNumber($0) }.count
        guard count > 0 else { return nil }
        return "\(count) selected \(count == 1 ? "item includes" : "items include") a national identification number (for example a resident registration, My Number or Social Security number). It will be sent to the receiving app."
    }

    var visibleExportItems: [VaultItem] {
        let query = exportSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return exportItems.filter { item in
            guard query.isEmpty || item.name.localizedCaseInsensitiveContains(query) else { return false }
            switch exportFilter {
            case .all: return true
            case .changed: if case .changed = exportStatus[item.id] { return true }; return false
            case .neverSent: return exportStatus[item.id] == .neverSent || exportStatus[item.id] == nil
            }
        }
    }

    func statusLabel(_ item: VaultItem) -> String? {
        guard keepsHistory, let status = exportStatus[item.id] else { return nil }
        return status.label
    }

    var selectedRepromptCount: Int {
        exportItems.filter { selection.contains($0.id) && $0.reprompt != 0 }.count
    }

    /// Selects the visible items, up to the per-transfer limit. Items that ask for the master
    /// password are never selected automatically: the user ticks them deliberately.
    func selectVisible() {
        let visible = visibleExportItems.filter { $0.reprompt == 0 }.map(\.id)
        selection = Set(visible.prefix(CredentialExchangeLimits.maximumExportItems))
    }

    private func preselectForFilter() {
        guard mode == .exporting, exportFilter != .all else { return }
        selectVisible()
    }

    // MARK: - Import review

    /// The actions an entry offers: always a new item; an update when the same source item was
    /// received before into an item of the same kind; adding passkeys to a matching login.
    func options(for entry: CredentialImportEntry) -> [CredentialImportAction] {
        var result: [CredentialImportAction] = [.create]
        // Reading the kind must not materialize a VaultItem (including all fields and URIs)
        // once per candidate, particularly for large groups of similarly named duplicates.
        let kind: ItemType = switch entry.draft.content {
        case .login: .login
        case .card: .card
        case .identity: .identity
        case .secureNote: .secureNote
        case .sshKey: .sshKey
        }
        if let prior = entry.prior, prior.state != .missing,
           let existing = existingItems[prior.itemID],
           CredentialImportApplier.kind(existing.content) == kind {
            result.append(.update(itemID: prior.itemID))
        }
        for target in entry.overwriteTargets where existingItems[target.itemID] != nil && target.itemID != entry.prior?.itemID {
            result.append(.overwrite(itemID: target.itemID))
        }
        for itemID in ([entry.prior].compactMap { $0?.state == .missing ? nil : $0?.itemID } + entry.overwriteTargets.map(\.itemID)).uniqued()
        where existingItems[itemID].map({ $0.canBeReplacedByImport && CredentialImportApplier.kind($0.content) == kind }) == true {
            result.append(.replace(itemID: itemID))
        }
        if canAddPasskeysToExisting, entry.origin.passkeyCount > 0, let target = entry.mergeTarget {
            result.append(.addPasskeys(itemID: target.itemID))
        }
        return result
    }

    func title(for action: CredentialImportAction, in entry: CredentialImportEntry) -> String {
        switch action {
        case .create: "Add as new item"
        case .update: "Update the item received before"
        case .overwrite(let id):
            "Overwrite “\(Self.targetTitle(id, in: entry))”"
        case .replace(let id):
            "Replace “\(entry.overwriteTargets.contains { $0.itemID == id } ? Self.targetTitle(id, in: entry) : existingItems[id]?.name ?? "existing item")” (delete it)"
        case .addPasskeys: "Add passkey to “\(entry.mergeTarget?.name ?? "existing login")”"
        }
    }

    /// More than the name only where two targets share it; numbered when the rest is the same too.
    static func targetTitle(_ id: String, in entry: CredentialImportEntry) -> String {
        guard let target = entry.overwriteTargets.first(where: { $0.itemID == id }) else { return "existing item" }
        func full(_ target: CredentialImportTarget) -> String {
            ([target.name] + [target.detail, target.reviewedRevision?.formatted(date: .abbreviated, time: .shortened)]
                .compactMap { $0 }.filter { !$0.isEmpty }).joined(separator: ", ")
        }
        guard entry.overwriteTargets.filter({ $0.name == target.name }).count > 1 else { return target.name }
        let title = full(target)
        let same = entry.overwriteTargets.filter { full($0) == title }
        guard same.count > 1, let index = same.firstIndex(of: target) else { return title }
        return title + " (\(index + 1))"
    }

    func status(for entry: CredentialImportEntry) -> String {
        if let prior = entry.prior {
            switch prior.state {
            case .unchanged where isUnchangedRepeat(entry): return "Unchanged since last transfer"
            case .unchanged: return "Received before; changed in source"
            case .changedInVaultPass: return "Conflict: edited in VaultPass since received"
            case .missing: return "Received before; deleted in VaultPass"
            }
        }
        var parts: [String] = []
        if entry.isDuplicate {
            let inBatchOnly = entry.isInBatchDuplicate && entry.overwriteTargets.isEmpty && entry.mergeTarget == nil
            parts.append(inBatchOnly ? "Duplicate in this import" : "Duplicate")
            switch action(for: entry) {
            case .overwrite(let id):
                if let found = differences(entry, with: id) {
                    parts.append(found.isEmpty ? "Same values" : found.count == 1 ? "1 difference" : "\(found.count) differences")
                }
            case .addPasskeys(let id):
                if let other = differences(entry, with: id)?.filter({ $0.key != .passkeys }), !other.isEmpty {
                    parts.append(other.count == 1 ? "1 other difference" : "\(other.count) other differences")
                }
            case .create, .update, .replace:
                break
            }
        } else if entry.overwriteTargets.contains(where: { existingItems[$0.itemID] != nil }) {
            parts.append("Similar to an existing item")
        }
        if entry.origin.isArchived { parts.append("Archived in source") }
        if entry.origin.passkeyCount > 0 { parts.append(entry.mergeTarget == nil ? "Has passkey" : "Passkey for an existing login") }
        if !entry.origin.attachments.isEmpty { parts.append("Has attached files") }
        return parts.isEmpty ? "New" : parts.joined(separator: " · ")
    }

    /// Items an entry may be written into, by VaultPass ID.
    private var existingItems: [String: VaultItem] = [:]
    /// Those whose collection hides passwords from this user.
    private var concealedItemIDs: Set<String> = []
    /// VaultPass IDs of source items that are in the vault from an earlier import.
    private var linkTargets: [String: String] = [:]
    /// Source items this import creates by default; a link to one is made only by updating its item.
    private var newSources: Set<String> = []
    /// Comparing 10,000 entries on every table update would stall it.
    private var differenceCache: [FieldChoiceKey: [CredentialImportField]] = [:]

    private static func linkTargets(_ entries: [CredentialImportEntry]) -> [String: String] {
        entries.reduce(into: [:]) { known, entry in
            guard let source = entry.origin.sourceItemID, let prior = entry.prior, prior.state != .missing else { return }
            known[source] = prior.itemID
        }
    }

    private func isUnchangedRepeat(_ entry: CredentialImportEntry) -> Bool {
        guard let prior = entry.prior else { return false }
        return differences(entry, with: prior.itemID)?.isEmpty == true
    }

    /// Default choice per entry. A repeat of an item left untouched in VaultPass updates it; an
    /// edit made in VaultPass since is a conflict and is skipped unless the user selects it;
    /// duplicates, archived and unchanged items start unselected. A duplicate's action is to
    /// overwrite, so that selecting everything does not fill the vault with second copies.
    private func applyDefaults(_ preview: CredentialImportPreview) {
        var chosen: [String: CredentialImportAction] = [:]
        var selected = Set<String>()
        for entry in preview.entries {
            let offered = options(for: entry)
            if let prior = entry.prior, offered.contains(.update(itemID: prior.itemID)) {
                chosen[entry.id] = .update(itemID: prior.itemID)
                if prior.state == .unchanged, !isUnchangedRepeat(entry) { selected.insert(entry.id) }
            } else if entry.isDuplicate, let target = entry.mergeTarget, offered.contains(.addPasskeys(itemID: target.itemID)) {
                // The login is there already, its passkey is not (the preview drops those the vault
                // has): left out as a plain duplicate, the passkey would be lost unnoticed. Adding
                // it asks for confirmation before anything is written.
                chosen[entry.id] = .addPasskeys(itemID: target.itemID)
                selected.insert(entry.id)
            } else {
                chosen[entry.id] = duplicateOverwrite(entry, offered: offered) ?? .create
                if entry.isCreatedByDefault { selected.insert(entry.id) }
            }
        }
        actions = chosen
        selection = selected
    }

    private func duplicateOverwrite(_ entry: CredentialImportEntry, offered: [CredentialImportAction]? = nil) -> CredentialImportAction? {
        guard entry.isDuplicate else { return nil }
        return (offered ?? options(for: entry)).first { if case .overwrite = $0 { true } else { false } }
    }

    // MARK: - Field choices

    private struct FieldChoiceKey: Hashable { let entryID: String; let itemID: String }

    /// The user's choices per entry and target; absent while the defaults apply.
    @Published private var fieldChoices: [FieldChoiceKey: Set<CredentialImportField.Key>] = [:]

    enum DuplicateHandling { case skip, overwrite, replace, addNew }

    /// Best match first, as offered.
    private func duplicateReplacement(_ entry: CredentialImportEntry) -> CredentialImportAction? {
        options(for: entry).first { if case .replace = $0 { true } else { false } }
    }

    /// Kept with `duplicates`, for the same reason.
    private(set) var canOverwriteDuplicates = false
    private(set) var canReplaceDuplicates = false

    /// A bulk overwrite or replacement must not leave a previous "Add as New" choice
    /// selected for duplicates without an eligible target.
    func resolveDuplicates(_ handling: DuplicateHandling) {
        guard !busy else { return }
        var actions = actions, selection = selection
        for entry in duplicates {
            switch handling {
            case .skip: selection.remove(entry.id)
            case .addNew:
                actions[entry.id] = .create
                selection.insert(entry.id)
            case .overwrite:
                guard let action = duplicateOverwrite(entry) else { selection.remove(entry.id); continue }
                actions[entry.id] = action
                selection.insert(entry.id)
            case .replace:
                guard let action = duplicateReplacement(entry) else { selection.remove(entry.id); continue }
                actions[entry.id] = action
                selection.insert(entry.id)
            }
        }
        self.actions = actions
        self.selection = selection
    }

    /// The item whose fields the action writes.
    private static func target(_ action: CredentialImportAction) -> String? {
        switch action {
        case .update(let id), .overwrite(let id): id
        case .create, .replace, .addPasskeys: nil
        }
    }

    func action(for entry: CredentialImportEntry) -> CredentialImportAction { actions[entry.id] ?? .create }

    /// Like choosing a field, choosing an action opts this row into the import.
    func chooseAction(_ action: CredentialImportAction, for entry: CredentialImportEntry) {
        guard !busy, options(for: entry).contains(action) else { return }
        actions[entry.id] = action
        selection.insert(entry.id)
    }

    /// The existing item the entry's action changes or deletes.
    func existingItem(for entry: CredentialImportEntry) -> VaultItem? {
        let action = action(for: entry)
        if case .replace(let id) = action { return existingItems[id] }
        return Self.target(action).flatMap { existingItems[$0] }
    }

    /// True when the user chooses field by field what is written.
    func choosesFields(for entry: CredentialImportEntry) -> Bool { Self.target(action(for: entry)) != nil }

    private func differences(_ entry: CredentialImportEntry, with itemID: String) -> [CredentialImportField]? {
        let key = FieldChoiceKey(entryID: entry.id, itemID: itemID)
        if let known = differenceCache[key] { return known }
        guard let existing = existingItems[itemID] else { return nil }
        let found = CredentialImportMerge.differences(existing: existing, entry: entry, configuration: FieldIntegrations.current,
                                                      links: .init(imported: linkTargets, new: newSources))
        differenceCache[key] = found
        return found
    }

    /// What the preview lists: the differences for an update or overwrite, otherwise all values.
    func previewFields(for entry: CredentialImportEntry) -> [CredentialImportField] {
        switch action(for: entry) {
        case .create: return CredentialImportMerge.contents(of: entry)
        case .replace(let id):
            let replacement = entry.replacementDrafts[id] ?? entry.draft
            var replacedEntry = entry
            replacedEntry.draft = replacement
            if case .login(let login) = replacement.content {
                replacedEntry.origin.passkeyCount = login.passkeys.count
            } else {
                replacedEntry.origin.passkeyCount = 0
            }
            return CredentialImportMerge.contents(of: replacedEntry)
        case .addPasskeys: return CredentialImportMerge.contents(of: entry).filter { $0.key == .passkeys }
        case .update(let id), .overwrite(let id): return differences(entry, with: id) ?? []
        }
    }

    func chosenFields(for entry: CredentialImportEntry) -> Set<CredentialImportField.Key> {
        let action = action(for: entry)
        guard let itemID = Self.target(action) else { return [] }
        return fieldChoices[.init(entryID: entry.id, itemID: itemID)]
            ?? CredentialImportMerge.defaults(differences(entry, with: itemID) ?? [], action: action)
    }

    /// Choosing a field also selects the entry: a choice for an item that stays unticked would
    /// silently do nothing.
    func setChosen(_ keys: Set<CredentialImportField.Key>, for entry: CredentialImportEntry) {
        guard !busy, let itemID = Self.target(action(for: entry)) else { return }
        fieldChoices[.init(entryID: entry.id, itemID: itemID)] = keys
        if !keys.isEmpty { selection.insert(entry.id) }
    }

    // MARK: Confirming an overwrite

    /// Set when the selection overwrites existing items and the user has not confirmed exactly that.
    @Published var confirmingOverwrite = false
    private var pendingOverwrite: ExistingItemsPlan?
    private var confirmedOverwrite = ExistingItemsPlan()

    /// What an import does to existing items. Replacements have no field choice.
    private struct ExistingItemsPlan: Equatable {
        var fields: [FieldChoiceKey: Set<CredentialImportField.Key>] = [:]
        var replaced: Set<FieldChoiceKey> = []
        var isEmpty: Bool { fields.isEmpty && replaced.isEmpty }
    }
    /// The master password was entered for this import or its preview.
    @Published private(set) var protectedItemsVerified = false
    private var performsAfterVerification = false

    /// Every selected overwrite (or VaultPass-edited conflict update) that changes something, with its fields, and every replacement.
    private var overwritePlan: ExistingItemsPlan {
        (preview?.entries ?? []).reduce(into: ExistingItemsPlan()) { plan, entry in
            guard selection.contains(entry.id) else { return }
            switch action(for: entry) {
            case .overwrite(let id):
                let keys = chosenFields(for: entry)
                if !keys.isEmpty { plan.fields[.init(entryID: entry.id, itemID: id)] = keys }
            case .update(let id) where entry.prior?.state == .changedInVaultPass:
                let keys = chosenFields(for: entry)
                if !keys.isEmpty { plan.fields[.init(entryID: entry.id, itemID: id)] = keys }
            case .replace(let id): plan.replaced.insert(.init(entryID: entry.id, itemID: id))
            case .create, .update, .addPasskeys: break
            }
        }
    }

    /// For the confirmation; set when it is asked for.
    @Published private(set) var overwriteCount = 0
    @Published private(set) var replaceCount = 0
    /// What is deleted with the replaced items and is not in the import; nil when nothing is.
    @Published private(set) var replacementLoss: String?

    /// Passkeys and files only the existing item has. Neither can be recovered after a replacement.
    func loss(replacing existing: VaultItem, with entry: CredentialImportEntry) -> (passkeys: Int, files: Int) {
        var passkeys = 0
        if case .login(let old) = existing.content {
            let draft = entry.replacementDrafts[existing.id] ?? entry.draft
            let received: [PasskeySummary] = if case .login(let new) = draft.content { new.passkeys } else { [] }
            let ids = Set(received.compactMap(PasskeyIdentity.init))
            passkeys = old.passkeys.filter { PasskeyIdentity($0).map(ids.contains) != true }.count
        }
        // Each received file stands for one stored file of that name and size.
        var received = entry.origin.attachments
        let files = existing.attachments.filter { file in
            guard let index = received.firstIndex(where: { CredentialImportAttachment.missing([$0], from: [file]).isEmpty }) else { return true }
            received.remove(at: index)
            return false
        }.count
        return (passkeys, files)
    }

    static func lossDescription(passkeys: Int, files: Int) -> String? {
        let parts = [passkeys > 0 ? "\(passkeys) \(passkeys == 1 ? "passkey" : "passkeys")" : nil,
                     files > 0 ? "\(files) attached \(files == 1 ? "file" : "files")" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
    }

    private func summarizeReplacements(_ plan: ExistingItemsPlan) {
        var passkeys = 0, files = 0
        var counted = Set<String>()
        for entry in preview?.entries ?? [] {
            guard case .replace(let id) = action(for: entry), plan.replaced.contains(.init(entryID: entry.id, itemID: id)),
                  let existing = existingItems[id], counted.insert(id).inserted else { continue }
            let lost = loss(replacing: existing, with: entry)
            passkeys += lost.passkeys
            files += lost.files
        }
        replaceCount = counted.count
        replacementLoss = Self.lossDescription(passkeys: passkeys, files: files)
    }

    func confirmOverwrite() {
        guard let pendingOverwrite else { return }
        self.pendingOverwrite = nil
        // Consent covers only the actions and fields shown in this dialog.
        confirmedOverwrite = pendingOverwrite
        perform()
    }

    /// Re-prompt items the selected updates and overwrites change.
    var protectedTargetCount: Int {
        (preview?.entries ?? []).filter { selection.contains($0.id) && existingItem(for: $0).map { $0.reprompt != 0 } == true }.count
    }

    /// True while an existing item asks for the master password before its secrets are shown.
    func hidesCurrentSecrets(for entry: CredentialImportEntry) -> Bool {
        guard let item = existingItem(for: entry) else { return false }
        return isConcealed(for: entry) || item.reprompt != 0 && !protectedItemsVerified
    }

    /// True when the existing item's collection hides its secrets: no password shows them.
    func isConcealed(for entry: CredentialImportEntry) -> Bool {
        existingItem(for: entry).map { concealedItemIDs.contains($0.id) } == true
    }

    var canVerifyMasterPassword: Bool { verifyPassword != nil }

    /// Asks for the master password so that a protected item's current values can be shown.
    func requestCurrentSecrets() {
        guard verifyPassword != nil, !busy else { return }
        performsAfterVerification = false
        masterPasswordError = nil
        needsMasterPassword = true
    }

    // MARK: Item preview

    /// The item as it will be in the vault after the import, for the detail view.
    func previewedItem(for entry: CredentialImportEntry) -> CredentialImportPreviewedItem? {
        let links = links(of: entry)
        let configuration = FieldIntegrations.current
        let options = importOptions()
        switch action(for: entry) {
        case .create:
            let folder = CredentialImportApplier.sourceFolder(entry, options: options)
            // A folder the import makes has no ID yet.
            let known = folder.flatMap { name in folders.first { $0.name.lowercased() == name.lowercased() } }
            let shown = folder.map { known ?? Folder(id: "import-preview-folder", name: $0) }
            let draft = CredentialImportApplier.arranged(entry, draft: entry.draft, options: options, replacing: nil,
                                                         folderID: shown?.id ?? folderID)
            return .init(draft: draft, base: nil, files: entry.origin.attachments, links: links,
                         newFolder: known == nil ? shown : nil, isArchived: entry.origin.isArchived, configuration: configuration)
        case .replace(let id):
            guard let existing = existingItems[id] else { return nil }
            let draft = CredentialImportApplier.arranged(entry, draft: entry.replacementDrafts[id] ?? entry.draft, options: options,
                                                         replacing: existing, folderID: existing.folderId)
            return .init(draft: draft, base: nil, files: entry.origin.attachments, links: links,
                         isArchived: existing.isArchived || entry.origin.isArchived, configuration: configuration)
        case .update(let id), .overwrite(let id):
            guard let existing = existingItems[id], let found = differences(entry, with: id) else { return nil }
            let keys = chosenFields(for: entry)
            guard var draft = CredentialImportMerge.applying(keys, of: found, from: entry, to: existing, configuration: configuration) else { return nil }
            if case .update = action(for: entry), !keys.isEmpty { draft.isFavorite = draft.isFavorite || entry.draft.isFavorite }
            if CredentialImportApplier.unlinksSignIn(entry, existing: existing, keys: keys, configuration: configuration) {
                ItemMetadata.set(configuration.signIn.fieldName, value: "", in: &draft.metadataFields, configuration: configuration)
            }
            return .init(draft: draft, base: existing,
                         files: keys.contains(.attachments) ? CredentialImportAttachment.missing(entry.origin.attachments, from: existing.attachments) : [],
                         passkeysFrom: keys.contains(.passkeys) ? entry.draft : nil,
                         links: keys.contains(.links) ? links : .init(), isConcealed: concealedItemIDs.contains(id), configuration: configuration)
        case .addPasskeys(let id):
            guard let existing = existingItems[id] else { return nil }
            return .init(draft: DraftVaultItem(existing), base: existing, files: [], passkeysFrom: entry.draft, links: .init(),
                         isConcealed: concealedItemIDs.contains(id), configuration: configuration)
        }
    }

    /// The items a received one links to: in the vault already, or coming with this import.
    private func links(of entry: CredentialImportEntry) -> CredentialImportPreviewedItem.Links {
        func item(_ source: String) -> VaultItem? {
            if let known = linkTargets[source].flatMap({ existingItems[$0] }) { return known }
            // An item that is not imported cannot be linked.
            guard let other = preview?.entries.first(where: { $0.origin.sourceItemID == source }), selection.contains(other.id) else { return nil }
            return switch action(for: other) {
            case .update(let id), .overwrite(let id), .addPasskeys(let id): existingItems[id] ?? VaultItem(other.draft)
            case .create, .replace: VaultItem(other.draft)
            }
        }
        return .init(signIn: entry.origin.signInSourceID.flatMap(item), related: entry.origin.relatedSourceIDs.compactMap(item))
    }

    // MARK: - Navigation

    func refreshAccess() async {
        readOnly = await vault.isReadOnly()
        // The repository reports only "read-only"; with no stored account the cause is signing in.
        accessBlock = readOnly ? (currentDestination() == nil ? .noAccount : .offline) : nil
    }

    func open(_ mode: Mode) {
        guard !busy else { return }
        clear()
        self.mode = mode
        isPresented = true
        operation = Task {
            do {
                switch mode {
                case .hub, .onePassword, .vaultFile, .vaultExport:
                    await refreshAccess()
                case .appleSync:
                    await refreshAccess()
                    await appleSync?.refresh(onlyIfUsed: false)
                case .history:
                    await refreshAccess()
                    await loadHistory()
                case .importing:
                    try await requireAccess()
                    let loadedFolders = try await vault.folders()
                    try Task.checkCancellation()
                    folders = loadedFolders
                case .exporting:
                    try await requireAccess()
                    let loadedFolders = try await vault.folders()
                    let loadedCollections = try await vault.collections()
                    // The export use case takes a fresh bulk snapshot after selection. Items whose
                    // passwords an organization hides from this user cannot be sent at all.
                    // Archived items are kept vault data, so they can be exported too.
                    let loadedItems = try await vault.itemsIncludingArchived().filter { $0.canViewPassword(in: loadedCollections) }
                    try Task.checkCancellation()
                    folders = loadedFolders
                    exportItems = loadedItems
                    await loadExportStatus(loadedItems)
                }
            } catch { show(error) }
        }
    }

    func receive(token: UUID) {
        // A transfer Passwords started for a waiting sync belongs to the sync, not the import.
        if let appleSync, appleSync.isWaitingForTransfer {
            mode = .appleSync
            isPresented = true
            appleSync.receive(token: token)
            return
        }
        guard !busy else {
            errorMessage = "Finish the current transfer, then start it again in the sending app."
            return
        }
        startImport { [importer] in try await importer.execute(token: token) }
    }

    func importOnePasswordFile(_ url: URL) {
        guard let onePassword, !busy else { return }
        startImport(file: url, trash: { try await onePassword.moveToTrash(fileURL: $0) }) {
            try await onePassword.execute(fileURL: url)
        }
    }

    /// Reads a Bitwarden or browser export file. A protected file first asks for its password
    /// here; the review opens only once the file has been read.
    func importVaultFile(_ url: URL, password: Data? = nil) {
        guard let vaultFiles, !busy else { return }
        busy = true
        errorMessage = nil
        filePasswordError = nil
        pendingVaultFile = url
        operation = Task {
            do {
                try await requireAccess()
                let result = try await vaultFiles.execute(fileURL: url, password: password)
                try Task.checkCancellation()
                let preview = result.preview
                // Only a file that was not encrypted is worth offering for the Trash.
                let trash: (@MainActor (URL) async throws -> Void)?
                if result.fileIsEncrypted {
                    trash = nil
                } else {
                    trash = { try await vaultFiles.moveToTrash(fileURL: $0) }
                }
                busy = false
                startImport(file: result.fileIsEncrypted ? nil : url, trash: trash) { preview }
            } catch VaultFileImportError.passwordRequired {
                guard !Task.isCancelled else { return }
                busy = false
                filePasswordNeeded = true
            } catch VaultFileImportError.wrongPassword {
                guard !Task.isCancelled else { return }
                busy = false
                filePasswordNeeded = true
                filePasswordError = VaultFileImportError.wrongPassword.localizedDescription
            } catch {
                guard !Task.isCancelled else { return }
                busy = false
                show(error)
            }
        }
    }

    // MARK: - Vault export

    /// Checks the export choices, then asks for the master password. Plain text needs the
    /// warning confirmed first; an encrypted export needs a long enough, confirmed file password.
    func beginVaultExport(filePassword: Data, confirmation: Data) {
        guard !busy else { return }
        exportPasswordError = nil
        errorMessage = nil
        message = nil
        wipeExportPassword()
        switch vaultExportFormat {
        case .passwordProtectedJSON:
            do {
                try VaultFilePolicy.validateExportPassword(filePassword, confirmation: confirmation)
            } catch {
                exportPasswordError = (error as? LocalizedError)?.errorDescription
                    ?? VaultFileExportError.passwordRequired.localizedDescription
                return
            }
            exportFilePassword = filePassword
        case .plainJSON:
            guard plainExportConfirmed else {
                confirmingPlainExport = true
                return
            }
        }
        guard verifyPassword != nil else {
            errorMessage = VaultFileExportError.verificationUnavailable.localizedDescription
            return
        }
        masterPasswordError = nil
        needsMasterPassword = true
    }

    func confirmPlainExport() {
        confirmingPlainExport = false
        plainExportConfirmed = true
        beginVaultExport(filePassword: Data(), confirmation: Data())
    }

    /// Re-verifies the master password, then lets the user choose where the file goes and writes it.
    func verifyMasterPasswordAndExportVault(_ password: Data) {
        guard let verifyPassword, let vaultExport, needsMasterPassword, !busy else { return }
        let format = vaultExportFormat
        guard format == .plainJSON ? plainExportConfirmed : exportFilePassword != nil else { return }
        busy = true
        errorMessage = nil
        message = nil
        operation = Task {
            do {
                try await verifyPassword(password)
            } catch {
                guard !Task.isCancelled else { return }
                busy = false
                masterPasswordError = VaultBrowserViewModel.verificationMessage(for: error)
                return
            }
            guard !Task.isCancelled else { return }
            needsMasterPassword = false
            masterPasswordError = nil
            defer {
                wipeExportPassword()
                plainExportConfirmed = false
                if !Task.isCancelled { busy = false }
            }
            guard let chooseExportDestination else {
                errorMessage = VaultFileExportError.verificationUnavailable.localizedDescription
                return
            }
            guard let destination = chooseExportDestination(Self.suggestedExportName(format)) else {
                message = "Export cancelled. Nothing was written."
                return
            }
            do {
                let summary = try await vaultExport.execute(to: destination, format: format,
                    password: format == .passwordProtectedJSON ? exportFilePassword : nil)
                guard !Task.isCancelled else { return }
                var text = summary.description + " Saved as “\(destination.lastPathComponent)”."
                if format == .plainJSON {
                    text += " The file is not encrypted: keep it somewhere safe and delete it when you no longer need it."
                } else {
                    text += " Keep the file password: the file cannot be opened without it."
                }
                message = text
            } catch {
                show(error)
            }
        }
    }

    static func suggestedExportName(_ format: VaultExportFormat, date: Date = Date()) -> String {
        let day = date.formatted(.iso8601.year().month().day())
        return format == .plainJSON ? "vaultpass_export_\(day).json" : "vaultpass_encrypted_export_\(day).json"
    }

    private func wipeExportPassword() {
        exportFilePassword?.wipe()
        exportFilePassword = nil
    }

    func fileSelectionFailed() {
        errorMessage = OnePasswordImportError.unreadableFile.localizedDescription
    }

    func moveImportedFileToTrash() {
        guard let file = importedFile, let trashImportedFile, !busy else { return }
        busy = true
        operation = Task {
            defer { if !Task.isCancelled { busy = false } }
            do {
                try await trashImportedFile(file)
                fileTrashed = true
                importedFile = nil
            } catch { show(error) }
        }
    }

    private func startImport(file: URL? = nil, trash: (@MainActor (URL) async throws -> Void)? = nil,
                             load: @escaping @MainActor () async throws -> CredentialImportPreview) {
        clear()
        trashImportedFile = file == nil ? nil : trash
        mode = .importing
        isPresented = true
        busy = true
        operation = Task {
            defer { if !Task.isCancelled { busy = false } }
            do {
                try await requireAccess()
                destination = currentDestination()
                let loadedFolders = try await vault.folders()
                let loadedOrganizations = try await vault.organizations()
                let loadedCollections = try await vault.collections()
                try Task.checkCancellation()
                folders = loadedFolders
                organizations = loadedOrganizations
                // Items can only be added to collections the user may edit.
                collections = loadedCollections.filter { !$0.readOnly }
                var received = try await load()
                try Task.checkCancellation()
                importedFile = file
                try await loadTargets(&received)
                await linkPriorTransfers(&received)
                try Task.checkCancellation()
                applyDefaults(received)
                // A 1Password vault becomes a folder unless the user chooses otherwise, so the
                // imported items keep their grouping.
                recreateSourceFolders = received.source.kind == .onePasswordFile && !received.sourceFolders.isEmpty
                preview = received
            } catch { show(error) }
        }
    }

    // MARK: - Perform

    /// Checks the master password once for this export, then continues it.
    func verifyMasterPasswordAndSend(_ password: Data) {
        guard let verifyPassword, !busy else { return }
        busy = true
        operation = Task {
            do {
                try await verifyPassword(password)
                guard !Task.isCancelled else { return }
                busy = false
                needsMasterPassword = false
                if mode == .importing {
                    protectedItemsVerified = true
                    if performsAfterVerification { perform() }
                } else {
                    repromptVerified = true
                    perform()
                }
            } catch {
                guard !Task.isCancelled else { return }
                busy = false
                masterPasswordError = VaultBrowserViewModel.verificationMessage(for: error)
            }
        }
    }

    func cancelMasterPassword() {
        needsMasterPassword = false
        masterPasswordError = nil
        performsAfterVerification = false
        // A vault export cancelled here starts again from the file password.
        wipeExportPassword()
        plainExportConfirmed = false
    }

    func confirmPasskeyMerge() {
        passkeyMergeConfirmed = true
        perform()
    }

    func perform() {
        guard canProceed else { return }
        if mode == .exporting, !repromptVerified, selectedRepromptCount > 0 {
            guard verifyPassword != nil else {
                errorMessage = CredentialExchangeError.reauthenticationRequired.localizedDescription
                return
            }
            masterPasswordError = nil
            needsMasterPassword = true
            return
        }
        if mode == .importing, !passkeyMergeConfirmed,
           selection.contains(where: { if case .addPasskeys = actions[$0] { return true }; return false }) {
            confirmingPasskeyMerge = true
            return
        }
        if mode == .importing {
            // Compared with what was confirmed: a choice changed since then is asked about again.
            let plan = overwritePlan
            if !plan.isEmpty, plan != confirmedOverwrite {
                pendingOverwrite = plan
                overwriteCount = plan.fields.count
                summarizeReplacements(plan)
                confirmingOverwrite = true
                return
            }
            if !protectedItemsVerified, protectedTargetCount > 0 {
                guard verifyPassword != nil else {
                    errorMessage = "Some selected items ask for your master password before they are changed. Deselect them, or edit them in VaultPass."
                    return
                }
                masterPasswordError = nil
                performsAfterVerification = true
                needsMasterPassword = true
                return
            }
        }
        busy = true
        errorMessage = nil
        operation = Task {
            defer { if !Task.isCancelled { busy = false } }
            do {
                try await requireAccess()
                if mode == .exporting { try await performExport() } else { try await performImport() }
            } catch {
                show(error)
            }
        }
    }

    private func performExport() async throws {
        let selected = selection
        let revisions = Dictionary(exportItems.map { ($0.id, $0.revisionDate) }, uniquingKeysWith: { first, _ in first })
        do {
            let verified = repromptVerified
            // One verification covers one export, whatever its outcome.
            repromptVerified = false
            let result = try await exporter.execute(itemIDs: selected, repromptVerified: verified)
            try Task.checkCancellation()
            await record(.sent, outcome: .handedOff, counterpart: "the app chosen in macOS",
                         marks: Self.marks(result.exportedItemIDs, revisions: revisions))
            message = "Handed \(result.exportedItems) items to macOS. " + result.lossDescription
            exportItems = []
            selection = []
        } catch CredentialExchangeError.resultUnknown {
            // Never resend automatically: the history marks these as possibly sent.
            await record(.sent, outcome: .resultUnknown, counterpart: "the app chosen in macOS",
                         marks: Self.marks(selected, revisions: revisions))
            throw CredentialExchangeError.resultUnknown
        }
    }

    private static func marks(_ ids: Set<String>, revisions: [String: Date]) -> [CredentialTransferRecord.Mark] {
        ids.sorted().compactMap { id in revisions[id].map { CredentialTransferRecord.Mark(itemID: id, revision: $0) } }
    }

    private func importOptions(known: [String: String] = [:], choices: [String: CredentialImportFieldChoice] = [:]) -> CredentialImportOptions {
        CredentialImportOptions(folderID: folderID, organizationID: organizationID,
            collectionIDs: organizationID == nil ? [] : collectionIDs.sorted(),
            recreateSourceFolders: recreateSourceFolders, tagsAsFolder: tagHandling == .folder,
            fieldConfiguration: FieldIntegrations.current, knownItems: known, fields: choices)
    }

    private func performImport() async throws {
        guard let preview else { return }
        if let destination, currentDestination()?.scope != destination.scope {
            throw CredentialExchangeError.destinationChanged
        }
        let work = preview.entries.filter { selection.contains($0.id) }
            .map { (entry: $0, action: action(for: $0)) }
        let choices = work.reduce(into: [String: CredentialImportFieldChoice]()) { choices, item in
            guard let id = Self.target(item.action), let found = differences(item.entry, with: id) else { return }
            let keys = chosenFields(for: item.entry)
            choices[item.entry.id] = .init(keys: keys, isComplete: found.allSatisfy { keys.contains($0.key) })
        }
        let start = completed
        total = start + work.count
        stopRequested = false
        let progress = CredentialImportProgress(work.map { ($0.entry, title(for: $0.action, in: $0.entry)) })
        self.progress = progress
        defer { progress.finish() }
        #if os(iOS)
        let activity = ImportActivity()
        activity.start(progress) { [weak self, weak progress] in
            guard let self, let progress, self.progress === progress else { return }
            self.stopImport()
        }
        var succeeded = false
        defer { activity.finish(succeeded && !Task.isCancelled) }
        #endif
        let generation = await vault.sessionGeneration
        let applier = CredentialImportApplier(vault: vault, create: create, merger: merger, uploader: uploader,
                                              processIcon: { try await AttachmentIconService.processOffMain($0) },
                                              discardIcon: { try await AttachmentIconService.shared.delete?.execute(cipherId: $0, attachmentId: $1) },
                                              folders: folders)
        // Links may point to items of this file that were imported before, now or on another day.
        let known = importedItemIDs.merging(Self.linkTargets(preview.entries)) { imported, _ in imported }
        let options = importOptions(known: known, choices: choices)
        // One list rebuild for the whole import, however it ends.
        await vault.beginBulkChanges()
        var failure: Error?
        do {
            try await applier.apply(work, options: options, generation: generation, shouldStop: { stopRequested }) { event in
                progress.handle(event)
                #if os(iOS)
                activity.update(progress)
                #endif
            }
        } catch { failure = error }
        progress.handle(.linking)
        #if os(iOS)
        activity.update(progress, force: true)
        #endif
        await vault.endBulkChanges()
        let result = applier.result
        #if os(iOS)
        succeeded = failure == nil && !result.wasStopped && result.failed.isEmpty && result.attachmentFailures.isEmpty
        #endif
        completed = start + result.appliedCount
        passkeyMergeConfirmed = false
        pendingOverwrite = nil
        confirmedOverwrite = .init()
        protectedItemsVerified = false
        let applied = result.appliedEntryIDs
        if !result.marks.isEmpty {
            await record(.received, outcome: failure == nil && result.failed.isEmpty ? .completed : .partial,
                         counterpart: preview.source.displayName, marks: result.marks, failed: result.failed.count)
        }
        // `clear()` (lock, closing the sheet) dropped the review meanwhile: putting it back would
        // keep decrypted items and the unencrypted export in memory of a locked app.
        guard !Task.isCancelled else { throw failure ?? CancellationError() }
        importedItemIDs = result.itemIDs
        progress.problems = result.attachmentFailures.map {
            PendingCredentialImport(title: $0.itemName, reason: "Attached file \"\($0.fileName)\" was not added. \($0.reason)")
        }
        if failure == nil, !result.needsAttention {
            // Closing now: the rest of the review needs no second look at the vault.
            onImportCompleted?()
            finishImport(summary: result.summary)
            return
        }
        if !applied.isEmpty || !result.changedDuringReview.isEmpty {
            // One preview update however the run ended (large imports re-render once).
            var remaining = preview
            remaining.entries.removeAll { applied.contains($0.id) }
            remaining.pending += progress.problems
            selection.subtract(applied)
            if !result.changedDuringReview.isEmpty {
                // Judged again below against their current state; they start unselected, and field
                // choices made for the old values no longer hold.
                selection.subtract(result.changedDuringReview)
                fieldChoices = fieldChoices.filter { !result.changedDuringReview.contains($0.key.entryID) }
            }
            // Entries left in the review may point at items this run changed.
            let before = existingItems.mapValues(\.revisionDate)
            do { try await loadTargets(&remaining) } catch {
                // Nothing read before the run may be offered: it can be changed or gone.
                existingItems = [:]
                for index in remaining.entries.indices {
                    remaining.entries[index].overwriteTargets = []
                    remaining.entries[index].mergeTarget = nil
                }
                historyNotice = "Your vault could not be read again, so duplicates can no longer be overwritten in this review. Start the import again to overwrite them."
            }
            await linkPriorTransfers(&remaining)
            if !result.replaced.isEmpty {
                for index in remaining.entries.indices where remaining.entries[index].mergeTarget.map({ existingItems[$0.itemID] == nil }) == true {
                    remaining.entries[index].mergeTarget = nil
                }
            }
            guard !Task.isCancelled else { throw failure ?? CancellationError() }
            for entry in remaining.entries {
                let action = action(for: entry), id: String
                switch action {
                case .overwrite(let target), .replace(let target): id = target
                case .update, .addPasskeys:
                    // Its item may have been replaced by another entry of this run.
                    if !self.options(for: entry).contains(action) {
                        actions[entry.id] = .create
                        selection.remove(entry.id)
                    } else if case .update(let target) = action, existingItems[target]?.revisionDate != before[target] {
                        selection.remove(entry.id)
                        fieldChoices[.init(entryID: entry.id, itemID: target)] = nil
                    }
                    continue
                case .create: continue
                }
                if !self.options(for: entry).contains(action) {
                    actions[entry.id] = .create
                    selection.remove(entry.id)
                } else if existingItems[id]?.revisionDate != before[id] {
                    // Its preview showed other values than the item has now.
                    selection.remove(entry.id)
                    fieldChoices[.init(entryID: entry.id, itemID: id)] = nil
                }
            }
            self.preview = remaining
            if !applied.isEmpty { onImportCompleted?() }
        }
        folders += applier.createdFolders
        if let failure {
            // Refused before the first item (a policy, for example): the review is where to go on.
            if progress.completed == 0, !result.wasStopped { self.progress = nil }
            // What was written stays written; say how much before the error.
            if result.appliedCount > 0 { message = result.summary }
            throw failure
        }
        message = result.summary
    }

    // MARK: - Progress and end

    /// Ends the run after the item being written; what was written stays.
    func stopImport() {
        guard progress?.canStop == true else { return }
        stopRequested = true
        progress?.isStopping = true
    }

    /// From the result back to the entries that are left.
    func returnToReview() {
        guard !busy else { return }
        progress = nil
        message = nil
    }

    /// Closes the import and returns to the app's first screen. An import without problems does this
    /// by itself; otherwise the user does it after reading the result.
    func finishImport(summary: String? = nil) {
        // An unencrypted export file must not be forgotten because the review closed.
        let file = importedFile.flatMap { url in trashImportedFile.map { CredentialImportCompletion.File(url: url, moveToTrash: $0) } }
        if summary != nil || file != nil {
            pendingCompletion = .init(summary: summary ?? "The import is finished.", file: file)
        }
        // The review is cleared when the sheet is gone; clearing it now would show the empty start
        // page while the sheet closes.
        isPresented = false
        importFinished.send()
    }

    /// Called when the sheet is gone.
    func sheetClosed() {
        // A transfer that arrived while the sheet was closing opened it again; it is not this one's
        // to clear. The completion is shown after that.
        guard !isPresented else { return }
        clear()
        completion = pendingCompletion
        pendingCompletion = nil
    }

    func trashCompletedFile(_ file: CredentialImportCompletion.File) {
        Task {
            do {
                try await file.moveToTrash(file.url)
                completion = .init(summary: "“\(file.url.lastPathComponent)” was moved to the Trash. Empty the Trash to remove it completely.", file: nil)
            } catch {
                completion = .init(summary: "“\(file.url.lastPathComponent)” could not be moved to the Trash. It is not encrypted: delete it in Finder.", file: nil)
            }
        }
    }

    // MARK: - History

    private func loadExportStatus(_ items: [VaultItem]) async {
        guard let historyStore, let scope = currentDestination()?.scope else { return }
        do {
            let records = try await historyStore.records(scope: scope)
            exportStatus = CredentialTransferPlanner.exportStatus(items: items, records: records)
        } catch {
            historyNotice = "The transfer history could not be read, so items sent before are not marked."
        }
    }

    private func store(_ items: [VaultItem], collections: [OrgCollection]) {
        for item in items {
            existingItems[item.id] = item
            if item.canViewPassword(in: collections) { concealedItemIDs.remove(item.id) } else { concealedItemIDs.insert(item.id) }
        }
    }

    private func updateNewSources(_ preview: CredentialImportPreview) {
        newSources = Set(preview.entries.filter(\.isCreatedByDefault).compactMap(\.origin.sourceItemID))
        differenceCache = [:]
    }

    /// Reads the items entries may overwrite, and drops targets that are gone. What the preview shows
    /// and the revision the import checks come from this one read.
    private func loadTargets(_ preview: inout CredentialImportPreview) async throws {
        // Passkey targets too: their preview shows the login the passkey joins.
        let ids = Set(preview.entries.flatMap { $0.overwriteTargets.map(\.itemID) + [$0.mergeTarget?.itemID].compactMap { $0 } })
        updateNewSources(preview)
        guard !ids.isEmpty else { return }
        let items = try await vault.itemsIncludingArchived().filter { ids.contains($0.id) }
        let collections = try await vault.collections()
        try Task.checkCancellation()   // As in `linkPriorTransfers`.
        for id in ids { existingItems[id] = nil }   // An item that is gone is no target any more.
        store(items, collections: collections)
        for index in preview.entries.indices where !preview.entries[index].overwriteTargets.isEmpty {
            preview.entries[index].overwriteTargets = preview.entries[index].overwriteTargets.compactMap { target in
                guard let item = existingItems[target.itemID] else { return nil }
                var target = target
                target.reviewedRevision = item.revisionDate
                return target
            }
        }
    }

    private func linkPriorTransfers(_ preview: inout CredentialImportPreview) async {
        guard let historyStore, let scope = currentDestination()?.scope else { return }
        let keys = Set(preview.entries.flatMap { [$0.origin.sourceKey, $0.origin.legacySourceKey].compactMap { $0 } })
        guard !keys.isEmpty else { return }
        do {
            let records = try await historyStore.records(scope: scope)
            let items = try await vault.itemsIncludingArchived()
            let links = CredentialTransferPlanner.links(sourceKeys: keys, records: records, items: items)
            guard !links.isEmpty else { return }
            let linkedIDs = Set(links.values.map(\.itemID))
            let collections = try await vault.collections()
            // `clear()` (lock, closing the sheet) ran while these were read: storing them now would
            // keep decrypted items in a locked app and mix them into the next review.
            try Task.checkCancellation()
            let itemsByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            store(items.filter { linkedIDs.contains($0.id) }, collections: collections)
            var claimedByPrimary = Set<String>()
            for index in preview.entries.indices {
                if let key = preview.entries[index].origin.sourceKey, let match = links[key] {
                    preview.entries[index].prior = match
                    claimedByPrimary.insert(match.itemID)
                }
            }
            for index in preview.entries.indices where preview.entries[index].prior == nil {
                guard let legacy = preview.entries[index].origin.legacySourceKey, let match = links[legacy],
                      !claimedByPrimary.contains(match.itemID) else { continue }
                let draftItem = VaultItem(preview.entries[index].draft)
                if let stored = itemsByID[match.itemID], !stored.isDeleted {
                    guard CredentialImportApplier.kind(stored.content) == CredentialImportApplier.kind(draftItem.content) else { continue }
                    if case .login(let storedLogin) = stored.content, case .login(let draftLogin) = draftItem.content {
                        let storedKeys = CredentialImportIdentity.keys(urls: storedLogin.uris.map(\.uri), username: storedLogin.username)
                        let draftKeys = CredentialImportIdentity.keys(urls: draftLogin.uris.map(\.uri), username: draftLogin.username)
                        let overlap = !storedKeys.isDisjoint(with: draftKeys)
                        let urlLessMatch = storedLogin.uris.isEmpty && draftLogin.uris.isEmpty
                            && stored.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                == draftItem.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            && storedLogin.username == draftLogin.username
                        guard overlap || urlLessMatch else { continue }
                    }
                }
                preview.entries[index].prior = match
            }
            linkTargets = Self.linkTargets(preview.entries)
            updateNewSources(preview)
        } catch {
            guard !Task.isCancelled else { return }
            historyNotice = "The transfer history could not be read, so items received before are not recognised. Review duplicates before importing."
        }
    }

    func loadHistory() async {
        guard let historyStore, let scope = currentDestination()?.scope else { return }
        do {
            history = try await historyStore.records(scope: scope).sorted { $0.date > $1.date }
        } catch {
            historyNotice = "The transfer history could not be read. Clearing it starts a new one."
        }
    }

    func clearHistory() {
        guard let historyStore, let scope = currentDestination()?.scope, !busy else { return }
        busy = true
        operation = Task {
            defer { if !Task.isCancelled { busy = false } }
            do {
                try await historyStore.clear(scope: scope)
                history = []
                historyNotice = nil
            } catch {
                historyNotice = "The transfer history could not be cleared."
            }
        }
    }

    private func record(_ direction: CredentialTransferRecord.Direction, outcome: CredentialTransferRecord.Outcome,
                        counterpart: String, marks: [CredentialTransferRecord.Mark], failed: Int = 0) async {
        guard let historyStore, let scope = currentDestination()?.scope, !marks.isEmpty else { return }
        do {
            try await historyStore.append(.init(date: Date(), direction: direction, counterpart: counterpart,
                                                outcome: outcome, marks: marks, failed: failed), scope: scope)
        } catch {
            historyNotice = "This transfer could not be added to the history. A later transfer may not recognise these items."
        }
    }

    // MARK: - State

    func clear() {
        // Leaving the sync page drops a review held in memory; a sync waiting for Passwords stays.
        appleSync?.leave()
        operation?.cancel()
        operation = nil
        preview = nil
        actions = [:]
        existingItems = [:]
        concealedItemIDs = []
        linkTargets = [:]
        newSources = []
        differenceCache = [:]
        fieldChoices = [:]
        confirmingOverwrite = false
        pendingOverwrite = nil
        confirmedOverwrite = .init()
        protectedItemsVerified = false
        performsAfterVerification = false
        importedItemIDs = [:]
        progress = nil
        stopRequested = false
        recreateSourceFolders = false
        tagHandling = .field
        destination = nil
        destinationConfirmed = false
        importedFile = nil
        fileTrashed = false
        trashImportedFile = nil
        pendingVaultFile = nil
        filePasswordNeeded = false
        filePasswordError = nil
        vaultExportFormat = .passwordProtectedJSON
        confirmingPlainExport = false
        plainExportConfirmed = false
        exportPasswordError = nil
        wipeExportPassword()
        confirmingPasskeyMerge = false
        passkeyMergeConfirmed = false
        exportItems = []
        needsMasterPassword = false
        masterPasswordError = nil
        repromptVerified = false
        exportStatus = [:]
        exportFilter = .all
        exportSearch = ""
        history = []
        historyNotice = nil
        folders = []
        selection = []
        folderID = nil
        organizations = []
        collections = []
        organizationID = nil
        collectionIDs = []
        message = nil
        errorMessage = nil
        completed = 0
        total = 0
        busy = false
    }

    func invalidActivity() {
        open(.importing)
        errorMessage = CredentialExchangeError.unavailable.localizedDescription
    }

    func locked() {
        appleSync?.locked()
        clear()
        completion = nil
        pendingCompletion = nil
        readOnly = true
        accessBlock = .locked
        isPresented = false
    }

    private func requireAccess() async throws {
        try Task.checkCancellation()
        await refreshAccess()
        guard !readOnly else { throw VaultAccessError.readOnly }
    }

    private func show(_ error: Error) {
        guard !Task.isCancelled else { return }
        if let known = error as? LocalizedError, let text = known.errorDescription,
           error is CredentialExchangeError || error is VaultAccessError || error is OnePasswordImportError
            || error is VaultFileImportError || error is VaultFileExportError {
            errorMessage = text
        } else if case VaultError.policyForbids = error {
            errorMessage = error.localizedDescription
        } else if error is VaultError {
            errorMessage = "Unlock your vault and try again."
        } else if mode == .exporting {
            errorMessage = "Credential export failed. Review the receiving app before retrying."
        } else if mode == .vaultExport {
            errorMessage = "The vault export failed. Nothing was saved; try again."
        } else {
            errorMessage = "Credential transfer failed. Some items may already have been imported; review your vault before retrying."
        }
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

nonisolated extension CredentialImportEntry {
    var reviewName: String { draft.name }
    var sortStatus: String {
        prior != nil ? "0" : isDuplicate ? "2" : origin.isArchived ? "3" : "1"
    }
}

/// Sorts the review table. Internal because the view model keeps the chosen order.
nonisolated struct ImportReviewComparator: SortComparator {
    enum Key { case name, duplicate }
    let key: Key
    var order: SortOrder = .forward
    func compare(_ lhs: CredentialImportEntry, _ rhs: CredentialImportEntry) -> ComparisonResult {
        let result = (key == .name ? lhs.reviewName : lhs.sortStatus)
            .localizedStandardCompare(key == .name ? rhs.reviewName : rhs.sortStatus)
        guard order == .reverse else { return result }
        return result == .orderedAscending ? .orderedDescending : result == .orderedDescending ? .orderedAscending : .orderedSame
    }
}

#if os(iOS)
import BackgroundTasks

/// iOS presents the continued task as a Live Activity. Never publish item metadata.
@MainActor
private final class ImportActivity {
    private let id = (Bundle.main.bundleIdentifier ?? "us.myong.vaultpass") + ".import." + UUID().uuidString
    private var job: BGContinuedProcessingTask?
    private var submitted = false
    private var lastUpdate = ContinuousClock.now

    func start(_ progress: CredentialImportProgress, stop: @escaping @MainActor () -> Void) {
        let scheduler = BGTaskScheduler.shared
        guard scheduler.register(forTaskWithIdentifier: id, using: .main, launchHandler: { [weak self, weak progress] task in
            MainActor.assumeIsolated {
                guard let self, self.submitted, let progress, progress.isRunning,
                      let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.job = task
                task.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        guard let self, self.submitted else { return }
                        stop()
                        self.finish(false)
                    }
                }
                task.progress.totalUnitCount = Int64(progress.rows.count + 1)
                self.update(progress, force: true)
            }
        }) else { progress.foregroundOnly = true; return }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: "Importing items", subtitle: "Preparing…")
        request.strategy = .fail
        do {
            try scheduler.submit(request)
            submitted = true
        } catch {
            // The review stays open for foreground processing.
            progress.foregroundOnly = true
        }
    }

    func update(_ progress: CredentialImportProgress, force: Bool = false) {
        guard let job, force || ContinuousClock.now - lastUpdate >= .milliseconds(500) else { return }
        lastUpdate = .now
        job.progress.completedUnitCount = Int64(progress.completed)
        job.updateTitle("Importing items", subtitle: progress.title)
    }

    func finish(_ success: Bool) {
        guard submitted else { return }
        submitted = false
        if let job {
            if success { job.progress.completedUnitCount = job.progress.totalUnitCount }
            job.setTaskCompleted(success: success)
            self.job = nil
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
        }
    }
}
#endif

#if DEBUG
extension CredentialExchangeViewModel {
    func stageCanvasImport(_ items: [VaultItem]) {
        let sample = CredentialImportPreview(entries: items.enumerated().map { index, item in
            CredentialImportEntry(draft: DraftVaultItem(item), isDuplicate: index == 1)
        }, pending: [])
        mode = .importing
        preview = sample
        applyDefaults(sample)
    }
}
#endif
