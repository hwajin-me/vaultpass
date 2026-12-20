import Foundation

/// Permanently deletes a vault item that is already in Trash.
///
/// **This operation is irreversible.** The item is removed from the server and
/// cannot be recovered. The caller is responsible for presenting a confirmation
/// dialog before invoking `execute(id:)`.
///
/// Unlike `DeleteVaultItemUseCase` (which soft-deletes active items), this use
/// case targets trashed items only. Calling it on an active item is unsupported
/// and may return an error from the server.
///
/// Implemented by `PermanentDeleteVaultItemUseCaseImpl` in the Data layer.
protocol PermanentDeleteVaultItemUseCase: AnyObject {
    /// Permanently deletes an item the last sync could not decrypt (see `VaultRepository`).
    func deleteUnreadable(id: String) async throws

    /// Permanently deletes the trashed item identified by `id`.
    ///
    /// - Parameter id: The cipher UUID of the trashed item to permanently remove.
    /// - Throws: `Error` on network or HTTP failure.
    func execute(id: String) async throws
}

extension PermanentDeleteVaultItemUseCase {
    /// Test doubles have no unreadable items.
    func deleteUnreadable(id: String) async throws { throw VaultError.readOnlyItem }
}
