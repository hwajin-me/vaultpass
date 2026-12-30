import Foundation
import Observation
import os.log

// MARK: - AttachmentAddViewModel

/// ViewModel for the single-file attachment add flow (tasks 6.1–6.4b).
///
/// Lifecycle:
/// 1. Created with `cipherId` when the user taps "Add Attachment" for a specific vault item.
/// 2. `selectFile()` opens `NSOpenPanel` and reads file metadata (size only) for validation.
/// 3. On confirmation, `confirm()` hands the file URL to the use case, which reads, encrypts
///    and uploads it off the main actor while `uploadProgress` follows the transfer.
/// 4. `cancel()` cancels the transfer; the Data layer removes the half-created attachment.
///
/// - Security goal: raw file bytes are held in memory only inside the Data layer for the
///   duration of the upload, and zeroed there on success, failure and cancellation
///   (Constitution §III).
///
/// - File bytes are NOT read at selection time — they are read at the moment the user
///   presses Confirm, minimising how long sensitive data is resident in memory.
///
/// - Testability: The `filePicker` closure is injectable so unit tests can bypass
///   `NSOpenPanel` (which requires an interactive session and cannot run in XCTest).
///   The default `NSOpenPanel` implementation lives in the App layer (`AppContainer`)
///   to keep AppKit out of the Presentation layer (Constitution §II).
@Observable
@MainActor
final class AttachmentAddViewModel: Identifiable {

    let id = UUID()

    // MARK: - Injected

    private let cipherId: String
    private let uploadUseCase: any UploadAttachmentUseCase
    /// Injectable file-picker closure.
    /// Returns all selected `(url, bytes)` pairs; empty array means the user cancelled.
    /// Multiple results trigger the batch sheet; a single result triggers the confirm sheet.
    /// `@MainActor` — AppKit panel classes require main-actor isolation on macOS 26.
    private let filePicker: @MainActor () -> [(url: URL, bytes: Int)]

    private let logger = Logger(subsystem: "com.vaultpass", category: "attachments")

    // MARK: - State (observable)

    /// URL of the file selected via `NSOpenPanel`. Non-nil once the user picks a file.
    private(set) var selectedFileURL: URL?

    /// Display name for the selected file (derived from `selectedFileURL`).
    private(set) var fileName: String = ""

    /// Byte count of the selected file (read at selection time for size validation only —
    /// bytes are NOT loaded into memory until Confirm).
    private(set) var fileSizeBytes: Int = 0

    /// `true` while `NSOpenPanel.runModal()` is blocking the main thread.
    /// Used by `AttachmentsSectionView` to disable the "Add Attachment" button and
    /// show a spinner so the UI does not appear unresponsive during the modal call.
    private(set) var isPickingFile: Bool = false

    /// `true` while the Confirm sheet is presented.
    private(set) var isConfirming: Bool = false

    /// `true` while an upload is in-flight.
    private(set) var isUploading: Bool = false

    /// Uploaded fraction (0...1) while `isUploading`; nil before the first report.
    private(set) var uploadProgress: Double? = nil

    /// Non-nil when the file exceeds 500 MB (shown inline before confirmation).
    private(set) var sizeError: String? = nil

    /// Non-nil when the upload fails (shown in the confirmation sheet).
    private(set) var uploadError: String? = nil

    /// `true` when the sheet should be dismissed (set by `cancel()` or upload success).
    private(set) var isDismissed: Bool = false

    /// Non-empty when the user selected multiple files — the caller should route to the
    /// batch sheet instead of the single-file confirm sheet.
    private(set) var pickedURLs: [URL] = []

    /// Advisory message shown when file is ≥50 MB but ≤500 MB.
    private(set) var sizeAdvisory: String? = nil

    // MARK: - Private

    /// Holds the in-flight upload task so `cancel()` can cancel it.
    private var uploadTask: Task<Void, Never>? = nil
    @ObservationIgnored private nonisolated(unsafe) var lockObserver: NSObjectProtocol?

    // MARK: - Init

    init(
        cipherId: String,
        uploadUseCase: any UploadAttachmentUseCase,
        filePicker: @escaping @MainActor () -> [(url: URL, bytes: Int)]
    ) {
        self.cipherId      = cipherId
        self.uploadUseCase = uploadUseCase
        self.filePicker    = filePicker
        // Without this an upload kept reading and sending files after the vault locked.
        lockObserver = NotificationCenter.default.addObserver(
            forName: .vaultDidLock, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    deinit {
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }
    }

    // MARK: - File selection (task 6.2)

    /// Invokes `filePicker` and validates the chosen file.
    func selectFile() async {
        isPickingFile = true
        await Task.yield()
        defer { isPickingFile = false }
        let results = filePicker()
        guard !results.isEmpty else { return }

        if results.count > 1 {
            pickedURLs = results.map(\.url)
            return
        }

        let (url, bytes) = results[0]

        if bytes > AttachmentLimits.maximumBytes {
            sizeError = AttachmentLimits.tooLargeMessage(bytes: bytes)
            return
        }

        let advisoryThreshold = 50 * 1024 * 1024
        sizeAdvisory = bytes >= advisoryThreshold
            ? "Large files take longer to encrypt and upload."
            : nil

        selectedFileURL = url
        fileName        = url.lastPathComponent
        fileSizeBytes   = bytes
        sizeError       = nil
        isConfirming    = true
    }

    // MARK: - Confirm (task 6.4)

    func confirm() {
        guard let url = selectedFileURL, !isUploading else { return }
        uploadError = nil
        uploadProgress = nil
        isUploading = true
        let relay = ProgressRelay { [weak self] value in
            guard let self, self.isUploading else { return }
            self.uploadProgress = max(self.uploadProgress ?? 0, value)
        }

        uploadTask = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.uploadUseCase.execute(
                    cipherId: self.cipherId,
                    fileName: self.fileName,
                    fileURL:  url,
                    progress: relay.handler
                )
                guard !Task.isCancelled else { return }
                self.isDismissed = true
            } catch AttachmentError.premiumRequired {
                self.uploadError = "Attachment storage requires a premium Bitwarden subscription."
            } catch is CancellationError {
                // cancel() already dismissed the sheet.
            } catch {
                guard !Task.isCancelled else { return }
                self.uploadError = "Upload failed: \(error.localizedDescription)"
                self.logger.error("upload failed")
            }
            self.isUploading = false
            self.uploadProgress = nil
            self.uploadTask  = nil
        }
    }

    // MARK: - Cancel (task 6.4b)

    func cancel() {
        uploadTask?.cancel()
        uploadTask   = nil
        isUploading  = false
        uploadProgress = nil
        isDismissed  = true
    }
}

// MARK: - ProgressRelay

/// Forwards transfer progress from URLSession's queue to the main actor, at most once per
/// percent, so a fast transfer cannot flood the main actor with updates.
nonisolated final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1.0
    private let deliver: @MainActor @Sendable (Double) -> Void

    init(_ deliver: @escaping @MainActor @Sendable (Double) -> Void) {
        self.deliver = deliver
    }

    var handler: TransferProgress {
        { [self] value in
            lock.lock()
            let send = value >= 1 || value - last >= 0.01
            if send { last = value }
            lock.unlock()
            guard send else { return }
            let deliver = self.deliver
            Task { @MainActor in deliver(value) }
        }
    }
}

#if DEBUG
extension AttachmentAddViewModel {
    func stageCanvasFiles() {
        fileName = "Recovery instructions.pdf"
        fileSizeBytes = 2048
        isConfirming = true
    }
}
#endif
