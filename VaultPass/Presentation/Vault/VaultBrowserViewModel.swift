#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import Combine
import Foundation
import os.log
import SwiftUI

// MARK: - VaultBrowserViewModel

/// ViewModel for the three-pane vault browser (User Story 3).
///
/// Responsibilities:
///   - Manages sidebar selection and item list content
///   - Runs in-memory search filter in real time (FR-012)
///   - Provides clipboard copy with 30-second auto-clear (FR-011, SC-004)
///   - Surfaces the last-synced timestamp for the toolbar (FR-037, FR-041)
///   - Tracks and dismisses the sync error banner (FR-049)
@MainActor
final class VaultBrowserViewModel: ObservableObject {
    // Members the extensions in VaultBrowserViewModel+*.swift read or set are internal (or have an
    // internal setter) rather than private, because Swift's private stops at the file. Views
    // still treat them as read-only state and change it through the view model's methods.

    weak var demoStore: ReviewDemoStore?
    var onSessionRevoked: (() -> Void)?
    var organizationWebVault: (() -> URL?)?
    var manualSyncAction: (() async throws -> SyncResult)?
    var syncAction: (() async throws -> SyncResult)?
    @Published private(set) var isSyncing = false
    var canSync: Bool { !isSyncing && itemJobs.isEmpty && syncAction != nil }

    private var syncTask: Task<SyncResult, Error>?
    var syncGeneration = 0

    private var cancelledSyncTask: Task<SyncResult, Error>?

    func finishCancelledSync() async {
        _ = await cancelledSyncTask?.result
        cancelledSyncTask = nil
    }

    func cancelSync() {
        clearSyncDiagnostics()
        isReadOnly = true
        accessMode = .refreshing
        syncGeneration += 1
        if let syncTask { cancelledSyncTask = syncTask }
        syncTask?.cancel()
        syncTask = nil
        isSyncing = false
    }

    /// Runs one sync from the toolbar, the menu or the periodic timer.
    ///
    /// A connection failure is an expected state, not an error: the vault switches to
    /// read-only "Offline" and no banner is shown. The next sync (timer, reconnection or the
    /// user) retries.
    /// - Returns: `true` when the sync completed online; `false` on failure, offline or when
    ///   superseded. Used by the periodic scheduler for back-off.
    @discardableResult
    func syncNow() async -> Bool { await syncNow(manual: false) }

    @discardableResult
    func syncNow(manual: Bool) async -> Bool {
        guard !Task.isCancelled, canSync, let syncAction = (manual ? manualSyncAction : nil) ?? syncAction else { return false }
        isSyncing = true
        let generation = syncGeneration
        let task = Task { try await syncAction() }
        syncTask = task
        defer { if generation == syncGeneration { isSyncing = false; syncTask = nil } }
        do {
            let result = try await withTaskCancellationHandler { try await task.value }
                onCancel: { task.cancel() }
            guard generation == syncGeneration, !Task.isCancelled else { return false }
            await refreshAccessMode()
            guard generation == syncGeneration, !Task.isCancelled else { return false }
            recordSyncResult(result)
            return result.accessMode == .online
        } catch {
            guard generation == syncGeneration, !Task.isCancelled, !(error is CancellationError),
                  error as? SyncError != .sessionChanged else { return false }
            // Another sync (e.g. the unlock sync) is already refreshing this vault.
            if error as? SyncError == .syncInProgress { return false }
            // Edits kept landing while it ran: the vault is current locally; the next sync catches up.
            if error as? SyncError == .localChangesDuringSync { return false }
            if error as? SyncError == .unauthorized { onSessionRevoked?(); return false }
            // The repository has already made the vault read-only; mirror it in the label.
            accessMode = .offlineReadOnly
            await refreshAccessMode()
            guard generation == syncGeneration, !Task.isCancelled else { return false }
            if Self.isConnectionFailure(error) {
                syncErrorMessage = nil
            } else {
                handleSyncError(error.localizedDescription)
            }
            return false
        }
    }

