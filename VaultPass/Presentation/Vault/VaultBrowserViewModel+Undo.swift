import Foundation
import os.log

extension VaultBrowserViewModel {
    // MARK: - Undo after removal

    /// Offers "Undo" for items just moved to Trash; undo uses the restore use case.
    func offerTrashUndo(_ ids: [String]) {
        routeUndoRequests()
        let generation = lockGeneration
        removalUndo.offer(.trashed, itemIDs: ids, restore: { [weak self] id in
            // Second line of defence behind the model's own session check.
            guard let self, generation == self.lockGeneration else { throw CancellationError() }
            try await self.restoreUseCase.execute(id: id)
        }, finished: { [weak self] outcome in
            self?.finishUndo(outcome)
        })
    }

    /// For Archive: `unarchive` takes one item back out of the archive.
    func offerArchiveUndo(_ ids: [String], unarchive: @escaping @MainActor (String) async throws -> Void) {
        routeUndoRequests()
        removalUndo.offer(.archived, itemIDs: ids, restore: unarchive, finished: { [weak self] outcome in
            self?.finishUndo(outcome)
        })
    }

    /// ⌘Z (the window's UndoManager) takes the same path as the Undo button.
    private func routeUndoRequests() {
        guard removalUndo.requestUndo == nil else { return }
        removalUndo.requestUndo = { [weak self] in
            Task { await self?.undoLastRemoval() }
        }
    }

    /// The toast's Undo button and ⌘Z. Read-only sessions keep the offer and say why.
    func undoLastRemoval() async {
        guard allowMutation() else { return }
        guard let ids = removalUndo.pending?.itemIDs, let work = beginItemWork("Undoing…", ids: ids) else { return }
        let outcome = await removalUndo.undo(work: work)
        endItemWork(work, success: outcome?.failed.isEmpty == true && outcome?.interrupted == false)
    }

    /// Refreshes, reports items that did not come back, and selects what did. Only called
    /// while the undo's session lasts; the reselection checks again after its await.
    func finishUndo(_ outcome: RemovalUndoModel.Outcome) {
        let generation = lockGeneration
        logger.info("Undo restored \(outcome.restored.count, privacy: .public), \(outcome.failed.count, privacy: .public) failed")
        if !outcome.failed.isEmpty {
            actionError = Self.trashBatchFailureMessage(failed: outcome.failed.count,
                                                        total: outcome.restored.count + outcome.failed.count,
                                                        verb: "restored", reason: outcome.firstError)
        }
        refreshItems()
        refreshCounts()
        guard let first = outcome.restored.first else { return }
        selectedItemIDs = Set(outcome.restored)
        Task { [weak self] in
            guard let self else { return }
            do {
                let item = try await self.vault.itemDetail(id: first)
                // Locked meanwhile: nothing from the ended session is selected.
                guard generation == self.lockGeneration else { return }
                // A sync may have removed it again meanwhile; select only what is back.
                if !item.isDeleted { self.itemSelection = item }
            } catch {
                // The restore itself succeeded; only the reselection is lost.
                self.logger.error("Undo could not reselect the item: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
