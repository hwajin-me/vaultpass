import Foundation

// MARK: - SyncUseCaseImpl

/// Thin wrapper around `SyncRepository.sync` — exposes the sync operation to the
/// Presentation layer via the Domain `SyncUseCase` protocol.
final class SyncUseCaseImpl: SyncUseCase {

    private let sync: any SyncRepository

    init(sync: any SyncRepository) {
        self.sync = sync
    }

    func retryPasswordSave(_ id: UUID) async throws { try await sync.retryPasswordSave(id) }

    func discardPendingPasskeyChange(_ id: UUID) async throws {
        try await sync.discardPendingPasskeyChange(id)
    }

    func restoreSnapshot() async throws -> SyncResult? { try await sync.restoreSnapshot() }

    func execute(progress: @Sendable @escaping (String) -> Void) async throws -> SyncResult {
        try await sync.sync(progress: progress)
    }
}
