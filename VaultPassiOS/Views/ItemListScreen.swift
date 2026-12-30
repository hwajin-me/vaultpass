import SwiftUI
import Combine

/// The Items tab: everything, narrowed with the category menu in the title.
struct ItemsScreen: View {
    @ObservedObject var vault: VaultBrowserViewModel
    @State private var selection: SidebarSelection = .allItems

    private var choices: [SidebarSelection] {
        [.allItems, .favorites, .verificationCodes, .passkeys] + ItemType.allCases.map(SidebarSelection.type)
            + ItemTemplate.allCases.map(SidebarSelection.template).filter { (vault.itemCounts[$0] ?? 0) > 0 }
    }

    var body: some View {
        ItemListScreen(vault: vault, selection: selection, tab: .items)
            .toolbarTitleMenu {
                Picker("Category", selection: $selection) {
                    ForEach(choices.filter { $0 == .allItems || vault.showsInSidebar($0) }, id: \.self) { Text($0.displayName).tag($0) }
                }
            }
            .toolbar { ToolbarItem(placement: .topBarLeading) { AccountMenu() } }
            .navigationBarTitleDisplayMode(.inline)
    }
}

/// One vault list: a category, folder, collection, tag, Codes, Archive or Trash.
struct ItemListScreen: View {
    @ObservedObject var vault: VaultBrowserViewModel
    let selection: SidebarSelection
    let tab: VaultCoordinator.Tab
    @Environment(VaultCoordinator.self) private var coordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editMode = EditMode.inactive
    @State private var selected: Set<String> = []
    @State private var mergePresented = false

    private var isTrash: Bool { selection == .trash }

    private var title: String {
        switch selection {
        case .folder(let id): vault.folders.first { $0.id == id }?.name ?? "Folder"
        case .collection(let id): vault.collections.first { $0.id == id }?.name ?? "Collection"
        case .organization(let id): vault.organizations.first { $0.id == id }?.name ?? "Organization"
        default: selection.displayName
        }
    }

    var body: some View {
        VStack(spacing: 0) { content }
            .accessibilityIdentifier(selection == .passkeys
                ? (vault.list.items.isEmpty ? AccessibilityID.Passkeys.emptyState : AccessibilityID.Passkeys.list)
                : "itemList.list")
            .sheet(isPresented: $mergePresented) {
                MergeItemsSheet(model: vault, items: vault.list.visibleSelection(selected))
            }
            .navigationTitle(editMode.isEditing ? "\(selected.count) Selected" : title)
            .toolbar { toolbar }
            .toolbar(editMode.isEditing ? .hidden : .automatic, for: .tabBar)
            .environment(\.editMode, $editMode)
            .onAppear(perform: activate)
            .onChange(of: coordinator.trashConfirmation) {
                if coordinator.tab == tab && editMode.isEditing { stopSelecting() }
            }
            .onChange(of: selection) { stopSelecting(); activate() }
            .onReceive(vault.$list) { snapshot in
                if !snapshot.isPartial && !selected.isEmpty { selected = selected.filter { snapshot.rowsByID[$0] != nil } }
            }
    }

    /// The view model holds one list at a time; the screen that is showing claims it.
    private func activate() {
        // A filter can replace a hidden tab’s empty state with its list while Search is active.
        guard coordinator.tab == tab else { return }
        if vault.isGlobalSearch { vault.deactivateGlobalSearch(restoreSelection: false) }
        if vault.itemSelection != nil { vault.itemSelection = nil }
        if vault.sidebarSelection != selection { vault.sidebarSelection = selection }
        else if vault.list.pane != selection { vault.refreshItems() }
    }

