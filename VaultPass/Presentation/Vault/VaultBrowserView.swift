import AppKit
import SwiftUI
import os.log

// MARK: - VaultBrowserView

/// Three-pane vault browser using `NavigationSplitView`.
///
/// - Sidebar:  `SidebarView` (categories, folders, counts) with the sync footer
/// - Content:  `ItemListView`, `VerificationCodesListView` or `TrashView`
/// - Detail:   `ItemDetailView`, or the bulk-action pane for a multi-selection
///
/// Liquid Glass stays on the toolbar (navigation layer); content panes use system materials.
struct VaultBrowserView: View {

    @Preference("secretRevealTimeoutSeconds") private var verificationTimeout = SecretDisplay.revealTimeoutSeconds
    @State private var verificationExpiryTask: Task<Void, Never>?
    @Preference(ItemListSort.defaultsKey) private var sortField = ItemListSort.name
    @Preference(ItemListSort.descendingKey) private var sortDescending = false
    @Preference(ItemListFilter.defaultsKey) private var listFilter = ItemListFilter.all
    @Preference(SearchHistorySuggestions.defaultsKey) private var showsSearchHistory = false
    @ObservedObject var viewModel: VaultBrowserViewModel
    let faviconLoader: FaviconLoader
    let makeEditViewModel: (VaultItem) -> ItemEditViewModel
    /// Opens Settings, on a pane when one needs attention; nil hides the button (previews).
    var onOpenSettings: ((SettingsNavigation.Pane?) -> Void)?
    let makeCreateViewModel: (ItemType, ItemTemplate?, String?) -> ItemEditViewModel
    var loadMetadataIcon: ((URL) async -> Data?)?
    /// Factory for creating `AttachmentAddViewModel` — injected from AppContainer to
    /// keep the Presentation layer decoupled from the Data layer (Constitution §II).
    var makeAddAttachmentViewModel: ((String) -> AttachmentAddViewModel)? = nil
    /// Factory for creating `AttachmentBatchViewModel` — injected from AppContainer.
    var makeBatchAttachmentViewModel: ((String) -> AttachmentBatchViewModel)? = nil
    /// Factory for `AttachmentRowViewModel` — injected from AppContainer.
    var makeAttachmentRowViewModel: ((String, Attachment) -> AttachmentRowViewModel)? = nil
    /// Factory for the TOTP code tracker — injected from AppContainer (Constitution §II).
    var makeCodesViewModel: (() -> TOTPCodesViewModel)? = nil
    /// Inputs for Security Check; nil hides its screen content (previews, tests).
    var securityCheck: SecurityCheckDependencies? = nil
    /// Local change history; nil hides Change History's local part (password history remains).
    var itemHistory: (any ItemHistoryRepository)? = nil
    /// Creates the Google Authenticator import flow; nil hides it.
    var makeAuthenticatorImport: (() -> AuthenticatorImportViewModel)? = nil

    @State private var createViewModel: ItemEditViewModel?
    /// The item whose detail is built; see `DetailReveal`.
    @State private var shownDetailID: String?
    @State private var sharingItem: VaultItem?
    @State private var menuCodeTask: Task<Void, Never>?
    @State private var showCreateSend = false
    /// A permanent deletion waiting for confirmation (Trash list, detail pane, toolbar).
    @State private var trashDeletionPending: TrashDeletion?
    @State private var showDeleteFolderAlert = false
    @State private var folderToDelete: Folder?
    @State private var isSearchFieldFocused = false
    @State private var searchSessionViewedIDs: [String]?
    /// Keyboard focus in the search field itself: ⌘F puts the cursor there even when search
    /// is already open (`isSearchFieldFocused` then stays true and would not move focus).
    @FocusState private var searchFieldKeyFocus: Bool
    @State private var mergePresented = false
    @State private var bulkTrashPending: [String] = []
    @State private var newFolderRequest = 0
    /// File › Rename… / Delete… on the sidebar's selected folder or collection.
    @State private var renameSidebarRequest = 0
    @State private var deleteSidebarRequest = 0
    /// Kept for the whole unlocked session so breach results survive leaving the screen. The
    /// model clears its own findings on lock; dropping it here also frees it.
    @State private var securityCheckModel: SecurityCheckViewModel?
    @State private var authenticatorImport: AuthenticatorImportViewModel?
    /// Runs after the re-prompt sheet has fully closed, so a follow-up sheet (the editor) is
    /// never presented while the first is still animating out.
    @State private var afterVerification: (@MainActor () -> Void)?
    @FocusState private var listFocused: Bool

    private let logger = Logger(subsystem: "com.vaultpass", category: "UI.VaultBrowser")

    // MARK: - Panes

    /// Nil while read-only or when the flow is not wired, which hides or disables its entries.
    private var importAuthenticatorAction: (() -> Void)? {
        guard let makeAuthenticatorImport, !viewModel.isReadOnly else { return nil }
        return { if authenticatorImport == nil { authenticatorImport = makeAuthenticatorImport() } }
    }

    private func openSetupLink() {
        // The link stays in the inbox while it cannot be shown: a window presents one sheet at a
        // time, and a read-only vault cannot save the code.
        guard let makeAuthenticatorImport, OneTimeCodeLinkInbox.shared.hasLink, !viewModel.isReadOnly,
              authenticatorImport != nil || !NSApp.windows.contains(where: { $0.attachedSheet != nil }),
              let link = OneTimeCodeLinkInbox.shared.take() else { return }
        let model = authenticatorImport ?? makeAuthenticatorImport()
        // Before the link: its matches are looked up as it is added.
        model.items = viewModel.metadataItems
        model.canEdit = { [viewModel] in viewModel.permissions(for: $0).blockedReason(for: .edit) == nil }
        model.add(setupLink: link)
        authenticatorImport = model
    }

    /// Codes and Security Check rows carry more than a name, so their column starts wider.
    private var usesWideListColumn: Bool {
        (viewModel.list.pane == .verificationCodes && !viewModel.isGlobalSearch)
            || (viewModel.sidebarSelection == .securityCheck && !viewModel.isGlobalSearch)
    }

    private var isWaitingForList: Bool {
        let target: SidebarSelection = viewModel.isGlobalSearch ? .allItems : viewModel.sidebarSelection
        return viewModel.list.pane != nil
            && viewModel.list.pane != target && target != .securityCheck
    }

