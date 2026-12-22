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
    // MARK: - Actions

    /// Activates global search mode: stores the current sidebar selection and sets the flag.
    func activateGlobalSearch() {
        guard !isGlobalSearch else { return }
        previousSelection = sidebarSelection
        isGlobalSearch = true
        refreshItems()
    }

    /// Deactivates global search mode: restores the previous sidebar selection and clears the query.
    /// - Parameter restoreSelection: When `true` (default), restores the sidebar selection
    ///   that was active before global search. Pass `false` when the caller already set a new selection.
    func deactivateGlobalSearch(restoreSelection: Bool = true) {
        guard isGlobalSearch else { return }
        let saved = previousSelection
        isGlobalSearch = false
        previousSelection = nil
        if restoreSelection, let previous = saved {
            sidebarSelection = previous
        }
        searchQuery = ""
    }

    /// The first screen: All Items, without a search or an open item.
    func showHome() {
        deactivateGlobalSearch(restoreSelection: false)
        searchQuery = ""
        itemSelection = nil
        if sidebarSelection == .allItems { refreshItems() } else { sidebarSelection = .allItems }
    }

    // MARK: - Empty list recovery

    /// The sidebar scope a search is limited to, named for the empty state ("Work", "Login");
    /// nil when the search already covers all items.
    var searchScopeTitle: String? {
        guard !isGlobalSearch else { return nil }
        switch sidebarSelection {
        case .allItems, .trash, .archive, .verificationCodes, .passkeys, .securityCheck, .newFolder, .newCollection: return nil
        case .folder(let id): return folders.first { $0.id == id }?.name ?? "Folder"
        case .collection(let id): return collections.first { $0.id == id }?.name ?? "Collection"
        case .organization(let id): return organizations.first { $0.id == id }?.name ?? "Organization"
        case .favorites, .type, .template, .tag: return sidebarSelection.displayName
        }
    }

    /// "Search All Items" in an empty result: widens the search to every item and keeps the
    /// query the user typed.
    func searchAllItems() {
        if isGlobalSearch {
            // Leaving global search would clear the query; the new scope is all items anyway.
            isGlobalSearch = false
            previousSelection = nil
        }
        if sidebarSelection == .allItems { refreshItems() } else { sidebarSelection = .allItems }
    }
}
