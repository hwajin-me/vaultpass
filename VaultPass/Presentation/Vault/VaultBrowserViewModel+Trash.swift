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
    // MARK: - Delete / Restore / Empty Trash

    /// Restores several trashed items. Keeps going past a failure, then reports how many did
    /// not come back and why; refreshes once at the end.
    func restore(ids: [String]) async {
        await performTrashBatch(ids, permanent: false)
    }

    /// Permanently deletes several trashed items (irreversible; the caller confirms first).
    func permanentlyDelete(ids: [String]) async {
        await performTrashBatch(ids, permanent: true)
    }

    /// Permanently deletes everything in Trash, also items a search currently hides.
    func emptyTrash() async {
        guard allowMutation() else { return }
        do {
            let generation = lockGeneration
            let trashed = try await vault.items(for: .trash)
            guard generation == lockGeneration else { return }
            await permanentlyDelete(ids: trashed.map(\.id))
        } catch {
            logger.error("Empty Trash failed to list items: \(error.localizedDescription, privacy: .public)")
            actionError = "Trash could not be emptied. \(error.localizedDescription)"
        }
    }

    /// Number of items in Trash, for "Empty Trash…" and its confirmation.
    var trashCount: Int { itemCounts[.trash] ?? 0 }

    /// Items whose collection forbids the action are skipped and counted as failures.
    private func performTrashBatch(_ ids: [String], permanent: Bool) async {
        let verb = permanent ? "deleted" : "restored"
        let allowed: KeyPath<ItemPermissions, Bool> = permanent ? \.delete : \.restore
        guard allowMutation(), !ids.isEmpty else { return }
        var done: Set<String> = []
        var kept = 0
        var failures = 0
        var firstError: String?
        guard let work = beginItemWork(permanent ? "Deleting permanently…" : "Restoring…", ids: ids) else { return }
        defer { endItemWork(work, success: failures == 0 && kept == 0) }
        // Permanent deletion checks Trash again under all item leases in the repository.
        if permanent, ids.count > 1, await work.ready() {
            let eligible = ids.filter { id in item(withID: id).map { basePermissions(for: $0).delete } ?? true }
            do {
                if eligible.count > 1, try await vault.tryBulkDelete(ids: eligible, permanent: true) {
                    done.formUnion(eligible)
                    work.advance(by: eligible.count)
                }
            } catch {
                await reconcileBulkDeletionFailure(error, work: work)
                return
            }
        }
        for id in ids where !done.contains(id) {
            guard await work.ready() else { break }
            defer { work.advance() }
            if let item = item(withID: id), !basePermissions(for: item)[keyPath: allowed] {
                failures += 1
                firstError = firstError ?? ItemPermissions.readOnlyReason
                continue
            }
            // The IDs were taken when the user confirmed; earlier requests take time, and a sync
            // or another window may have restored or removed an item since. Look again right
            // before its request (the repository refuses too, under the item's lease).
            switch permanent ? await trashState(of: id) : .trashed {
            case .trashed: break
            case .restored: kept += 1; continue
            case .gone: done.insert(id); continue
            }
            do {
                guard await work.ready() else { break }
                if permanent { try await permanentDeleteUseCase.execute(id: id) }
                else { try await restoreUseCase.execute(id: id) }
                done.insert(id)
            } catch VaultError.notInTrash {
                kept += 1
            } catch {
                failures += 1
                firstError = firstError ?? error.localizedDescription
                logger.error("Trash batch action failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard owns(work) else { return }
        logger.info("Trash batch: \(done.count, privacy: .public) \(verb, privacy: .public), \(failures, privacy: .public) failed")
        var messages: [String] = []
        if failures > 0 {
            messages.append(Self.trashBatchFailureMessage(failed: failures, total: ids.count, verb: verb, reason: firstError))
        }
        if kept > 0 { messages.append(Self.restoredMeanwhileMessage(kept)) }
        if !messages.isEmpty { actionError = messages.joined(separator: " ") }
        selectedItemIDs.subtract(done)
        if let id = itemSelection?.id, done.contains(id) { itemSelection = nil }
        refreshItems()
        refreshCounts()
    }

    /// Some servers stop at the first failed ID after applying earlier deletions.
    /// Finish the job before syncing, since an active item job prevents sync.
    func reconcileBulkDeletionFailure(_ error: Error, work: ItemWork) async {
        guard owns(work) else { return }
        logger.error("Bulk deletion failed: \(error.localizedDescription, privacy: .private)")
        let generation = lockGeneration
        endItemWork(work, success: false)
        let refreshed = await syncNow()
        guard generation == lockGeneration else { return }
        let guidance = refreshed ? "Check the refreshed vault before retrying." : "Sync your vault before retrying."
        actionError = "Some items may have changed. \(guidance) \(error.localizedDescription)"
    }

    /// Where an item stands just before a permanent deletion.
    enum TrashState { case trashed, restored, gone }

    private func trashState(of id: String) async -> TrashState {
        do {
            return try await vault.itemDetail(id: id).isDeleted ? .trashed : .restored
        } catch VaultError.itemNotFound {
            // Deleted elsewhere already: the goal is reached.
            return .gone
        } catch {
            // Unknown: let the repository decide; it checks again under the item's lease.
            logger.error("Could not re-check a trashed item: \(String(describing: type(of: error)), privacy: .public)")
            return .trashed
        }
    }

    nonisolated static func restoredMeanwhileMessage(_ count: Int) -> String {
        count == 1 ? "1 item was restored and kept." : "\(count) items were restored and kept."
    }

    nonisolated static func trashBatchFailureMessage(failed: Int, total: Int, verb: String, reason: String?) -> String {
        let count = total == 1 ? "The item could not be \(verb)" : "\(failed) of \(total) items could not be \(verb)"
        guard let reason, !reason.isEmpty else { return count + "." }
        return "\(count): \(reason.hasSuffix(".") ? String(reason.dropLast()) : reason)."
    }

    /// Soft-deletes `id`, moving it to Trash.
    ///
    /// On success refreshes the active list and sidebar counts. If the deleted item was
    /// selected in the detail pane, it is deselected so the empty-state appears.
    /// Errors are surfaced via `actionError` for the Presentation layer to show as an alert.
    func performSoftDelete(id: String) async {
        guard allowMutation() else { return }
        guard let work = beginItemWork("Moving to Trash…", ids: [id]) else { return }
        defer { endItemWork(work, success: work.completed == 1) }
        do {
            try await deleteUseCase.execute(id: id)
            guard owns(work) else { return }
            work.advance()
            vaultContentRevision &+= 1
            logger.info("Item soft-deleted: \(id, privacy: .public)")
            offerTrashUndo([id])
            if itemSelection?.id == id {
                let index = listSource.items.firstIndex { $0.id == id } ?? 0
                let remaining = listSource.items.filter { $0.id != id }
                selectAfterDeletion(remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)])
                listSource.items = remaining
                rebuildListSections()
                refreshItems()
            } else {
                refreshItems()
            }
            refreshCounts()
        } catch {
            logger.error("Soft-delete failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            actionError = error.localizedDescription
        }
    }

    /// Restores the trashed item with `id` to the active vault.
    ///
    /// On success refreshes the list and sidebar counts. If the restored item was selected
    /// in the detail pane, deselects it (it has moved to the active vault).
    func performRestore(id: String) async {
        guard allowMutation() else { return }
        guard let work = beginItemWork("Restoring…", ids: [id]) else { return }
        defer { endItemWork(work, success: work.completed == 1) }
        do {
            try await restoreUseCase.execute(id: id)
            guard owns(work) else { return }
            work.advance()
            vaultContentRevision &+= 1
            logger.info("Item restored: \(id, privacy: .public)")
            if itemSelection?.id == id { itemSelection = nil }
            refreshItems()
            refreshCounts()
        } catch {
            logger.error("Restore failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            actionError = error.localizedDescription
        }
    }

    /// Deletes an item the last sync could not decrypt, then syncs so the problem list updates.
    /// Only IDs from that list are accepted. Returns why it failed, shown where it was asked.
    func deleteUnreadable(id: String) async -> String? {
        guard decryptionFailures.contains(where: { $0.cipherID == id }) else { return "This item is no longer in the list." }
        guard !isReadOnly else { return VaultAccessError.readOnly.localizedDescription }
        guard let work = beginItemWork("Deleting permanently…", ids: [id]) else { return actionError }
        defer { endItemWork(work, success: work.completed == 1) }
        do {
            try await permanentDeleteUseCase.deleteUnreadable(id: id)
            guard owns(work) else { return actionError }
            work.advance()
            logger.info("Unreadable item deleted: \(id, privacy: .public)")
            endItemWork(work, success: true)
            await syncNow()
            return nil
        } catch {
            logger.error("Deleting unreadable item \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return error.localizedDescription
        }
    }

    /// Permanently deletes the trashed item with `id`.
    ///
    /// The item must already be in Trash (`isDeleted == true`). Calls `DELETE /ciphers/{id}`
    /// via `PermanentDeleteVaultItemUseCase`, which permanently removes the cipher from the server.
    /// The caller is responsible for showing a confirmation alert before invoking this method.
    func performPermanentDelete(id: String) async {
        guard allowMutation() else { return }
        guard let work = beginItemWork("Deleting permanently…", ids: [id]) else { return }
        defer { endItemWork(work, success: work.completed == 1) }
        do {
            try await permanentDeleteUseCase.execute(id: id)
            guard owns(work) else { return }
            work.advance()
            vaultContentRevision &+= 1
            logger.info("Item permanently deleted: \(id, privacy: .public)")
            if itemSelection?.id == id { itemSelection = nil }
            refreshItems()
            refreshCounts()
        } catch {
            logger.error("Permanent delete failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            actionError = error.localizedDescription
        }
    }
}
