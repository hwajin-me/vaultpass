import SwiftUI

// MARK: - ItemListView

/// Middle-column list of vault items for the current sidebar category (FR-040).
///
/// Rows arrive precomputed and grouped (`VaultBrowserViewModel.listSections`), so the body
/// only lays them out. Selection is a set of IDs: one selected row drives the detail pane,
/// several enable the bulk actions (favorite, move to folder, Trash).
///
/// Keyboard: arrows move (native), Return or double-click runs the primary action (Edit),
/// Delete asks to move the selection to Trash, Escape clears the search.
struct ItemListView: View {

    let sections: [ItemListSection]
    /// Built once with `sections` (see `VaultBrowserViewModel.listRowsByID`); never per lookup.
    let rowsByID: [String: ItemListRow]
    @Binding var selection: Set<String>
    let faviconLoader: FaviconLoader
    var searchQuery: String? = nil
    var emptyTitle = "No Items"
    var emptyMessage = "No items in this category."
    var folders: [Folder] = []
    var focus: FocusState<Bool>.Binding
    var onMenuAction: ((VaultMenuAction, VaultItem) -> Void)? = nil
    /// Return or double-click on one row.
    var onPrimaryAction: ((VaultItem) -> Void)? = nil
    var onBulkFavorite: (([String], Bool) -> Void)? = nil
    var onBulkTrash: (([String]) -> Void)? = nil
    var onMoveToFolder: (([String], String?) -> Void)? = nil
    var onEscape: (() -> Void)? = nil
    /// Lets search also match concealed values; nil hides the option.
    var includeConcealed: Binding<Bool>? = nil
    /// The sidebar scope a search is limited to ("Work", "Login"); nil when it covers all items.
    var scopeTitle: String? = nil
    /// Widens an empty search to all items, keeping the query.
    var onSearchAllItems: (() -> Void)? = nil
    /// What an empty category offers to create; empty while read-only.
    var createActions: [ItemListCreateAction] = []
    /// The snapshot's identity (`ItemListSnapshot.id`): equal IDs mean the same sections, so
    /// `==` skips comparing every row. Nil compares the sections themselves.
    var listID: UUID? = nil
    var busyIDs: Set<String> = []

    @Environment(\.vaultReadOnly) private var readOnly
    @Preference(ItemListSort.descendingKey) private var sortDescending = false
    @Preference(ItemListSort.defaultsKey) private var sortField = ItemListSort.name
    @Preference(ItemListFilter.defaultsKey) private var filter = ItemListFilter.all
    @State private var pendingTrash: [String] = []

