import Foundation

/// Fetches the encrypted vault from the server and populates the in-memory store.
/// Called once per unlock event (after login and after every relaunch + unlock).
/// No background sync, periodic polling, or user-triggered re-sync in v1.
/// Implemented by `SyncRepositoryImpl` in the Data layer.
protocol SyncRepository: Actor {

    /// Syncs the vault from the server.
    ///
    /// Sequence:
    /// 1. GET `/sync?excludeDomains=true` → encrypted JSON.
    /// 2. Decrypt each cipher via `VaultPassCryptoServiceImpl`.
    /// 3. Populate `VaultRepositoryImpl` in-memory store.
    ///
    /// - Parameter progress: Callback fired with human-readable status messages
    ///   (minimum: "Syncing vault…" then "Decrypting…"). Called on the calling actor.
    /// - Returns: `SyncResult` with counts of synced and failed ciphers.
    /// - Throws: `SyncError` on catastrophic failure. Individual cipher failures
    ///   are skipped and counted in `SyncResult.failedDecryptionCount`.
    func retryPasswordSave(_ id: UUID) async throws
    func discardPendingPasskeyChange(_ id: UUID) async throws
    func restoreSnapshot() async throws -> SyncResult?
    func sync(progress: @Sendable @escaping (String) -> Void) async throws -> SyncResult
}

// MARK: - Supporting types

nonisolated struct SyncResult {
    var decryptionFailures: [CipherDecryptionFailure] = []
    var unsupportedCipherCount: Int { decryptionFailures.filter { $0.reason.hasPrefix("unsupportedCipherType(") }.count }
    var accessMode: VaultAccessMode = .online
    var pendingPasskeyIssues: [PendingPasskeyIssue] = []
    var pendingPasskeyRetry: Bool = false
    let syncedAt: Date
    let totalCiphers: Int
    let failedDecryptionCount: Int
}

nonisolated enum SyncError: Error, LocalizedError, Equatable {
    case networkUnavailable
    case serverUnreachable(URL)
    /// Access token is invalid or expired; user must sign in again.
    case unauthorized
    case sessionChanged
    /// Symmetric key decryption failed catastrophically (not per-cipher).
    case organizationKeySetupFailed
    case decryptionFailed
    /// A second `sync()` call arrived while one is already in flight.
    case syncInProgress
    /// The vault changed on this device while the sync ran (an edit, a delete): installing the
    /// older download would undo it, so the sync starts over instead.
    case localChangesDuringSync

    var errorDescription: String? {
        switch self {
        case .networkUnavailable:
            return "No internet connection. Check your network connection."
        case .serverUnreachable(let url):
            return "Cannot reach \(url.host ?? url.absoluteString). Verify the URL and check your connection."
        case .sessionChanged:
            return "The vault session changed."
        case .unauthorized:
            return "Your session has expired. Try signing out and signing in again."
        case .organizationKeySetupFailed:
            return "Failed to decrypt organization keys. Unlock and sync your vault again."
        case .decryptionFailed:
            return "Failed to decrypt your vault. Please sign in again."
        case .syncInProgress:
            return "Sync is already in progress."
        case .localChangesDuringSync:
            return "The vault changed during sync. Sync again to get the latest items."
        }
    }
}

/// Offline snapshots may be viewed but must never accept mutations.
nonisolated enum VaultAccessMode: Sendable { case online, refreshing, offlineReadOnly }
nonisolated enum VaultAccessError: Error, LocalizedError {
    case readOnly
    var errorDescription: String? { "This vault is offline and read-only. Connect and sync to make changes." }
}

actor VaultAccessState {
    private(set) var mode: VaultAccessMode = .online
    func setMode(_ mode: VaultAccessMode) { self.mode = mode }
    /// Enforces the offline boundary before encryption, local mutation, or network writes.
    func requireWritable() throws {
        if mode != .online { throw VaultAccessError.readOnly }
    }
}

nonisolated struct PendingPasskeyIssue: Codable, Sendable, Equatable, Identifiable {
    static let unconfirmedPassword = "Could not confirm a saved login. Check the server before saving it again."
    let id: UUID
    /// Fixed reason codes only; never server bodies or credential identifiers.
    let reason: String

    var displayMessage: String {
        switch reason {
        case "rejected": "The server rejected this credential change. Check the server settings before trying again."
        case "invalidPayload": "This credential change could not be read. Check the login before discarding it."
        case "cipherDeleted": "The original login was deleted from the server."
        case "organizationKeyUnavailable": "Unlock the organization vault to access this login."
        default: reason
        }
    }
}

extension SyncRepository {
    func restoreSnapshot() async throws -> SyncResult? { nil }
    func retryPasswordSave(_ id: UUID) async throws { throw CocoaError(.featureUnsupported) }
    func discardPendingPasskeyChange(_ id: UUID) async throws {
        throw CocoaError(.featureUnsupported)
    }
}

/// Contains fixed diagnostic labels only; never plaintext field names or values.
nonisolated struct CipherDecryptionFailure: Sendable, Equatable {
    let cipherID: String
    let cipherType: Int
    let isOrganization: Bool
    let reason: String
    let failedFieldNames: [String]

    /// True when saving the item could overwrite data that did not decrypt.
    var blocksEditing: Bool { failedFieldNames.isEmpty || Self.blocksEditing(failedFieldNames) }

    /// Attachments, passkeys and password history are sent back exactly as the server stored
    /// them, so an unreadable one survives an edit and must not lock the rest of the item.
    static func blocksEditing(_ failedFieldNames: [String]) -> Bool {
        failedFieldNames.contains { !$0.hasPrefix("attachment.") && !$0.hasPrefix("passkey.") && $0 != "Password history" }
    }
}