    @ViewBuilder private var content: some View {
        if vault.list.pane != selection {
            Group {
                if vault.isListLoadingDelayed { VaultListSkeleton(showsCodes: selection == .verificationCodes) }
                else { Color.clear }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vault.list.pane == .verificationCodes {
            CodesList(vault: vault, codes: coordinator.container.makeTOTPCodesViewModel)
        } else if vault.list.sections.isEmpty && !vault.list.isPartial {
            empty
        } else {
            List(selection: editMode.isEditing ? $selected : nil) {
                if isTrash {
                    TrashNotice(message: "Items in Trash can be restored until they are deleted permanently.")
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .selectionDisabled()
                        .deleteDisabled(true)
                }
                ForEach(vault.list.sections) { section in
                    Section {
                        ForEach(section.rows) { row in
                            NavigationLink(value: VaultRoute.item(row.id)) {
                                ItemRow(row: row, loader: coordinator.container.faviconLoader).equatable()
                                if vault.busy(row.id) {
                                    Label("Read-only", systemImage: "lock.fill").font(Typography.utility)
                                }
                            }
                                .listRowInsets(EdgeInsets(top: Spacing.cardTop, leading: Spacing.pageMargin,
                                                          bottom: Spacing.cardBottom, trailing: Spacing.pageMargin))
                                .modifier(ItemRowActions(vault: vault, row: row, readOnly: vault.isReadOnly || vault.busy(row.id)))
                                .tag(row.id)
                        }
                    } header: { Text(section.letter).accessibilityAddTraits(.isHeader) }
                }
            }
            .listStyle(.plain)
            .disabled(vault.list.pane != selection || vault.isGlobalSearch)
            .refreshable { await vault.syncNow() }
        }
    }

    private var empty: some View {
        ScrollView {
            ContentUnavailableView {
                Label(emptyText.0, systemImage: vault.listOptions.filter == .all ? "tray" : "line.3.horizontal.decrease")
            } description: { Text(emptyText.1) } actions: {
                if vault.listOptions.filter != .all { ClearFilterButton() }
            }
            .containerRelativeFrame(.vertical)
        }
        .refreshable { await vault.syncNow() }
    }

    private var emptyText: (String, String) {
        if vault.listOptions.filter != .all { return ("No Matching Items", "No item here matches the filter “\(vault.listOptions.filter.title)”.") }
        return switch selection {
        case .passkeys: ("No Passkeys", "Items with passkeys appear here after you create a passkey on a website.")
        case .favorites: ("No Favorites", "Items you add to Favorites appear here.")
        case .folder: ("Empty Folder", "Select items in a list and choose Move to Folder.")
        case .collection, .organization: ("No Items", "Nothing in this collection is shared with you.")
        case .archive: ("No Archived Items", "Archive items you want to keep but no longer use. They stay out of search, Security Check and AutoFill.")
        case .trash: ("Trash Is Empty", "Deleted items appear here.")
        default: ("No Items", "Items you add appear here.")
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if editMode.isEditing {
            ToolbarItemGroup(placement: .topBarTrailing) {
                let all = !selected.isEmpty && selected.count == vault.list.rowsByID.count
                Button(all ? "Deselect All" : "Select All") {
                    selected = all ? [] : Set(vault.list.rowsByID.keys)
                }
                .disabled(vault.list.isPartial || vault.list.pane != selection || vault.isGlobalSearch)
                Button("Done") { stopSelecting() }
            }
            ToolbarItemGroup(placement: .bottomBar) { bulkActions }
        } else {
            if isTrash {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Empty Trash", role: .destructive) { coordinator.deletionPending = .everything }
                        .disabled(vault.trashCount == 0).vaultMutationControl()
                }
            } else if selection != .archive, selection != .verificationCodes {
                ToolbarItem(placement: .topBarTrailing) { NewItemButton() }
            }
            if selection != .verificationCodes {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Sort and Filter", systemImage: "ellipsis") {
                        Button("Select Items", systemImage: "checkmark.circle") { withAnimation(reduceMotion ? nil : .default) { editMode = .active } }
                            .disabled(vault.isReadOnly || vault.list.rowsByID.isEmpty || vault.list.pane != selection || vault.isGlobalSearch)
                        ListOptionsMenu()
                    }
                }
            }
        }
    }