    /// The middle column: Trash, Verification Codes, or the regular item list.
    ///
    /// Trash and Codes follow the pane the list was loaded for, not the sidebar, so the column
    /// changes together with its rows: a large category still loading never shows as Trash.
    @ViewBuilder
    private var itemListPane: some View {
        if viewModel.sidebarSelection == .securityCheck, !viewModel.isGlobalSearch, let securityCheck {
            // Global search shows its results in the regular list below instead.
            if let securityCheckModel {
                SecurityCheckView(model: securityCheckModel,
                                  access: SecurityCheckAccess(mode: viewModel.accessMode),
                                  revision: viewModel.itemsRevision,
                                  filterIDs: viewModel.searchResultIDs,
                                  openItem: { viewModel.selectedItemIDs = [$0] })
                    .id(ObjectIdentifier(securityCheckModel))
            } else {
                ProgressView()
                    .onAppear { securityCheckModel = SecurityCheckViewModel(dependencies: securityCheck) }
            }
        } else if viewModel.list.pane == nil {
            // Nothing loaded yet; "No Items" would be wrong, and a blank pane looks broken.
            Group {
                if viewModel.isListLoadingDelayed { VaultListSkeleton(showsCodes: !viewModel.isGlobalSearch && viewModel.sidebarSelection == .verificationCodes) }
                else { Color.clear }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.list.pane == .trash {
            TrashView(
                items:             viewModel.displayedItems,
                selection:         $viewModel.selectedItemIDs,
                faviconLoader:     faviconLoader,
                trashCount:        viewModel.trashCount,
                onRestore:         { ids in restoreFromTrash(ids) },
                onPermanentDelete: { ids in trashDeletionPending = .items(ids) },
                onEmptyTrash:      { trashDeletionPending = .everything(count: viewModel.trashCount) }
            )
        } else if viewModel.list.pane == .verificationCodes, let makeCodesViewModel {
            VerificationCodesListView(
                list:          viewModel.list,
                selection:     $viewModel.itemSelection,
                faviconLoader: faviconLoader,
                searchQuery:   viewModel.searchQuery.isEmpty ? nil : viewModel.searchQuery,
                makeViewModel: makeCodesViewModel,
                onCreateLogin: viewModel.isReadOnly ? nil : {
                    viewModel.createTemplate = nil
                    viewModel.createItemType = .login
                },
                onImport:      importAuthenticatorAction,
                onCopy:        { viewModel.copy($0, label: "One-Time Code") }
            )
        } else {
            ItemListView(
                sections:       viewModel.listSections,
                rowsByID:       viewModel.listRowsByID,
                selection:      $viewModel.selectedItemIDs,
                faviconLoader:  faviconLoader,
                searchQuery:    viewModel.searchQuery.isEmpty ? nil : viewModel.searchQuery,
                emptyTitle:     emptyState.title,
                emptyMessage:   emptyState.message,
                folders:        viewModel.folders,
                focus:          $listFocused,
                onMenuAction:   { action, item in performMenuAction(action, item: item) },
                onPrimaryAction: { item in primaryAction(for: item) },
                onBulkFavorite: { ids, favorite in Task { await viewModel.setFavorite(favorite, ids: ids) } },
                onBulkTrash:    { ids in Task { await viewModel.moveToTrash(ids: ids) } },
                onMoveToFolder: { ids, folderId in viewModel.moveItemsToFolder(itemIds: ids, folderId: folderId) },
                onEscape:       { if !viewModel.searchQuery.isEmpty { clearSearch() } },
                includeConcealed: $viewModel.includeConcealedInSearch,
                scopeTitle:     viewModel.searchScopeTitle,
                onSearchAllItems: { viewModel.searchAllItems() },
                createActions:  emptyCreateActions,
                listID:         viewModel.list.id,
                busyIDs:        viewModel.itemJobs.reduce(viewModel.peerIDs.union(viewModel.writingIDs)) { $0.union($1.ids) }
            )
            .equatable()
            .id(viewModel.list.pane)
            .contextMenu { if viewModel.selectedItemIDs.count > 1 { mergeButton } }
            .accessibilityIdentifier(viewModel.list.pane == .passkeys
                ? (viewModel.list.items.isEmpty ? AccessibilityID.Passkeys.emptyState : AccessibilityID.Passkeys.list)
                : "itemList.list")
        }
    }

    private var emptyState: (title: String, message: String) {
        switch viewModel.sidebarSelection {
        case .passkeys: ("No Passkeys", "Items with passkeys appear here after you create a passkey on a website.")
        case .favorites: ("No Favorites", "Items you add to Favorites appear here.")
        case .folder: ("Empty Folder", "Drag items here or choose Move to Folder.")
        case .collection, .organization: ("No Items", "Nothing in this collection is shared with you.")
        case .allItems: ("No Items", "Choose New Item to add your first login.")
        case .archive: ("No Archived Items", "Archive items you want to keep but no longer use. They stay out of search, Watchtower and AutoFill.")
        default: ("No Items", "No items in this category.")
        }
    }

    /// The detail column. Extracted from `body` to keep the type checker fast.
    @ViewBuilder
    private var itemDetail: some View {
        if viewModel.selectedItemIDs.count > 1, viewModel.list.pane == .trash {
            let ids = Array(viewModel.selectedItemIDs)
            TrashSelectionView(count: ids.count,
                               onRestore: { restoreFromTrash(ids) },
                               onPermanentDelete: { trashDeletionPending = .items(ids) })
        } else if viewModel.selectedItemIDs.count > 1 {
            let selected = viewModel.selectedItems
            VStack(spacing: Spacing.small) {
                mergeButton
                MultiSelectionView(
                items: selected, folders: viewModel.folders, readOnly: viewModel.isReadOnly,
                onFavorite: { favorite in Task { await viewModel.setFavorite(favorite, ids: selected.map(\.id)) } },
                onMove: { folderId in
                    viewModel.moveItemsToFolder(itemIds: selected.filter { $0.organizationId == nil }.map(\.id), folderId: folderId)
                },
                onTrash: { bulkTrashPending = selected.map(\.id) }
                )
            }
            .contextMenu { mergeButton }
        } else if DetailReveal.isPending(selectedID: viewModel.itemSelection?.id, shownID: shownDetailID) {
            DetailLoadingPlaceholder()
                .task(id: viewModel.itemSelection?.id) {
                    guard let id = viewModel.itemSelection?.id else { return }
                    // Cancelled when another item is picked first: only the last pick is built.
                    try? await Task.sleep(for: DetailReveal.delay)
                    guard !Task.isCancelled, viewModel.itemSelection?.id == id else { return }
                    shownDetailID = id
                }
        } else {
            ItemDetailView(
                passkeyAlias: viewModel.passkeyAlias, renamePasskeyAlias: viewModel.renamePasskeyAlias,
                item:                           viewModel.itemSelection,
                preparedRow:                    viewModel.itemSelection.flatMap { viewModel.listRowsByID[$0.id] },
                faviconLoader:                  faviconLoader,
                folders:                        viewModel.folders,
                collections:                    viewModel.collections,
                organizations:                  viewModel.organizations,
                onCopy:                         { viewModel.copy($0, itemID: viewModel.itemSelection?.id) },
                decryptionFailures: viewModel.decryptionFailures,
                makeEditViewModel:              { item in
                    let vm = makeEditViewModel(item)
                    vm.metadataItems = viewModel.metadataItems
                    vm.onRequestSync = { Task { await viewModel.syncNow() } }
                    return vm
                },
                makeAddAttachmentViewModel:     makeAddAttachmentViewModel,
                makeBatchAttachmentViewModel:   makeBatchAttachmentViewModel,
                makeAttachmentRowViewModel:     makeAttachmentRowViewModel,
                onAttachmentsChanged:           { viewModel.refreshItemSelection() },
                onEditSheetChanged:             { viewModel.handleEditSheetState($0) },
                onSoftDelete:                   { id in await viewModel.performSoftDelete(id: id) },
                onRestore:                      { id in await viewModel.performRestore(id: id) },
                makeCodesViewModel:             makeCodesViewModel,
                verifiedItemID: viewModel.verifiedItemID,
                onVerify: { item, then in withVerification(item, then) },
                consumeEdit:                    viewModel.consumeEdit,
                editTrigger:                    viewModel.editTrigger,
                saveTrigger:                    viewModel.saveTrigger,
                metadataItems:                  viewModel.metadataItems,
                metadataIndex:                  viewModel.metadataIndex,
                itemsRevision:                  viewModel.itemsRevision,
                onSelectRelated:                { viewModel.itemSelection = $0 },
                onMenuAction: { action, item in performMenuAction(action, item: item) },
                loadMetadataIcon:               loadMetadataIcon,
                onShowLocation:                 { viewModel.sidebarSelection = $0 },
                itemHistory:                    itemHistory
            )
        }
    }

    @ViewBuilder
    private var newItemEntries: some View {
        ForEach(ItemType.allCases) { type in
            Button {
                viewModel.createTemplate = nil
                viewModel.createItemType = type
            } label: {
                Label(type.displayName, systemImage: type.sfSymbol).labelStyle(.titleAndIcon)
            }
        }
        Divider()
        Menu {
            ForEach(DocumentMenu.ordered(region: DocumentMenu.currentRegion), id: \.self) { template in
                Button { createFromTemplate(template) } label: {
                    Label(template.title, systemImage: template.symbol).labelStyle(.titleAndIcon)
                }
            }
        } label: {
            Label("Identity Documents", systemImage: "person.text.rectangle").labelStyle(.titleAndIcon)
        }
        ForEach(DocumentMenu.otherTemplates, id: \.self) { template in
            Button {
                createFromTemplate(template)
            } label: { Label(template.title, systemImage: template.symbol).labelStyle(.titleAndIcon) }
        }
        // Importing creates items too; it lives here and in the Codes empty state, not in a
        // toolbar button of its own.
        if let importAuthenticatorAction {
            Divider()
            Button(action: importAuthenticatorAction) {
                Label("Import from Google Authenticator…", systemImage: "square.and.arrow.down").labelStyle(.titleAndIcon)
            }
            .help("Import accounts from a Google Authenticator export")
        }
    }

    /// What an empty category offers: its own kind ("New Card"), or every type for mixed lists
    /// (All Items, Favorites, folders, collections, tags). Nothing while read-only.
    private var emptyCreateActions: [ItemListCreateAction] {
        guard !viewModel.isReadOnly else { return [] }
        let create = { (type: ItemType) in
            ItemListCreateAction(title: "New \(type.displayName)", symbol: type.sfSymbol) {
                viewModel.createTemplate = nil
                viewModel.createItemType = type
            }
        }
        switch viewModel.sidebarSelection {
        case .type(let type):
            return [create(type)]
        case .template(let template):
            return [ItemListCreateAction(title: "New \(template.title)", symbol: template.symbol) { createFromTemplate(template) }]
        case .allItems, .favorites, .folder, .collection, .organization, .tag:
            return ItemType.allCases.map(create)
        case .trash, .archive, .verificationCodes, .passkeys, .securityCheck, .newFolder, .newCollection:
            return []
        }
    }

    /// One item keeps the single-item path (and its log line); several go in one batch.
    private func restoreFromTrash(_ ids: [String]) {
        if ids.count == 1, let id = ids.first { Task { await viewModel.performRestore(id: id) } }
        else { Task { await viewModel.restore(ids: ids) } }
    }

    private func createFromTemplate(_ template: ItemTemplate) {
        viewModel.createTemplate = template
        // Identity documents are stored as identities so their fields map to Bitwarden's.
        viewModel.createItemType = template.isIdentity ? .identity : .secureNote
    }

    // MARK: - Sidebar footer

    /// The account and sync controls stay below the last scrollable row.
    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            AccountFooterView()
            // A fixed height: the status text, the spinner during a sync and the badge must not
            // resize the footer, which would move the sidebar's rows above it on every sync.
            sidebarSyncStatus
                .frame(height: InterfaceAppearance.points(40))
        }
        .padding(.horizontal, Spacing.rowHorizontal)
        .padding(.vertical, Spacing.small)
    }

