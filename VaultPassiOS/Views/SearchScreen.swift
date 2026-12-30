import SwiftUI

/// Global search over the whole vault, with the Mac's operators (type:, tag:, has:…).
struct SearchScreen: View {
    @ObservedObject var vault: VaultBrowserViewModel
    @Environment(VaultCoordinator.self) private var coordinator
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var excludeQueryFromHistory = false
    @State private var confirmsClearHistory = false
    @State private var showPlaceholders = false
    @State private var suggestions: [SearchOperators.Suggestion] = []

    private var isEmptyQuery: Bool { query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var isLoaded: Bool {
        vault.isGlobalSearch && vault.searchQuery == query &&
            vault.finishedSearchGeneration == vault.searchGeneration &&
            (vault.listTask == nil || vault.list.isPartial)
    }

    var body: some View {
        let empty = isEmptyQuery
        let loaded = isLoaded
        let pending = !empty && !loaded
        List {
            if empty {
                if !vault.searchHistory.isEmpty {
                    Section {
                        RecentSearchLabels(terms: vault.recentSearchLabels, search: { query = $0 },
                                           remove: { vault.removeSearch($0) })
                        if vault.searchHistory.count > HistoryLimits.shownSearches {
                            NavigationLink {
                                AllSearchesScreen(vault: vault, search: { query = $0 })
                            } label: {
                                Label("All Searches (\(vault.searchHistory.count))", systemImage: "clock.arrow.circlepath")
                            }
                        }
                    } header: {
                        Text("Recent Searches")
                    }
                }
                let viewed = vault.recentlyViewed
                if !viewed.isEmpty {
                    Section("Recently Viewed") {
                        ForEach(viewed) { item in
                            ItemLink(vault: vault, item: item)
                                .swipeActions {
                                    Button("Remove", role: .destructive) {
                                        // Search presents one shortcut even if it belongs to both lists.
                                        if vault.recentItemIDs.contains(item.id) { vault.removeRecentlyUsed(item.id) }
                                        vault.removeViewed(item.id)
                                    }
                                    .accessibilityLabel("Remove from Recent Activity")
                                }
                        }
                    }
                }
                let recents = vault.recentItems.filter { !vault.viewedIDs.contains($0.id) }
                if !recents.isEmpty { Section("Recently Used") { ForEach(recents) { RecentlyUsedLink(vault: vault, item: $0) } } }
                Section {
                    DisclosureGroup("Search Tips") {
                        Text(SearchOperators.help).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            } else if loaded {
                ForEach(vault.list.sections) { section in
                    Section(section.letter) { ForEach(section.rows) { row in
                        NavigationLink(value: VaultRoute.item(row.id)) { ItemRow(row: row, loader: coordinator.container.faviconLoader).equatable() }
                            .contextMenu { ItemActionsMenu(vault: vault, item: row.item) }
                    } }
                }
                if vault.list.isPartial {
                    Section {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .listRowBackground(Color.clear)
                            .accessibilityLabel("Loading remaining results…")
                    }
                }
            } else if showPlaceholders {
                ForEach(0..<8, id: \.self) { index in
                    VaultSkeletonIdentity(index: index)
                        .frame(minHeight: MobileMetrics.touchTarget)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
        }
        // Keep one List. Fast hits skip skeleton layout, continuous typing starts one timer.
        .task(id: pending) {
            showPlaceholders = false
            guard pending else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard !Task.isCancelled else { return }
            showPlaceholders = true
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if !empty && loaded && vault.list.sections.isEmpty && !vault.list.isPartial {
                if vault.searchFailed {
                    ContentUnavailableView {
                        Label("Search Failed", systemImage: "exclamationmark.triangle")
                    } actions: {
                        Button("Try Again", systemImage: "arrow.clockwise") { vault.refreshItems() }
                    }
                } else if vault.list.items.isEmpty {
                    ContentUnavailableView {
                        Label("No Results", systemImage: "magnifyingglass")
                    } description: {
                        Text("Try another name, username, or website.")
                    } actions: {
                        Button("Clear Search") { query = "" }
                            .accessibilityIdentifier("search.clearQuery")
                    }
                } else {
                    ContentUnavailableView {
                        Label("No Matching Items", systemImage: "line.3.horizontal.decrease")
                    } description: {
                        Text("The filter “\(vault.listOptions.filter.title)” hides all results.")
                    } actions: { ClearFilterButton() }
                }
            }
        }
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
        // The adaptive tab bar can collapse automatic search into a second tap.
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search vault")
        .searchFocused($searchFocused)
        .onChange(of: coordinator.focusSearch, initial: true) { _, requested in
            guard requested else { return }
            coordinator.focusSearch = false
            searchFocused = true
        }
        .searchPresentationToolbarBehavior(.avoidHidingContent)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onSubmit(of: .search) {
            vault.applySettledQuery(query, excludeFromHistory: excludeQueryFromHistory)
            vault.rememberSearch()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                VaultSearchFilterMenu(query: $query, concealed: $vault.includeConcealedInSearch)
            }
            if empty && (!vault.searchHistory.isEmpty || !vault.viewedIDs.isEmpty || !vault.recentItemIDs.isEmpty) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        confirmsClearHistory = true
                    } label: {
                        Label("Clear Recent Activity", systemImage: "clock.arrow.circlepath")
                    }
                    .accessibilityIdentifier("search.clearActivity")
                }
            }
        }
        .alert("Clear recent activity?", isPresented: $confirmsClearHistory) {
            if !vault.recentItemIDs.isEmpty && (!vault.searchHistory.isEmpty || !vault.viewedIDs.isEmpty) {
                Button("Clear Searches and Recently Viewed", role: .destructive) { vault.clearSearchHistory() }
            }
            Button("Clear All Activity", role: .destructive) { vault.clearActivityHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Clear All Activity removes search, viewing, and usage history. Your vault items and their change history are kept.")
        }
        .searchSuggestions {
            if !empty {
                ForEach(suggestions) { suggestion in
                    Label(suggestion.title, systemImage: suggestion.symbol).searchCompletion(suggestion.completion)
                }
            }
        }
        .onAppear {
            if vault.itemSelection != nil { vault.itemSelection = nil }
            // Global search keeps a folder as its scope (the Mac's ⌘F in a folder); this tab
            // always searches the whole vault.
            if vault.sidebarSelection != .allItems, !vault.isGlobalSearch { vault.sidebarSelection = .allItems }
            vault.activateGlobalSearch()
            vault.applySettledQuery(query, excludeFromHistory: excludeQueryFromHistory)
        }
        .onChange(of: query) { _, query in
            if !suggestions.isEmpty { suggestions = [] }
            // Mark concealed input at once so switching modes cannot expose it in history; the
            // search itself waits for typing to pause (`.task(id: query)`), as a scan of every
            // password per keystroke is the costliest search there is.
            if query.isEmpty {
                excludeQueryFromHistory = false
                vault.applySettledQuery(query, excludeFromHistory: false)
            } else if vault.includeConcealedInSearch {
                excludeQueryFromHistory = true
            }
        }
        .onChange(of: vault.includeConcealedInSearch) { _, enabled in
            if enabled && !query.isEmpty && vault.isGlobalSearch {
                excludeQueryFromHistory = true
                vault.applySettledQuery(query, excludeFromHistory: true)
            }
        }
        .task(id: query) {
            let text = query
            if !text.isEmpty && text != vault.searchQuery {
                do { try await Task.sleep(for: .milliseconds(85)) } catch { return }
                guard !Task.isCancelled, query == text, vault.isGlobalSearch else { return }
                vault.applySettledQuery(text, excludeFromHistory: excludeQueryFromHistory)
            }
            guard text.contains(":") else { return }
            do { try await Task.sleep(for: .milliseconds(35)) } catch { return }
            guard !Task.isCancelled, query == text else { return }
            suggestions = SearchOperators.suggestions(for: text, folderNames: vault.folders.map(\.name),
                                                      tagNames: vault.tagTree.flatMap(\.allPaths))
        }
    }
}

/// The newest searches as labels: a tap searches again, a long press removes one.
private struct RecentSearchLabels: View {
    let terms: [String]
    let search: (String) -> Void
    let remove: (String) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        DetailTagLayout {
            ForEach(terms, id: \.self) { term in
                Button { search(term) } label: {
                    // A compact chip drawn inside a 44pt touch area: a 44pt-tall capsule per word
                    // read as a button bar, a 28pt button was too small to tap.
                    Text(term)
                        .font(Typography.listSubtitle)
                        .lineLimit(dynamicType.isAccessibilitySize ? 3 : 1)
                        .truncationMode(.middle)
                        .foregroundStyle(.tint)
                        .padding(.horizontal, Spacing.rowHorizontal)
                        .padding(.vertical, Spacing.rowVertical)
                        .background(.tint.opacity(0.15), in: Capsule())
                        .frame(minHeight: ControlMetrics.listRowMinHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Remove from Recent Searches", systemImage: "trash", role: .destructive) { remove(term) }
                }
                .accessibilityLabel(term)
                .accessibilityHint("Searches again")
                .accessibilityAction(named: "Remove from Recent Searches") { remove(term) }
            }
        }
        .padding(.vertical, Spacing.compact)
    }
}

/// Every kept search (up to `HistoryLimits.searches`), newest first.
private struct AllSearchesScreen: View {
    @ObservedObject var vault: VaultBrowserViewModel
    let search: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            ForEach(vault.searchHistory, id: \.self) { term in
                Button { search(term); dismiss() } label: {
                    Label {
                        Text(term).foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .swipeActions {
                    Button("Delete", role: .destructive) { vault.removeSearch(term) }
                }
            }
        }
        .overlay {
            if vault.searchHistory.isEmpty {
                ContentUnavailableView("No Recent Searches", systemImage: "clock.arrow.circlepath")
            }
        }
        .navigationTitle("All Searches")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#if DEBUG
#Preview("SearchScreen") {
    CanvasPreview(seed: true) { data in
        NavigationStack { SearchScreen(vault: data.vault) }
    }
}
#endif
