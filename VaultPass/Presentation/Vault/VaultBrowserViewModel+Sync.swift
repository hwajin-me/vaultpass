#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import Combine
import Foundation
import os.log
import SwiftUI

extension VaultBrowserViewModel {
    /// Dismisses the sync error banner (FR-049).
    func dismissSyncError() {
        syncErrorMessage = nil
    }

    // MARK: - Refresh

    /// Refreshes the Domain write boundary after sync or offline unlock.
    func refreshAccessMode() async {
        if let demoStore { isReadOnly = !demoStore.writable; return }
        let generation = syncGeneration
        let offline = await vault.isReadOnly()
        guard generation == syncGeneration else { return }
        if !offline, accessMode != .refreshing, let id = itemSelection?.id {
            // Resolve the selected object from the newly refreshed store before writes resume.
            let reload = await reloadSelection(id: id)
            guard generation == syncGeneration else { return }
            // Selecting another item meanwhile only makes this reload moot. Returning here left the
            // vault read-only until a later sync.
            if itemSelection?.id == id { apply(reload, to: id) }
        }
        guard generation == syncGeneration else { return }
        isReadOnly = accessMode != .online || offline

    }

    var accessStatusLabel: String {
        switch accessMode {
        case .online: syncStatusLabel
        case .refreshing: "Refreshing — read-only vault"
        case .offlineReadOnly: "Offline — read-only vault"
        }
    }

    func markOfflineReadOnly() {
        accessMode = .offlineReadOnly
        isReadOnly = true
    }

    func recordSyncResult(_ result: SyncResult) {
        accessMode = result.accessMode
        isReadOnly = accessMode != .online || itemSelection != nil
        if accessMode == .online, itemSelection != nil {
            Task { await refreshAccessMode() }
        }
        pendingPasskeyIssues = result.pendingPasskeyIssues
        pendingPasskeyRetry = result.pendingPasskeyRetry
        failedDecryptionCount = result.failedDecryptionCount
        decryptionFailures = result.decryptionFailures
        unsupportedCipherCount = result.unsupportedCipherCount
        handleSyncCompleted(syncedAt: result.syncedAt)
        if accessMode == .refreshing { syncStatusLabel = "Refreshing — read-only vault" }
    }

    func retryPasswordSave(_ id: UUID) async {
        guard let retryPasswordSaveAction, canSync else { return }
        do {
            try await retryPasswordSaveAction(id)
            pendingPasskeyIssues.removeAll { $0.id == id }
            _ = await syncNow()
        } catch { handleSyncError(error.localizedDescription) }
    }

    func discardSyncIssue(_ id: UUID) async {
        guard let discardSyncIssueAction else { return }
        do {
            try await discardSyncIssueAction(id)
            pendingPasskeyIssues.removeAll { $0.id == id }
        } catch { handleSyncError(error.localizedDescription) }
    }

    /// Re-scopes the sync timestamp repository to a newly resolved account email.
    ///
    /// Called by `RootViewModel` immediately after a login or unlock transition to `.vault`,
    /// before `handleSyncCompleted` — ensures the timestamp is written to and read from
    /// the correct per-account UserDefaults key even on first launch (when the email was
    /// not yet known at `AppContainer.init()` time).
    func updateSyncTimestamp(
        repository: any SyncTimestampRepository,
        useCase:    any GetLastSyncDateUseCase
    ) {
        self.syncTimestamp   = repository
        self.getLastSyncDate = useCase
        // Reload the persisted timestamp from the now-correct account-scoped key.
        lastSyncedAt    = useCase.execute()
        syncStatusLabel = lastSyncedAt.syncStatusLabel()
    }

    /// Called after a successful sync to update counts, items, and timestamp.
    ///
    /// Also persists the timestamp via `SyncTimestampRepository` so it survives app restarts.
    /// Error paths MUST NOT call this method — the stored timestamp reflects the last *successful* sync.
    func handleSyncCompleted(syncedAt: Date) {
        lastSyncedAt = syncedAt
        syncStatusLabel = syncedAt.syncStatusLabel()
        if accessMode == .online { syncTimestamp.recordSuccessfulSync() }
        refreshItems()
        refreshCounts()
        refreshFolders()
        refreshOrganizations()
        // Re-read the selected item from the vault store so its attachment list
        // reflects the latest sync data. Without this, itemSelection can be a
        // stale copy (e.g. from before a cipher-key fix that silently dropped
        // attachments), and the detail pane would show "No attachments" even
        // after a sync that correctly mapped them.
        refreshItemSelection()
        syncErrorMessage = nil
    }

    /// Called when a sync fails mid-session (FR-049).
    func handleSyncError(_ message: String) {
        syncErrorMessage = message
    }
}
