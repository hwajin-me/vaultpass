import Foundation
import Observation
import os.log

// MARK: - BatchItemState

/// Per-item upload state for the batch attachment flow.
nonisolated enum BatchItemState: Equatable {
    case valid                  // passes size validation; not yet uploaded
    case tooLarge               // exceeds 500 MB limit
    case notAFile               // a folder or package; only single files can be attached
    case uploading              // upload Task is in-flight
    case succeeded              // upload completed successfully
    case failed(String)         // upload failed with a human-readable message

    static func == (lhs: BatchItemState, rhs: BatchItemState) -> Bool {
        switch (lhs, rhs) {
        case (.valid, .valid), (.tooLarge, .tooLarge), (.notAFile, .notAFile),
             (.uploading, .uploading), (.succeeded, .succeeded): return true
        case (.failed(let l), .failed(let r)):                   return l == r
        default: return false
        }
    }

    /// Items that will never upload; they do not keep the sheet open after a batch.
    var isRejected: Bool { self == .tooLarge || self == .notAFile }
}

// MARK: - AttachmentBatchItem

/// Model for a single file in the batch upload sheet.
///
/// - `fileURL` is the local Finder URL from the drop — distinct from `Attachment.url`
///   which is a server download URL.
/// - File bytes are NOT read here; they are read at confirm time per §III.
nonisolated struct AttachmentBatchItem: Identifiable {
    let id:        UUID
    let fileURL:   URL
    let fileName:  String
    let sizeName:  String
    let sizeBytes: Int
    var state:     BatchItemState
    /// Uploaded fraction (0...1) while `state == .uploading`.
    var progress:  Double? = nil

    init(fileURL: URL, sizeBytes: Int, isRegularFile: Bool = true) {
        self.id        = UUID()
        self.fileURL   = fileURL
        self.fileName  = fileURL.lastPathComponent
        self.sizeBytes = sizeBytes
        self.sizeName  = ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
        if !isRegularFile { self.state = .notAFile }
        else { self.state = sizeBytes > AttachmentLimits.maximumBytes ? .tooLarge : .valid }
    }
}

// MARK: - AttachmentBatchViewModel

/// ViewModel for the drag-and-drop batch attachment upload flow (tasks 6b.2–6b.8).
///
/// Lifecycle:
/// 1. Created with `cipherId` when files are dropped onto the Attachments section.
/// 2. `loadItems(from urls:)` reads file sizes (not bytes) to populate the item list.
/// 3. `confirm()` launches concurrent upload Tasks — one per valid item.
/// 4. `cancel()` cancels all in-flight tasks and zeroes buffered bytes.
///
/// - Security goal: file bytes are held in memory only during each individual upload.
///   Each Task reads its file, uploads it, then zeroes the buffer immediately — regardless
///   of success or failure (Constitution §III). Files already partially uploaded appear as
///   "Upload incomplete" on the next sync.
@Observable
@MainActor
final class AttachmentBatchViewModel: Identifiable {

    let id = UUID()

    // MARK: - Injected

    private let cipherId: String
    private let uploadUseCase: any UploadAttachmentUseCase

    private let logger = Logger(subsystem: "com.vaultpass", category: "attachments")

    // MARK: - State (observable)

    /// All items in the batch (valid and too-large).
    private(set) var items: [AttachmentBatchItem] = []

    /// `true` while at least one upload Task is in-flight.
    private(set) var isUploading: Bool = false

    /// `true` when the sheet should be dismissed.
    private(set) var isDismissed: Bool = false

    // MARK: - Derived state

    /// `true` if at least one item can be uploaded or retried.
    var canConfirm: Bool {
        !isUploading && items.contains { $0.state == .valid || $0.isFailed }
    }

    /// `true` once a batch ran and some files failed: Confirm then retries only those.
    var hasFailures: Bool { items.contains { $0.isFailed } }

    /// Overall fraction across the files being uploaded, for one combined progress bar.
    var overallProgress: Double? {
        let active = items.filter { $0.state == .uploading || $0.state == .succeeded }
        guard isUploading, !active.isEmpty else { return nil }
        let done = active.reduce(0.0) { $0 + ($1.state == .succeeded ? 1 : ($1.progress ?? 0)) }
        return done / Double(active.count)
    }

    // MARK: - Private

    /// One Task per valid item — held so `cancel()` can cancel them.
    private var uploadTasks: [Task<Void, Never>] = []
    @ObservationIgnored private nonisolated(unsafe) var lockObserver: NSObjectProtocol?

    // MARK: - Init

