import SwiftUI

/// Home: favorites as tiles, recently used items, then categories, folders, collections and
/// tags. Counts and order come from the same view model as the Mac sidebar.
struct HomeScreen: View {
    @ObservedObject var vault: VaultBrowserViewModel
    @ObservedObject var sends: SendListViewModel
    @Environment(VaultCoordinator.self) private var coordinator
    @State private var namePrompt: NamePrompt?
    @State private var name = ""
    @State private var deleting: Deletion?
    @State private var expandedTags: Set<String> = []
    @State private var showsMoreCategories = false

    private enum NamePrompt { case newFolder, newCollection(Organization), rename(SidebarRename)
        var title: String {
            switch self {
            case .newFolder: "New Folder"
            case .rename(let target): target.title
            case .newCollection: "New Collection"
            }
        }
    }
    private enum Deletion { case folder(Folder), collection(OrgCollection)
        var name: String { switch self { case .folder(let f): f.name; case .collection(let c): c.name } }
        var noun: String { if case .folder = self { "Folder" } else { "Collection" } }
    }

    var body: some View {
        List {
            if vault.showsInSidebar(.favorites), !vault.homeFavorites.isEmpty {
                favoritesSection(vault.homeFavorites)
            }
            let recents = Array(vault.recentItems.prefix(5))
            if !recents.isEmpty {
                Section("Recently Used") { ForEach(recents) { RecentlyUsedLink(vault: vault, item: $0) } }
            }
            categories
            folders
            ForEach(vault.organizations) { organization in collections(of: organization) }
            if !vault.tagTree.isEmpty, vault.showsInSidebar(.tag("")) {
                Section("Tags") { ForEach(vault.tagTree) { TagRow(node: $0, expanded: $expandedTags) } }
            }
            more
        }
        .listStyle(.insetGrouped)
        .refreshable { await vault.syncNow() }
        .navigationTitle("Home")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { AccountMenu() }
            ToolbarItem(placement: .topBarTrailing) { NewItemButton() }
        }
        .sheet(item: $iconFolder) { FolderIconPicker(folder: $0) }
        .alert(namePrompt?.title ?? "", isPresented: Binding(get: { namePrompt != nil }, set: { if !$0 { namePrompt = nil } }),
               presenting: namePrompt) { prompt in
            TextField("Name", text: $name)
            Button("Save") { save(prompt) }
                .disabled(vault.isReadOnly || validName(prompt) == nil)
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            if case .newFolder = prompt { Text("Use / to nest a folder, for example Social/Forums.") }
        }
        .alert("Delete \(deleting?.noun ?? "")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { target in
            Button("Delete", role: .destructive) {
                switch target {
                case .folder(let folder): vault.deleteFolder(id: folder.id)
                case .collection(let collection): vault.deleteCollection(id: collection.id, organizationId: collection.organizationId)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("“\($0.name)” is deleted. Its items stay in the vault.") }
    }

    private func favoritesSection(_ favorites: [VaultItem]) -> some View {
        Section {
            ScrollView(.horizontal) {
                LazyHStack(spacing: MobileMetrics.rowGap) {
                    ForEach(favorites) { item in
                        Button { coordinator.push(.item(item.id)) } label: { FavoriteTile(item: item, loader: coordinator.container.faviconLoader) }
                            .buttonStyle(.plain)
                            .contextMenu { ItemActionsMenu(vault: vault, item: item) }
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
            .scrollClipDisabled()
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } header: {
            NavigationLink(value: VaultRoute.list(.favorites)) {
                HStack {
                    Text("Favorites")
                    Spacer()
                    Text(favorites.count, format: .number).monospacedDigit()
                    Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                }
                .frame(minHeight: MobileMetrics.touchTarget)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("All Favorites")
            .accessibilityValue(Text(favorites.count, format: .number))
            .accessibilityIdentifier("home.allFavorites")
        }
    }

    private var categories: some View {
        Section("Categories") {
            CategoryRow(title: "All Items", symbol: "square.grid.2x2", selection: .allItems, count: count(.allItems))
            if vault.showsInSidebar(.verificationCodes) {
                CategoryRow(title: "Codes", symbol: "clock", selection: .verificationCodes, count: count(.verificationCodes))
            }
            if vault.showsInSidebar(.passkeys) {
                CategoryRow(title: "Passkeys", symbol: "person.badge.key", selection: .passkeys, count: count(.passkeys))
                    .accessibilityIdentifier(AccessibilityID.Passkeys.sidebarRow)
            }
            ForEach(ItemType.allCases.filter { vault.showsInSidebar(.type($0)) }) { type in
                CategoryRow(title: type.displayName, symbol: type.sfSymbol, selection: .type(type), count: count(.type(type)))
            }
            let templates = ItemTemplate.allCases.filter { vault.showsInSidebar(.template($0)) && count(.template($0)) > 0 }
            if !templates.isEmpty {
                DisclosureGroup("More Categories", isExpanded: $showsMoreCategories) {
                    ForEach(templates, id: \.rawValue) { template in
                        CategoryRow(title: template.title, symbol: template.symbol, selection: .template(template), count: count(.template(template)))
                    }
                }
            }
        }
    }

    @State private var iconFolder: Folder?

    private var folders: some View {
        Section {
            ForEach(vault.folders) { folder in
                managedRow(title: folder.name, symbol: ItemArrangement.shared.folderSymbol(folder.id),
                           selection: .folder(folder.id)) {
                    Button("Rename…", systemImage: "pencil") { ask(.rename(.folder(folder))) }
                        .disabled(vault.isReadOnly)
                    Button("Change Icon…", systemImage: "square.grid.2x2") { iconFolder = folder }
                    Button("Delete…", systemImage: "trash", role: .destructive) { deleting = .folder(folder) }
                        .disabled(vault.isReadOnly)
                }
            }
            Button("New Folder", systemImage: "folder.badge.plus") { ask(.newFolder) }.disabled(vault.isReadOnly)
        } header: { Text("Folders") }
    }

    private func collections(of organization: Organization) -> some View {
        Section {
            CategoryRow(title: "All of \(organization.name)", symbol: "building.2", selection: .organization(organization.id),
                        count: count(.organization(organization.id)))
            ForEach(vault.homeCollections[organization.id] ?? []) { collection in
                managedRow(title: collection.name, symbol: "tray.full", selection: .collection(collection.id)) {
                    Button("Rename…", systemImage: "pencil") { ask(.rename(.collection(collection))) }
                        .disabled(vault.isReadOnly || !organization.canEdit(collection))
                    Button("Delete…", systemImage: "trash", role: .destructive) { deleting = .collection(collection) }
                        .disabled(vault.isReadOnly || !organization.canDelete(collection))
                }
            }
            if organization.canCreateCollections {
                Button("New Collection", systemImage: "plus") { ask(.newCollection(organization)) }.disabled(vault.isReadOnly)
            }
        } header: {
            HStack {
                Text(organization.name)
                Spacer()
                if organization.role == .owner, !vault.isReadOnly,
                   let url = OrganizationWebAction.edit(organization).url(vault.organizationWebVault?()) {
                    Menu {
                        Link("Edit Organization in Web Vault…", destination: url)
                        Link("Delete Organization in Web Vault…", destination: url)
                    } label: {
                        Label("Manage Organization", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
        }
    }

    private var more: some View {
        Section("More") {
            NavigationLink(value: VaultRoute.generator) { CategoryLabel(title: "Password Generator", symbol: "wand.and.stars", tint: .indigo) }
            if sends.isAvailable {
                NavigationLink(value: VaultRoute.sends) { CategoryLabel(title: "Sends", symbol: "paperplane", tint: .blue) }
            }
            if vault.isArchiveAvailable { CategoryRow(title: "Archive", symbol: "archivebox", selection: .archive, count: count(.archive)) }
            CategoryRow(title: "Trash", symbol: "trash", selection: .trash, count: count(.trash))
        }
    }

    private func count(_ selection: SidebarSelection) -> Int { vault.itemCounts[selection] ?? 0 }

    private func managedRow<Actions: View>(title: String, symbol: String, selection: SidebarSelection,
                                           @ViewBuilder actions: () -> Actions) -> some View {
        HStack {
            CategoryRow(title: title, symbol: symbol, selection: selection, count: count(selection))
                .contextMenu(menuItems: actions)
            Menu(content: actions) {
                Image(systemName: "ellipsis.circle")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Actions for \(title)")
        }
    }

    private func ask(_ prompt: NamePrompt) {
        if case .rename(let target) = prompt { name = target.initialName } else { name = "" }
        namePrompt = prompt
    }

    private func validName(_ prompt: NamePrompt) -> String? {
        if case .rename(let target) = prompt { return target.validated(name) }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func save(_ prompt: NamePrompt) {
        guard let name = validName(prompt) else { return }
        switch prompt {
        case .newFolder: vault.createFolder(name: name)
        case .rename(.folder(let folder)): vault.renameFolder(id: folder.id, name: name)
        case .newCollection(let organization): vault.createCollection(name: name, organizationId: organization.id)
        case .rename(.collection(let collection)):
            vault.renameCollection(id: collection.id, organizationId: collection.organizationId, name: name)
        }
    }
}

// MARK: - Rows

struct CategoryLabel: View {
    let title: String
    let symbol: String
    var tint: Color = .accentColor

    var body: some View {
        Label { Text(title).foregroundStyle(.primary) } icon: { Image(systemName: symbol).foregroundStyle(tint) }
    }
}

private struct CategoryRow: View {
    let title: String
    let symbol: String
    let selection: SidebarSelection
    let count: Int

    var body: some View {
        NavigationLink(value: VaultRoute.list(selection)) {
            CategoryLabel(title: title, symbol: symbol, tint: SidebarIconTint.color(for: selection) ?? AccentStyle.text)
                .sidebarCount(count)
        }
    }
}

/// Tags nested with "/" open like folders.
private struct TagRow: View {
    let node: ItemTagNode
    @Binding var expanded: Set<String>

    var body: some View {
        if node.children.isEmpty { row } else {
            DisclosureGroup(isExpanded: Binding(get: { expanded.contains(node.id) },
                                                set: { if $0 { expanded.insert(node.id) } else { expanded.remove(node.id) } })) {
                ForEach(node.children) { TagRow(node: $0, expanded: $expanded) }
            } label: { row }
        }
    }

    private var row: some View {
        CategoryRow(title: node.name, symbol: "tag", selection: .tag(node.path), count: node.count)
            .accessibilityLabel("Tag \(node.path)")
    }
}

private struct FavoriteTile: View {
    let item: VaultItem
    let loader: FaviconLoader
    @ScaledMetric private var width = MobileMetrics.tileHeight * 1.15

    var body: some View {
        VStack(spacing: Spacing.headerGap) {
            VaultItemIcon(row: ItemListRow(item: item, orgName: nil), faviconLoader: loader, size: MobileMetrics.listIcon)
                .clipShape(.rect(cornerRadius: MobileMetrics.listIcon / 4, style: .continuous))
            Text(item.name).font(.caption).lineLimit(1)
        }
        .padding(.horizontal, Spacing.headerGap)
        .frame(width: width)
        .frame(minHeight: MobileMetrics.tileHeight)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: MobileMetrics.cardCorner, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.name)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Toolbar

/// The account avatar, top left as in 1Password: switch, add and lock.
struct AccountMenu: View {
    @Environment(AccountSwitcherModel.self) private var accounts
    @Environment(VaultCoordinator.self) private var coordinator

    var body: some View {
        Menu {
            if let active = accounts.active { Section(active.emailAndServer) {} }
            ForEach(accounts.others) { other in
                Button { accounts.onSwitch(other.id) } label: { Text(other.displayName); Text(other.serverDisplayName) }
                    .accessibilityLabel(other.switchActionLabel)
            }
            Button("Add Account…", systemImage: "person.badge.plus") { accounts.onAdd() }
            Section {
                Button("Settings", systemImage: "gearshape") { coordinator.tab = .settings }
                Button("Lock Now", systemImage: "lock") { accounts.onLock() }
            }
        } label: {
            if let active = accounts.active { AccountAvatar(account: active, size: 30) }
            else { Image(systemName: "person.crop.circle") }
        }
        .accessibilityLabel("Account: \(accounts.active?.accessibilityDescription ?? "")")
        .accessibilityHint("Switch accounts, add an account or lock VaultPass.")
    }
}

struct NewItemButton: View {
    @Environment(VaultCoordinator.self) private var coordinator
    var body: some View {
        Button("New Item", systemImage: "plus") { coordinator.choosesNewItem = true }
            .vaultMutationControl()
            .accessibilityIdentifier(AccessibilityID.Create.newItemButton)
    }
}

/// What to create, by type and then by document template.
struct NewItemPicker: View {
    @Environment(VaultCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss
    @State private var choice: (@MainActor () -> Void)?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ItemType.allCases) { type in
                        row(type.displayName, type.sfSymbol, SidebarIconTint.color(for: .type(type))) { coordinator.create(type) }
                    }
                }
                Section("Identity Documents") {
                    ForEach(DocumentMenu.ordered(region: DocumentMenu.currentRegion), id: \.self) { template in
                        row(template.title, template.symbol) { coordinator.create(template) }
                    }
                }
                Section("More") {
                    ForEach(DocumentMenu.otherTemplates, id: \.self) { template in
                        row(template.title, template.symbol) { coordinator.create(template) }
                    }
                }
            }
            .navigationTitle("New Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        // The editor is a sheet too, so it opens after this one has gone.
        .onDisappear { choice?() }
    }

    private func row(_ title: String, _ symbol: String, _ tint: Color? = nil, action: @escaping @MainActor () -> Void) -> some View {
        Button { choice = action; dismiss() } label: {
            CategoryLabel(title: title, symbol: symbol, tint: tint ?? AccentStyle.text)
                .frame(maxWidth: .infinity, minHeight: MobileMetrics.touchTarget, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

#if DEBUG
#Preview("HomeScreen") {
    CanvasPreview(seed: true) { data in
        NavigationStack { HomeScreen(vault: data.vault, sends: data.vault.sendList) }
    }
}
#endif