    private var sidebarSyncStatus: some View {
        HStack(spacing: Spacing.headerGap) {
            SyncStatusView(viewModel: viewModel)
            Button {
                Task { await viewModel.syncNow() }
            } label: {
                ZStack {
                    if viewModel.isSyncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .imageScale(.medium)
                    }
                }
                .frame(width: ControlMetrics.iconSmall, height: ControlMetrics.iconSmall)
            }
            .modifier(VaultActionHover())
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(viewModel.isReadOnly ? "Reconnect (⌘R)" : "Sync Now (⌘R)")
            .accessibilityLabel(viewModel.isSyncing ? "Syncing" : (viewModel.isReadOnly ? "Reconnect" : "Sync Now"))
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!viewModel.canSync)
            if let onOpenSettings {
                let attention = !viewModel.syncAlerts.isEmpty
                Button { onOpenSettings(attention ? .sync : nil) } label: {
                    Image(systemName: "gearshape").imageScale(.medium).alertBadge(attention)
                }
                .modifier(VaultActionHover())
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(attention ? "Sync needs attention. Open Settings." : "Settings (⌘,)")
                .accessibilityLabel("Settings")
                .accessibilityValue(attention ? "Sync needs attention" : "")
                .accessibilityIdentifier(AccessibilityID.Vault.settingsButton)
            }
        }
    }

    // MARK: - Body

    var body: some View {
        // The confirmations live in a helper: as one modifier chain the view exceeds the
        // type checker's time limit.
        confirmations(mainContent)
    }

    private var browserNavigation: some View {
        NavigationSplitView(
            sidebar: {
                // Keep the scroll viewport independent of the footer's safe-area measurements.
                VStack(spacing: Spacing.none) {
                    SidebarView(
                        selection: Binding(
                            get: { viewModel.isGlobalSearch ? nil : viewModel.sidebarSelection },
                            set: { newValue in
                                // Deferred out of the view update; a pick equal to the current category by
                                // then changes nothing (compared when applied, so a quick A-then-B lands on B).
                                guard let value = newValue else { return }
                                Task { @MainActor in
                                    if viewModel.sidebarSelection != value { viewModel.sidebarSelection = value }
                                }
                            }
                        ),
                        itemCounts: viewModel.itemCounts,
                        sendViewModel: viewModel,
                        inputs: SidebarInputs(tagTree: viewModel.tagTree, hiddenCategories: viewModel.hiddenSidebarCategories,
                                              archiveAvailable: viewModel.isArchiveAvailable,
                                              quietSendErrors: viewModel.accessMode != .online || viewModel.lastSyncedAt == nil),
                        onCreateSend: { showCreateSend = true },
                        folders: viewModel.folders,
                        organizations: viewModel.organizations,
                        collections: viewModel.collections,
                        onCreateFolder: { name in viewModel.createFolder(name: name) },
                        onRenameFolder: { id, name in viewModel.renameFolder(id: id, name: name) },
                        onDeleteFolder: { folder in
                            folderToDelete = folder
                            showDeleteFolderAlert = true
                        },
                        newFolderRequest: newFolderRequest,
                        renameRequest: renameSidebarRequest,
                        deleteRequest: deleteSidebarRequest,
                        onCreateCollection: { name, orgId in viewModel.createCollection(name: name, organizationId: orgId) },
                        onRenameCollection: { id, orgId, name in viewModel.renameCollection(id: id, organizationId: orgId, name: name) },
                        onDeleteCollection: { id, orgId in viewModel.deleteCollection(id: id, organizationId: orgId) }
                    )
                    .equatable()
                    .scrollEdgeEffectHidden(true, for: .bottom)
                    sidebarFooter.fixedSize(horizontal: false, vertical: true)
                }
                .searchable(text: $viewModel.searchQuery, isPresented: $isSearchFieldFocused,
                            placement: .sidebar, prompt: "Search vault")
                .searchFocused($searchFieldKeyFocus)
                .onSubmit(of: .search) { viewModel.rememberSearch() }
                .searchSuggestions {
                    if SearchHistorySuggestions.shows(enabled: showsSearchHistory, query: viewModel.searchQuery) {
                        historySuggestions
                    }
                    ForEach(SearchOperators.suggestions(for: viewModel.searchQuery,
                                                        folderNames: viewModel.folders.map(\.name),
                                                        tagNames: viewModel.tagTree.flatMap(\.allPaths))) { suggestion in
                        Label(suggestion.title, systemImage: suggestion.symbol)
                            .searchCompletion(suggestion.completion)
                    }
                }
                .navigationSplitViewColumnWidth(min: ControlMetrics.sidebarColumnMin, ideal: ControlMetrics.sidebarColumnIdeal)
            },
            content: {
                VStack(spacing: Spacing.none) {
                    itemListPane
                        .disabled(isWaitingForList)
                        .overlay(alignment: .bottom) {
                            if isWaitingForList && viewModel.isListLoadingDelayed {
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(Spacing.small)
                                    .glassSurface(Capsule())
                                    .padding(.bottom, Spacing.small)
                                    .accessibilityLabel("Loading items")
                                    .allowsHitTesting(false)
                            }
                        }
                }
                .toolbar {
                    // Preserve native toolbar insets and let the list scroll under the actions.
                    ToolbarItemGroup(placement: .navigation) {
                        Menu {
                            newItemEntries
                        } label: {
                            Label("New Item", systemImage: "plus")
                        }
                        .modifier(VaultActionHover())
                        .help("New Item (⌘N for a Login)")
                        .accessibilityIdentifier(AccessibilityID.Create.newItemButton)
                        // One symbol, no chevron: the system draws an icon-only item as a circle.
                        .menuIndicator(.hidden)
                        .vaultMutationControl()
                        // An organization's "Disable Send" policy: unavailable, and the tooltip says why.
                        let sendRefusal = PolicyEvaluator.sendRefusal(policies: OrganizationPolicyState.shared.effective)
                        Button("New Send…", systemImage: "paperplane") { showCreateSend = true }
                            .modifier(VaultActionHover())
                            .help(sendRefusal ?? "New Send")
                            .disabled(sendRefusal != nil)
                            .vaultMutationControl()
                    }
                    .sharedBackgroundVisibility(.visible)
                }
                // The Verification Codes list shows name, code, countdown, and COPY on one line,
                // so it needs a wider column than the regular item list.
                .navigationSplitViewColumnWidth(
                    min:   usesWideListColumn ? ControlMetrics.codesColumnMin : ControlMetrics.listColumnMin,
                    ideal: usesWideListColumn ? ControlMetrics.codesColumnIdeal : ControlMetrics.listColumnIdeal
                )
            },
            detail: {
                itemDetail
                // Progress changes must not resize the sidebar or the item list.
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let work = viewModel.itemWork { ItemWorkHUD(work: work) }
                    else if let progress = viewModel.peerProgress {
                        Label(progress, systemImage: "lock.icloud").font(Typography.utility).padding(Spacing.headerGap)
                    }
                }
                .environment(\.vaultReadOnly, viewModel.isReadOnly || viewModel.itemSelection.map { viewModel.busy($0.id) } == true)
                .overlay(alignment: .bottom) {
                    // Undo above "Copied", so a copy right after a delete never covers Undo.
                    VStack(spacing: Spacing.none) {
                        RemovalUndoToast(model: viewModel.removalUndo) {
                            Task { await viewModel.undoLastRemoval() }
                        }
                        copyFeedback
                    }
                }
                .toolbar { detailToolbar }
            }
        )
        .navigationSplitViewStyle(.balanced)
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .scrollEdgeEffectStyle(.soft, for: .top)
    }

    private var browserAlerts: some View {
        browserNavigation
        .alert("Action Failed", isPresented: Binding(
            get:  { viewModel.actionError != nil },
            set:  { if !$0 { viewModel.actionError = nil } }
        )) {
            Button("OK", role: .cancel) { viewModel.actionError = nil }
        } message: {
            Text(viewModel.actionError ?? "")
        }
        .alert("Delete Folder?", isPresented: $showDeleteFolderAlert) {
            Button("Delete Folder", role: .destructive) {
                if let folder = folderToDelete {
                    viewModel.deleteFolder(id: folder.id)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Items in \"\(folderToDelete?.name ?? "")\" will not be deleted. They will become unfoldered.")
        }
        .task { await viewModel.refreshAccessMode() }
        // Typing right after opening or switching to the app searches the vault (macOS).
        .searchFieldAutoFocus(isModalOpen: { viewModel.editSheetOpen || createViewModel != nil || authenticatorImport != nil }) {
            isSearchFieldFocused = true
            searchFieldKeyFocus = true
        }
        // Icons load in the background after unlock and each sync, so rows find them in
        // memory while scrolling. Only public website hosts; nothing secret is sent.
        .task(id: viewModel.itemsRevision) {
            let items = viewModel.metadataItems
            let hosts = await ItemListRow.iconHosts(items)
            await faviconLoader.prefetch(hosts)
        }
        .onChange(of: ItemListOptions(sort: sortField, descending: sortDescending, filter: listFilter), initial: true) { _, options in
            viewModel.listOptions = options
        }
        .accessibilityIdentifier(AccessibilityID.Vault.navigationSplit)
    }

    private var browserSelection: some View {
        browserAlerts
        .onChange(of: viewModel.sidebarSelection) { _, newValue in
            if newValue == .trash {
                viewModel.searchQuery = ""
            }
        }
        .onChange(of: viewModel.searchQuery) { _, newValue in
            if newValue.isEmpty && viewModel.isGlobalSearch && !isSearchFieldFocused {
                viewModel.deactivateGlobalSearch()
            }
        }
        .onChange(of: searchFieldKeyFocus) { _, focused in
            if focused { searchSessionViewedIDs = viewModel.viewedIDs }
        }
        .onChange(of: viewModel.viewedIDs) { _, ids in
            // Startup can focus search before the history store delivers its first snapshot.
            if ids.isEmpty || (isSearchFieldFocused && searchSessionViewedIDs?.isEmpty == true) {
                searchSessionViewedIDs = ids
            }
        }
        .onChange(of: isSearchFieldFocused) { _, focused in
            // Hold the ranking for the open suggestions. A clicked item is recorded
            // immediately, but it moves to the top only the next time suggestions open.
            searchSessionViewedIDs = focused ? viewModel.viewedIDs : nil
            // Leaving an empty search field returns to the category that was showing.
            if !focused, viewModel.searchQuery.isEmpty, viewModel.isGlobalSearch {
                viewModel.deactivateGlobalSearch()
                listFocused = true
            }
        }
        .onChange(of: viewModel.isGlobalSearch) { _, isActive in
            if !isActive { isSearchFieldFocused = false }
        }
        .onChange(of: viewModel.syncErrorMessage) { _, newMessage in
            if let message = newMessage {
                AccessibilityNotification.Announcement(message).post()
            }
        }
        .onChange(of: viewModel.actionError) { _, newError in
            if let error = newError {
                AccessibilityNotification.Announcement(error).post()
            }
        }
        // Return focus to the list when an editor sheet closes, so arrows keep working.
        .onChange(of: viewModel.editSheetOpen) { _, open in if !open { listFocused = true } }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in
            viewModel.clear()
            securityCheckModel = nil
            authenticatorImport = nil
            createViewModel = nil
            sharingItem = nil
            showCreateSend = false
            afterVerification = nil
            bulkTrashPending = []
        }
        // A setup link from another app (System Settings > Set Up Codes In), also one that
        // arrived while the vault was locked. Nothing is saved before the user confirms.
        .onChange(of: OneTimeCodeLinkInbox.shared.revision, initial: true) {
            if viewModel.isReadOnly, OneTimeCodeLinkInbox.shared.hasLink {
                viewModel.actionError = "The verification code cannot be added while the vault is read-only. Reconnect within 5 minutes to continue."
            }
            openSetupLink()
        }
        .onChange(of: viewModel.isReadOnly) { openSetupLink() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in
            // After the sheet's own dismissal has finished.
            Task { @MainActor in openSetupLink() }
        }
    }

    private var browserSheets: some View {
        browserSelection
        .onChange(of: viewModel.createItemType) { _, type in
            createViewModel = type.map { makeMetadataCreateViewModel($0) }
            if type == nil { listFocused = true }
        }
        .sheet(isPresented: $mergePresented) {
            MergeItemsSheet(model: viewModel, items: viewModel.selectedItems)
        }
        .sheet(item: $viewModel.createItemType) { _ in
            if let createViewModel {
                ItemEditView(
                    viewModel: createViewModel,
                    isPresented: Binding(
                        get: { viewModel.createItemType != nil },
                        set: { if !$0 { viewModel.createItemType = nil } }
                    )
                ).vaultpassWindowChrome()
            }
        }
        .sheet(item: $sharingItem, onDismiss: { listFocused = true }) { item in
            ShareItemSheet(item: item, organizations: viewModel.organizations,
                           collections: viewModel.collections,
                           onShare: { org, collections in
                               try await viewModel.shareItem(item, organizationId: org, collectionIds: collections)
                           },
                           canWrite: { !$0.readOnly })
            .vaultpassWindowChrome()
        }
        .sheet(isPresented: Binding(get: { authenticatorImport != nil }, set: { if !$0 { authenticatorImport = nil } }),
               onDismiss: { listFocused = true }) {
            if let authenticatorImport {
                AuthenticatorImportSheet(model: authenticatorImport, items: viewModel.metadataItems,
                                         itemsRevision: viewModel.itemsRevision,
                                         readOnly: viewModel.isReadOnly,
                                         canEdit: { viewModel.permissions(for: $0).blockedReason(for: .edit) == nil },
                                         onImported: { viewModel.refreshItems(); viewModel.refreshCounts() })
                    .vaultpassWindowChrome()
            }
        }
        .sheet(isPresented: $showCreateSend, onDismiss: { listFocused = true }) {
            CreateSendSheet(list: viewModel.sendList).vaultpassWindowChrome()
        }
        .onChange(of: viewModel.isReadOnly) { _, readOnly in
            if readOnly {
                // Only when the vault really went offline: the moment of read-only after each
                // sync (while the selected item reloads) closed a Send or share being filled in,
                // and emptied Sends, which nothing loaded again.
                if viewModel.accessMode != .online {
                    sharingItem = nil
                    showCreateSend = false
                    viewModel.clearSends()
                }
            } else if !viewModel.sendList.hasLoaded {
                // Only after an offline spell emptied them: a reload per sync was a request each time.
                Task { await viewModel.refreshSends() }
            }
        }
    }

    private var mainContent: some View {
        browserSheets
        .focusedSceneValue(\.vaultMenu, browserMenuContext)
        .environment(\.vaultCanShare, !viewModel.organizations.isEmpty)
        .environment(\.vaultCanArchive, viewModel.isArchiveAvailable)
        .sheet(isPresented: Binding(get: { viewModel.verificationItem != nil }, set: { if !$0 { viewModel.cancelVerification() } }),
               onDismiss: { verificationDismissed() }) {
            verificationSheet
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            viewModel.cancelVerification()
            verificationExpiryTask?.cancel()
            verificationExpiryTask = Task {
                do {
                    if verificationTimeout == 0 { return }
                    try await Task.sleep(for: .seconds(verificationTimeout.isFinite ? max(1, verificationTimeout) : SecretDisplay.revealTimeoutSeconds))
                    viewModel.verifiedItemID = nil
                } catch { /* Reactivated before the timeout: verification stays. */ }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            verificationExpiryTask?.cancel()
        }
        .onDisappear { menuCodeTask?.cancel(); viewModel.verifiedItemID = nil; viewModel.cancelVerification() }
        // The browser can outlive a lock (menu bar mode): a code read before it must not be copied after.
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in menuCodeTask?.cancel(); menuCodeTask = nil }
        .environment(\.vaultReadOnly, viewModel.isReadOnly)
    }

    private var browserMenuContext: VaultMenuContext {
        VaultMenuContext(
            item: viewModel.itemSelection,
            permissions: viewModel.itemSelection.map { viewModel.permissions(for: $0) } ?? .full,
            selectionCount: viewModel.selectedItemIDs.count,
            mergeReason: viewModel.mergeReason(viewModel.selectedItems),
            readOnly: viewModel.isReadOnly, canShare: !viewModel.organizations.isEmpty,
            canArchive: viewModel.isArchiveAvailable,
            perform: { action in if let item = viewModel.itemSelection { performMenuAction(action, item: item) } },
            performBulk: { performBulk($0) },
            save: {
                if let createViewModel {
                    if createViewModel.canSave && !viewModel.isReadOnly { createViewModel.save() }
                } else { viewModel.triggerSave() }
            }, canSave: viewModel.editSheetOpen || createViewModel != nil,
            find: {
                // ⌘F searches the whole vault (or the open folder), like the search field.
                viewModel.activateGlobalSearch()
                isSearchFieldFocused = true
                searchFieldKeyFocus = true
            },
            // Changing the pane removes the open editor and with it what was typed.
            select: { if !viewModel.editSheetOpen, createViewModel == nil { viewModel.sidebarSelection = $0 } },
            create: { viewModel.createTemplate = nil; viewModel.createItemType = $0 },
            template: { createFromTemplate($0) },
            newFolder: { newFolderRequest += 1 },
            // As the sidebar sees it: global search shows no sidebar selection, so nothing to rename.
            sidebarTarget: SidebarEditTarget.resolve(selection: viewModel.isGlobalSearch ? nil : viewModel.sidebarSelection,
                                                     folders: viewModel.folders,
                                                     organizations: viewModel.organizations,
                                                     collections: viewModel.collections, readOnly: viewModel.isReadOnly),
            renameSidebarTarget: { renameSidebarRequest += 1 },
            deleteSidebarTarget: { deleteSidebarRequest += 1 },
            folders: viewModel.folders,
            movableItemIDs: movableItemIDs,
            moveToFolder: { ids, folderId in viewModel.moveItemsToFolder(itemIds: ids, folderId: folderId) },
            isEditingText: isSearchFieldFocused || viewModel.editSheetOpen || createViewModel != nil,
            canChangePane: !viewModel.editSheetOpen && createViewModel == nil,
            importAuthenticator: importAuthenticatorAction)
    }

    private func verificationDismissed() {
        let action = afterVerification
        afterVerification = nil
        if let action { action() } else { listFocused = true }
    }

    private var verificationSheet: some View {
        MasterPasswordVerificationSheet(
            itemName: viewModel.verificationItem?.name ?? "This item",
            error: viewModel.verificationError,
            busy: viewModel.verificationBusy,
            verify: { await viewModel.verify($0) },
            cancel: { viewModel.cancelVerification() })
        .vaultpassWindowChrome()
    }

    /// Delete-permanently, Empty Trash and Move to Trash confirmations.
    private func confirmations(_ content: some View) -> some View {
        content
        .alert(trashDeletionPending?.title ?? "Delete Permanently?",
               isPresented: Binding(get: { trashDeletionPending != nil }, set: { if !$0 { trashDeletionPending = nil } }),
               presenting: trashDeletionPending) { deletion in
            Button(deletion.isEverything ? "Empty Trash" : "Delete Permanently", role: .destructive) {
                trashDeletionPending = nil
                switch deletion {
                case .items(let ids):
                    if ids.count == 1, let id = ids.first { Task { await viewModel.performPermanentDelete(id: id) } }
                    else { Task { await viewModel.permanentlyDelete(ids: ids) } }
                case .everything:
                    Task { await viewModel.emptyTrash() }
                }
            }
            Button("Cancel", role: .cancel) { trashDeletionPending = nil }
        } message: { deletion in
            Text(deletion.message)
        }
        .alert(bulkTrashPending.count == 1 ? "Move to Trash?" : "Move \(bulkTrashPending.count) Items to Trash?",
               isPresented: Binding(get: { !bulkTrashPending.isEmpty }, set: { if !$0 { bulkTrashPending = [] } })) {
            Button("Move to Trash", role: .destructive) {
                let ids = bulkTrashPending
                bulkTrashPending = []
                // One item keeps the "select the next row" behaviour of a single delete.
                if ids.count == 1, let id = ids.first { Task { await viewModel.performSoftDelete(id: id) } }
                else { Task { await viewModel.moveToTrash(ids: ids) } }
            }
            Button("Cancel", role: .cancel) { bulkTrashPending = [] }
        } message: {
            Text("Items in Trash can be restored until they are deleted permanently.")
        }
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        // Item actions sit at the trailing edge, as in Mail and Notes.
        ToolbarSpacer(.flexible, placement: .primaryAction)
        if viewModel.selectedItemIDs.count <= 1, let item = viewModel.itemSelection {
            // Split into two builders: as one expression it exceeds the type checker's time limit.
            if item.isDeleted {
                trashedItemToolbar(item)
            } else {
                itemToolbar(item)
            }
        }
    }

    @ToolbarContentBuilder
    private func trashedItemToolbar(_ item: VaultItem) -> some ToolbarContent {
        let permissions = viewModel.permissions(for: item)
        ToolbarItem(placement: .primaryAction) {
            Button("Restore", systemImage: "arrow.uturn.backward") {
                Task { await viewModel.performRestore(id: item.id) }
            }
            .disabled(!permissions.restore)
            .help(permissions.restore ? "Restore" : ItemPermissions.readOnlyReason)
            .accessibilityIdentifier(AccessibilityID.Trash.restoreButton)
            .vaultMutationControl()
        }
        ToolbarItem(placement: .destructiveAction) {
            Button("Delete Permanently…", systemImage: "trash", role: .destructive) {
                trashDeletionPending = .items([item.id])
            }
            .disabled(!permissions.delete)
            .help(permissions.delete ? "Delete Permanently" : ItemPermissions.readOnlyReason)
            .accessibilityIdentifier(AccessibilityID.Trash.permanentDeleteButton)
            .vaultMutationControl()
        }
    }

    @ToolbarContentBuilder
    private func itemToolbar(_ item: VaultItem) -> some ToolbarContent {
        let permissions = viewModel.permissions(for: item)
        // Move to Organization and Favorite form one glass group; Edit is the prominent trailing action.
        ToolbarItemGroup(placement: .primaryAction) {
            if item.organizationId == nil {
                Button(VaultMenuAction.share.rawValue, systemImage: "person.2") { sharingItem = item }
                    .help(viewModel.organizations.isEmpty ? "Join an organization to move items into it" : "Move this item into an organization")
                    .disabled(viewModel.organizations.isEmpty)
                    .vaultMutationControl()
            }
            Button {
                viewModel.toggleFavorite(item: item)
            } label: {
                Label(item.isFavorite ? "Remove from Favorites" : "Add to Favorites",
                      systemImage: item.isFavorite ? "star.fill" : "star")
            }
            .help(item.isFavorite ? "Remove from Favorites" : "Add to Favorites")
            .accessibilityValue(item.isFavorite ? "Favorite" : "Not favorite")
            .vaultMutationControl()
        }
        if PendingOpenFill.website(of: item) != nil {
            ToolbarItem(placement: .primaryAction) {
                Button(VaultMenuAction.openAndFill.rawValue, systemImage: VaultMenuAction.openAndFill.symbol) {
                    performMenuAction(.openAndFill, item: item)
                }
                .help("Open the website in your browser; VaultPass's Safari extension fills this login there")
            }
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
            Button("Edit") { performMenuAction(.edit, item: item) }
                // The toolbar already draws the glass capsule: an explicit .glassProminent
                // here stacked a second glass layer inside it (the odd inner area) and sized
                // the button differently from its icon neighbours. .borderedProminent lets the
                // toolbar tint its own capsule and keeps Reduce Transparency working.
                .buttonStyle(.borderedProminent)
                .help(permissions.blockedReason(for: .edit) ?? "Edit (⌘E)")
                .disabled(viewModel.editSheetOpen || permissions.blockedReason(for: .edit) != nil)
                .accessibilityIdentifier(AccessibilityID.Edit.editButton)
                .vaultMutationControl()
        }
    }

    // MARK: - Status


    /// "Copied …" capsule. The view model also posts the VoiceOver announcement.
    @ViewBuilder
    private var copyFeedback: some View {
        if let notice = viewModel.copyNotice {
            Label(notice, systemImage: "checkmark.circle.fill")
                .font(Typography.copyNotice)
                .padding(.horizontal, Spacing.pageMargin)
                .padding(.vertical, Spacing.rowHorizontal)
                // A transient control floating above the content, so Liquid Glass (opaque with
                // Reduce Transparency, `GlassSurface`).
                .glassSurface(Capsule())
                .padding(.bottom, Spacing.pageMargin)
                .transition(.opacity)
                .accessibilityHidden(true)
        }
    }

    private func makeMetadataCreateViewModel(_ type: ItemType) -> ItemEditViewModel {
        let vm = makeCreateViewModel(type, viewModel.createTemplate, viewModel.selectedCollectionId ?? viewModel.selectedFolderId)
        vm.metadataItems = viewModel.metadataItems
        if let duplicate = viewModel.pendingDuplicate { vm.loadDuplicate(duplicate, notice: DuplicateNotice.text) }
        return vm
    }

    @ViewBuilder private var historySuggestions: some View {
        if !viewModel.searchHistory.isEmpty {
            Section("Recent Searches") {
                ForEach(viewModel.recentSearchLabels, id: \.self) { term in
                    Label(term, systemImage: "clock.arrow.circlepath").searchCompletion(term)
                }
            }
        }
        let currentIDs = Set(viewModel.viewedIDs)
        let orderedIDs = searchSessionViewedIDs ?? viewModel.viewedIDs
        let recentlyViewed = RecentItems.resolve(orderedIDs.filter { currentIDs.contains($0) },
                                                 in: viewModel.metadataByID)
        if !recentlyViewed.isEmpty {
            Section("Recently Viewed") {
                ForEach(recentlyViewed) { item in
                    Button(item.name) {
                        viewModel.deactivateGlobalSearch(restoreSelection: false)
                        isSearchFieldFocused = false
                        viewModel.sidebarSelection = .allItems
                        viewModel.itemSelection = item
                    }
                }
            }
        }
        if !viewModel.searchHistory.isEmpty || !recentlyViewed.isEmpty {
            Button("Clear Searches and Recently Viewed") { viewModel.clearSearchHistory() }
        }
    }

    private func clearSearch() {
        if viewModel.isGlobalSearch { viewModel.deactivateGlobalSearch() } else { viewModel.searchQuery = "" }
        isSearchFieldFocused = false
        listFocused = true
    }

    /// Runs `action` now, or after the master password re-prompt for protected items.
    private func withVerification(_ item: VaultItem, _ action: @escaping @MainActor () -> Void) {
        if item.reprompt != 0, viewModel.verifiedItemID != item.id {
            viewModel.requestVerification(item) { afterVerification = action }
        } else {
            action()
        }
    }

    /// Return or double-click: edit when writable, otherwise open the website if there is one.
    private func primaryAction(for item: VaultItem) {
        let available = VaultMenuAction.available(item: item, readOnly: viewModel.isReadOnly)
        // Double-click on a read-only item opens its website (or does nothing) instead of
        // reporting a blocked edit.
        let canEdit = viewModel.permissions(for: item).blockedReason(for: .edit) == nil
        if available.contains(.edit), canEdit { performMenuAction(.edit, item: item) }
        else if available.contains(.openWebsite) { performMenuAction(.openWebsite, item: item) }
    }

    /// The selected items Item › Move to Folder can move: personal, not in Trash. Organization
    /// items live in collections, as in the list's own Move to Folder.
    private var movableItemIDs: [String] {
        let selected = viewModel.selectedItemIDs.count > 1
            ? viewModel.selectedItems : (viewModel.itemSelection.map { [$0] } ?? [])
        return selected.filter { !$0.isCertificate && $0.organizationId == nil && !$0.isDeleted }.map(\.id)
    }

    private var mergeButton: some View {
        let reason = viewModel.mergeReason(viewModel.selectedItems)
        return Button("Merge Items…", systemImage: "arrow.triangle.merge") { mergePresented = true }
            .disabled(reason != nil)
            .help(reason ?? "Combine selected items")
            .accessibilityHint(reason ?? "Choose the item to keep")
    }

    private func performBulk(_ action: VaultBulkAction) {
        let ids = Array(viewModel.selectedItemIDs)
        guard !ids.isEmpty else { return }
        switch action {
        case .favorite(let favorite): Task { await viewModel.setFavorite(favorite, ids: ids) }
        case .merge: mergePresented = true
        case .trash: bulkTrashPending = ids
        }
    }

    private func performMenuAction(_ action: VaultMenuAction, item snapshot: VaultItem) {
        // Menus and shortcuts carry the item as it was when they were built; a sync since then
        // may have deleted it, added re-prompt or changed access. Decide on the current item.
        guard let item = viewModel.currentItem(id: snapshot.id) else {
            viewModel.actionError = "This item is no longer available."
            return
        }
        guard VaultMenuAction.available(item: item, readOnly: viewModel.isReadOnly).contains(action) else { return }
        // Keyboard shortcuts reach here even when the menu item is disabled-looking; say why.
        if let reason = viewModel.permissions(for: item).blockedReason(for: action) {
            viewModel.actionError = "\(action.rawValue) is unavailable: \(reason.lowercased())."
            return
        }
        // Only secrets ask for the master password; copying a username or trashing does not.
        if action.requiresVerification, item.reprompt != 0, viewModel.verifiedItemID != item.id {
            withVerification(item) { performMenuAction(action, item: item) }
            return
        }
        switch action {
        case .openWebsite:
            if case .login(let login) = item.content, let uri = login.uris.first?.uri, let url = URL(string: uri),
               ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
                viewModel.recordUse(item.id)
            }
        case .openAndFill:
            Task {
                switch await SafariAppBridge.openAndFill(item) {
                case .fillingInSafari: viewModel.recordUse(item.id)
                case .openedWithoutFill: viewModel.showNotice("Opened — use VaultPass in Safari to fill")
                case .nothingToOpen: break
                }
            }
        case .username, .password, .website:
            if case .login(let login) = item.content {
                let value = action == .username ? login.username : (action == .password ? login.password : login.uris.first?.uri)
                if let value { viewModel.copy(value, label: action.copiedLabel, itemID: item.id) }
            }
        case .code:
            guard let codes = makeCodesViewModel?() else { return }
            menuCodeTask?.cancel()
            // Cancelled when the browser goes away, so a lock never leaves a code on the clipboard.
            menuCodeTask = Task {
                await codes.refreshNow(items: [item])
                guard !Task.isCancelled else { return }
                let value = await codes.currentCopyValue(for: item.id)
                guard !Task.isCancelled else { return }
                if let value {
                    viewModel.copy(value, label: action.copiedLabel, itemID: item.id)
                } else {
                    viewModel.actionError = "A one-time code is not available for this item."
                }
            }
        case .edit:
            viewModel.itemSelection = item
            viewModel.recordUse(item.id)
            viewModel.triggerEdit()
        case .duplicate: viewModel.duplicate(item)
        case .favorite: viewModel.toggleFavorite(item: item)
        case .showHistory:
            // The detail pane owns the history sheets (and the re-prompt), so it needs the item on screen.
            viewModel.itemSelection = item
            ItemHistoryCommands.shared.request(itemID: item.id)
        case .changeIcon, .removeIcon:
            // The detail pane's icon owns the editor, so it needs the item on screen.
            viewModel.itemSelection = item
            ItemIconCommands.shared.request(action == .changeIcon ? .change : .remove, itemID: item.id)
        case .share: if item.organizationId == nil && !viewModel.organizations.isEmpty { sharingItem = item }
        case .trash: bulkTrashPending = [item.id]
        case .restore: Task { await viewModel.performRestore(id: item.id) }
        case .archive, .unarchive:
            // Hidden when the server has no Archive; a shortcut or stale menu still says why.
            guard viewModel.isArchiveAvailable else {
                viewModel.actionError = VaultError.archiveUnsupported.localizedDescription
                return
            }
            Task { await viewModel.setArchived(action == .archive, ids: [item.id]) }
        }
    }
}