    @ViewBuilder private var bulkActions: some View {
        let items = vault.list.visibleSelection(selected)
        let ids = items.map(\.id)
        let movable = items.filter { $0.organizationId == nil }.map(\.id)
        Group {
            if isTrash {
                Button("Restore") { Task { await vault.restore(ids: ids) }; stopSelecting() }
                Spacer()
                Button("Delete", role: .destructive) { coordinator.deletionPending = .items(ids) }
            } else {
                if items.count >= 2 {
                    let reason = vault.mergeReason(items)
                    Button("Merge Items…", systemImage: "arrow.triangle.merge") { mergePresented = true }
                        .disabled(reason != nil)
                        .accessibilityHint(reason ?? "Choose the item to keep")
                }
                let addsFavorite = items.contains { !$0.isFavorite }
                Button(addsFavorite ? "Add to Favorites" : "Remove from Favorites", systemImage: addsFavorite ? "star" : "star.slash") {
                    Task { await vault.setFavorite(addsFavorite, ids: ids) }
                    stopSelecting()
                }
                Spacer()
                Menu("Move to Folder", systemImage: "folder") {
                    // Organization items live in collections, not in personal folders.
                    Button("No Folder") { vault.moveItemsToFolder(itemIds: movable, folderId: nil); stopSelecting() }
                    ForEach(vault.folders) { folder in
                        Button(folder.name) { vault.moveItemsToFolder(itemIds: movable, folderId: folder.id); stopSelecting() }
                    }
                }
                .disabled(movable.isEmpty)
                Spacer()
                Button("Move to Trash", systemImage: "trash", role: .destructive) { coordinator.trashPending = ids }
                    .accessibilityIdentifier("bulk.trash")
            }
        }
        .disabled(ids.isEmpty || ids.contains(where: vault.busy) || vault.isReadOnly || vault.list.pane != selection || vault.isGlobalSearch || vault.list.isPartial)
    }

    private func stopSelecting() {
        selected = []
        withAnimation(reduceMotion ? nil : .default) { editMode = .inactive }
    }
}

/// Sort and filter choices; the same synced settings as the Mac list.
private struct ListOptionsMenu: View {
    @Preference(ItemListSort.defaultsKey) private var sort = ItemListSort.name
    @Preference(ItemListSort.descendingKey) private var descending = false
    @Preference(ItemListFilter.defaultsKey) private var filter = ItemListFilter.all

    var body: some View {
        Picker("Sort By", selection: $sort) { ForEach(ItemListSort.allCases) { Text($0.title).tag($0) } }
        Picker("Order", selection: $descending) {
            Text(sort == .name ? "A to Z" : "Newest First").tag(false)
            Text(sort == .name ? "Z to A" : "Oldest First").tag(true)
        }
        Picker("Show", selection: $filter) { ForEach(ItemListFilter.allCases) { Text($0.title).tag($0) } }
            .pickerStyle(.menu)
    }
}

struct ClearFilterButton: View {
    @Preference(ItemListFilter.defaultsKey) private var filter = ItemListFilter.all
    var body: some View { Button("Show All Items") { filter = .all } }
}

// MARK: - Rows

