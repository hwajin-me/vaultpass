import Combine
import Foundation
import Observation
import os.log

// MARK: - SendListViewModel

/// Owns the Send list shown in the sidebar and every Send action.
///
/// - Security goal: Send names live in memory only while unlocked; `clear()` (called on lock
///   and in read-only mode) drops them, and a generation counter discards answers that arrive
///   after a lock. Links carry the Send key in their fragment, so they are copied only through
///   `SecretClipboard`, which clears the clipboard after a timeout and on lock.
@MainActor
final class SendListViewModel: ObservableObject {
    @Published private(set) var sends: [TextSend] = []
    /// Sends that exist on the server but could not be decrypted.
    @Published private(set) var unreadableCount = 0
    @Published private(set) var isLoading = false
    /// A list has loaded since the last `clear()`: a reload then keeps what is shown (rows, or
    /// "No Sends") instead of swapping in "Loading Sends…" and back.
    @Published private(set) var hasLoaded = false
    /// Last list or delete failure, shown inside the sidebar section.
    @Published var errorMessage: String?

    private let useCase: (any TextSendUseCase)?
    private let copyToClipboard: @MainActor (String) -> Void
    private var generation: UInt64 = 0
    /// The newest refresh, so an older answer that arrives later never replaces a newer one.
    private var latestRefresh: UInt64 = 0
    /// Local changes applied to `sends`. A list read before one of them is stale: it could
    /// bring back a Send just deleted or drop one just created.
    private var localChanges: UInt64 = 0
    private let logger = Logger(subsystem: "com.vaultpass", category: "TextSend")

    init(useCase: (any TextSendUseCase)?,
         copyToClipboard: @escaping @MainActor (String) -> Void = { SecretClipboard.shared.copy($0) }) {
        self.useCase = useCase
        self.copyToClipboard = copyToClipboard
    }

    var isAvailable: Bool { useCase != nil }

    // MARK: - List

    func refresh() async {
        guard let useCase else { return }
        let started = generation
        latestRefresh &+= 1
        let request = latestRefresh
        let changes = localChanges
        isLoading = true
        defer { if started == generation, request == latestRefresh { isLoading = false } }
        do {
            let report = try await useCase.listReport()
            guard started == generation, request == latestRefresh, changes == localChanges else { return }
            if sends != report.sends { sends = report.sends }
            if unreadableCount != report.unreadableCount { unreadableCount = report.unreadableCount }
            if errorMessage != nil { errorMessage = nil }
            if !hasLoaded { hasLoaded = true }
        } catch {
            guard started == generation, request == latestRefresh else { return }
            logger.error("Loading Sends failed")
            errorMessage = "Sends could not be loaded. \(error.localizedDescription)"
        }
    }

    /// Lock or read-only: forget everything and ignore answers still in flight.
    func clear() {
        generation &+= 1
        sends = []
        unreadableCount = 0
        errorMessage = nil
        isLoading = false
        hasLoaded = false
    }

    // MARK: - Actions

    func copyLink(_ send: TextSend) {
        copyToClipboard(send.link.absoluteString)
    }

    func create(_ draft: TextSendDraft) async throws -> TextSend {
        let useCase = try requireUseCase()
        let started = generation
        let created = try await useCase.create(draft)
        try insert(created, ifStillCurrent: started)
        return created
    }

    func createFile(_ draft: TextSendDraft, fileURL: URL, progress: TransferProgress?) async throws -> TextSend {
        let useCase = try requireUseCase()
        let started = generation
        let created = try await useCase.createFile(draft, fileURL: fileURL, progress: progress)
        try insert(created, ifStillCurrent: started)
        return created
    }

    func details(_ send: TextSend) async throws -> SendDetails {
        try await requireUseCase().details(id: send.id)
    }

    func update(_ send: TextSend, with draft: TextSendDraft) async throws -> TextSend {
        let useCase = try requireUseCase()
        let started = generation
        let updated = try await useCase.update(id: send.id, draft)
        guard started == generation else { throw VaultError.vaultLocked }
        if let index = sends.firstIndex(where: { $0.id == updated.id }) { sends[index] = updated }
        localChanges &+= 1
        return updated
    }