/// Master password re-prompt. Shows which item asked, keeps the field focused, and clears the
/// typed password from memory as soon as it is submitted.
private struct MasterPasswordVerificationSheet: View {
    let itemName: String
    let error: String?
    let busy: Bool
    let verify: (Data) async -> Void
    let cancel: () -> Void
    @State private var password = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.rowHorizontal) {
            Label("Verify Master Password", systemImage: "lock")
                .font(Typography.sectionHeader)
                .accessibilityAddTraits(.isHeader)
            Text("“\(itemName)” is protected. Enter your master password to continue.")
                .font(Typography.fieldValue)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            AuthSecretInput(title: "Master password", text: $password)
                .focused($focused)
                .onSubmit(submit)
                .disabled(busy)
            if let error { InlineNotice(message: error, isError: true) }
            HStack {
                Spacer()
                if busy { ProgressView().controlSize(.small).accessibilityLabel("Verifying") }
                Button("Cancel") { password = ""; cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Verify", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty || busy)
            }
        }
        .padding(Spacing.pageMargin)
        .frame(width: ControlMetrics.compactSheetWidth)
        .onAppear { focused = true }
        .onChange(of: error) { if error != nil { focused = true } }
        // A typed but unsubmitted password never outlives the sheet (lock, window close).
        .onDisappear { password = "" }
    }

    private func submit() {
        guard !password.isEmpty, !busy else { return }
        var bytes = Data(password.utf8)
        password = ""
        Task {
            defer { bytes.wipe() }
            await verify(bytes)
        }
    }
}

