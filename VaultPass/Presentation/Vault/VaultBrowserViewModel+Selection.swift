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
    /// Re-reads the currently selected item from the vault store and updates `itemSelection`.
    ///
    /// Called after a successful attachment upload so the detail pane reflects the new
    /// attachment list without requiring a full vault sync. Safe to call on cancel — if
    /// the item hasn't changed the assignment is a no-op.
    func refreshItemSelection() {
        guard let currentId = itemSelection?.id else { return }
        Task { [weak self] in
            guard let self else { return }
            let reload = await reloadSelection(id: currentId)
            guard itemSelection?.id == currentId else { return }
            apply(reload, to: currentId)
        }
    }

    /// What re-reading the selected item found.
    enum SelectionReload {
        case updated(VaultItem)
        /// Deleted or moved away (sync, another device): the old copy must go.
        case gone
        /// Reading failed for another reason (decryption, a lock in progress, cancellation).
        case failed
    }

    /// Only a missing item deselects. Any other failure keeps the selection: deselecting would
    /// look like the item had been deleted, and the detail pane re-reads it on the next change.
    func reloadSelection(id: String) async -> SelectionReload {
        do {
            return .updated(try await vault.itemDetail(id: id))
        } catch VaultError.itemNotFound {
            logger.info("Selected item is no longer in the vault")
            return .gone
        } catch is CancellationError {
            // Replaced by a newer refresh or a lock, which handles the selection itself.
            return .failed
        } catch {
            // The error type only: messages can carry item details.
            logger.error("Could not reload the selected item, keeping it: \(String(describing: type(of: error)), privacy: .public)")
            return .failed
        }
    }

    func apply(_ reload: SelectionReload, to id: String) {
        switch reload {
        // Only a real change: re-assigning the same item makes a macOS List scroll its selected
        // row back into view, which pulled the list (Codes) away from where the user scrolled.
        case .updated(let item): if itemSelection != item { itemSelection = item }
        case .gone: itemSelection = nil
        case .failed: break
        }
    }

    /// Called by `ItemDetailView` when the edit sheet opens or closes.
    func handleEditSheetState(_ open: Bool) {
        editSheetOpen = open
    }

    /// Called after a successful item edit save to refresh the list pane and detail pane.
    ///
    /// Updates `itemSelection` so the detail pane reflects the saved values, then
    /// refreshes the item list and sidebar counts so any name change appears immediately.
    func handleItemSaved(_ updatedItem: VaultItem) {
        itemSelection = updatedItem
        refreshItems()
        refreshCounts()
    }

    // MARK: - Bulk actions (multi-selection)

    /// Sets or clears Favorite on every item. The repository has no batch update, so items are
    /// saved one by one; the first failure stops the run and is reported.
    func setFavorite(_ favorite: Bool, ids: [String]) async {
        guard allowMutation() else { return }
        guard let work = beginItemWork("Updating favorites…", ids: ids) else { return }
        var failed = false
        defer { endItemWork(work, success: !failed) }
        for id in ids {
            guard await work.ready() else { break }
            defer { work.advance() }
            guard let current = item(withID: id), !current.isCertificate, current.isFavorite != favorite else { continue }
            var draft = DraftVaultItem(current)
            draft.isFavorite = favorite
            do { _ = try await vault.update(draft) } catch {
                failed = true
                guard owns(work) else { return }
                logger.error("Bulk favorite failed: \(error.localizedDescription, privacy: .public)")
                actionError = error.localizedDescription
                break
            }
        }
        guard owns(work) else { return }
        refreshItems()
        refreshItemSelection()
        refreshCounts()
    }

    /// Move eligible items together, retaining per-item handling on older servers.
    func moveToTrash(ids: [String]) async {
        guard allowMutation() else { return }
        guard let work = beginItemWork("Moving to Trash…", ids: ids) else { return }
        var removed: Set<String> = []
        defer { endItemWork(work, success: removed.count == ids.count) }
        // Items in read-only collections are skipped up front and reported, not attempted.
        let blocked = ids.filter { id in item(withID: id).map { !basePermissions(for: $0).delete } ?? false }
        let skipped = Set(blocked)
        let eligible = ids.filter { !skipped.contains($0) }
        work.advance(by: blocked.count)
        if eligible.count > 1, await work.ready() {
            do {
                if try await vault.tryBulkDelete(ids: eligible, permanent: false) {
                    removed.formUnion(eligible)
                    work.advance(by: eligible.count)
                }
            } catch {
                await reconcileBulkDeletionFailure(error, work: work)
                return
            }
        }
        for id in eligible where !removed.contains(id) {
            guard await work.ready() else { break }
            defer { work.advance() }
            do {
                try await deleteUseCase.execute(id: id)
                removed.insert(id)
            } catch {
                guard owns(work) else { return }
                logger.error("Bulk move to Trash failed: \(error.localizedDescription, privacy: .public)")
                actionError = error.localizedDescription
                break
            }
        }
        guard owns(work) else { return }
        if !blocked.isEmpty, actionError == nil {
            actionError = blocked.count == 1
                ? "1 item was not moved to Trash: \(ItemPermissions.readOnlyReason.lowercased())."
                : "\(blocked.count) items were not moved to Trash: \(ItemPermissions.readOnlyReason.lowercased())."
        }
        // Undo covers exactly what moved, in the order given, even after a partial failure.
        offerTrashUndo(ids.filter { removed.contains($0) })
        selectedItemIDs.subtract(removed)
        if let id = itemSelection?.id, removed.contains(id) { itemSelection = nil }
        refreshItems()
        refreshCounts()
    }
}