    init(cipherId: String, uploadUseCase: any UploadAttachmentUseCase) {
        self.cipherId      = cipherId
        self.uploadUseCase = uploadUseCase
        // Without this an upload kept reading and sending files after the vault locked.
        lockObserver = NotificationCenter.default.addObserver(
            forName: .vaultDidLock, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleVaultLock() }
        }
    }

    deinit {
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }
    }

    // MARK: - Load items from dropped URLs (task 6b.2)

    /// Reads file size (not bytes) for each URL and populates `items`.
    ///
    /// Called by the drop handler immediately after drop to populate the batch sheet
    /// before the user clicks Confirm.
    func loadItems(from urls: [URL]) {
        items = urls.map { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            return AttachmentBatchItem(fileURL: url, sizeBytes: values?.fileSize ?? 0,
                                       isRegularFile: values?.isRegularFile ?? true)
        }
    }

    // MARK: - Confirm (task 6b.5)

    /// Maximum number of concurrent upload tasks.
    ///
    /// Each in-flight upload briefly holds the file plus its encrypted copy (up to about
    /// 1 GB for a 500 MB file), so two keeps the worst case near 2 GB while still overlapping
    /// one file's encryption with another's network transfer.
    private static let maxConcurrentUploads = 2

    /// Launches up to `maxConcurrentUploads` concurrent upload Tasks for valid items.
    ///
    /// Each Task: (1) reads file bytes at confirm time; (2) uploads; (3) zeroes bytes.
    /// Per-item state is updated as each Task completes. The sheet dismisses automatically
    /// when all items have succeeded.
    func confirm() {
        guard !isUploading else { return }
        isUploading = true

        // A second Confirm after a partial failure retries only the failed files.
        let validIndices = items.indices.filter { items[$0].state == .valid || items[$0].isFailed }
        guard !validIndices.isEmpty else {
            isUploading = false
            return
        }

        // Feed indices through an AsyncStream so at most `maxConcurrentUploads` run
        // at once. Each worker pulls the next index when it finishes, keeping the
        // pipeline full without launching all tasks up front.
        let (stream, continuation) = AsyncStream<Int>.makeStream()
        for idx in validIndices {
            items[idx].state = .uploading
            items[idx].progress = nil
            continuation.yield(idx)
        }
        continuation.finish()

        let coordinator = Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                var iterator = stream.makeAsyncIterator()
                // Seed the group with up to maxConcurrentUploads workers.
                for _ in 0..<Self.maxConcurrentUploads {
                    guard let idx = await iterator.next() else { break }
                    let item = self.items[idx]
                    group.addTask { [weak self] in
                        guard let self else { return }
                        await self.uploadItem(item, at: idx)
                    }
                }
                // As each worker finishes, start the next queued item.
                for await _ in group {
                    if let idx = await iterator.next() {
                        let item = self.items[idx]
                        group.addTask { [weak self] in
                            guard let self else { return }
                            await self.uploadItem(item, at: idx)
                        }
                    }
                }
            }
            self.uploadTasks.removeAll()
            self.isUploading = false
            if self.items.allSatisfy({ $0.state == .succeeded || $0.state.isRejected }) {
                self.isDismissed = true
            }
        }
        uploadTasks.append(coordinator)
    }

    // MARK: - Cancel (task 6b.7)

    /// Cancels all in-flight upload Tasks and signals dismissal.
    ///
    /// Files already partially uploaded will show as "Upload incomplete" on the next sync.
    /// - Security: each Task catches `CancellationError` and zeroes its file bytes before exiting.
    func cancel() {
        for task in uploadTasks { task.cancel() }
        uploadTasks.removeAll()
        isUploading  = false
        isDismissed  = true
    }

    // MARK: - Vault lock (task 6b.6)

    /// Cancels all tasks when the vault is locked during a batch upload.
    ///
    /// Identical to `cancel()` — both zero all in-flight buffers and dismiss.
    func handleVaultLock() {
        cancel()
    }

    // MARK: - Private

    private func uploadItem(_ item: AttachmentBatchItem, at index: Int) async {
        let itemID = item.id
        let relay = ProgressRelay { [weak self] value in
            guard let self, let current = self.items.firstIndex(where: { $0.id == itemID }),
                  self.items[current].state == .uploading else { return }
            self.items[current].progress = max(self.items[current].progress ?? 0, value)
        }
        do {
            // The use case reads and encrypts the file off the main actor and zeroes the
            // plaintext on every exit path.
            _ = try await uploadUseCase.execute(
                cipherId: cipherId,
                fileName: item.fileName,
                fileURL:  item.fileURL,
                progress: relay.handler
            )
            guard !Task.isCancelled, items.indices.contains(index), items[index].id == item.id else { return }
            items[index].state = .succeeded
            items[index].progress = 1
            logger.info("batch upload succeeded")
        } catch is CancellationError {
            // State stays .uploading — cancel() dismisses the sheet.
        } catch {
            guard !Task.isCancelled, items.indices.contains(index), items[index].id == item.id else { return }
            items[index].state = .failed(Self.message(for: error))
            items[index].progress = nil
            logger.error("batch upload failed")
        }
    }

    private static func message(for error: Error) -> String {
        if case AttachmentError.premiumRequired = error {
            return "Attachment storage requires a premium Bitwarden subscription."
        }
        return error.localizedDescription
    }
}

nonisolated extension AttachmentBatchItem {
    var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }
}

#if DEBUG
extension AttachmentBatchViewModel {
    func stageCanvasFiles() {
        items = [AttachmentBatchItem(fileURL: URL(fileURLWithPath: "/sample/Notes.txt"), sizeBytes: 240),
                 AttachmentBatchItem(fileURL: URL(fileURLWithPath: "/sample/Video.mov"), sizeBytes: 900_000_000)]
    }
}
#endif