    /// Offline is reported by the repository as `networkUnavailable`; a raw `URLError` can
    /// still arrive from paths that do not translate it.
    private static func isConnectionFailure(_ error: Error) -> Bool {
        if error as? SyncError == .networkUnavailable { return true }
        if case .serverUnreachable = error as? SyncError { return true }
        guard let urlError = error as? URLError else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                .cannotConnectToHost, .dnsLookupFailed, .timedOut].contains(urlError.code)
    }
    @Published var createTemplate: ItemTemplate?

    // MARK: - Published state

    @Published var sidebarSelection: SidebarSelection = .allItems {
        didSet {
            if oldValue != sidebarSelection {
                if isGlobalSearch { deactivateGlobalSearch(restoreSelection: false) }
                // A recent-item action may immediately set the destination selection.
                // Clear only the old pane's selection, before that action continues.
                itemSelection = nil
                // The old pane's search must not land in the gap before the refresh below runs;
                // its generation is left alone (the refresh bumps it) so list loading keeps order.
                searchTask?.cancel()
                Task { @MainActor [weak self] in self?.refreshItems() }
            }
        }
    }

    var verifyPassword: ((Data) async throws -> Void)?
    /// Archive and Unarchive (see `VaultBrowserViewModel+Archive.swift`). Wired by
    /// `AppContainer`; nil in previews and tests that do not need it, which hides Archive.
    var archiveUseCase: (any ArchiveVaultItemUseCase)?
    /// False once the server said it has no Archive (until the vault locks); every Archive
    /// control is hidden then.
    @Published var archiveSupportedByServer = true
    @Published var verifiedItemID: String?
    @Published var verificationItem: VaultItem?
    @Published var verificationError: String?
    @Published var verificationBusy = false
    private var verificationGeneration = 0
    private var afterVerification: (() -> Void)?

    func requestVerification(_ item: VaultItem, then action: (() -> Void)? = nil) {
        itemSelection = item
        verificationItem = item
        verificationError = nil
        afterVerification = action
    }
    func cancelVerification() {
        verificationGeneration += 1
        if verificationItem != nil { verificationItem = nil }
        if verificationError != nil { verificationError = nil }
        if verificationBusy { verificationBusy = false }
        afterVerification = nil
    }
    func verify(_ password: Data) async {
        guard !verificationBusy, let item = verificationItem, let verifyPassword else { return }
        let generation = verificationGeneration
        verificationBusy = true
        do {
            try await verifyPassword(password)
            guard generation == verificationGeneration, itemSelection?.id == item.id else { return }
            verifiedItemID = item.id
            let action = afterVerification
            cancelVerification()
            action?()
        } catch {
            guard generation == verificationGeneration else { return }
            verificationError = Self.verificationMessage(for: error)
            verificationBusy = false
        }
    }

    /// A wrong password, throttling and an unavailable check each get their own message:
    /// only the first means the typed password was wrong.
    static func verificationMessage(for error: Error) -> String {
        switch error as? AuthError {
        case .invalidCredentials?: return "Incorrect master password."
        case let authError?: return authError.errorDescription ?? error.localizedDescription
        case nil: return error.localizedDescription
        }
    }

    @Published var itemSelection: VaultItem? {
        didSet {
            if oldValue?.id != itemSelection?.id {
                pendingEditID = nil
                if verifiedItemID != nil { verifiedItemID = nil }
                cancelVerification()
            }
            if !isSelectingNeighbor, let item = itemSelection, !item.isDeleted, oldValue?.id != item.id {
                let updated = RecentItems.recording(item.id, in: viewedIDs)
                if viewedIDs != updated { viewedIDs = updated }
                history?.recordViewed(item.id)
                if list.indexByID[item.id] != nil { rememberSearch() }
            }
            // Keep the list's ID selection in step; a multi-selection sets this to nil itself.
            guard !isSyncingSelection else { return }
            let ids: Set<String> = itemSelection.map { [$0.id] } ?? []
            if selectedItemIDs != ids {
                isSyncingSelection = true
                selectedItemIDs = ids
                isSyncingSelection = false
            }
        }
    }

    /// The list's selection. One ID drives the detail pane; several show the bulk-action pane.
    @Published var selectedItemIDs: Set<String> = [] {
        didSet {
            guard !isSyncingSelection, oldValue != selectedItemIDs else { return }
            isSyncingSelection = true
            defer { isSyncingSelection = false }
            if selectedItemIDs.count == 1, let id = selectedItemIDs.first {
                if itemSelection?.id != id { itemSelection = item(withID: id) }
            } else if itemSelection != nil {
                itemSelection = nil
            }
        }
    }
    private var isSyncingSelection = false
    private var isSelectingNeighbor = false

    func selectAfterDeletion(_ neighbor: VaultItem?) {
        #if os(iOS)
        itemSelection = nil
        #else
        isSelectingNeighbor = true
        defer { isSelectingNeighbor = false }
        itemSelection = neighbor
        #endif
    }

    /// Items behind the current multi-selection, in list order.
    var selectedItems: [VaultItem] {
        guard !selectedItemIDs.isEmpty else { return [] }
        if selectedItemIDs.count > displayedItems.count / 4 {
            return displayedItems.filter { selectedItemIDs.contains($0.id) }
        }
        return selectedItemIDs.compactMap { list.indexByID[$0] }.sorted().map { displayedItems[$0] }
    }

    /// The item as the vault knows it now (list, Trash or all items), or nil when it is gone.
    /// Actions resolve through this instead of acting on a snapshot taken before a sync.
    func currentItem(id: String) -> VaultItem? { item(withID: id) }

    /// The freshest copy of an item. The shown list and the vault list reload separately after
    /// a sync or save, so either can lag: the newer revision wins, and an active item the vault
    /// list no longer has is gone (deleted or moved to Trash elsewhere). Trash rows are only in
    /// the shown list.
    func item(withID id: String) -> VaultItem? {
        let shown = list.isPartial
            ? listSource.items.first { $0.id == id }
            : list.item(id: id)
        let stored = metadataByID[id]
        switch (shown, stored) {
        case let (shown?, stored?): return stored.revisionDate > shown.revisionDate ? stored : shown
        case let (shown?, nil): return shown.isDeleted || !metadataLoaded ? shown : nil
        case let (nil, stored): return stored
        }
    }
    // Changing the switch must not turn the same concealed query into a history entry.
    private var excludedFromHistory = false
    // The iOS field waits locally so intermediate keystrokes don't publish across all tabs.
    private var applyingSettledQuery = false
    func applySettledQuery(_ text: String, excludeFromHistory: Bool = false) {
        // The iOS field survives tab changes even when the shared model clears its query.
        if excludeFromHistory && !text.isEmpty { excludedFromHistory = true }
        guard text != searchQuery else { return }
        applyingSettledQuery = true
        defer { applyingSettledQuery = false }
        searchQuery = text
    }

    @Published var searchQuery: String = "" {
        didSet {
            if searchQuery.isEmpty { excludedFromHistory = false }
            else if includeConcealedInSearch { excludedFromHistory = true }
            refreshItems(debounce: !applyingSettledQuery)
        }
    }

    /// When true, search queries are scoped to `.allItems` regardless of sidebar selection.
    @Published var isGlobalSearch: Bool = false

    /// The sidebar selection that was active before global search was activated.
    var previousSelection: SidebarSelection?

    /// The list on screen: items, rows and lookups, always replaced together.
    @Published var list = ItemListSnapshot()
    /// What the newest finished search returned. Ahead of `list` while a large list is built.
    var listSource = ItemListInput.Source()
    /// Revision captured before the search that supplied this source began.
    var listSourceRevision = 0
    var listTask: Task<Void, Never>?
    var listGeneration = 0
    var vaultContentRevision = 0
    var paneCache = ItemListPaneCache()
    /// When the last local edit was allowed; see `consumeSnapshotRefresh`. Not published.
    var lastLocalEditAt: Date?
    /// Edits often come in bursts (a save, then a move): one sync after they settle.
    nonisolated static let snapshotRefreshDelay: TimeInterval = 15
    var loadingIndicatorTask: Task<Void, Never>?
    @Published var isListLoadingDelayed = false
    /// Keep synchronous row preparation within one small visible batch. Larger lists
    /// publish a first batch off the main actor before preparing the remaining rows.
    nonisolated static let backgroundListThreshold = 80

    var displayedItems: [VaultItem] { list.items }
    /// Rows grouped by letter or date, or in one ranked group while searching.
    var listSections: [ItemListSection] { list.sections }
    var listRowsByID: [String: ItemListRow] { list.rowsByID }
    /// IDs the current search returned (before the list filter); nil without a query. Screens
    /// such as Security Check filter with it without rescanning.
    var searchResultIDs: Set<String>? { list.searchResultIDs }
    /// Where each result matched, by item ID ("Matched in Notes"). Empty without a query.
    var searchMatches: [String: VaultSearchMatch] { list.source.matches }

    /// Search may also match passwords, hidden fields and other concealed values. Off by
    /// default and after every lock; matches then report only "Matched in a hidden field".
    @Published var includeConcealedInSearch = false {
        didSet {
            if includeConcealedInSearch && !searchQuery.isEmpty { excludedFromHistory = true }
            if oldValue != includeConcealedInSearch, !isResettingSearch { refreshItems() }
        }
    }
    var isResettingSearch = false
    /// Sort and filter for the item list; the view mirrors them from AppStorage.
    @Published var listOptions = ItemListOptions() {
        didSet { if oldValue != listOptions { rebuildListSections() } }
    }
    /// List rows kept between rebuilds (search keystrokes, filters); emptied on lock.
    let rowCache = ItemListRowCache()
    /// False until the vault list has loaded once; before that the shown list is all there is.
    var metadataLoaded = false
    /// Every item not in Trash. The vault loads it through `refreshCounts()`, which builds the
    /// lookups, the metadata index and the tags off the main actor and publishes only a changed
    /// list. Assigning it directly (tests, previews) does the same work at once.
    @Published var metadataItems: [VaultItem] = [] {
        didSet {
            metadataLoaded = true
            guard !isApplyingMetadata, metadataItems != oldValue else { return }
            applyMetadata(VaultMetadataSnapshot(items: metadataItems), assignItems: false)
        }
    }
    private var isApplyingMetadata = false
    var metadataRefresh: Task<Void, Never>?
    /// Set by `refreshCounts()`; the running refresh loads once more instead of a second one
    /// starting next to it.
    var metadataRefreshPending = false

    #if os(iOS)
    private(set) var homeFavorites: [VaultItem] = []
    #endif

    /// `assignItems` is false when `metadataItems` already holds the snapshot's items.
    func applyMetadata(_ snapshot: VaultMetadataSnapshot, assignItems: Bool = true) {
        isApplyingMetadata = true
        metadataByID = snapshot.byID
        #if os(iOS)
        homeFavorites = snapshot.homeFavorites
        #endif
        metadataIndex = snapshot.index
        if assignItems { metadataItems = snapshot.items }
        isApplyingMetadata = false
        // One bump per changed list (not per render) keeps unchanged reloads from re-running
        // dependent work such as Security Check.
        vaultContentRevision &+= 1
        itemsRevision &+= 1
        publishTagTree(snapshot.tagTree)
    }

    /// The snapshot for `items` built off the main actor, or nil when nothing changed: comparing
    /// and parsing 10,000 decrypted items took seconds of main-thread time.
    @concurrent nonisolated static func metadataSnapshot(_ items: [VaultItem], previous: [VaultItem]) async -> VaultMetadataSnapshot? {
        let active = items.filter { !$0.isDeleted }
        guard !Task.isCancelled, active != previous else { return nil }
        return VaultMetadataSnapshot(items: active)
    }

    @concurrent nonisolated static func metadataIndex(of items: [VaultItem]) async -> ItemMetadataIndex {
        ItemMetadataIndex(items: items)
    }

    // MARK: - Sidebar tags and hidden categories

    /// The sidebar's Tags section (`ItemTags`), rebuilt off the main actor whenever the vault
    /// list changes; empty when no item has a tag.
    @Published var tagTree: [ItemTagNode] = []

    /// Settings > Appearance > Sidebar (`HiddenSidebarCategories` keys). Only the sidebar
    /// changes: the items stay in All Items and search. The app assigns this from the synced
    /// settings.
    @Published var hiddenSidebarCategories: Set<String> = [] {
        didSet {
            guard hiddenSidebarCategories != oldValue else { return }
            if let previous = previousSelection, HiddenSidebarCategories.isHidden(previous, in: hiddenSidebarCategories) {
                previousSelection = .allItems
            }
            leaveUnavailableSelection()
        }
    }

    /// Whether the sidebar shows `selection` (a category row, or the Tags section for `.tag`).
    func showsInSidebar(_ selection: SidebarSelection) -> Bool {
        !HiddenSidebarCategories.isHidden(selection, in: hiddenSidebarCategories)
    }

    /// A hidden category, or a tag no item has any more, cannot stay selected: like a deleted
    /// folder, the sidebar moves to All Items.
    private func leaveUnavailableSelection() {
        guard sidebarSelection != .allItems else { return }
        var gone = HiddenSidebarCategories.isHidden(sidebarSelection, in: hiddenSidebarCategories)
        if case .tag(let path) = sidebarSelection, metadataLoaded {
            gone = gone || !tagTree.lazy.flatMap(\.allPaths).contains { $0.caseInsensitiveCompare(path) == .orderedSame }
        }
        if gone { sidebarSelection = .allItems }
    }

    private func publishTagTree(_ tree: [ItemTagNode]) {
        if tree != tagTree { tagTree = tree }
        leaveUnavailableSelection()
    }

    /// Results limited to one tag (and tags nested under it), off the main actor.
    @concurrent nonisolated static func results(_ results: VaultSearchResults, taggedWith path: String) async -> VaultSearchResults {
        let items = results.items.filter { ItemTags.item($0, hasTag: path) }
        let ids = Set(items.map(\.id))
        return VaultSearchResults(items: items, matches: results.matches.filter { ids.contains($0.key) })
    }
    /// Bumped whenever the full item list is replaced (sync, edit, delete). Screens that re-run
    /// work on vault changes compare this instead of thousands of items.
    @Published private(set) var itemsRevision = 0
    /// Related-item and "Sign in with" links, rebuilt with `itemsRevision`.
    private(set) var metadataIndex = ItemMetadataIndex()
    var metadataByID: [String: VaultItem] = [:]
    @Published var itemCounts: [SidebarSelection: Int] = [:]
    @Published var folders: [Folder] = [] {
        didSet {
            #if os(macOS)
            if folders != oldValue { sidebarFolders = FolderTreeNode.buildTree(from: folders) }
            #endif
        }
    }
    #if os(macOS)
    private(set) var sidebarFolders: [FolderTreeNode] = []
    private(set) var sidebarCollections: [String: [CollectionTreeNode]] = [:]
    #endif
    @Published var organizations: [Organization] = [] {
        didSet { if oldValue != organizations { rebuildListSections() } }
    }
    @Published var collections: [OrgCollection] = [] {
        didSet {
            guard oldValue != collections else { return }
            collectionIndex = CollectionIndex(collections)
            #if os(iOS)
            homeCollections = Dictionary(grouping: collections, by: \.organizationId)
            #elseif os(macOS)
            sidebarCollections = Dictionary(grouping: collections, by: \.organizationId)
                .mapValues { CollectionTreeNode.buildTree(from: $0) }
            #endif
            rebuildListSections()
        }
    }
    /// Rebuilt with `collections`, so the many permission checks of menus, bulk actions and the
    /// detail pane look collections up by ID instead of searching the array each time.
    private(set) var collectionIndex = CollectionIndex([])
    #if os(iOS)
    private(set) var homeCollections: [String: [OrgCollection]] = [:]
    #endif

    /// Collection permissions for one item (detail pane, menus, shortcuts).
    func permissions(for item: VaultItem) -> ItemPermissions {
        var result = basePermissions(for: item)
        if busy(item.id) { result.edit = false; result.delete = false; result.restore = false }
        return result
    }

    func basePermissions(for item: VaultItem) -> ItemPermissions {
        var result = item.organizationId == nil && !item.isCertificate ? ItemPermissions.full : ItemPermissions(item: item, collections: collectionIndex)
        if decryptionFailures.contains(where: { $0.cipherID == item.id && SyncIssueDiagnostics.blocksEditing($0) }) { result.edit = false }
        return result
    }
    /// Text and file Sends; owns loading, create, edit and delete.
    let sendList: SendListViewModel
    var sends: [TextSend] { sendList.sends }

    func shareItem(_ item: VaultItem, organizationId: String, collectionIds: [String]) async throws {
        guard !isReadOnly else { throw VaultAccessError.readOnly }
        do {
            let updated = try await vault.shareItem(id: item.id, organizationId: organizationId,
                                                    collectionIds: collectionIds)
            itemSelection = updated
            refreshItems()
            refreshCounts()
        } catch let error as SharingError {
            if case .sharedButRefreshNeeded = error {
                itemSelection = nil
                lastSyncedAt = nil
                syncStatusLabel = lastSyncedAt.syncStatusLabel()
                syncErrorMessage = error.localizedDescription
                refreshItems()
                refreshCounts()
            }
            throw error
        }
    }

    func refreshSends() async {
        guard !isReadOnly else { return }
        await sendList.refresh()
    }

    func createSend(_ draft: TextSendDraft) async throws {
        guard !isReadOnly else { throw VaultAccessError.readOnly }
        _ = try await sendList.create(draft)
    }

    func deleteSend(_ send: TextSend) async {
        guard allowMutation() else { return }
        await sendList.delete(send)
    }

    func clearSends() { sendList.clear() }

    var selectedFolderId: String? {
        if case .folder(let id) = sidebarSelection { return id }
        return nil
    }

    /// Non-nil when the active sidebar selection is a specific collection.
    /// Used to pre-fill the collection picker when creating items from a collection context (task 5.9).
    var selectedCollectionId: String? {
        if case .collection(let id) = sidebarSelection { return id }
        return nil
    }
    @Published var lastSyncedAt: Date?
    @Published var syncErrorMessage: String? = nil
    /// Reflects whether the edit sheet is currently open. Used by `MenuBarViewModel`
    /// to enable/disable the Edit and Save menu bar actions.
    @Published var editSheetOpen: Bool = false

    // MARK: - Published state (trash actions)

    /// Writes remain disabled until the Domain access mode has been loaded.
    @Published var isReadOnly = true

    /// Mutation failures are surfaced as an alert.
    @Published var actionError: String? = nil

    /// Set to a non-nil `ItemType` to present the create sheet for that type.
    /// Creating from Trash opens a new unfiled item. Read-only vaults still reject writes.
    @Published var createItemType: ItemType? = nil {
        didSet {
            if createItemType != nil && isReadOnly { createItemType = nil }
            if createItemType == nil { pendingDuplicate = nil }
        }
    }

    /// Set by `duplicate(_:)`; the create sheet loads it instead of a blank draft.
    private(set) var pendingDuplicate: DraftVaultItem?

    /// Opens the create sheet with a copy of `item` (new ID, no passkeys or attachments).
    func duplicate(_ item: VaultItem) {
        guard allowMutation(), !item.isDeleted else { return }
        guard !item.hasUnreadableFields else {
            actionError = "This item can’t be duplicated because some of its fields could not be decrypted."
            return
        }
        createTemplate = nil
        pendingDuplicate = ItemDuplicate.draft(from: item)
        createItemType = item.displayType
        recordUse(item.id)
    }

    // MARK: - Dependencies

    let vault:                  any VaultRepository
    let search:                 any SearchVaultUseCase
    let deleteUseCase:          any DeleteVaultItemUseCase
    let permanentDeleteUseCase: any PermanentDeleteVaultItemUseCase
    let restoreUseCase:         any RestoreVaultItemUseCase
    let createFolderUseCase:      any CreateFolderUseCase
    let renameFolderUseCase:      any RenameFolderUseCase
    let deleteFolderUseCase:      any DeleteFolderUseCase
    let moveItemUseCase:          any MoveItemToFolderUseCase
    let createCollectionUseCase:  any CreateCollectionUseCase
    let renameCollectionUseCase:  any RenameCollectionUseCase
    let deleteCollectionUseCase:  any DeleteCollectionUseCase
    var syncTimestamp:          any SyncTimestampRepository
    var getLastSyncDate:        any GetLastSyncDateUseCase
    let logger = Logger(subsystem: "com.vaultpass", category: "VaultBrowserViewModel")

    // MARK: - Menu bar action relay

    /// Incremented each time the "Item > Edit" menu bar action fires (spec §9.3).
    /// `ItemDetailView` uses `.onChange(of: editTrigger)` to open the edit sheet.
    /// An integer counter (rather than a Combine PassthroughSubject) keeps the relay
    /// within the async/await pattern mandated by CLAUDE.md.
    @Published private(set) var editTrigger: Int = 0

    /// Incremented each time the "Item > Save" menu bar action fires (spec §9.4).
    /// `ItemDetailView` uses `.onChange(of: saveTrigger)` to call `save()`.
    @Published private(set) var saveTrigger: Int = 0

    private var pendingEditID: String?

    func triggerEdit() {
        guard !isReadOnly else { return }
        pendingEditID = itemSelection?.id
        editTrigger += 1
    }

    func consumeEdit(for id: String) -> Bool {
        guard pendingEditID == id else { return false }
        pendingEditID = nil
        return !isReadOnly
    }
    func triggerSave() { saveTrigger += 1 }

    // MARK: - Sync label refresh timer

    /// Fires every 60 seconds to re-evaluate the relative sync label while the app is open.
    /// Invalidated in `deinit` to prevent the timer outliving the ViewModel.
    // nonisolated(unsafe) is required because deinit is always nonisolated in Swift 6,
    // and Timer is non-Sendable. The timer is only mutated on MainActor, so this is safe.
    nonisolated(unsafe) private var labelRefreshTimer: Timer?

    /// Relative label derived from `lastSyncedAt`, refreshed every 60 seconds.
    @Published var syncStatusLabel: String = "Never synced"

    // MARK: - Clipboard auto-clear


    // MARK: - Init

    init(
        vault:             any VaultRepository,
        search:            any SearchVaultUseCase,
        delete:            any DeleteVaultItemUseCase,
        permanentDelete:   any PermanentDeleteVaultItemUseCase,
        restore:           any RestoreVaultItemUseCase,
        createFolder:      any CreateFolderUseCase,
        renameFolder:      any RenameFolderUseCase,
        deleteFolder:      any DeleteFolderUseCase,
        moveItem:          any MoveItemToFolderUseCase,
        createCollection:  any CreateCollectionUseCase,
        renameCollection:  any RenameCollectionUseCase,
        deleteCollection:  any DeleteCollectionUseCase,
        syncTimestamp:     any SyncTimestampRepository,
        getLastSyncDate:   any GetLastSyncDateUseCase,
        textSend:         (any TextSendUseCase)? = nil
    ) {
        self.vault                  = vault
        self.sendList               = SendListViewModel(useCase: textSend)
        self.search                 = search
        self.deleteUseCase          = delete
        self.permanentDeleteUseCase = permanentDelete
        self.restoreUseCase         = restore
        self.createFolderUseCase    = createFolder
        self.renameFolderUseCase    = renameFolder
        self.deleteFolderUseCase    = deleteFolder
        self.moveItemUseCase        = moveItem
        self.createCollectionUseCase = createCollection
        self.renameCollectionUseCase = renameCollection
        self.deleteCollectionUseCase = deleteCollection
        self.syncTimestamp          = syncTimestamp
        self.getLastSyncDate        = getLastSyncDate
        refreshItems()
        refreshCounts()
        refreshFolders()
        refreshOrganizations()
        lastSyncedAt    = getLastSyncDate.execute()
        syncStatusLabel = lastSyncedAt.syncStatusLabel()
        startLabelRefreshTimer()
        recentLockObserver = NotificationCenter.default.addObserver(forName: .vaultDidLock, object: nil, queue: .main) { [weak self] _ in
            // The browser view may not be on screen (window closed, menu bar only), so the model
            // clears itself: search text (possibly a secret typed with hidden-field search on),
            // results, selection and decrypted items.
            MainActor.assumeIsolated {
                self?.clearSyncDiagnostics()
                self?.clear()
            }
        }
        fieldIntegrationsObserver = NotificationCenter.default.addObserver(
            forName: FieldIntegrations.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fieldIntegrationsDidChange() }
        }
    }

    /// Settings > Custom Fields renamed or switched a feature: links, icons and hidden fields
    /// read differently now. The metadata index is rebuilt off the main actor, and the bumped
    /// revision makes the detail pane and editor re-read; the search index notices the new
    /// configuration revision and rebuilds on the next search.
    func fieldIntegrationsDidChange() {
        // The items stay equal, so the refresh alone would keep rows with the old icons.
        rebuildListSections()
        refreshItems()
        let items = metadataItems
        let revision = itemsRevision
        let generation = lockGeneration
        Task { [weak self] in
            let index = await Self.metadataIndex(of: items)
            // A newer vault list brought its own index, built with the new settings.
            guard let self, generation == self.lockGeneration, revision == self.itemsRevision else { return }
            self.metadataIndex = index
            self.itemsRevision &+= 1
        }
    }

    deinit {
        labelRefreshTimer?.invalidate()
        if let recentLockObserver { NotificationCenter.default.removeObserver(recentLockObserver) }
        if let fieldIntegrationsObserver { NotificationCenter.default.removeObserver(fieldIntegrationsObserver) }
    }

    // MARK: - Timer

    private func startLabelRefreshTimer() {
        // Re-evaluate the relative label every 60 seconds so "2 minutes ago" stays accurate
        // without requiring a view reload. The timer is weak-captured to avoid a retain cycle.
        labelRefreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Guard against no-op updates: only assign when the label text changes,
                // avoiding unnecessary SwiftUI re-renders every 60 seconds.
                let updated = lastSyncedAt.syncStatusLabel()
                if syncStatusLabel != updated { syncStatusLabel = updated }
            }
        }
    }

    // MARK: - State used by the extension files
    //
    // Extensions cannot hold stored properties, so the state each VaultBrowserViewModel+*.swift
    // file works on is declared here, grouped by that file.

    // VaultBrowserViewModel+Clipboard.swift
    @Published var copyNotice: String?
    var copyNoticeTask: Task<Void, Never>?

    // VaultBrowserViewModel+Undo.swift
    /// "Moved to Trash · Undo"; observed by `RemovalUndoToast` directly.
    let removalUndo = RemovalUndoModel()

    // VaultBrowserViewModel+List.swift
    /// Resolve IDs against live metadata. The decrypted lists never outlive the session.
    private(set) var history: (any ActivityHistoryRepository)?
    func bindHistory(_ repository: (any ActivityHistoryRepository)?) {
        history = repository
        repository?.onSnapshot = { [weak self] snapshot in
            guard let self else { return }
            if searchHistory != snapshot.search { searchHistory = snapshot.search }
            if viewedIDs != snapshot.viewed { viewedIDs = snapshot.viewed }
            if recentItemIDs != snapshot.used { recentItemIDs = snapshot.used }
        }
    }

    @Published var viewedIDs: [String] = []
    /// Up to `HistoryLimits.searches`, newest first; the first `shownSearches` show as labels.
    @Published var searchHistory: [String] = []
    var recentSearchLabels: [String] { Array(searchHistory.prefix(HistoryLimits.shownSearches)) }
    var recentlyViewed: [VaultItem] { RecentItems.resolve(viewedIDs, in: metadataByID) }

    func rememberSearch() {
        guard !includeConcealedInSearch, !excludedFromHistory else { return }
        // Canonical form, so the same text typed as composed or decomposed characters is one entry.
        let term = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard RecentSearchPolicy.isRememberable(term) else { return }
        let others = searchHistory.filter { $0.caseInsensitiveCompare(term) != .orderedSame }
        let updated = Array(([term] + others).prefix(HistoryLimits.searches))
        if searchHistory != updated { searchHistory = updated }
        history?.record(term, in: .search)
    }

    func removeSearch(_ term: String) {
        searchHistory.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
        history?.remove(term, from: .search)
    }

    func removeViewed(_ id: String) {
        viewedIDs.removeAll { $0 == id }
        history?.remove(id, from: .viewed)
    }

    func clearSearchHistory() {
        history?.clear([.search, .viewed])
        searchHistory = []
        viewedIDs = []
    }

    @Published var recentItemIDs: [String] = []
    private nonisolated(unsafe) var recentLockObserver: NSObjectProtocol?
    private nonisolated(unsafe) var fieldIntegrationsObserver: NSObjectProtocol?

    // VaultBrowserViewModel+Refresh.swift
    /// Reloads items for the current selection and search query.
    var searchTask: Task<Void, Never>?
    var searchGeneration = 0
    /// The newest search that has ended. Behind `searchGeneration` while one is running.
    // Equal result sets skip list publication. Views still need to know the new query finished.
    @Published var finishedSearchGeneration = 0
    @Published var searchFailed = false
    @Published var itemJobs: [ItemWork] = []
    var itemWork: ItemWork? { itemJobs.first(where: { $0.total > 1 }) ?? itemJobs.first }
    @Published var writingIDs: Set<String> = []
    @Published var peerIDs: Set<String> = []
    @Published var peerProgress: String?
    var openRelay: ((Account) -> Void)?
    var closeRelay: (() -> Void)?
    var workChanged: (() -> Void)?
    var workEnded: (() -> Void)?
    func busy(_ id: String) -> Bool { writingIDs.contains(id) || peerIDs.contains(id) || itemJobs.contains { $0.ids.contains(id) } }
    func owns(_ work: ItemWork) -> Bool { itemJobs.contains { $0 === work } }
    var continueItemWork: ((ItemWork) -> Void)?
    var lockGeneration = 0

    // VaultBrowserViewModel+Sync.swift
    @Published var pendingPasskeyIssues: [PendingPasskeyIssue] = []
    @Published var pendingPasskeyRetry = false
    @Published var failedDecryptionCount = 0
    var aliasSettingsSubscription: AnyCancellable?
    var passkeyAlias: (Data) -> String? = { _ in nil }
    var renamePasskeyAlias: (Data, String) throws -> Void = { _, _ in }
    @Published var decryptionFailures: [CipherDecryptionFailure] = []
    @Published var unsupportedCipherCount = 0
    /// From `observeSyncSources`: iCloud settings and Apple Passwords, shown with the vault's own.
    @Published var settingsSyncError: String?
    @Published var serverConflict: String?
    @Published var appleSyncStatus: AppleSyncStatus?
    var syncSources: [AnyCancellable] = []

    var syncIssueDetails: String {
        decryptionFailures.map(SyncIssueDiagnostics.text).joined(separator: "\n\n")
    }

    func clearSyncDiagnostics() {
        decryptionFailures = []
        unsupportedCipherCount = 0
        failedDecryptionCount = 0
        pendingPasskeyIssues = []
        pendingPasskeyRetry = false
    }
    var retryPasswordSaveAction: ((UUID) async throws -> Void)?
    var discardSyncIssueAction: ((UUID) async throws -> Void)?
    @Published var accessMode: VaultAccessMode = .online
}

