import Foundation
import os.log

// MARK: - AttachmentRepositoryImpl

/// Concrete implementation of `AttachmentRepository`.
///
/// Handles the full upload/download/delete lifecycle for vault item attachments,
/// including two-layer encryption (attachment key + cipher key), the Bitwarden
/// two-step v2 upload flow, and in-memory vault cache patching.
///
/// - Security goal: all file bytes and key material are encrypted before leaving the
///   device. The attachment key (64 random bytes) encrypts the file blob. The cipher
///   key encrypts the attachment key. Both use AES-256-CBC + HMAC-SHA256
///   (EncString type-2 for key/metadata; binary IV‖ciphertext‖HMAC for the blob).
///
/// - Algorithm: Bitwarden two-layer attachment encryption per Security Whitepaper §4.
///   - Layer 1: `encryptData` — AES-256-CBC + HMAC-SHA256 over raw file bytes.
///   - Layer 2: `encryptAttachmentKey` — EncString type-2 wrapping the 64-byte attachment key.
///   - File name: `encryptFileName` — EncString type-2 wrapping the plaintext name.
///
/// - Crypto injection: takes `any VaultPassCryptoService` (protocol, not concrete type) so that
///   tests can supply a mock. The 6 attachment crypto methods (`generateAttachmentKey`,
///   `encryptData`, `decryptData`, `encryptAttachmentKey`, `decryptAttachmentKey`,
///   `encryptFileName`) are declared `nonisolated` on the protocol and implemented in
///   `AttachmentCrypto.swift` via an extension on `VaultPassCryptoServiceImpl`.
///
/// - Key handling:
///   - The 64-byte `cipherKey: Data` parameter (encKey ‖ macKey) is split into
///     `CryptoKeys` at the Data layer boundary (encryptionKey = first 32 bytes,
///     macKey = last 32 bytes) before being passed to `VaultPassCryptoService` methods.
///   - All key material is zeroed as soon as it is no longer needed.
///   - No key material appears in log output (Constitution §V).
///
/// - Blob framing: uploads use Bitwarden's EncArrayBuffer layout
///   (type ‖ IV ‖ MAC ‖ ciphertext, see `EncArrayBuffer`) so official clients can open them.
///   Downloads accept that layout and, for files uploaded by earlier VaultPass builds, the raw
///   IV ‖ ciphertext ‖ MAC layout. Both are authenticated by the same HMAC before decryption.
///   Blobs are encrypted and decrypted in 1 MiB chunks between private scratch files
///   (`EncryptedFileStream`, `TransferScratch`) and uploaded from disk, so a 500 MB file
///   never sits in memory. The whole-file MAC is verified before any plaintext is written.
///
/// - Deviations: none in the upload flow, which matches the Bitwarden reference client,
///   including its rollback (delete the attachment) when the blob upload fails.
///
/// - What is NOT done: no key persistence beyond the current operation; the attachment
///   key exists only in memory for the duration of the upload/download call.
final class AttachmentRepositoryImpl: AttachmentTransferRepository {

    private let apiClient:       any VaultPassAPIClientProtocol
    private let crypto:          any VaultPassCryptoService
    private let vaultRepository: any VaultRepository
    private let accessState: VaultAccessState?
    private let scratch: TransferScratch

    private let logger = Logger(subsystem: "com.vaultpass", category: "attachments")

    init(
        apiClient:       any VaultPassAPIClientProtocol,
        crypto:          any VaultPassCryptoService,
        vaultRepository: any VaultRepository,
        accessState: VaultAccessState? = nil,
        scratch: TransferScratch = .standard
    ) {
        self.scratch = scratch
        self.apiClient       = apiClient
        self.crypto          = crypto
        self.vaultRepository = vaultRepository
        self.accessState = accessState
    }

    // MARK: - Upload