/// Detail pane for a multi-selection: what is selected and what can be done with all of it.
private struct MultiSelectionView: View {
    let items: [VaultItem]
    let folders: [Folder]
    let readOnly: Bool
    let onFavorite: (Bool) -> Void
    let onMove: (String?) -> Void
    let onTrash: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("\(items.count) Items Selected", systemImage: "square.stack")
        } description: {
            Text(items.prefix(5).map(\.name).joined(separator: ", ") + (items.count > 5 ? "…" : ""))
        } actions: {
            HStack(spacing: Spacing.headerGap) {
                if items.contains(where: { !$0.isFavorite }) {
                    Button("Add to Favorites", systemImage: "star") { onFavorite(true) }
                } else {
                    Button("Remove from Favorites", systemImage: "star.slash") { onFavorite(false) }
                }
                if !folders.isEmpty {
                    Menu("Move to Folder", systemImage: "folder") {
                        Button("No Folder") { onMove(nil) }
                        Divider()
                        ForEach(folders) { folder in
                            Button(folder.name, systemImage: ItemArrangement.shared.folderSymbol(folder.id)) { onMove(folder.id) }
                        }
                    }
                    .fixedSize()
                }
                Button("Move to Trash", systemImage: "trash", role: .destructive, action: onTrash)
            }
            .disabled(readOnly)
            .help(readOnly ? VaultAccessError.readOnly.localizedDescription : "")
        }
    }
}