/// Tracks settled requests, including skips. Only aggregate counts cross into system UI.
@MainActor
final class ItemWork: ObservableObject {
    let title: String
    let total: Int
    @Published private(set) var completed = 0
    @Published private(set) var running = true
    @Published var foregroundOnly = false
    var onAdvance: ((Int) -> Void)?
    var onFinish: ((Bool) -> Void)?

    let ids: Set<String>
    @Published private(set) var paused = false
    private var waiter: CheckedContinuation<Void, Never>?
    var activeInBackground = false
    var publish: (() -> Void)?
    var onState: (() -> Void)?

    func setPaused(_ value: Bool) {
        guard running, paused != value else { return }
        paused = value
        if !value { wake() }
        onState?()
        publish?()
    }

    private func wake() {
        let pending = waiter
        waiter = nil
        pending?.resume()
    }

    func ready() async -> Bool {
        while paused && running && !Task.isCancelled {
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter = $0 }
            } onCancel: {
                Task { @MainActor in self.stop() }
            }
        }
        if Task.isCancelled { stop() }
        return running
    }

    func stop() {
        guard running else { return }
        running = false
        paused = false
        wake()
        onState?()
    }

    init(_ title: String, total: Int, ids: Set<String> = []) {
        self.ids = ids
        self.title = title
        self.total = total
    }

    func advance(by count: Int = 1) {
        guard running else { return }
        completed = min(total, completed + count)
        onAdvance?(completed)
        publish?()
    }

    func cancel() { finish(success: false) }

    func finish(success: Bool) {
        let succeeded = running && success && completed == total
        running = false
        activeInBackground = false
        wake()
        onFinish?(succeeded)
        onState = nil
        onAdvance = nil
        onFinish = nil
    }
}