/// Icon, name and subtitle at touch size.
struct ItemRow: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.loader === rhs.loader && lhs.row == rhs.row
    }

    let row: ItemListRow
    let loader: FaviconLoader

    var body: some View {
        HStack(spacing: MobileMetrics.rowGap) {
            VaultItemIcon(row: row, faviconLoader: loader, size: MobileMetrics.listIcon)
                .clipShape(.rect(cornerRadius: MobileMetrics.listIcon / 4, style: .continuous))
            VStack(alignment: .leading, spacing: MobileMetrics.labelGap) {
                Text(row.name.isEmpty ? "Untitled" : row.name).font(Typography.listTitle).lineLimit(1)
                if let detail = row.matchSummary ?? row.subtitle, !detail.isEmpty {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if row.item.isFavorite {
                Image(systemName: "star.fill").imageScale(.small).foregroundStyle(.orange).accessibilityLabel("Favorite")
            }
        }
        .frame(minHeight: MobileMetrics.touchTarget)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A row outside the main list (Home), built from an item.
struct ItemLink: View {
    @ObservedObject var vault: VaultBrowserViewModel
    let item: VaultItem
    @Environment(VaultCoordinator.self) private var coordinator

    var body: some View {
        NavigationLink(value: VaultRoute.item(item.id)) {
            ItemRow(row: ItemListRow(item: item, orgName: nil), loader: coordinator.container.faviconLoader)
        }
        .contextMenu { ItemActionsMenu(vault: vault, item: item) }
    }
}

/// Removing a shortcut never deletes the underlying vault item.
struct RecentlyUsedLink: View {
    let vault: VaultBrowserViewModel
    let item: VaultItem

    var body: some View {
        ItemLink(vault: vault, item: item)
            .swipeActions {
                Button("Remove", systemImage: "clock.badge.xmark", role: .destructive) {
                    vault.removeRecentlyUsed(item.id)
                }
                .accessibilityLabel("Remove from Recently Used")
            }
    }
}

struct ItemActionsMenu: View {
    @ObservedObject var vault: VaultBrowserViewModel
    let item: VaultItem
    @Environment(VaultCoordinator.self) private var coordinator

    var body: some View {
        VaultItemActions(item: item, readOnly: vault.isReadOnly, permissions: vault.permissions(for: item)) {
            coordinator.perform($0, on: item)
        }
        if item.isDeleted {
            Button("Delete Permanently…", systemImage: "trash", role: .destructive) { coordinator.deletionPending = .items([item.id]) }
                .disabled(vault.isReadOnly || !vault.permissions(for: item).delete)
        }
    }
}

/// Swipes and the touch-and-hold menu of a list row.
private struct ItemRowActions: ViewModifier {
    // The list observes the model once. Opening an item should not invalidate
    // every swipe action when selection and recent history change.
    let vault: VaultBrowserViewModel
    let row: ItemListRow
    let readOnly: Bool
    @Environment(VaultCoordinator.self) private var coordinator

    private var item: VaultItem { row.item }

    func body(content: Content) -> some View {
        content
            .contextMenu { ItemActionsMenu(vault: vault, item: item) }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if item.isDeleted {
                    Button(role: .destructive) { coordinator.deletionPending = .items([item.id]) } label: {
                        Image(systemName: "trash").accessibilityLabel("Delete")
                    }
                    .disabled(readOnly || !row.permissions.delete)
                } else {
                    Button(action: { coordinator.perform(.trash, on: item) }) {
                        Image(systemName: "trash").accessibilityLabel("Trash")
                    }
                    .tint(.red).disabled(readOnly || !row.permissions.delete)
                }
            }
            .swipeActions(edge: .leading) {
                if item.isDeleted {
                    Button(action: { coordinator.perform(.restore, on: item) }) {
                        Image(systemName: "arrow.uturn.backward").accessibilityLabel("Restore")
                    }
                    .tint(.blue).disabled(readOnly || !row.permissions.restore)
                } else {
                    if case .login(let login) = item.content, login.password?.isEmpty == false, row.permissions.viewSecrets {
                        Button(action: { coordinator.perform(.password, on: item) }) {
                            Image(systemName: "key").accessibilityLabel("Copy Password")
                        }.tint(.blue)
                    }
                    Button { coordinator.perform(.favorite, on: item) } label: {
                        Image(systemName: item.isFavorite ? "star.slash" : "star")
                            .accessibilityLabel(item.isFavorite ? "Unfavorite" : "Favorite")
                    }
                    .tint(.orange).disabled(readOnly)
                }
            }
    }
}

// MARK: - Codes

/// During a flick, collect row appearances without invalidating the entire list
/// for every individual ID. No item content or code is retained here.
@MainActor
final class CodeRowVisibility: ObservableObject {
    @Published private(set) var settled: [String] = []
    private var pending: Set<String> = []
    private var flush: Task<Void, Never>?
    private var deadline = ContinuousClock.now

    func update(_ id: String, visible: Bool) {
        if visible {
            guard pending.insert(id).inserted else { return }
        } else {
            guard pending.remove(id) != nil else { return }
        }
        deadline = .now + .milliseconds(100)
        guard flush == nil else { return }
        flush = Task { [weak self] in
            while let next = self?.deadline, next > .now {
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            let ids = self.pending.sorted()
            if ids != self.settled { self.settled = ids }
            self.flush = nil
        }
    }

    func reset() {
        flush?.cancel()
        flush = nil
        pending.removeAll()
        if !settled.isEmpty { settled = [] }
    }
}

// Own both publishers without subscribing the List to every visible-set or code change.
@MainActor
private final class CodesSession: ObservableObject {
    let codes: TOTPCodesViewModel
    let visibility = CodeRowVisibility()
    init(_ codes: TOTPCodesViewModel) { self.codes = codes }
}

private struct CodesList: View {
    @ObservedObject var vault: VaultBrowserViewModel
    @StateObject private var session: CodesSession
    @Environment(VaultCoordinator.self) private var coordinator

    init(vault: VaultBrowserViewModel, codes: @escaping () -> TOTPCodesViewModel) {
        self.vault = vault
        _session = StateObject(wrappedValue: CodesSession(codes()))
    }

    var body: some View {
        Group {
            if vault.list.items.isEmpty {
                ContentUnavailableView("No Codes", systemImage: "clock",
                                       description: Text("Logins with a one-time code setup key appear here. Scan a setup QR code in a login’s editor."))
            } else {
                List {
                    ForEach(vault.list.sections) { section in
                        ForEach(section.rows) { row in
                            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                                NavigationLink(value: VaultRoute.item(row.id)) { ItemRow(row: row, loader: coordinator.container.faviconLoader).equatable() }
                                CodeValue(row: row, vault: vault, codes: session.codes, slot: session.codes.slot(for: row.id))
                            }
                            .onAppear { session.visibility.update(row.id, visible: true) }
                            .onDisappear { session.visibility.update(row.id, visible: false) }
                        }
                    }
                }
                .listStyle(.plain)
                .refreshable { await vault.syncNow() }
            }
        }
        .background {
            CodeTracking(vault: vault, visibility: session.visibility, codes: session.codes)
        }
    }
}

private struct CodeTracking: View {
    @ObservedObject var vault: VaultBrowserViewModel
    @ObservedObject var visibility: CodeRowVisibility
    let codes: TOTPCodesViewModel
    @Environment(\.scenePhase) private var phase

    /// Re-prompt items and hidden-password collections never get a code in the list.
    private var tracked: [VaultItem] {
        visibility.settled.compactMap { vault.list.rowsByID[$0] }
            .filter { $0.permissions.viewSecrets && $0.item.reprompt == 0 }.map(\.item)
    }

    var body: some View {
        let items = tracked
        Color.clear
            .allowsHitTesting(false)
            .task(id: items) {
                guard !Task.isCancelled else { return }
                codes.setVisible(phase == .active, items: items)
            }
            // `.inactive` (Control Center, a Face ID prompt) keeps the codes: clearing them there
            // blanked every row and regenerated them all on return. The privacy cover and
            // auto-lock already protect a backgrounded app.
            .onChange(of: phase) { _, phase in
                guard phase != .inactive else { return }
                codes.setVisible(phase == .active, items: items)
            }
            .onDisappear { visibility.reset(); codes.stop() }
    }
}

private struct CodeValue: View {
    let row: ItemListRow
    let vault: VaultBrowserViewModel
    /// Not observed: a new code for another row must not redraw this one. `slot` is.
    let codes: TOTPCodesViewModel
    let slot: TOTPCodeSlot

    var body: some View {
        if !row.permissions.viewSecrets {
            Label(ItemPermissions.hiddenSecretsReason, systemImage: "eye.slash").font(.footnote).foregroundStyle(.secondary)
        } else if row.item.reprompt != 0 {
            Label("Open the item and verify to see its code", systemImage: "lock").font(.footnote).foregroundStyle(.secondary)
        } else if slot.state == .unavailable {
            Label("Code unavailable. Edit the login to enter its setup key again.", systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(.secondary)
        } else if let state = slot.state {
            TOTPCodeRowView(itemId: row.id, name: row.name, state: state, showsName: false, showsCountdown: true,
                            currentCopyValue: { await codes.currentCopyValue(for: row.id) },
                            onCopy: { vault.copy($0, label: VaultMenuAction.code.copiedLabel, itemID: row.id) })
        } else {
            CodeRowSkeleton()
        }
    }
}

#if DEBUG
#Preview("ItemsScreen") {
    CanvasPreview(seed: true) { data in
        NavigationStack { ItemsScreen(vault: data.vault) }
    }
}
#endif
