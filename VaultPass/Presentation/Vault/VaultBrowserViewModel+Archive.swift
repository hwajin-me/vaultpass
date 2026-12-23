import Foundation
import os.log

extension VaultBrowserViewModel {
    // MARK: - Archive

    /// Archive controls are shown: the use case is wired and the server has not refused Archive.
    var isArchiveAvailable: Bool { archiveUseCase != nil && archiveSupportedByServer }

    /// Number of archived items, for the sidebar row.
    var archiveCount: Int { itemCounts[.archive] ?? 0 }

    /// Archives (`true`) or unarchives items, one request per item like Trash, so each reports
    /// its own failure. Archived items leave All Items, search, Watchtower, Quick Access and
    /// AutoFill; unarchived ones come back. Both leave the list they were in, so they are
    /// deselected.
    ///
    /// A server without Archive stops the batch, since every request would fail the same way,
    /// and hides Archive. Nothing is marked locally: the server is the only place it can live.
    func setArchived(_ archived: Bool, ids: [String]) async {
        guard allowMutation(), !ids.isEmpty else { return }
        guard let archiveUseCase, archiveSupportedByServer else {
            actionError = VaultError.archiveUnsupported.localizedDescription
            return
        }
        let verb = archived ? "archived" : "unarchived"
        var done: Set<String> = []
        var failures = 0
        var firstError: String?
        guard let work = beginItemWork(archived ? "Archiving…" : "Unarchiving…", ids: ids) else { return }
        defer { endItemWork(work, success: failures == 0) }
        for id in ids {
            guard await work.ready() else { break }
            defer { work.advance() }
            if let item = item(withID: id), !basePermissions(for: item).edit {
                failures += 1
                firstError = firstError ?? ItemPermissions.readOnlyReason
                continue
            }
            do {
                try await archiveUseCase.execute(id: id, archived: archived)
                done.insert(id)
            } catch VaultError.itemNoLongerExists {
                // Removed by another client; the repository dropped it, the list refreshes below.
                done.insert(id)
                failures += 1
                firstError = firstError ?? VaultError.itemNoLongerExists.localizedDescription
            } catch VaultError.archiveUnsupported {
                logger.error("Archive unsupported by this server; Archive hidden until the next unlock")
                guard owns(work) else { return }
                failures += 1
                archiveUnsupportedByServer()
                finishArchiveBatch(done: done)
                return
            } catch {
                failures += 1
                firstError = firstError ?? error.localizedDescription
                logger.error("Archive batch action failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard owns(work) else { return }
        logger.info("Archive batch: \(done.count, privacy: .public) \(verb, privacy: .public), \(failures, privacy: .public) failed")
        if failures > 0 {
            actionError = Self.trashBatchFailureMessage(failed: failures, total: ids.count, verb: verb, reason: firstError)
        }
        finishArchiveBatch(done: done)
    }

    /// Hides Archive and says why. Leaves the Archive list, which can only be empty on such a server.
    func archiveUnsupportedByServer() {
        archiveSupportedByServer = false
        actionError = VaultError.archiveUnsupported.localizedDescription
        if sidebarSelection == .archive { sidebarSelection = .allItems }
    }

    private func finishArchiveBatch(done: Set<String>) {
        selectedItemIDs.subtract(done)
        if let id = itemSelection?.id, done.contains(id) { itemSelection = nil }
        refreshItems()
        refreshCounts()
    }
}