struct VaultActionHover: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .frame(minWidth: 30, minHeight: 30)
            .contentShape(Rectangle())
            .background(.primary.opacity(enabled && hovering ? 0.12 : 0), in: Circle())
            .onHover { hovering = $0 }
    }
}

// MARK: - Detail reveal

/// A newly selected item's detail is built one frame after the selection: the list draws its
/// highlight and a loading placeholder at once instead of waiting for the detail Form, and
/// quick successive picks (scrolling, arrow keys) build only the last one.
nonisolated enum DetailReveal {
    /// About one display frame, long enough for the placeholder to be committed first.
    static let delay: Duration = .milliseconds(16)

    static func isPending(selectedID: String?, shownID: String?) -> Bool {
        guard let selectedID else { return false }
        return selectedID != shownID
    }
}

/// Shown in the detail column while a newly selected item's detail is being built.
private struct DetailLoadingPlaceholder: View {
    var body: some View {
        ProgressView()
            .controlSize(.small)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .detailSurface()
            .accessibilityLabel("Loading item")
            .accessibilityIdentifier(AccessibilityID.Vault.detailLoading)
    }
}

// MARK: - Search history suggestions

/// Whether the empty macOS search field offers Recent Searches and Recently Viewed. Off by
/// default: the field takes focus whenever the window opens, so the list popped up unasked, and
/// rebuilding it on every selection (it tracks viewed items) slowed clicks in a large vault.
nonisolated enum SearchHistorySuggestions {
    /// Bool in `AppDefaults.store`, default false.
    static let defaultsKey = "searchSuggestionsShowHistory"

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }

    /// Operator completions still show for a typed query; history only for an empty one.
    static func shows(enabled: Bool, query: String) -> Bool {
        enabled && query.isEmpty
    }
}