extension VaultBrowserViewModel {
    func beginItemWork(_ title: String, ids: [String], atomic: Bool = false) -> ItemWork? {
        let total = atomic ? min(ids.count, 1) : ids.count
        guard total > 0 else { return nil }
        guard !ids.contains(where: busy), total == 1 || !itemJobs.contains(where: { $0.total > 1 }) else {
            actionError = "Wait for the current item operation to finish."
            return nil
        }
        let work = ItemWork(title, total: total, ids: Set(ids))
        itemJobs.append(work)
        work.publish = { [weak self] in self?.workChanged?() }
        workChanged?()
        if total > 1 { continueItemWork?(work) }
        return work
    }

    func endItemWork(_ work: ItemWork, success: Bool) {
        guard owns(work) else { return }
        if !work.running {
            actionError = "Operation stopped. Check your vault before retrying. Requests already sent may still finish."
        }
        work.finish(success: success)
        itemJobs.removeAll { $0 === work }
        lastLocalEditAt = Date()
        workChanged?()
        workEnded?()
    }
}

struct ItemWorkHUD: View {
    @ObservedObject var work: ItemWork

    var body: some View {
        HStack(spacing: Spacing.rowHorizontal) {
            if work.total == 1 {
                ProgressView().controlSize(.small)
            }
            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                HStack {
                    Text(work.paused ? "Paused" : work.running ? work.title : "Stopping…").font(Typography.progressLabel)
                    if work.total > 1 {
                        Spacer(minLength: Spacing.pageHeaderBottom)
                        Text("\(work.completed) / \(work.total)").monospacedDigit().font(Typography.utility)
                    }
                }
                if work.total > 1 {
                    ProgressView(value: Double(work.completed), total: Double(work.total))
                    if work.foregroundOnly { Text("Keep VaultPass open to finish.").font(Typography.utility) }
                }
            }
            .accessibilityElement(children: .combine)
            if work.total > 1 {
                Button { work.setPaused(!work.paused) } label: {
                    Image(systemName: work.paused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .accessibilityLabel(work.paused ? "Resume" : "Pause after current request")
                .disabled(!work.running)
                Button { work.stop() } label: {
                    Image(systemName: "stop.fill")
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .accessibilityLabel("Stop after current request")
                .disabled(!work.running)
            }
        }
        .padding(.horizontal, Spacing.pageMargin).padding(.vertical, Spacing.rowHorizontal)
        .frame(maxWidth: ControlMetrics.sheetMinWidth)
        .glassEffect(.regular, in: .rect(cornerRadius: Spacing.authCardCornerRadius))
        .padding()
        .accessibilityIdentifier("vault.itemProgress")
    }
}

import AppIntents

struct SyncVaultIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Vault"
    static var supportedModes: IntentModes { .foreground }
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @MainActor static weak var root: RootViewModel?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let root = Self.root, root.isVaultUnlocked else {
            return .result(dialog: "Open VaultPass and unlock your vault first.")
        }
        guard await root.vaultBrowserVM.syncNow() else {
            return .result(dialog: "Sync could not complete. Check VaultPass.")
        }
        return .result(dialog: "Vault synced.")
    }
}

struct VaultSyncShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SyncVaultIntent(), phrases: ["Sync \(.applicationName)"],
                    shortTitle: "Sync Vault", systemImageName: "arrow.triangle.2.circlepath")
    }
}

#if DEBUG
#Preview("Moving items") {
    let work = ItemWork("Moving items", total: 10)
    ItemWorkHUD(work: work).onAppear { work.advance(by: 4) }
}
#endif
