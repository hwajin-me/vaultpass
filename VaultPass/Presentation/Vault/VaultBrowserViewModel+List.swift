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
    // MARK: - Recently used


    func recordUse(_ id: String) {
        let updated = RecentItems.recording(id, in: recentItemIDs)
        if recentItemIDs != updated { recentItemIDs = updated }
        history?.record(id, in: .used)
    }

    func removeRecentlyUsed(_ id: String) {
        recentItemIDs.removeAll { $0 == id }
        history?.remove(id, from: .used)
    }

    func clearActivityHistory() {
        history?.clear([.search, .viewed, .used])
        searchHistory = []
        viewedIDs = []
        recentItemIDs = []
    }

    func forgetRecentItems() { recentItemIDs = [] }

    /// Recently used items that still exist and are not in Trash.
    var recentItems: [VaultItem] { RecentItems.resolve(recentItemIDs, in: metadataByID) }

    /// Builds the list again from the newest items, options and permissions. A large list is
    /// built off the main actor; the previous one stays on screen until the new one is complete,
    /// and only the newest build is published.
    func rebuildListSections() {
        guard let pane = listSource.pane else { return }   // nothing loaded, or locked
        listTask?.cancel()
        listTask = nil
        listGeneration += 1
        let generation = listGeneration
        paneCache.configure(collections: collections, organizations: organizations, revision: FieldIntegrations.revision)
        let cacheGeneration = paneCache.generation
        let contentRevision = listSourceRevision
        // The Codes pane has no sort or filter menu: always every code, A to Z.
        let input = ItemListInput(source: listSource, organizations: organizations, collections: collections,
                                  options: pane == .verificationCodes ? ItemListOptions() : listOptions)
        if !isGlobalSearch, searchQuery.isEmpty, contentRevision == vaultContentRevision,
           let cached = paneCache.reusable(for: input, revision: contentRevision) {
            publish(cached)
            return
        }
        // Taken here, not in the task: a lock before the task runs must shut this build out.
        let cache = rowCache.prepare(collections: collections, configurationRevision: FieldIntegrations.revision,
                                     itemCount: max(metadataByID.count, input.source.items.count))
        guard input.source.items.count >= Self.backgroundListThreshold else {
            let snapshot = ItemListSnapshot(input, cache: cache)
            publish(snapshot)
            if !isGlobalSearch && searchQuery.isEmpty && contentRevision == vaultContentRevision {
                paneCache.store(snapshot, options: input.options, generation: cacheGeneration, revision: contentRevision)
            }
            return
        }
        listTask = Task { [weak self] in
            if let self, self.canPublishListPreview(for: pane),
               let preview = await input.buildFirstBatch(cache: cache),
               generation == self.listGeneration,
               self.canPublishListPreview(for: pane) {
                self.list = preview
            }
            // Compared off the main actor: a large list's items are many to compare.
            guard let previous = self?.list, let snapshot = await ItemListSnapshot.build(input, cache: cache) else { return }
            let unchanged = await Self.sameContent(snapshot, previous)
            guard let self, generation == self.listGeneration else { return }
            listTask = nil
            publish(snapshot, unchangedFrom: unchanged ? previous.id : nil)
            if !isGlobalSearch && searchQuery.isEmpty && contentRevision == vaultContentRevision {
                paneCache.store(snapshot, options: input.options, generation: cacheGeneration, revision: contentRevision)
            }
        }
    }

    private func canPublishListPreview(for pane: SidebarSelection) -> Bool {
        #if os(macOS)
        // Keep an existing list intact until the final ordering is available.
        list.pane == nil
        #else
        list.pane != pane || list.items.isEmpty
        #endif
    }

    @concurrent nonisolated private static func sameContent(_ snapshot: ItemListSnapshot,
                                                             _ previous: ItemListSnapshot) async -> Bool {
        snapshot.hasSameContent(as: previous)
    }

    /// - Parameter unchangedFrom: the list a background build already found equal to `snapshot`.
    private func publish(_ snapshot: ItemListSnapshot, unchangedFrom previousID: UUID? = nil) {
        // A sync or revision bump that changed nothing on screen keeps the list as it is. Only
        // small lists are compared here on the main actor; large ones were compared while built.
        let unchanged = if let previousID { previousID == list.id }
            else { snapshot.id == list.id
                   || (snapshot.items.count < Self.backgroundListThreshold && snapshot.hasSameContent(as: list)) }
        if !unchanged { list = snapshot }
        if isListLoadingDelayed { isListLoadingDelayed = false }
        loadingIndicatorTask?.cancel()
        // A running search may be about to add the selected item (just created or restored); it
        // checks the selection itself when it ends.
        if finishedSearchGeneration == searchGeneration { pruneHiddenSelection() }
    }

    /// Like Mail and Notes: a selected item that leaves the list (search, filter, sync, delete)
    /// is deselected, single or multiple, so the detail pane, Item menu and bulk actions never
    /// act on an item the user cannot see. Screens with their own list (Codes, Trash, Security
    /// Check) check against their items, not the filtered regular list. An open editor keeps
    /// its item so a draft is never lost.
    func pruneHiddenSelection() {
        guard !list.isPartial, !selectedItemIDs.isEmpty, !editSheetOpen else { return }
        let ownList = list.pane == .verificationCodes || list.pane == .trash || list.pane == .securityCheck
        let visible = selectedItemIDs.filter { ownList ? list.indexByID[$0] != nil : list.rowsByID[$0] != nil }
        if visible != selectedItemIDs { selectedItemIDs = visible }
    }
}
