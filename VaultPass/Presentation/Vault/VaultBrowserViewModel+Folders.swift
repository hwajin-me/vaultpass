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
    // MARK: - Folder CRUD

    func createFolder(name: String) {
        guard allowMutation() else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            do {
                _ = try await createFolderUseCase.execute(name: trimmed)
                refreshFolders()
                refreshCounts()
            } catch {
                logger.error("Create folder failed: \(error.localizedDescription, privacy: .public)")
                actionError = error.localizedDescription
            }
        }
    }

    func renameFolder(id: String, name: String) {
        guard allowMutation() else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            do {
                _ = try await renameFolderUseCase.execute(id: id, name: trimmed)
                refreshFolders()
            } catch {
                logger.error("Rename folder failed: \(error.localizedDescription, privacy: .public)")
                actionError = error.localizedDescription
            }
        }
    }

    func deleteFolder(id: String) {
        guard allowMutation() else { return }
        Task {
            do {
                let wasSelected = if case .folder(let fid) = sidebarSelection { fid == id } else { false }
                try await deleteFolderUseCase.execute(id: id)
                if wasSelected { sidebarSelection = .allItems }
                refreshFolders()
                refreshItems()
                refreshCounts()
            } catch {
                logger.error("Delete folder failed: \(error.localizedDescription, privacy: .public)")
                actionError = error.localizedDescription
            }
        }
    }

    /// `folderId` nil moves the items out of any folder.
    /// Which dropped IDs may move to a folder: items this vault knows, not in Trash, that the
    /// user can edit. A drop carries plain strings (any app can drag text onto a folder), and a
    /// multi-row drag joins its IDs with newlines.
    func folderDropIDs(_ payloads: [String]) -> (accepted: [String], rejected: Int) {
        var seen: Set<String> = []
        var accepted: [String] = []
        var rejected = 0
        for id in payloads.flatMap({ $0.split(whereSeparator: \.isNewline).map(String.init) })
            where seen.insert(id).inserted {
            if let item = item(withID: id), !item.isDeleted, permissions(for: item).edit {
                accepted.append(id)
            } else {
                rejected += 1
            }
        }
        return (accepted, rejected)
    }

    /// Handles a drop on a folder. Returns false (the drop is refused, nothing moves) when no
    /// payload is a movable item; moves the valid ones and says how many were left out otherwise.
    func dropItems(_ payloads: [String], onFolder folderId: String) -> Bool {
        guard !isReadOnly else { return false }
        let (accepted, rejected) = folderDropIDs(payloads)
        guard !accepted.isEmpty else {
            logger.info("Folder drop refused: no movable items")
            return false
        }
        if rejected > 0 {
            actionError = rejected == 1
                ? "1 item was not moved: it is in Trash, read-only or no longer in the vault."
                : "\(rejected) items were not moved: they are in Trash, read-only or no longer in the vault."
        }
        moveItemsToFolder(itemIds: accepted, folderId: folderId)
        return true
    }

    func moveItemsToFolder(itemIds: [String], folderId: String?) {
        guard allowMutation() else { return }
        guard let work = beginItemWork("Moving to folder…", ids: itemIds, atomic: true) else { return }
        Task {
            defer { endItemWork(work, success: work.completed == work.total) }
            guard work.running else { return }
            do {
                if itemIds.count == 1, let id = itemIds.first {
                    try await moveItemUseCase.execute(itemId: id, folderId: folderId)
                } else {
                    try await moveItemUseCase.execute(itemIds: itemIds, folderId: folderId)
                }
                guard owns(work) else { return }
                work.advance(by: work.total)
                refreshItems()
                refreshItemSelection()
                refreshCounts()
            } catch {
                guard owns(work) else { return }
                logger.error("Move to folder failed: \(error.localizedDescription, privacy: .public)")
                actionError = error.localizedDescription
            }
        }
    }

    // MARK: - Refresh

    func refreshFolders() {
        let generation = lockGeneration
        Task { [weak self] in
            guard let self else { return }
            do {
                let loaded = try await vault.folders()
                guard generation == lockGeneration else { return }
                folders = loaded
            } catch {
                logger.error("Failed to load folders: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
