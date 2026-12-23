import Foundation
import os.log

extension VaultBrowserViewModel {
    func mergeReason(_ items: [VaultItem], keeping id: String? = nil) -> String? {
        if isReadOnly { return VaultAccessError.readOnly.localizedDescription }
        do {
            _ = try ItemMerge.validate(items, keeping: id ?? ItemMerge.defaultKeeper(items) ?? "") {
                let access = self.permissions(for: $0)
                return access.edit && access.delete && access.viewSecrets
            }
            return nil
        } catch { return error.localizedDescription }
    }

    /// Save first; only then trash sources. A failure leaves all remaining sources recoverable.
    func mergeItems(ids: [String], keeping id: String) async -> Bool {
        guard allowMutation() else { return false }
        guard let work = beginItemWork("Merging items…", ids: ids) else { return false }
        var succeeded = false
        defer { endItemWork(work, success: succeeded) }
        let generation = lockGeneration
        let repositoryGeneration = await vault.sessionGeneration
        do {
            var current: [VaultItem] = []
            for itemID in ids {
                current.append(try await vault.itemDetail(id: itemID))
                guard generation == lockGeneration, await work.ready(), allowMutation() else { return false }
            }
            let draft = try ItemMerge.merge(current, keeping: id) {
                let access = self.basePermissions(for: $0)
                return access.edit && access.delete && access.viewSecrets
            }
            guard await vault.sessionGeneration == repositoryGeneration,
                  generation == lockGeneration, await work.ready(), allowMutation() else { return false }
            _ = try await vault.update(draft)
            guard generation == lockGeneration else { return false }
            work.advance()
            var moved: [String] = []
            var failures = 0
            for source in current where source.id != id {
                guard generation == lockGeneration else { return false }
                guard await vault.sessionGeneration == repositoryGeneration, generation == lockGeneration,
                      await work.ready(), allowMutation() else { work.cancel(); break }
                defer { work.advance() }
                do {
                    try await deleteUseCase.execute(id: source.id)
                    guard generation == lockGeneration else { return false }
                    moved.append(source.id)
                } catch {
                    guard generation == lockGeneration else { return false }
                    logger.error("Merge source could not be moved to Trash: \(String(describing: type(of: error)), privacy: .public)")
                    failures += 1
                }
            }
            selectedItemIDs.subtract(moved)
            offerTrashUndo(moved)
            refreshItems()
            refreshCounts()
            refreshItemSelection()
            if failures > 0 {
                actionError = failures == 1
                    ? "Merged item saved. 1 other item could not be moved to Trash; it remains in your vault."
                    : "Merged item saved. \(failures) other items could not be moved to Trash; they remain in your vault."
            }
            succeeded = failures == 0
            return true
        } catch {
            guard generation == lockGeneration else { return false }
            actionError = "Merge failed; no remaining items were moved to Trash. \(error.localizedDescription)"
            return false
        }
    }
}
