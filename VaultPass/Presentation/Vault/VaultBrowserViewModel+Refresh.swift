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
    func allowMutation() -> Bool {
        guard !isReadOnly else {
            actionError = VaultAccessError.readOnly.localizedDescription
            return false
        }
        lastLocalEditAt = Date()
        return true
    }

    /// The offline copy (and the AutoFill extension, which reads it) is only rewritten by a
    /// sync, so an edit stays missing from it until the next one. True once, a short quiet
    /// period after the last edit: the lifetime controllers then sync early.
    func consumeSnapshotRefresh(now: Date = Date()) -> Bool {
        guard let edited = lastLocalEditAt, now.timeIntervalSince(edited) >= Self.snapshotRefreshDelay else { return false }
        lastLocalEditAt = nil
        return true
    }

    /// Called by the lock path before releasing the unlocked browser.
    func clear() {
        // Rows hold decrypted items; nothing outlives a lock.
        editSheetOpen = false
        lastLocalEditAt = nil
        rowCache.removeAll()
        paneCache.reset()
        loadingIndicatorTask?.cancel()
        loadingIndicatorTask = nil
        isListLoadingDelayed = false
        cancelSync()
        verifiedItemID = nil
        cancelVerification()
        // The next unlock may be another account or an upgraded server: ask it again.
        archiveSupportedByServer = true
        itemJobs.forEach { $0.cancel() }
        itemJobs.removeAll()
        writingIDs.removeAll()
        peerIDs.removeAll()
        peerProgress = nil
        closeRelay?()
        lockGeneration += 1
        listTask?.cancel()
        listTask = nil
        listGeneration += 1
        searchTask?.cancel()
        searchGeneration += 1
        history?.close()
        searchHistory = []
        viewedIDs = []
        forgetRecentItems()
        searchQuery = ""
        searchTask?.cancel()
        searchGeneration += 1
        finishedSearchGeneration = searchGeneration
        isGlobalSearch = false
        previousSelection = nil
        isResettingSearch = true
        includeConcealedInSearch = false
        isResettingSearch = false
        listSource = ItemListInput.Source()
        list = ItemListSnapshot()
        itemSelection = nil
        selectedItemIDs = []
        // Tag names are vault content: none outlives a lock, also not from a refresh still running.
        metadataRefresh?.cancel()
        metadataRefresh = nil
        metadataRefreshPending = false
        tagTree = []
        metadataItems = []
        // Not loaded again until the next unlock reloads the vault list.
        metadataLoaded = false
        folders = []
        organizations = []
        collections = []
        // The rules belong to the account that just locked.
        OrganizationPolicyState.shared.clear()
        itemCounts = [:]
        clearSends()
        createItemType = nil
        createTemplate = nil
        actionError = nil
        syncErrorMessage = nil
    }

    func refreshItems(debounce: Bool = false) {
        let contentRevision = vaultContentRevision
        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        if searchFailed { searchFailed = false }
        let query = searchQuery
        let includeConcealed = includeConcealedInSearch
        let scope: SidebarSelection = isGlobalSearch ? {
            if case .folder = sidebarSelection { return sidebarSelection }
            return .allItems
        }() : {
            switch sidebarSelection {
            // Security Check filters its own rows; tags are fields, filtered below.
            case .securityCheck, .tag: return .allItems
            default: return sidebarSelection
            }
        }()
        let tag: String? = if !isGlobalSearch, case .tag(let path) = sidebarSelection { path } else { nil }
        // Global results always use the regular list, also when started from Trash or Codes.
        let pane: SidebarSelection = isGlobalSearch ? .allItems : sidebarSelection
        let isRanked = !query.trimmingCharacters(in: .whitespaces).isEmpty
        #if os(iOS)
        // A search snapshot has no query identity. Invalidate it and its pending builder
        // before accepting another query so first-batch previews cannot show stale rows.
        let needsSearchSnapshot = isGlobalSearch
        if needsSearchSnapshot {
            listTask?.cancel()
            listTask = nil
            listGeneration += 1
            if list.pane != nil { list = ItemListSnapshot() }
            // A sort/filter change during debounce must not rebuild the discarded rows.
            listSource = ItemListInput.Source()
            // Empty mobile search shows history from metadataByID, never the full vault.
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                loadingIndicatorTask?.cancel()
                isListLoadingDelayed = false
                searchTask = nil
                finishedSearchGeneration = generation
                return
            }
        }
        #else
        let needsSearchSnapshot = false
        #endif
        // Non-global panes keep their current build until search supplies its replacement.
        paneCache.configure(collections: collections, organizations: organizations, revision: FieldIntegrations.revision)
        if listSource.pane != pane, !isGlobalSearch && !isRanked,
           let cached = paneCache.snapshot(for: pane, options: pane == .verificationCodes ? ItemListOptions() : listOptions, revision: vaultContentRevision) {
            list = cached
        }
        loadingIndicatorTask?.cancel()
        if isListLoadingDelayed { isListLoadingDelayed = false }
        if !needsSearchSnapshot && list.pane != pane {
            loadingIndicatorTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                guard let self, generation == self.searchGeneration, self.list.pane != pane else { return }
                self.isListLoadingDelayed = true
            }
        }

        searchTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Typing restarts this task, so a burst of keystrokes runs one search.
                if debounce {
                    if !query.isEmpty { try await Task.sleep(for: .milliseconds(85)) }
                }
                var results: VaultSearchResults
                if let ranked = search as? any RankedSearchVaultUseCase {
                    results = try await ranked.search(query, in: scope, includeConcealed: includeConcealed)
                } else {
                    results = VaultSearchResults(items: try await search.execute(query: query, in: scope))
                }
                if let tag { results = await Self.results(results, taggedWith: tag) }
                guard !Task.isCancelled, generation == searchGeneration else { return }
                // Comparing thousands of decrypted items field by field is done off the main
                // actor; typing stays responsive while the previous list is still shown.
                let itemsChanged: Bool
                if needsSearchSnapshot {
                    itemsChanged = true
                } else {
                    itemsChanged = await Self.itemsDiffer(listSource.items, results.items)
                }
                guard !Task.isCancelled, generation == searchGeneration else { return }
                finishedSearchGeneration = generation
                let revisionChanged = listSourceRevision != contentRevision
                listSourceRevision = contentRevision
                if revisionChanged || itemsChanged || listSource.matches != results.matches || listSource.isRanked != isRanked
                    || listSource.pane != pane {
                    listSource = ItemListInput.Source(items: results.items, matches: results.matches,
                                                      isRanked: isRanked, pane: pane)
                    rebuildListSections()
                } else if listTask == nil {
                    // A list built while this search ran left the selection alone; check it now.
                    pruneHiddenSelection()
                }
            } catch is CancellationError {
                // Replaced by a newer search, or the vault locked.
                if generation == searchGeneration { finishedSearchGeneration = generation }
            } catch {
                guard !Task.isCancelled, generation == searchGeneration else { return }
                logger.error("Failed to load vault items: \(String(describing: type(of: error)), privacy: .public)")
                if isGlobalSearch { searchFailed = true }
                finishedSearchGeneration = generation
                listSourceRevision = contentRevision
                listSource = ItemListInput.Source(isRanked: isRanked, pane: pane)
                rebuildListSections()
            }
        }
    }

    /// Whether a search changed the listed items, off the main actor. Compares what identifies
    /// a version of a row: ID and order, the dates the list sorts and groups by, and every value
    /// a row shows or a list filter reads (`rowInputsEqual`). Comparing whole decrypted items,
    /// passwords and history included, cost milliseconds per keystroke on 10,000 items.
    @concurrent nonisolated static func itemsDiffer(_ old: [VaultItem], _ new: [VaultItem]) async -> Bool {
        guard old.count == new.count else { return true }
        return zip(old, new).contains { !sameListedVersion($0, $1) }
    }

    nonisolated static func sameListedVersion(_ lhs: VaultItem, _ rhs: VaultItem) -> Bool {
        lhs.id == rhs.id && lhs.revisionDate == rhs.revisionDate && lhs.creationDate == rhs.creationDate
            && rowInputsEqual(lhs, rhs)
    }

    /// The inputs of `ItemListRow` and the list filters. The revision date alone is not enough:
    /// favorite, folder and attachment changes are patched locally without a new revision
    /// (`updateAttachments`), and a missed one would leave a wrong badge on the row.
    nonisolated static func rowInputsEqual(_ lhs: VaultItem, _ rhs: VaultItem) -> Bool {
        // Per-user and sharing state: favorite star, re-prompt lock, shared badge, permissions.
        guard lhs.name == rhs.name, lhs.isFavorite == rhs.isFavorite, lhs.folderId == rhs.folderId,
              lhs.isDeleted == rhs.isDeleted, lhs.reprompt == rhs.reprompt,
              lhs.organizationId == rhs.organizationId, lhs.collectionIds == rhs.collectionIds,
              // Attachment badge and the "With Attachments" filter.
              lhs.attachments.map(\.id) == rhs.attachments.map(\.id),
              // Custom icon, template symbol and subtitle, tags.
              lhs.metadataFields == rhs.metadataFields
        else { return false }
        switch (lhs.content, rhs.content) {
        case let (.login(a), .login(b)):
            // Subtitle, favicon host, one-time code and passkey badges and filters.
            return a.username == b.username && a.uris.first == b.uris.first && a.totp == b.totp
                && a.passkeys.count == b.passkeys.count
        case let (.card(a), .card(b)):
            return a.number == b.number && a.brand == b.brand
        case let (.identity(a), .identity(b)):
            // Names, email, company and document numbers all feed the subtitle.
            return a == b
        case let (.secureNote(a), .secureNote(b)):
            return a.notes == b.notes
        case let (.sshKey(a), .sshKey(b)):
            return a.keyFingerprint == b.keyFingerprint
        default:
            return false
        }
    }

    /// Refreshes sidebar item counts from the vault store.
    ///
    /// Saves, deletes and syncs call this in bursts; one refresh runs at a time and loads once
    /// more afterwards if asked meanwhile.
    func refreshCounts() {
        // Mutation callers arrive here before the asynchronous metadata comparison finishes.
        // Withdraw old panes immediately; only changed metadata advances the revision.
        paneCache.beginRefresh()
        metadataRefreshPending = true
        guard metadataRefresh == nil else { return }
        let generation = lockGeneration
        metadataRefresh = Task { [weak self] in
            while let self, self.metadataRefreshPending, generation == self.lockGeneration {
                self.metadataRefreshPending = false
                do {
                    let counts = try await self.vault.itemCounts()
                    let items = try await self.vault.allItems()
                    let snapshot = await Self.metadataSnapshot(items, previous: self.metadataItems)
                    guard generation == self.lockGeneration else { return }
                    if self.itemCounts != counts { self.itemCounts = counts }
                    self.metadataLoaded = true
                    if let snapshot { self.applyMetadata(snapshot) }
                    if !self.metadataRefreshPending { self.paneCache.endRefresh(revision: self.vaultContentRevision) }
                    await self.refreshAccessMode()
                } catch {
                    if generation == self.lockGeneration { self.paneCache.removeAll() }
                    self.logger.error("Failed to load item counts: \(error.localizedDescription, privacy: .public)")
                }
            }
            // After a lock, a new session's refresh owns the slot.
            if let self, generation == self.lockGeneration { self.metadataRefresh = nil }
        }
    }
}