// MARK: - Search field focus

/// When the vault window should put the cursor in the search field: on opening, when the app is
/// activated and when the window gets focus back from another window, so typing searches at once.
/// Decided apart from the view so the rules are testable.
nonisolated enum SearchFieldAutoFocusPolicy {
    enum Trigger: Equatable {
        case appeared
        case appActivated
        /// `fromChild`: the window that lost focus was this window's sheet or popover, whose
        /// dismissal already chose where focus goes (usually the list).
        case windowBecameKey(fromChild: Bool)
    }

    /// `modalOpen`: a sheet or the item editor is open; typing belongs there.
    static func shouldFocus(_ trigger: Trigger, modalOpen: Bool) -> Bool {
        guard !modalOpen else { return false }
        if case .windowBecameKey(fromChild: true) = trigger { return false }
        return true
    }
}

/// Watches the hosting window's focus and app activation and calls `focus` when
/// `SearchFieldAutoFocusPolicy` says so. macOS only.
private struct SearchFieldAutoFocus: ViewModifier {
    let isModalOpen: () -> Bool
    let focus: () -> Void
    @State private var window: NSWindow?
    /// Whether the window that last lost focus was a sheet or popover of `window`.
    @State private var lastResignedWasChild = false

    func body(content: Content) -> some View {
        content
            .background { HostWindowReader(window: $window).frame(width: 0, height: 0) }
            // Once the view is in its window: a focus request before the search field exists is lost.
            .onChange(of: window) { old, new in if old == nil, new != nil { apply(.appeared) } }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                // Only the window that is in front; the menu bar panel or Settings keep their focus.
                guard let window, window.isKeyWindow || NSApp.keyWindow == nil else { return }
                apply(.appActivated)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                guard let resigned = note.object as? NSWindow, let window, resigned !== window else { return }
                // Sheets, popovers and panels (open and save panels) chose where focus goes back to.
                lastResignedWasChild = resigned.sheetParent === window || resigned.parent === window || resigned is NSPanel
            }
            // Leaving the app forgets which window lost focus last: activation decides on return.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                lastResignedWasChild = false
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                guard let window, note.object as? NSWindow === window else { return }
                let fromChild = lastResignedWasChild
                lastResignedWasChild = false
                // Activation also makes the window key; it is handled there.
                guard NSApp.isActive else { return }
                apply(.windowBecameKey(fromChild: fromChild))
            }
    }

    private func apply(_ trigger: SearchFieldAutoFocusPolicy.Trigger) {
        let modalOpen = isModalOpen() || window?.attachedSheet != nil
        guard SearchFieldAutoFocusPolicy.shouldFocus(trigger, modalOpen: modalOpen) else { return }
        focus()
    }
}

/// Reports the window a view is in.
private struct HostWindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> NSView { WindowReportingView(report: { window = $0 }) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowReportingView: NSView {
        let report: (NSWindow?) -> Void
        init(report: @escaping (NSWindow?) -> Void) {
            self.report = report
            super.init(frame: .zero)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = self.window
            // After the current update: a binding written during layout is ignored.
            DispatchQueue.main.async { [report] in report(window) }
        }
    }
}

extension View {
    /// See `SearchFieldAutoFocus`.
    fileprivate func searchFieldAutoFocus(isModalOpen: @escaping () -> Bool, focus: @escaping () -> Void) -> some View {
        modifier(SearchFieldAutoFocus(isModalOpen: isModalOpen, focus: focus))
    }
}

#if DEBUG
#Preview("Sample vault", traits: CanvasData.vaultLayout) {
    CanvasPreview(seed: true) { data in
        data.browser()
    }
}

#Preview("Empty vault", traits: CanvasData.vaultLayout) {
    CanvasPreview(seed: true, empty: true) { $0.browser() }
}
#endif
