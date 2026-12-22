import Foundation
import os

/// Reads a .1pux file the user picked, entirely in memory.
///
/// Security goal: the file holds every secret unencrypted. VaultPass reads it once, never copies
/// it, never writes any part of it to disk and never logs its content; after the import the
/// user is asked to delete it and can move it to the Trash from here. Archive handling is
/// `SafeZipArchive` (limits, no traversal); the decompressed JSON buffer is overwritten once
/// parsed. Swift strings derived from it can outlive that; they live only as long as the
/// import preview, which is discarded on lock.
@MainActor
struct OnePasswordImportUseCaseImpl: ImportOnePasswordFileUseCase {
    let vault: any VaultRepository
    var limits = SafeZipArchive.Limits()
    private let logger = Logger(subsystem: "com.vaultpass", category: "OnePasswordImport")

    init(vault: any VaultRepository, limits: SafeZipArchive.Limits = SafeZipArchive.Limits()) {
        self.vault = vault
        self.limits = limits
    }

    func execute(fileURL: URL) async throws -> CredentialImportPreview {
        try Task.checkCancellation()
        guard !(await vault.isReadOnly()) else { throw VaultAccessError.readOnly }
        let generation = await vault.sessionGeneration
        let limits = limits
        let batch: CredentialImportBatch
        do {
            // Off the main actor: reading and inflating a large export takes a moment.
            batch = try await Task.detached(priority: .userInitiated) {
                try Self.read(fileURL, limits: limits)
            }.value
        } catch let error as OnePasswordImportError {
            logger.error("1Password import refused: \(String(describing: error), privacy: .public)")
            throw error
        } catch let error as CredentialExchangeError {
            throw error
        }
        try Task.checkCancellation()
        guard generation == (await vault.sessionGeneration) else { throw VaultError.vaultLocked }
        guard !(await vault.isReadOnly()) else { throw VaultAccessError.readOnly }
        logger.info("1Password import prepared for review")
        return try await CredentialImportReview.preview(batch, vault: vault, generation: generation)
    }

    func moveToTrash(fileURL: URL) async throws {
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
        do {
            try FileManager.default.trashItem(at: fileURL, resultingItemURL: nil)
            logger.info("1Password export file moved to the Trash")
        } catch {
            logger.error("Moving the 1Password export file to the Trash failed")
            throw OnePasswordImportError.unreadableFile
        }
    }

    /// Reads, unzips and maps one file. Separate and synchronous so tests can drive it with
    /// synthetic archives in a temporary directory.
    nonisolated static func read(_ url: URL, limits: SafeZipArchive.Limits) throws -> CredentialImportBatch {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= limits.maximumArchiveBytes else { throw OnePasswordImportError.tooLarge }
        guard let bytes = try? Data(contentsOf: url) else { throw OnePasswordImportError.unreadableFile }
        let archive: SafeZipArchive
        do { archive = try SafeZipArchive(data: bytes, limits: limits) }
        catch SafeZipArchive.Failure.notAnArchive { throw OnePasswordImportError.notOnePasswordExport }
        catch SafeZipArchive.Failure.tooLarge { throw OnePasswordImportError.tooLarge }
        catch { throw OnePasswordImportError.unsafeArchive }
        guard archive.entry(named: "export.data") != nil else { throw OnePasswordImportError.notOnePasswordExport }
        var json: Data
        do { json = try archive.contents(of: "export.data") }
        catch SafeZipArchive.Failure.tooLarge { throw OnePasswordImportError.tooLarge }
        catch { throw OnePasswordImportError.unsafeArchive }
        defer { json.wipe() }
        let files = archive.entries.filter(\.isAttachment).map { entry in
            OnePasswordExportMapper.ArchiveFile(
                name: String(entry.name.dropFirst("files/".count)), size: entry.uncompressedSize,
                isTooLarge: entry.uncompressedSize > limits.maximumAttachmentBytes,
                load: { try archive.contents(of: entry) })
        }
        do {
            var batch = try OnePasswordExportMapper.batch(exportData: json, files: files)
            CredentialImportReview.removeRepeatedPasskeys(&batch)
            return batch
        } catch OnePasswordExportMapper.Failure.tooManyItems(let limit) {
            throw CredentialExchangeError.limitExceeded(limit)
        } catch {
            throw OnePasswordImportError.malformedData
        }
    }
}