    func delete(_ send: TextSend) async {
        guard let useCase else { return }
        let started = generation
        do {
            try await useCase.delete(id: send.id)
            guard started == generation else { return }
            sends.removeAll { $0.id == send.id }
            localChanges &+= 1
        } catch {
            guard started == generation else { return }
            logger.error("Deleting Send failed")
            errorMessage = "The Send could not be deleted. \(error.localizedDescription)"
        }
    }

    /// Downloads a file Send, which uses one of its accesses, then reloads the list so the
    /// new access count shows. The plaintext file belongs to the caller.
    func download(_ send: TextSend, password: String?, consent: SendDownloadConsent,
                  progress: TransferProgress?) async throws -> (fileName: String, file: DecryptedFile) {
        let useCase = try requireUseCase()
        let started = generation
        let result: (fileName: String, file: DecryptedFile)
        do {
            result = try await useCase.downloadFile(id: send.id, password: password, consent: consent,
                                                    progress: progress)
        } catch {
            await refresh()   // A failed download may still have been counted.
            throw error
        }
        guard started == generation else {
            // Locked while downloading: the plaintext must not outlive the session.
            discardDecryptedFile(result.file)
            throw VaultError.vaultLocked
        }
        await refresh()
        return result
    }

    /// Overwrites and deletes a decrypted Send file. A failure is logged; the scratch folder is
    /// purged on lock, quit and launch.
    func discardDecryptedFile(_ file: DecryptedFile) {
        let logger = self.logger
        Task {
            do { try await TransferScratch.standard.shredInBackground(file.url) }
            catch { logger.error("Decrypted Send file could not be removed") }
        }
    }

    /// Closures for `SendEditorModel`, so the editor can also run without a list (legacy sheet).
    var editorActions: SendEditorActions {
        SendEditorActions(
            createText: { [weak self] draft in
                guard let self else { throw VaultError.vaultLocked }
                return try await self.create(draft)
            },
            createFile: { [weak self] draft, url, progress in
                guard let self else { throw VaultError.vaultLocked }
                return try await self.createFile(draft, fileURL: url, progress: progress)
            },
            details: { [weak self] send in
                guard let self else { throw VaultError.vaultLocked }
                return try await self.details(send)
            },
            update: { [weak self] send, draft in
                guard let self else { throw VaultError.vaultLocked }
                return try await self.update(send, with: draft)
            },
            download: { [weak self] send, password, consent, progress in
                guard let self else { throw VaultError.vaultLocked }
                return try await self.download(send, password: password, consent: consent, progress: progress)
            },
            discardFile: { [weak self] file in self?.discardDecryptedFile(file) },
            copyLink: { [weak self] url in self?.copyToClipboard(url.absoluteString) }
        )
    }

    private func requireUseCase() throws -> any TextSendUseCase {
        guard let useCase else { throw VaultError.vaultLocked }
        return useCase
    }

    private func insert(_ send: TextSend, ifStillCurrent started: UInt64) throws {
        guard started == generation else { throw VaultError.vaultLocked }
        sends.removeAll { $0.id == send.id }
        sends.append(send)
        localChanges &+= 1
    }
}

// MARK: - SendEditorActions

/// What the Send editor can do. `nil` members hide the matching controls.
struct SendEditorActions {
    var createText: @MainActor (TextSendDraft) async throws -> TextSend?
    var createFile: (@MainActor (TextSendDraft, URL, TransferProgress?) async throws -> TextSend)?
    var details: (@MainActor (TextSend) async throws -> SendDetails)?
    var update: (@MainActor (TextSend, TextSendDraft) async throws -> TextSend)?
    var download: (@MainActor (TextSend, String?, SendDownloadConsent, TransferProgress?) async throws
                   -> (fileName: String, file: DecryptedFile))?
    /// Removes a decrypted file once it has been exported or abandoned.
    var discardFile: @MainActor (DecryptedFile) -> Void = { _ in }
    var copyLink: @MainActor (URL) -> Void
}