    @ViewBuilder
    private var emptyState: some View {
        switch ItemListEmptyState(searchQuery: searchQuery, scopeTitle: onSearchAllItems == nil ? nil : scopeTitle,
                                  filter: filter, canCreate: !readOnly && !createActions.isEmpty) {
        case .noResults(let query, let scope, let activeFilter):
            ContentUnavailableView {
                Label("No Results", systemImage: "magnifyingglass")
            } description: {
                Text(ItemListEmptyState.noResultsMessage(query: query, scope: scope, filter: activeFilter))
            } actions: {
                // Say what limits the search and offer the way out, keeping what was typed.
                if scope != nil, let onSearchAllItems {
                    Button("Search All Items", action: onSearchAllItems)
                }
                if activeFilter != nil {
                    Button("Show All Items") { filter = .all }
                }
            }
        case .filtered(let activeFilter):
            ContentUnavailableView {
                Label("No Matching Items", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("Nothing here matches the filter “\(activeFilter.title)”.")
            } actions: {
                Button("Show All Items") { filter = .all }
            }
        case .empty(let canCreate):
            ContentUnavailableView {
                Label(emptyTitle, systemImage: "tray")
            } description: {
                Text(emptyMessage)
            } actions: {
                if canCreate { createControl }
            }
        }
    }

    /// One action is a button ("New Card"); several share a "New Item" menu.
    @ViewBuilder
    private var createControl: some View {
        if createActions.count == 1, let only = createActions.first {
            Button(only.title, action: only.perform)
                .vaultMutationControl()
        } else {
            Menu("New Item") {
                ForEach(createActions) { action in
                    Button(action: action.perform) {
                        Label(action.title, systemImage: action.symbol).labelStyle(.titleAndIcon)
                    }
                }
            }
            .fixedSize()
            .vaultMutationControl()
        }
    }

    /// Kept for the codes list and existing tests; the list itself uses `ItemListBuilder`.
    static func groupedSections(for items: [VaultItem]) -> [(letter: String, items: [VaultItem])] {
        ItemListBuilder.sections(for: items).map { (letter: $0.letter, items: $0.rows.map(\.item)) }
    }

    var body: some View {
        Group {
            if sections.isEmpty {
                emptyState
                    .accessibilityIdentifier(AccessibilityID.ItemList.emptyState)
            } else {
                list.modifier(ListResizeLayout(enabled: rowsByID.count >= 500))
            }
        }
        // safeAreaBar (not safeAreaInset + .background(.bar)): the system fades the list under
        // the notice with the same soft scroll-edge blur as the toolbar, instead of a hard
        // opaque strip and divider.
        .safeAreaBar(edge: .top, spacing: Spacing.none) {
            if let includeConcealed, includeConcealed.wrappedValue {
                // Visible while on, so concealed values are never searched without the user knowing.
                HStack(spacing: Spacing.headerGap) {
                    Label("Searching passwords and hidden fields", systemImage: "eye.trianglebadge.exclamationmark")
                        .font(Typography.fieldLabel)
                    Spacer(minLength: Spacing.headerGap)
                    Button("Turn Off") { includeConcealed.wrappedValue = false }
                        .buttonStyle(.borderless)
                        .font(Typography.fieldLabel)
                }
                .padding(.horizontal, Spacing.rowHorizontal)
                .padding(.vertical, Spacing.small)
                .accessibilityElement(children: .combine)
            }
        }
        .toolbar {
            ToolbarItem {
                Menu {
                    Picker("Sort By", selection: $sortField) {
                        ForEach(ItemListSort.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    Picker("Order", selection: $sortDescending) {
                        Text(sortField == .name ? "A to Z" : "Newest First").tag(false)
                        Text(sortField == .name ? "Z to A" : "Oldest First").tag(true)
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Picker("Show", selection: $filter) {
                        ForEach(ItemListFilter.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Section("Search") {
                        if let includeConcealed {
                            Toggle("Include Passwords and Hidden Fields", isOn: includeConcealed)
                            Text("Results only say a hidden field matched. Turns off when VaultPass locks.")
                        }
                    }
                    Section("Search Operators") {
                        ForEach(SearchOperators.helpLines, id: \.self) { Text($0) }
                    }
                } label: {
                    Label("Sort and Filter", systemImage: filter == .all ? "arrow.up.arrow.down" : "line.3.horizontal.decrease.circle.fill")
                }
                // One symbol, no chevron: the system draws an icon-only item as a circle.
                .menuIndicator(.hidden)
                .modifier(VaultActionHover())
                .help("Sort and Filter")
            }
            .sharedBackgroundVisibility(.visible)
        }
        .alert(pendingTrash.count == 1 ? "Move to Trash?" : "Move \(pendingTrash.count) Items to Trash?",
               isPresented: Binding(get: { !pendingTrash.isEmpty }, set: { if !$0 { pendingTrash = [] } })) {
            Button("Move to Trash", role: .destructive) {
                let ids = pendingTrash
                pendingTrash = []
                onBulkTrash?(ids)
            }
            Button("Cancel", role: .cancel) { pendingTrash = [] }
        } message: {
            Text("Items in Trash can be restored until they are deleted permanently.")
        }
    }

    private var list: some View {
        List(selection: $selection) {
            // Sorted, filtered and grouped by the view model; this only lays the rows out.
            ForEach(sections) { section in
                Section {
                    // Scroll the letter with its rows so a pinned material never covers them.
                    Text(section.letter)
                        .font(Typography.listSectionLetter)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Section \(section.letter)")
                        .accessibilityAddTraits(.isHeader)
                        .lineLimit(1)
                        // Fixed like the item rows, so no row is measured differently than estimated.
                        .frame(height: ControlMetrics.listLetterMinHeight)
                        .listRowInsets(.vertical, 0)
                        .selectionDisabled()
                        .listRowSeparator(.hidden)
                    ForEach(section.rows) { row in
                        ItemRowView(row: row, faviconLoader: faviconLoader, searchQuery: searchQuery)
                            .overlay(alignment: .trailing) {
                                if busyIDs.contains(row.id) {
                                    Image(systemName: "lock.fill").accessibilityLabel("Read-only")
                                }
                            }
                            .frame(height: ControlMetrics.listRowHeight)
                            .listRowInsets(.vertical, 0)
                            .tag(row.id)
                            // Dragging a selected row carries the whole selection to a folder;
                            // dropped in another app, a single row is its website.
                            .onDrag {
                                let many = selection.contains(row.id) && selection.count > 1
                                return ItemDragPolicy.provider(itemIDs: many ? selection.sorted() : [row.id],
                                                               website: many ? nil : ItemDragPolicy.websiteURL(for: row.item))
                            }
                            .listRowSeparator(.hidden)
                            .accessibilityIdentifier(AccessibilityID.ItemList.row(row.id))
                    }
                }
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        // Estimate offscreen rows at the item height. Using the shorter letter height
        // moves the viewport when selection forces a fresh measurement.
        .environment(\.defaultMinListRowHeight, ControlMetrics.listRowHeight)
        .scrollEdgeEffectStyle(.hard, for: .top)
        .focused(focus)
        .contextMenu(forSelectionType: String.self) { ids in
            contextMenu(for: ids)
        } primaryAction: { ids in
            let readOnly = self.readOnly || !ids.isDisjoint(with: busyIDs)
        if ids.count == 1, let id = ids.first, let row = rowsByID[id] { onPrimaryAction?(row.item) }
        }
        .onDeleteCommand {
            guard !readOnly, !selection.isEmpty else { return }
            pendingTrash = Array(selection)
        }
        .onExitCommand { onEscape?() }
        .accessibilityLabel("Items")
    }

    @ViewBuilder
    private func contextMenu(for ids: Set<String>) -> some View {
        if ids.count == 1, let id = ids.first, let row = rowsByID[id] {
            VaultItemActions(item: row.item, readOnly: readOnly, permissions: row.permissions) { action in
                onMenuAction?(action, row.item)
            }
            if !readOnly, !folders.isEmpty, row.item.organizationId == nil { moveMenu(ids: [id]) }
        } else if ids.count > 1 {
            let items = ids.compactMap { rowsByID[$0]?.item }
            Button("Add to Favorites", systemImage: "star") { onBulkFavorite?(Array(ids), true) }
                .disabled(readOnly || items.allSatisfy(\.isFavorite))
            Button("Remove from Favorites", systemImage: "star.slash") { onBulkFavorite?(Array(ids), false) }
                .disabled(readOnly || !items.contains(where: \.isFavorite))
            if !readOnly, !folders.isEmpty {
                // Organization items live in collections, not folders.
                moveMenu(ids: items.filter { $0.organizationId == nil }.map(\.id))
            }
            Divider()
            let deletable = ids.filter { rowsByID[$0]?.permissions.delete ?? false }
            Button("Move \(ids.count) Items to Trash", systemImage: "trash", role: .destructive) {
                pendingTrash = Array(ids)
            }
            .disabled(readOnly || deletable.isEmpty)
            if deletable.count < ids.count {
                Label("\(ids.count - deletable.count) in a read-only collection", systemImage: "lock").disabled(true)
            }
        }
    }

    @ViewBuilder
    private func moveMenu(ids: [String]) -> some View {
        Menu("Move to Folder", systemImage: "folder") {
            Button("No Folder") { onMoveToFolder?(ids, nil) }
            Divider()
            ForEach(folders) { folder in
                Button(folder.name, systemImage: ItemArrangement.shared.folderSymbol(folder.id)) { onMoveToFolder?(ids, folder.id) }
            }
        }
        .disabled(ids.isEmpty)
    }
}

// MARK: - Empty states

/// Something an empty list offers to create.
struct ItemListCreateAction: Identifiable {
    let title: String
    let symbol: String
    let perform: () -> Void
    var id: String { title }
}

/// Which empty state the list shows. Decided apart from the view so the rules are testable.
nonisolated enum ItemListEmptyState: Equatable {
    /// A search found nothing; `scope` and `filter` are what limited it (nil when not limited).
    case noResults(query: String, scope: String?, filter: ItemListFilter?)
    /// No search, but the list filter hides everything here.
    case filtered(ItemListFilter)
    /// Nothing in this category at all.
    case empty(canCreate: Bool)

    init(searchQuery: String?, scopeTitle: String?, filter: ItemListFilter, canCreate: Bool) {
        let activeFilter = filter == .all ? nil : filter
        if let searchQuery {
            self = .noResults(query: searchQuery, scope: scopeTitle, filter: activeFilter)
        } else if let activeFilter {
            self = .filtered(activeFilter)
        } else {
            self = .empty(canCreate: canCreate)
        }
    }

    static func noResultsMessage(query: String, scope: String?, filter: ItemListFilter?) -> String {
        var limits: [String] = []
        if let scope { limits.append("in “\(scope)”") }
        if let filter { limits.append("with the filter “\(filter.title)”") }
        guard !limits.isEmpty else {
            return "No items match “\(query)”. Narrow or widen with operators such as type:login, has:otp or is:favorite."
        }
        return "No items \(limits.joined(separator: " ")) match “\(query)”."
    }
}

extension ItemListView: Equatable {
    /// Lets the browser skip this list when an unrelated property of its view model changes
    /// ("Copied", the sync label, verification state…). Closures are ignored: they call into the
    /// view model, a stable reference, and read its current state when they run.
    nonisolated static func == (lhs: ItemListView, rhs: ItemListView) -> Bool {
        MainActor.assumeIsolated {
            let sameList = if let left = lhs.listID, let right = rhs.listID { left == right }
                           else { lhs.sections == rhs.sections }
            return sameList && lhs.selection == rhs.selection && lhs.searchQuery == rhs.searchQuery
                && lhs.emptyTitle == rhs.emptyTitle && lhs.emptyMessage == rhs.emptyMessage
                && lhs.folders == rhs.folders && lhs.scopeTitle == rhs.scopeTitle
                && lhs.includeConcealed?.wrappedValue == rhs.includeConcealed?.wrappedValue
                && lhs.createActions.map(\.title) == rhs.createActions.map(\.title)
                && (lhs.onMenuAction == nil) == (rhs.onMenuAction == nil)
                && lhs.faviconLoader === rhs.faviconLoader
        }
    }
}


/// Keep the same native List and selection while the split divider moves. Relayout of
/// thousands of rows can take longer than a frame, so coalesce rapid width changes.
private struct ListResizeLayout: ViewModifier {
    let enabled: Bool
    @State private var settledWidth: CGFloat?

    func body(content: Content) -> some View {
        GeometryReader { viewport in
            let width = viewport.size.width
            content
                .frame(width: enabled ? settledWidth ?? width : width, height: viewport.size.height)
                .task(id: width) {
                    guard enabled, width > 0 else { return }
                    if settledWidth != nil {
                        do { try await Task.sleep(for: .milliseconds(100)) }
                        catch { return }
                    }
                    settledWidth = width
                }
        }
        .clipped()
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