    func upload(cipherId: String, fileName: String, data: Data, cipherKey: Data) async throws -> Attachment {
        // Captured first: the cipher key belongs to the account unlocked now (see requireSession).
        let session = await crypto.sessionGeneration
        try await requireEditable(cipherId)
        guard data.count <= AttachmentLimits.maximumBytes else {
            throw AttachmentTransferError.tooLarge(bytes: data.count)
        }
        let keys = try splitKey(cipherKey)
        let encrypted = try await AttachmentBlobCrypto.encryptToFile(.data(data), fileName: fileName, keys: keys,
                                                                     crypto: crypto, scratch: scratch)
        defer { discard(encrypted.folder) }
        return try await register(encrypted, cipherId: cipherId, fileName: fileName, plainSize: data.count,
                                  progress: nil, session: session)
    }

    func upload(cipherId: String, fileName: String, fileURL: URL, cipherKey: Data,
                progress: TransferProgress?) async throws -> Attachment {
        let session = await crypto.sessionGeneration
        try await requireEditable(cipherId)
        let size: Int
        do { size = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
        catch { throw AttachmentTransferError.unreadableFile }
        guard size <= AttachmentLimits.maximumBytes else { throw AttachmentTransferError.tooLarge(bytes: size) }
        let keys = try splitKey(cipherKey)
        let encrypted = try await AttachmentBlobCrypto.encryptToFile(.file(fileURL), fileName: fileName, keys: keys,
                                                                     crypto: crypto, scratch: scratch)
        defer { discard(encrypted.folder) }
        try Task.checkCancellation()
        return try await register(encrypted, cipherId: cipherId, fileName: fileName,
                                  plainSize: size, progress: progress, session: session)
    }

    /// Encrypts and uploads a file to the Bitwarden v2 attachment endpoint.
    ///
    /// Upload flow (Bitwarden Security Whitepaper §4, "Attachments"):
    /// 1. Generate a 64-byte random per-attachment key.
    /// 2. Encrypt the file name as an EncString using the cipher key.
    /// 3. Encrypt the file blob using the attachment key (EncArrayBuffer framing).
    /// 4. Wrap the attachment key as an EncString using the cipher key.
    /// 5. POST metadata to `/api/ciphers/{id}/attachment/v2` to register the attachment.
    /// 6. Upload the encrypted blob:
    ///    - fileUploadType 0: POST multipart to `/api/ciphers/{id}/attachment/{attachmentId}`.
    ///    - fileUploadType 1: PUT to the Azure signed URL with `x-ms-blob-type: BlockBlob`.
    ///    On failure or cancellation, DELETE the registered attachment (as the Bitwarden
    ///    clients do) so no empty attachment is left on the item.
    /// 7. Zero the attachment key; the caller removes the encrypted scratch file.
    /// 8. Update the in-memory vault cache via `VaultRepository.updateAttachments`, which also
    ///    refreshes the item's revision so the next save is not refused as a conflict.
    private func register(_ encrypted: AttachmentBlobCrypto.EncryptedFile, cipherId: String, fileName: String,
                          plainSize: Int, progress: TransferProgress?, session: UInt64) async throws -> Attachment {
        logger.debug("upload: starting for cipher=\(cipherId, privacy: .public) size=\(plainSize, privacy: .public)B")

        // Step 5: POST metadata to /v2 endpoint.
        let metaRequest = AttachmentMetadataRequest(
            fileName:     encrypted.fileName,
            key:          encrypted.key,
            fileSize:     encrypted.encryptedSize,
            adminRequest: false
        )
        let metaResponse: AttachmentMetadataResponse
        // Encryption suspended; another account with a same-ID cipher may be active now.
        try await requireSession(session)
        do {
            metaResponse = try await apiClient.createAttachmentMetadata(cipherId: cipherId, body: metaRequest)
        } catch APIError.httpError(statusCode: 402, _) {
            throw AttachmentError.premiumRequired
        }
        logger.info("upload: metadata registered attachmentId=\(metaResponse.attachmentId, privacy: .public) type=\(metaResponse.fileUploadType, privacy: .public)")

        // Step 6: Upload the encrypted blob.
        do {
            try Task.checkCancellation()
            try await requireSession(session)
            switch metaResponse.fileUploadType {
            case 0:
                try await apiClient.uploadAttachmentBitwardenHosted(
                    cipherId:      cipherId,
                    attachmentId:  metaResponse.attachmentId,
                    encryptedFileURL: encrypted.url,
                    progress:      progress
                )
            case 1:
                guard let azureURL = URL(string: metaResponse.url) else { throw AttachmentError.downloadFailed }
                try await apiClient.uploadAttachmentAzure(signedURL: azureURL, encryptedFileURL: encrypted.url,
                                                          progress: progress)
            default:
                logger.fault("upload: unknown fileUploadType=\(metaResponse.fileUploadType, privacy: .public)")
                throw AttachmentError.downloadFailed
            }
        } catch {
            try await rollBack(cipherId: cipherId, attachmentId: metaResponse.attachmentId, after: error, session: session)
        }
        logger.info("upload: blob uploaded for attachmentId=\(metaResponse.attachmentId, privacy: .public)")

        // url = nil — the v2 response URL is the signed upload URL, not a download URL.
        // The download flow handles url = nil by fetching a fresh URL on demand.
        let sizeName = ByteCountFormatter.string(fromByteCount: Int64(plainSize), countStyle: .file)
        let newAttachment = Attachment(
            id:                 metaResponse.attachmentId,
            fileName:           fileName,
            encryptedKey:       encrypted.key,
            // The encrypted size, as the server reports it after the next sync.
            size:               encrypted.encryptedSize,
            sizeName:           sizeName,
            url:                nil,
            isUploadIncomplete: false
        )

        // Step 8: Patch the in-memory vault cache — only the originating account's: after a
        // switch the cache holds another account's vault, possibly with a same-ID cipher.
        try await requireSession(session)
        let currentList = await cachedAttachments(of: cipherId)
        // Again after the read, which suspends: a list read from one account's cache must not
        // be written into the next account's.
        try await requireSession(session)
        if let currentList {
            await vaultRepository.updateAttachments(currentList.filter { $0.id != newAttachment.id } + [newAttachment],
                                                    for: cipherId)
        }
        return newAttachment
    }

    /// Deletes a registered attachment whose blob never arrived, then rethrows.
    ///
    /// Runs in its own task so that a cancelled upload still cleans up. Registering the
    /// attachment already advanced the item's server revision, so the cache is refreshed
    /// either way; otherwise the next save of the open editor would be refused as a conflict.
    private func rollBack(cipherId: String, attachmentId: String, after error: Error,
                          session: UInt64) async throws -> Never {
        // The attachment was registered on the originating account. After a lock or switch,
        // a delete would go out with another account's credentials (and could remove that
        // account's attachment with the same ID), and the cache is that account's: nothing
        // is rolled back. The incomplete attachment stays visible to its own account.
        guard await isCurrent(session) else {
            logger.error("upload: stopped for \(attachmentId, privacy: .public): the vault was locked or the account changed; no rollback")
            throw VaultError.vaultLocked
        }
        let apiClient = self.apiClient
        let vaultRepository = self.vaultRepository
        let removed = await Task { () -> Bool in
            var removed = false
            do {
                try await apiClient.deleteAttachment(cipherId: cipherId, attachmentId: attachmentId)
                removed = true
            } catch {
                removed = false
            }
            // An unreadable item keeps its cached list (see `cachedAttachments(of:)`).
            if let current = try? await vaultRepository.itemDetail(id: cipherId).attachments {
                await vaultRepository.updateAttachments(current.filter { $0.id != attachmentId }, for: cipherId)
            }
            return removed
        }.value
        logger.error("upload: blob upload failed for \(attachmentId, privacy: .public); rollback \(removed ? "succeeded" : "failed", privacy: .public)")
        if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
        if case AttachmentError.premiumRequired = error { throw error }
        throw removed ? AttachmentTransferError.uploadFailedRolledBack : AttachmentTransferError.uploadFailedNeedsCleanup
    }

    // MARK: - Download

    func download(cipherId: String, attachment: Attachment, cipherKey: Data) async throws -> Data {
        try await download(cipherId: cipherId, attachment: attachment, cipherKey: cipherKey, progress: nil)
    }

    /// Downloads and decrypts the file blob for the given attachment.
    ///
    /// Download flow:
    /// 1. Obtain a download URL: use `Attachment.url` if non-nil; otherwise fetch a fresh URL
    ///    via `GET /api/ciphers/{id}/attachment/{attachmentId}`.
    /// 2. Fetch the encrypted blob from the URL.
    /// 3. On HTTP 403 (stale signed URL): discard URL, re-fetch, retry blob download once.
    ///    If the retry also fails, throw `AttachmentError.downloadFailed`.
    /// 4. Decrypt off the main actor: unwrap the attachment key (EncString → 64 bytes) using
    ///    the cipher key, then verify and decrypt the blob using the attachment key.
    /// 5. Zero key and blob buffers.
    func download(cipherId: String, attachment: Attachment, cipherKey: Data,
                  progress: TransferProgress?) async throws -> Data {
        let keys = try splitKey(cipherKey)
        let folder = try scratch.makeFolder()
        defer { discard(folder) }
        let blob = try await fetchBlob(cipherId: cipherId, attachment: attachment, into: folder, progress: progress)
        try Task.checkCancellation()
        let plaintext = try await AttachmentBlobCrypto.decryptToMemory(blob, wrappedKey: attachment.encryptedKey,
                                                                       keys: keys, crypto: crypto)
        logger.info("download: decrypted \(plaintext.count, privacy: .public) bytes for \(attachment.id, privacy: .public)")
        return plaintext
    }

    /// Streams the encrypted blob to a scratch file, verifies its MAC over the whole file and
    /// only then decrypts into a second private file, which the caller owns.
    func downloadToFile(cipherId: String, attachment: Attachment, cipherKey: Data,
                        progress: TransferProgress?) async throws -> DecryptedFile {
        let keys = try splitKey(cipherKey)
        let encryptedFolder = try scratch.makeFolder()
        defer { discard(encryptedFolder) }
        let blob = try await fetchBlob(cipherId: cipherId, attachment: attachment, into: encryptedFolder,
                                       progress: progress)
        try Task.checkCancellation()
        let plainFolder = try scratch.makeFolder()
        let destination = plainFolder.appendingPathComponent("plaintext")
        do {
            let count = try await AttachmentBlobCrypto.decryptToFile(blob, wrappedKey: attachment.encryptedKey,
                                                                     keys: keys, crypto: crypto, to: destination)
            try Task.checkCancellation()
            logger.info("download: decrypted \(count, privacy: .public) bytes for \(attachment.id, privacy: .public)")
            return DecryptedFile(url: destination, byteCount: count)
        } catch {
            discard(plainFolder)
            throw error
        }
    }

    /// Fetches the encrypted blob into `folder` and returns its file.
    ///
    /// 1. Use `Attachment.url` if non-nil; otherwise fetch a fresh URL via
    ///    `GET /api/ciphers/{id}/attachment/{attachmentId}`.
    /// 2. On HTTP 403 (stale signed URL): fetch a fresh URL and retry once.
    ///    If the retry also fails, throw `AttachmentError.downloadFailed`.
    private func fetchBlob(cipherId: String, attachment: Attachment, into folder: URL,
                           progress: TransferProgress?) async throws -> URL {
        logger.debug("download: starting for cipher=\(cipherId, privacy: .public) attachment=\(attachment.id, privacy: .public)")
        var downloadURL: URL
        if let urlStr = attachment.url, let url = URL(string: urlStr) {
            downloadURL = url
        } else {
            downloadURL = try await fetchFreshDownloadURL(cipherId: cipherId, attachmentId: attachment.id)
        }
        // 0 means the server sent no readable size; the client's hard cap still applies.
        let expected = attachment.size > 0 ? attachment.size : nil
        let first = folder.appendingPathComponent("blob")
        do {
            try await apiClient.downloadBlob(from: downloadURL, to: first, expectedBytes: expected, progress: progress)
            return first
        } catch let err as APIError where statusCode(of: err) == 403 {
            logger.info("download: 403 on first attempt — fetching fresh URL for \(attachment.id, privacy: .public)")
            downloadURL = try await fetchFreshDownloadURL(cipherId: cipherId, attachmentId: attachment.id)
            let retry = folder.appendingPathComponent("blob-retry")
            do {
                try await apiClient.downloadBlob(from: downloadURL, to: retry, expectedBytes: expected, progress: progress)
                return retry
            } catch {
                logger.error("download: retry failed for \(attachment.id, privacy: .public)")
                if Task.isCancelled { throw CancellationError() }
                throw AttachmentError.downloadFailed
            }
        }
    }

    /// Removes a scratch folder. It holds ciphertext, or a plaintext file that
    /// `EncryptedFileStream` already shredded on failure, so a plain delete suffices (and is
    /// instant even for 500 MB). A failure is logged; the folder is purged on lock, quit and launch.
    private func discard(_ folder: URL) {
        do { try FileManager.default.removeItem(at: folder) }
        catch { logger.error("scratch folder could not be removed") }
    }

    // MARK: - Delete

    /// Deletes the attachment from the server and patches the in-memory vault cache.
    func delete(cipherId: String, attachmentId: String) async throws {
        // Captured first, like uploads: the permission check suspends, and the shared API
        // client follows whichever account is unlocked when the request is sent.
        let session = await crypto.sessionGeneration
        try await requireEditable(cipherId)
        try await requireSession(session)
        logger.debug("delete: cipher=\(cipherId, privacy: .public) attachment=\(attachmentId, privacy: .public)")
        try await apiClient.deleteAttachment(cipherId: cipherId, attachmentId: attachmentId)
        // Deleted on the server; patch only the cache of the account that asked.
        try await requireSession(session)
        let currentList = await cachedAttachments(of: cipherId)
        try await requireSession(session)   // The read suspends too.
        if let currentList {
            await vaultRepository.updateAttachments(currentList.filter { $0.id != attachmentId }, for: cipherId)
        }
        logger.info("delete: removed \(attachmentId, privacy: .public) from cache")
    }

    // MARK: - Private helpers

    /// Refuses writes before any network call: offline/read-only sessions, and items whose
    /// organization collections are all read-only (`VaultItem.canEdit(in:)`). Every write path
    /// (upload, delete, and the custom icon replace, which is an upload plus a delete) passes
    /// here. An item missing from the cache is refused too: its permissions cannot be checked.
    // MARK: - Session binding

    /// - Security goal: an attachment encrypted with one account's cipher key is registered,
    ///   uploaded and rolled back only with that account's credentials, and only that
    ///   account's cache is patched. Encryption and uploads suspend, and the shared API client
    ///   follows the active account; the crypto session generation changes on every lock and
    ///   unlock, so an unchanged generation means the same unlocked account.
    /// - Not done: a request already in flight at the switch is not recalled; the check runs
    ///   immediately before each request.
    private func requireSession(_ session: UInt64) async throws {
        guard await isCurrent(session) else {
            logger.error("attachment write stopped: the vault was locked or the account changed")
            throw VaultError.vaultLocked
        }
    }

    private func isCurrent(_ session: UInt64) async -> Bool {
        // Every lock and every unlock advances the generation, so equality alone rules out
        // a lock, a switch, or a lock followed by unlocking the same account again.
        await crypto.sessionGeneration == session
    }

    private func requireEditable(_ cipherId: String) async throws {
        try await accessState?.requireWritable()
        let item = try await vaultRepository.itemDetail(id: cipherId)
        let collections = try await vaultRepository.collections()
        guard item.canEdit(in: collections) else {
            logger.info("attachment write refused: read-only item")
            throw VaultError.readOnlyItem
        }
    }

    /// Splits a 64-byte raw cipher key into `CryptoKeys`.
    ///
    /// - Security goal: `CryptoKeys` is required by `VaultPassCryptoService` methods;
    ///   the raw Data passed through the domain boundary is split here at the Data layer.
    /// - Throws: `AttachmentCryptoError.invalidKeyLength` if key is not 64 bytes.
    private func splitKey(_ raw: Data) throws -> CryptoKeys {
        guard raw.count >= 64 else {
            throw AttachmentCryptoError.invalidKeyLength
        }
        return CryptoKeys(
            encryptionKey: raw[raw.startIndex..<raw.startIndex.advanced(by: 32)],
            macKey:        raw[raw.startIndex.advanced(by: 32)..<raw.startIndex.advanced(by: 64)]
        )
    }

    /// Fetches a fresh signed download URL for the given attachment.
    private func fetchFreshDownloadURL(cipherId: String, attachmentId: String) async throws -> URL {
        let response = try await apiClient.fetchAttachmentDownloadURL(
            cipherId:     cipherId,
            attachmentId: attachmentId
        )
        guard let url = URL(string: response.url) else {
            throw AttachmentError.downloadFailed
        }
        return url
    }

    /// Extracts the status code from an `APIError.httpError`, or nil for other error types.
    private func statusCode(of error: APIError) -> Int? {
        if case .httpError(let code, _) = error { return code }
        return nil
    }
}

// MARK: - Blob crypto off the main actor

/// Attachment encryption and decryption, run on the concurrent pool so files up to 500 MB
/// never block the main actor. Key buffers are zeroed; plaintext chunks are zeroed by
/// `EncryptedFileStream`.
nonisolated enum AttachmentBlobCrypto {
    /// An encrypted blob in its own scratch folder; the caller removes `folder`.
    nonisolated struct EncryptedFile: Sendable {
        let fileName: String
        let key: String
        let url: URL
        let folder: URL
        let encryptedSize: Int
    }

    /// Streams `source` through `EncryptedFileStream` under a fresh 64-byte attachment key.
    @concurrent static func encryptToFile(_ source: EncryptedFileStream.Source, fileName: String, keys: CryptoKeys,
                                          crypto: any VaultPassCryptoService,
                                          scratch: TransferScratch) async throws -> EncryptedFile {
        var attachmentKey = try crypto.generateAttachmentKey()
        defer { attachmentKey.wipe() }
        let encryptedName = try crypto.encryptFileName(fileName, cipherKey: keys)
        let wrappedKey = try crypto.encryptAttachmentKey(attachmentKey, cipherKey: keys)
        let folder = try scratch.makeFolder()
        let url = folder.appendingPathComponent("blob")
        do {
            let size = try EncryptedFileStream.encrypt(source, key: attachmentKey, to: url)
            return EncryptedFile(fileName: encryptedName, key: wrappedKey, url: url, folder: folder, encryptedSize: size)
        } catch {
            try? FileManager.default.removeItem(at: folder)   // Ciphertext at most; the error is rethrown.
            throw error
        }
    }

    /// Verify-then-decrypt into `destination`; both the EncArrayBuffer and the legacy layout are read.
    @concurrent static func decryptToFile(_ blob: URL, wrappedKey: String, keys: CryptoKeys,
                                          crypto: any VaultPassCryptoService, to destination: URL) async throws -> Int {
        var attachmentKey = try crypto.decryptAttachmentKey(wrappedKey, cipherKey: keys)
        defer { attachmentKey.wipe() }
        return try EncryptedFileStream.decrypt(blob, key: attachmentKey, acceptLegacyLayout: true, to: destination)
    }

    @concurrent static func decryptToMemory(_ blob: URL, wrappedKey: String, keys: CryptoKeys,
                                            crypto: any VaultPassCryptoService) async throws -> Data {
        var attachmentKey = try crypto.decryptAttachmentKey(wrappedKey, cipherKey: keys)
        defer { attachmentKey.wipe() }
        return try EncryptedFileStream.decryptToMemory(blob, key: attachmentKey, acceptLegacyLayout: true)
    }
}

extension AttachmentRepositoryImpl {
    /// The item's cached attachment list; nil when the item cannot be read from the cache (for
    /// example, partly decrypted). The caller then leaves the cache alone: patching an empty list
    /// in would hide the item's other attachments until the next sync.
    fileprivate func cachedAttachments(of cipherId: String) async -> [Attachment]? {
        do {
            return try await vaultRepository.itemDetail(id: cipherId).attachments
        } catch {
            logger.error("Attachment list not refreshed; the next sync updates it: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }
}