// MARK: - SendEditorModel

/// State and rules of the create/edit Send sheet, kept out of the view for testing.
@Observable
@MainActor
final class SendEditorModel {
    enum Mode: Equatable {
        case create
        case edit(TextSend)
    }

    let mode: Mode
    private let actions: SendEditorActions

    // Form values
    var kind: SendKind = .text
    var name = ""
    var text = ""
    var hideText = false
    var deletion = Date().addingTimeInterval(7 * 24 * 60 * 60)
    var expirationEnabled = false
    var expiration = Date().addingTimeInterval(24 * 60 * 60)
    var limitEnabled = false
    var limit = 1
    var password = ""
    var removePassword = false
    var disabled = false
    /// Password typed to download a protected file Send.
    var downloadPassword = ""

    // File chosen for a new file Send
    private(set) var fileURL: URL?
    private(set) var fileSizeText: String?
    private(set) var fileError: String?

    // Status
    private(set) var isLoadingDetails = false
    private(set) var busy = false
    private(set) var progress: Double?
    private(set) var statusText: String?
    private(set) var errorMessage: String?
    private(set) var attempted = false
    /// Set after creation; the sheet then shows the link instead of the form.
    private(set) var created: TextSend?
    /// The sheet should close.
    private(set) var isFinished = false
    /// Decrypted download waiting for the save panel; shredded right after export.
    private(set) var exportFile: DecryptedFile?
    /// Text of the "uses one access" confirmation; non-nil while it is shown.
    private(set) var downloadConfirmation: String?
    private(set) var exportName = "Send file"
    /// Values of the Send being edited, as last loaded.
    private(set) var original: TextSend?

    @ObservationIgnored private var task: Task<Void, Never>?

    init(mode: Mode, actions: SendEditorActions) {
        self.mode = mode
        self.actions = actions
        if case .edit(let send) = mode { apply(send) }
    }

    var isEditing: Bool { if case .edit = mode { true } else { false } }
    var canCreateFiles: Bool { actions.createFile != nil }
    var canDownload: Bool { actions.download != nil && original?.kind == .file }
    /// The organization policies in force; replaceable in tests.
    @ObservationIgnored var policies: @MainActor () -> EffectivePolicies = { OrganizationPolicyState.shared.effective }

    /// Nil when the Send can be created or edited; otherwise why not (shown instead of the
    /// Save button). An organization's "Disable Send" policy blocks both; deleting stays possible.
    var editBlockedReason: String? {
        if let refusal = PolicyEvaluator.sendRefusal(policies: policies()) { return refusal }
        return original?.editBlockedReason
    }
    var canEditPassword: Bool {
        if case .emails = original?.access { false } else { true }
    }
    /// Who may open the Send when that is narrower than "anyone with the link".
    var accessSummary: String? {
        guard case .emails(let addresses)? = original?.access else { return nil }
        return "Only people who verify one of these email addresses can open this Send: "
            + addresses.joined(separator: ", ") + ". VaultPass keeps this list unchanged."
    }
    var hasAccessesLeft: Bool { original?.remainingAccesses != 0 }
    var title: String {
        switch mode {
        case .create: "New Send"
        case .edit: "Edit Send"
        }
    }

    var draft: TextSendDraft {
        TextSendDraft(name: name.trimmingCharacters(in: .whitespacesAndNewlines), text: text,
                      expirationDate: expirationEnabled ? expiration : nil,
                      deletionDate: deletion, maxAccessCount: limitEnabled ? limit : nil,
                      password: password.isEmpty ? nil : password,
                      hideText: hideText, disabled: disabled,
                      removePassword: removePassword && password.isEmpty)
    }

    /// The first problem with the form, or nil. Shown after the first save attempt.
    var validationMessage: String? {
        if let message = draft.validationMessage() { return message }
        if kind == .text, text.isEmpty { return "Enter the text to share." }
        if kind == .file, !isEditing, fileURL == nil { return fileError ?? "Choose a file to share." }
        if let original, let max = draft.maxAccessCount, max < original.accessCount {
            return "The access limit cannot be lower than the \(original.accessCount) accesses so far."
        }
        return nil
    }

    var visibleValidationMessage: String? { attempted ? validationMessage : nil }

    // MARK: - Loading (edit)

    func loadDetails() async {
        guard case .edit(let send) = mode, let details = actions.details else { return }
        isLoadingDetails = true
        defer { isLoadingDetails = false }
        do {
            let loaded = try await details(send)
            // Fix: details that arrive after a lock or a close must not put the decrypted
            // text back into an editor whose secrets were already cleared.
            guard !isFinished, !Task.isCancelled else { return }
            apply(loaded.send)
            text = loaded.text ?? ""
        } catch {
            guard !isFinished, !Task.isCancelled else { return }
            errorMessage = "The Send could not be loaded. \(error.localizedDescription)"
        }
    }

    // MARK: - File choice

    /// Accepts a file from the file importer or a drop. Checks the size from metadata only.
    func chooseFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values?.isRegularFile ?? false else {
            fileURL = nil
            fileError = "Choose a single file. Folders cannot be sent."
            return
        }
        let size = values?.fileSize ?? 0
        guard size <= SendLimits.maximumFileBytes else {
            fileURL = nil
            fileError = SendError.fileTooLarge(limitBytes: SendLimits.maximumFileBytes).localizedDescription
            return
        }
        guard size > 0 else {
            fileURL = nil
            fileError = SendError.emptyFile.localizedDescription
            return
        }
        fileURL = url
        fileError = nil
        fileSizeText = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        if name.trimmingCharacters(in: .whitespaces).isEmpty { name = url.lastPathComponent }
    }

    var fileName: String? { fileURL?.lastPathComponent ?? original?.fileName }

    // MARK: - Save

    func submit() {
        attempted = true
        if let reason = editBlockedReason, isEditing || policies().sendDisabled {
            errorMessage = reason
            announce(reason)
            return
        }
        guard !busy, validationMessage == nil else {
            if let message = validationMessage { announce(message) }
            return
        }
        let draft = self.draft
        errorMessage = nil
        busy = true
        progress = nil
        let relay = ProgressRelay { [weak self] value in
            guard let self, self.busy else { return }
            self.progress = max(self.progress ?? 0, value)
        }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                switch self.mode {
                case .create where self.kind == .file:
                    guard let createFile = self.actions.createFile, let url = self.fileURL else {
                        throw SendError.wrongKind
                    }
                    self.statusText = "Encrypting and uploading…"
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    self.created = try await createFile(draft, url, relay.handler)
                    self.clearSecrets()
                case .create:
                    self.statusText = "Creating…"
                    let result = try await self.actions.createText(draft)
                    self.clearSecrets()
                    if let result { self.created = result } else { self.isFinished = true }
                case .edit(let send):
                    guard let update = self.actions.update else { throw SendError.wrongKind }
                    self.statusText = "Saving…"
                    _ = try await update(send, draft)
                    self.clearSecrets()
                    self.isFinished = true
                }
            } catch is CancellationError {
                self.statusText = nil
            } catch {
                self.errorMessage = error.localizedDescription
                self.announce(error.localizedDescription)
            }
            self.busy = false
            self.progress = nil
            self.statusText = nil
            self.task = nil
        }
    }

    /// Escape or Cancel: stop a running transfer first; otherwise close the sheet.
    func cancel() {
        if let task {
            task.cancel()
            return
        }
        clearSecrets()
        discardExport()
        isFinished = true
    }

    func copyCreatedLink() {
        guard let created else { return }
        actions.copyLink(created.link)
    }

    func finish() {
        clearSecrets()
        isFinished = true
    }

    // MARK: - Download

    /// Asks before downloading: the server counts the owner's download as an access.
    func requestDownload() {
        guard case .edit = mode, actions.download != nil, !busy, let original else { return }
        guard let remaining = original.remainingAccesses else {
            downloadConfirmation = "Downloading counts as one access of this Send. It has no access limit."
            return
        }
        switch remaining {
        case 0:
            errorMessage = SendError.noAccessesLeft.localizedDescription
            announce(SendError.noAccessesLeft.localizedDescription)
        case 1:
            downloadConfirmation = "Downloading uses this Send's last access. Afterwards nobody can open it, including recipients who have the link."
        default:
            downloadConfirmation = "Downloading counts as one access of this Send. \(remaining) of \(original.maxAccessCount ?? remaining) remain; \(remaining - 1) will remain afterwards."
        }
    }

    func cancelDownloadConfirmation() {
        downloadConfirmation = nil
    }

    /// Runs the download the user just confirmed, for the remaining count they were shown.
    func confirmDownload() {
        guard downloadConfirmation != nil else { return }
        downloadConfirmation = nil
        download(consent: SendDownloadConsent(remainingAccesses: original?.remainingAccesses))
    }

    private func download(consent: SendDownloadConsent) {
        guard case .edit(let send) = mode, let download = actions.download, !busy else { return }
        errorMessage = nil
        busy = true
        progress = nil
        statusText = "Downloading…"
        let password = downloadPassword.isEmpty ? nil : downloadPassword
        let relay = ProgressRelay { [weak self] value in
            guard let self, self.busy else { return }
            self.progress = max(self.progress ?? 0, value)
        }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await download(send, password, consent, relay.handler)
                if Task.isCancelled || self.isFinished {
                    self.actions.discardFile(result.file)
                    throw CancellationError()
                }
                self.discardExport()
                self.exportName = result.fileName
                self.exportFile = result.file
                self.downloadPassword = ""
            } catch is CancellationError {
                self.statusText = nil
            } catch {
                self.errorMessage = error.localizedDescription
                self.announce(error.localizedDescription)
            }
            self.busy = false
            self.progress = nil
            self.statusText = nil
            self.task = nil
            await self.refreshAccessCounts()
        }
    }

    /// Called when the save panel closes, saved or not: the plaintext file is shredded either way.
    func finishExport(error: Error?) {
        discardExport()
        if let error, (error as NSError).code != NSUserCancelledError {
            errorMessage = "The file could not be saved. \(error.localizedDescription)"
        }
    }

    private func discardExport() {
        guard let exportFile else { return }
        self.exportFile = nil
        actions.discardFile(exportFile)
    }

    /// Reloads counts after a download without touching values the user is editing.
    private func refreshAccessCounts() async {
        guard case .edit(let send) = mode, let details = actions.details, !isFinished else { return }
        do {
            original = try await details(send).send
        } catch {
            errorMessage = errorMessage ?? "The access count could not be refreshed. \(error.localizedDescription)"
        }
    }

    // MARK: - Lock

    func handleVaultLock() {
        task?.cancel()
        clearSecrets()
        downloadConfirmation = nil
        discardExport()
        isFinished = true
    }

    // MARK: - Private

    private func apply(_ send: TextSend) {
        original = send
        kind = send.kind
        name = send.name
        hideText = send.hideText
        if let deletionDate = send.deletionDate { deletion = deletionDate }
        expirationEnabled = send.expirationDate != nil
        if let expirationDate = send.expirationDate { expiration = expirationDate }
        limitEnabled = send.maxAccessCount != nil
        limit = send.maxAccessCount ?? max(1, send.accessCount)
        disabled = send.disabled
        removePassword = false
    }

    /// Every caller ends the editor (saved, created, closed or locked), so the shared text
    /// goes too. Fix: a new text Send kept its plaintext after creation, a close and a lock,
    /// because `created` was assigned only after this ran.
    private func clearSecrets() {
        password = ""
        downloadPassword = ""
        text = ""
    }

    private func announce(_ message: String) {
        statusAnnouncement = message
    }

    /// Latest message for VoiceOver; the view posts it as an announcement.
    private(set) var statusAnnouncement: String?
}
