import SwiftUI

// MARK: - SidebarView

/// Left-column sidebar with sections: Menu Items, Folders, Types, Trash.
///
/// Each row displays a live item count sourced from `VaultBrowserViewModel.itemCounts`.
/// The sidebar is always visible, even when a category is empty.
struct SidebarView: View {
    @Binding var selection: SidebarSelection?
    private static let sidebarSections: [SidebarSection] = [.menu, .types, .folders, .tags, .organizations, .send, .trash]
    let itemCounts: [SidebarSelection: Int]
    /// Folder and collection trees are cached by the browser, outside the render path.
    /// Also the source of tags and of the categories Settings hides.
    ///
    /// Deliberately not observed: the browser publishes ~50 properties (selection, search text,
    /// "Copied", sync label…), and observing all of them re-rendered the whole sidebar on every
    /// click and keystroke. `inputs` carries what the sidebar shows, so `==` can skip the rest.
    let sendViewModel: VaultBrowserViewModel
    /// The view model state the sidebar reads, compared by `==` (see `SidebarInputs`).
    let inputs: SidebarInputs
    let onCreateSend: () -> Void
    let folders: [Folder]
    var organizations: [Organization] = []
    var collections: [OrgCollection] = []

    // Folder actions — provided by VaultBrowserViewModel
    var onCreateFolder: ((String) -> Void)?
    var onRenameFolder: ((String, String) -> Void)?  // (id, newName)
    var onDeleteFolder: ((Folder) -> Void)?
    /// Incremented by File > New Folder (⇧⌘N); starts the inline name field.
    var newFolderRequest: Int = 0
    /// Incremented by File > Rename Folder… / Rename Collection…: renames the selected one inline.
    var renameRequest: Int = 0
    /// Incremented by File > Delete Folder… / Delete Collection…: asks to delete the selected one.
    var deleteRequest: Int = 0

    // Collection actions — provided by VaultBrowserViewModel
    var onCreateCollection: ((String, String) -> Void)?  // (name, organizationId)
    var onRenameCollection: ((String, String, String) -> Void)?  // (id, orgId, newName)
    var onDeleteCollection: ((String, String) -> Void)?  // (id, orgId)

    // Inline folder rename/create state
    @State private var renamingFolderId: String?
    @State private var renameText: String = ""
    @FocusState private var isRenameFocused: Bool

    @State private var isCreatingFolder = false
    @State private var newFolderName: String = ""
    /// Collapsed sections; everything starts expanded.
    /// Sends start open, so an empty list shows "No Sends" and its New Send button instead of a
    /// bare header; they are loaded when the sidebar appears and each time the section opens.
    @State private var collapsed: Set<SidebarSection> = []
    @State private var expandedTagIDs: Set<String> = []
    @State private var editingSend: TextSend?
    @State private var deletingSend: TextSend?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(SidebarView.moreCategoriesKey, store: AppDefaults.store) private var moreCategoriesExpanded = false
    static let moreCategoriesKey = "sidebarMoreCategoriesExpanded"
    @FocusState private var isNewFolderFocused: Bool

    // Inline collection create state: keyed by orgId
    @State private var creatingCollectionInOrg: String? = nil
    @State private var newCollectionName: String = ""
    @FocusState private var isNewCollectionFocused: Bool

    // Inline collection rename state
    @State private var renamingCollectionId: String?
    @State private var renamingCollectionOrgId: String?
    @State private var collectionRenameText: String = ""
    @FocusState private var isCollectionRenameFocused: Bool

    // Delete collection confirmation
    @State private var collectionToDelete: OrgCollection? = nil
    @State private var showDeleteCollectionAlert = false

    // Tree collapse state (per-session)
    @State private var expandedFolderIds: Set<String> = []
    @Environment(\.vaultReadOnly) private var readOnly
    @State private var expandedOrgIds: Set<String> = []

    var body: some View {
        List(selection: $selection) {
            ForEach(Self.sidebarSections, id: \.self) { section in
                // Hide the organizations section when the user has no org memberships.
                if !isShown(section) { EmptyView() }
                else if section.isCollapsible {
                    // Native sidebar disclosure: the chevron appears on hover over the header and
                    // the rows slide in, without motion when Reduce Motion is on.
                    Section(isExpanded: Binding(
                        get: { !collapsed.contains(section) },
                        set: { if $0 { collapsed.remove(section) } else { collapsed.insert(section) } }
                    ).animation(reduceMotion ? nil : .default)) {
                        renderRows(for: section)
                    } header: {
                        sectionHeader(for: section)
                    }
                } else {
                    Section { renderRows(for: section) } header: { sectionHeader(for: section) }
                }
            }
        }
        .listStyle(.sidebar)
        .environment(\.sidebarSelection, selection)
        .interfaceSidebar()
        .accessibilityLabel("Sidebar")
        .onChange(of: newFolderRequest) { beginNewFolder() }
        .onChange(of: renameRequest) { beginRenameOfSelection() }
        .onChange(of: deleteRequest) { deleteSelection() }
        .onChange(of: selection, initial: true) { _, selection in
            // A template chosen elsewhere (menu, search, Back) must not hide inside the closed group.
            if case .template? = selection, !moreCategoriesExpanded { moreCategoriesExpanded = true }
        }
        .task { if !collapsed.contains(.send) { await sendViewModel.sendList.refresh() } }
        .onChange(of: collapsed.contains(.send)) { _, closed in
            if !closed { Task { await sendViewModel.sendList.refresh() } }
        }
        .sheet(item: $editingSend) { send in
            SendEditorSheet(list: sendViewModel.sendList, editing: send).vaultpassWindowChrome()
        }
        .alert("Delete Send?", isPresented: Binding(get: { deletingSend != nil }, set: { if !$0 { deletingSend = nil } })) {
            Button("Delete", role: .destructive) {
                if let send = deletingSend { Task { await sendViewModel.sendList.delete(send) } }
                deletingSend = nil
            }
            Button("Cancel", role: .cancel) { deletingSend = nil }
        } message: { Text("The shared link will no longer work.") }
        .onChange(of: readOnly) { _, readOnly in if readOnly { editingSend = nil } }
        .scrollEdgeEffectHidden(true, for: .top)
        .toolbar(removing: .title)
        .alert("Delete Collection", isPresented: $showDeleteCollectionAlert,
               presenting: collectionToDelete) { col in
            Button("Delete", role: .destructive) {
                onDeleteCollection?(col.id, col.organizationId)
            }
            Button("Cancel", role: .cancel) {}
        } message: { col in
            Text("\u{201C}\(col.name)\u{201D} will be permanently deleted. Items in this collection will remain in the vault.")
        }
    }

    // MARK: - Section Headers

    @ViewBuilder
    private func sectionHeader(for section: SidebarSection) -> some View {
        switch section {
        case .menu:
            EmptyView()
        case .folders:
            HStack {
                Text(section.title)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: beginNewFolder) {
                    Label("New Folder", systemImage: "plus")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("New Folder")
                .help("New Folder (⇧⌘N)")
                .vaultMutationControl()
            }
        case .trash:
            EmptyView()
        case .organizations:
            Text(section.title).accessibilityAddTraits(.isHeader)
        case .send:
            SidebarSectionHeader(title: section.title, addLabel: "New Send", addHelp: "New Send…", onAdd: onCreateSend)
                .contextMenu {
                    Button("New Send…", action: onCreateSend)
                        .vaultMutationControl()
                    Button("Refresh Sends") { Task { await sendViewModel.sendList.refresh() } }
                }
        default:
            Text(section.title).accessibilityAddTraits(.isHeader)
        }
    }

    // MARK: - Row Rendering

    @ViewBuilder
    private func renderRows(for section: SidebarSection) -> some View {
        switch section {
        case .menu:
            SidebarRowView(title: "All Items", systemImage: "square.grid.2x2", selection: .allItems, count: itemCounts[.allItems] ?? 0)
            if shows(.favorites) {
                SidebarRowView(title: "Favorites", systemImage: "star", selection: .favorites, count: itemCounts[.favorites] ?? 0)
            }
            if shows(.verificationCodes) {
                SidebarRowView(title: "Codes", systemImage: "clock", selection: .verificationCodes, count: itemCounts[.verificationCodes] ?? 0)
            }
            if shows(.passkeys) {
                SidebarRowView(title: "Passkeys", systemImage: "person.badge.key", selection: .passkeys, count: itemCounts[.passkeys] ?? 0)
                    .accessibilityIdentifier(AccessibilityID.Passkeys.sidebarRow)
            }
            if shows(.securityCheck) {
                SidebarRowView(title: "Security Check", systemImage: "checkmark.shield", selection: .securityCheck, count: 0)
            }
        case .folders:
            if isCreatingFolder {
                TextField("New folder name", text: $newFolderName, prompt: Text("Folder name"))
                .accessibilityIdentifier("sidebar.newFolderName")
                .onSubmit(commitCreate)
                .focused($isNewFolderFocused)
                .selectionDisabled()
                .help("Nest a folder by adding the parent folder's name followed by a /. Example: Social/Forums")
                .onExitCommand {
                    isCreatingFolder = false
                }
            }
            ForEach(sendViewModel.sidebarFolders) { node in
                FolderTreeRow(
                    node: node,
                    itemCounts: itemCounts,
                    expandedIds: $expandedFolderIds,
                    renamingFolderId: $renamingFolderId,
                    renameText: $renameText,
                    isRenameFocused: $isRenameFocused,
                    onDeleteFolder: { onDeleteFolder?($0) },
                    onDropItems: { ids, fid in sendViewModel.dropItems(ids, onFolder: fid) },
                    onRenameFolder: { id, name in onRenameFolder?(id, name) }
                )
            }
            if folders.isEmpty && !isCreatingFolder {
                SidebarPlaceholder("No Folders")
            }
        case .types:
            ForEach(ItemType.allCases.filter { shows(.type($0)) }, id: \.self) { type in
                SidebarRowView(title: type.displayName, systemImage: type.sfSymbol, selection: .type(type), count: itemCounts[.type(type)] ?? 0)
            }
            // Templates are many and used less: one remembered disclosure under the core types.
            let templates = ItemTemplate.allCases.filter { shows(.template($0)) }
            if !templates.isEmpty {
                DisclosureGroup(isExpanded: $moreCategoriesExpanded.animation(reduceMotion ? nil : .default)) {
                    ForEach(templates, id: \.rawValue) { template in
                        SidebarRowView(title: SidebarTemplateTitle.short(template), systemImage: template.symbol,
                                       selection: .template(template), count: itemCounts[.template(template)] ?? 0,
                                       fullTitle: template.title)
                    }
                } label: {
                    SidebarLabel("More Categories", systemImage: "ellipsis.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityHint(moreCategoriesExpanded ? "Hides the template categories" : "Shows the template categories")
                }
            }
        case .organizations:
            ForEach(organizations) { org in
                OrgDisclosureRow(
                    org: org,
                    collectionTree: sendViewModel.sidebarCollections[org.id] ?? [],
                    itemCounts: itemCounts,
                    isExpanded: Binding(
                        get: { expandedOrgIds.contains(org.id) },
                        set: { if $0 { expandedOrgIds.insert(org.id) } else { expandedOrgIds.remove(org.id) } }
                    ),
                    creatingCollectionInOrg: $creatingCollectionInOrg,
                    newCollectionName: $newCollectionName,
                    isNewCollectionFocused: $isNewCollectionFocused,
                    renamingCollectionId: $renamingCollectionId,
                    renamingCollectionOrgId: $renamingCollectionOrgId,
                    collectionRenameText: $collectionRenameText,
                    isCollectionRenameFocused: $isCollectionRenameFocused,
                    onCreateCollection: { name in onCreateCollection?(name, org.id) },
                    onRenameCollection: { colId, name in onRenameCollection?(colId, org.id, name) },
                    onDeleteCollection: { col in
                        collectionToDelete = col
                        showDeleteCollectionAlert = true
                    }
                )
            }
        case .tags:
            ForEach(inputs.tagTree) { node in
                SidebarTagRow(node: node, expandedIDs: $expandedTagIDs)
            }
        case .send:
            SidebarSendRows(list: sendViewModel.sendList,
                            quietErrors: inputs.quietSendErrors,
                            onCreate: onCreateSend,
                            onEdit: { editingSend = $0 },
                            onDelete: { deletingSend = $0 })
        case .trash:
            SidebarRowView(title: "Trash", systemImage: "trash", selection: .trash, count: itemCounts[.trash] ?? 0)
            // Under Trash, as in 1Password; hidden on servers without Archive.
            if inputs.archiveAvailable {
                SidebarRowView(title: "Archive", systemImage: "archivebox", selection: .archive,
                               count: itemCounts[.archive] ?? 0)
                    .accessibilityIdentifier(AccessibilityID.Sidebar.archive)
            }
        }
    }

    private func shows(_ selection: SidebarSelection) -> Bool {
        !HiddenSidebarCategories.isHidden(selection, in: inputs.hiddenCategories)
    }

    /// Organizations need a membership, Tags a tagged item; Settings can hide Tags and every
    /// category, and a section with nothing left in it goes too.
    private func isShown(_ section: SidebarSection) -> Bool {
        switch section {
        case .organizations: !organizations.isEmpty
        case .tags: !inputs.tagTree.isEmpty && shows(.tag(""))
        case .types:
            ItemType.allCases.contains { shows(.type($0)) } || ItemTemplate.allCases.contains { shows(.template($0)) }
        default: true
        }
    }

    private var editTarget: SidebarEditTarget? {
        SidebarEditTarget.resolve(selection: selection, folders: folders, organizations: organizations,
                                  collections: collections, readOnly: readOnly)
    }

    /// The menu-bar twin of the row's Rename: the same inline field, on the selected row. The
    /// section (and organization) opens first so the field is on screen.
    private func beginRenameOfSelection() {
        guard let target = editTarget, target.canRename else { return }
        switch target.kind {
        case .folder:
            guard let folder = folders.first(where: { $0.id == target.id }) else { return }
            collapsed.remove(.folders)
            renameText = folder.name.split(separator: "/").last.map(String.init) ?? folder.name
            renamingFolderId = folder.id
            isRenameFocused = true
        case .collection:
            guard let collection = collections.first(where: { $0.id == target.id }) else { return }
            collapsed.remove(.organizations)
            expandedOrgIds.insert(collection.organizationId)
            collectionRenameText = collection.name
            renamingCollectionId = collection.id
            renamingCollectionOrgId = collection.organizationId
            isCollectionRenameFocused = true
        }
    }

    /// Same confirmation as the row's Delete: nothing is deleted from the menu without it.
    private func deleteSelection() {
        guard let target = editTarget, target.canDelete else { return }
        switch target.kind {
        case .folder:
            if let folder = folders.first(where: { $0.id == target.id }) { onDeleteFolder?(folder) }
        case .collection:
            guard let collection = collections.first(where: { $0.id == target.id }) else { return }
            collectionToDelete = collection
            showDeleteCollectionAlert = true
        }
    }

    private func beginNewFolder() {
        guard !readOnly else { return }
        newFolderName = ""
        collapsed.remove(.folders)
        isCreatingFolder = true
        isNewFolderFocused = true
    }

    private func commitCreate() {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        isCreatingFolder = false
        guard !trimmed.isEmpty else { return }
        onCreateFolder?(trimmed)
    }
}

// MARK: - FolderTreeRow

/// Recursive tree row: renders a DisclosureGroup for nodes with children,
/// or a plain folder row for leaf nodes.
private struct FolderTreeRow: View {
    let node: FolderTreeNode
    let itemCounts: [SidebarSelection: Int]
    @Binding var expandedIds: Set<String>
    @Binding var renamingFolderId: String?
    @Binding var renameText: String
    @FocusState.Binding var isRenameFocused: Bool
    var onDeleteFolder: (Folder) -> Void
    /// Drag payloads and the folder ID; false refuses the drop (see `VaultBrowserViewModel.dropItems`).
    var onDropItems: ([String], String) -> Bool
    var onRenameFolder: ((String, String) -> Void)?

    var body: some View {
        if node.hasChildren {
            DisclosureGroup(isExpanded: Binding(
                get: { expandedIds.contains(node.id) },
                set: { expanded in
                    if expanded { expandedIds.insert(node.id) }
                    else { expandedIds.remove(node.id) }
                }
            )) {
                ForEach(node.children) { child in
                    FolderTreeRow(
                        node: child,
                        itemCounts: itemCounts,
                        expandedIds: $expandedIds,
                        renamingFolderId: $renamingFolderId,
                        renameText: $renameText,
                        isRenameFocused: $isRenameFocused,
                        onDeleteFolder: onDeleteFolder,
                        onDropItems: onDropItems,
                        onRenameFolder: onRenameFolder
                    )
                }
            } label: {
                nodeLabel
            }
        } else {
            nodeLabel
        }
    }

    @ViewBuilder
    private var nodeLabel: some View {
        if let folder = node.folder, renamingFolderId == folder.id {
            TextField("Folder name", text: $renameText).onSubmit {
                let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                renamingFolderId = nil
                isRenameFocused = false
                guard !trimmed.isEmpty else { return }
                let parts = folder.name.split(separator: "/").map(String.init)
                let newName = parts.count > 1
                    ? parts.dropLast().joined(separator: "/") + "/" + trimmed
                    : trimmed
                guard newName != folder.name else { return }
                onRenameFolder?(folder.id, newName)
            }
            .focused($isRenameFocused)
            .tag(SidebarSelection.folder(folder.id))
            .help("Nest a folder by adding the parent folder's name followed by a /. Example: Social/Forums")
            .onExitCommand {
                renamingFolderId = nil
                isRenameFocused = false
            }
        } else if let folder = node.folder {
            // Real folder — selectable, droppable
            FolderRowLabel(
                folder: folder,
                displayName: node.name,
                count: itemCounts[.folder(folder.id)] ?? 0,
                onRename: {
                    renameText = node.name
                    renamingFolderId = folder.id
                    isRenameFocused = true
                },
                onDelete: { onDeleteFolder(folder) },
                onDrop: { ids in onDropItems(ids, folder.id) }
            )
        } else {
            // Virtual parent — not selectable, no drop, no context menu
            SidebarLabel(node.name, systemImage: "folder")
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - FolderRowLabel

/// Folder row with drop-target highlight and context menu.
/// Extracted to a struct so `@State var isDropTargeted` is per-row.
private struct FolderRowLabel: View {
    let folder: Folder
    var displayName: String? = nil
    let count: Int
    var onRename: () -> Void
    var onDelete: () -> Void
    var onDrop: ([String]) -> Bool

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isDropTargeted = false
    @State private var choosesIcon = false

    var body: some View {
        SidebarActionRow(actionsLabel: "Actions for \(displayName ?? folder.name)",
                         selectionTag: .folder(folder.id)) {
            SidebarLabel(displayName ?? folder.name, systemImage: ItemArrangement.shared.folderSymbol(folder.id))
        } actions: {
            Button("Rename…", systemImage: "pencil") { onRename() }.vaultMutationControl()
            // A setting of this app, not vault data: it also works while the vault is read-only.
            if ItemArrangement.shared.canEdit {
                Button("Change Icon…", systemImage: "square.grid.2x2") { choosesIcon = true }
            }
            Divider()
            Button("Delete Folder…", systemImage: "trash", role: .destructive) { onDelete() }.vaultMutationControl()
        }
            .sidebarCount(count)
            .tag(SidebarSelection.folder(folder.id))
            .sheet(isPresented: $choosesIcon) { FolderIconPicker(folder: folder) }
            .listRowBackground(isDropTargeted ? Color.accentColor.opacity(Opacity.dropTarget(contrast)) : Color.clear)
            .dropDestination(for: String.self) { itemIds, _ in
                // Only known, writable items are accepted; anything else is refused, not "moved".
                guard !itemIds.isEmpty else { return false }
                return onDrop(itemIds)
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
    }
}

// MARK: - SidebarSection

enum SidebarSection: String, CaseIterable {
    case menu, folders, types, tags, organizations, send, trash
    var title: String {
        switch self {
        case .types: "Categories"
        case .send: "Sends"
        default: rawValue.capitalized
        }
    }
    /// Long or optional groups collapse; the fixed top rows and Trash do not.
    var isCollapsible: Bool { self != .menu && self != .trash }
}

// MARK: - OrgDisclosureRow

/// Renders one organization as a DisclosureGroup with its collection rows as children.
/// The header optionally shows a `+` button when the user can manage collections.
private struct OrgDisclosureRow: View {
    let org: Organization
    let collectionTree: [CollectionTreeNode]
    let itemCounts: [SidebarSelection: Int]
    @Binding var isExpanded: Bool

    // Inline collection create state
    @Binding var creatingCollectionInOrg: String?
    @Binding var newCollectionName: String
    @FocusState.Binding var isNewCollectionFocused: Bool

    // Inline collection rename state
    @Binding var renamingCollectionId: String?
    @Binding var renamingCollectionOrgId: String?
    @Binding var collectionRenameText: String
    @FocusState.Binding var isCollectionRenameFocused: Bool

    var onCreateCollection: (String) -> Void
    var onRenameCollection: (String, String) -> Void   // (collectionId, newName)
    var onDeleteCollection: (OrgCollection) -> Void

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            // Inline new-collection TextField (matching folder create pattern)
            if creatingCollectionInOrg == org.id {
                TextField("Collection name", text: $newCollectionName, prompt: Text("Collection name"))
                .accessibilityIdentifier("sidebar.newCollectionName")
                .onSubmit(commitCreate)
                .focused($isNewCollectionFocused)
                .selectionDisabled()
                .onExitCommand {
                    creatingCollectionInOrg = nil
                    newCollectionName = ""
                }
            }

            ForEach(collectionTree) { node in
                CollectionTreeRow(
                    node: node,
                    org: org,
                    itemCounts: itemCounts,
                    renamingCollectionId: $renamingCollectionId,
                    renamingCollectionOrgId: $renamingCollectionOrgId,
                    collectionRenameText: $collectionRenameText,
                    isCollectionRenameFocused: $isCollectionRenameFocused,
                    onRenameCollection: onRenameCollection,
                    onDeleteCollection: onDeleteCollection
                )
            }

            if collectionTree.isEmpty && creatingCollectionInOrg != org.id {
                Text("No Collections")
                    .foregroundStyle(.secondary)
                    .selectionDisabled()
            }
        } label: {
            orgHeader
        }
        .tag(SidebarSelection.organization(org.id))
        .contextMenu {
            if org.canCreateCollections {
                Button("New Collection…") {
                    newCollectionName = ""
                    creatingCollectionInOrg = org.id
                    isExpanded = true
                    isNewCollectionFocused = true
                }
                .vaultMutationControl()
            }
        }
    }

    @ViewBuilder
    private var orgHeader: some View {
        SidebarLabel(org.name, systemImage: "building.2")
    }

    private func commitCreate() {
        let trimmed = newCollectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        creatingCollectionInOrg = nil
        newCollectionName = ""
        guard !trimmed.isEmpty else { return }
        onCreateCollection(trimmed)
    }
}

// MARK: - CollectionTreeRow

/// Recursive tree row for collections: renders a DisclosureGroup for nodes with children,
/// or a plain collection row for leaf nodes. Mirrors `FolderTreeRow`.
private struct CollectionTreeRow: View {
    let node: CollectionTreeNode
    let org: Organization
    let itemCounts: [SidebarSelection: Int]
    @Binding var renamingCollectionId: String?
    @Binding var renamingCollectionOrgId: String?
    @Binding var collectionRenameText: String
    @FocusState.Binding var isCollectionRenameFocused: Bool
    var onRenameCollection: (String, String) -> Void   // (collectionId, newName)
    var onDeleteCollection: (OrgCollection) -> Void

    @State private var isExpanded = false

    var body: some View {
        if node.hasChildren {
            DisclosureGroup(isExpanded: $isExpanded) {
                ForEach(node.children) { child in
                    CollectionTreeRow(
                        node: child,
                        org: org,
                        itemCounts: itemCounts,
                        renamingCollectionId: $renamingCollectionId,
                        renamingCollectionOrgId: $renamingCollectionOrgId,
                        collectionRenameText: $collectionRenameText,
                        isCollectionRenameFocused: $isCollectionRenameFocused,
                        onRenameCollection: onRenameCollection,
                        onDeleteCollection: onDeleteCollection
                    )
                }
            } label: {
                nodeLabel
            }
        } else {
            nodeLabel
        }
    }

    @ViewBuilder
    private var nodeLabel: some View {
        if let col = node.collection,
           renamingCollectionId == col.id && renamingCollectionOrgId == col.organizationId {
            TextField("Collection name", text: $collectionRenameText).onSubmit {
                let trimmed = collectionRenameText.trimmingCharacters(in: .whitespacesAndNewlines)
                renamingCollectionId    = nil
                renamingCollectionOrgId = nil
                isCollectionRenameFocused = false
                guard !trimmed.isEmpty, trimmed != col.name else { return }
                onRenameCollection(col.id, trimmed)
            }
            .focused($isCollectionRenameFocused)
            .tag(SidebarSelection.collection(col.id))
            .onExitCommand {
                renamingCollectionId    = nil
                renamingCollectionOrgId = nil
                isCollectionRenameFocused = false
            }
        } else if let col = node.collection {
            // Per collection, not per organization: a member may manage one collection and only
            // read the next (Bitwarden `manage`). A collection with no action gets no "…".
            if org.canEdit(col) || org.canDelete(col) {
                SidebarActionRow(actionsLabel: "Actions for \(node.name)",
                                 selectionTag: .collection(col.id)) {
                    SidebarLabel(node.name, systemImage: "tray.2")
                } actions: {
                    collectionActions(col)
                }
                .sidebarCount(itemCounts[.collection(col.id)] ?? 0)
                .tag(SidebarSelection.collection(col.id))
            } else {
                SidebarLabel(node.name, systemImage: "tray.2")
                    .sidebarCount(itemCounts[.collection(col.id)] ?? 0)
                    .tag(SidebarSelection.collection(col.id))
            }
        } else {
            // Virtual parent node — not selectable, no context menu
            SidebarLabel(node.name, systemImage: "tray.2")
                .foregroundStyle(.secondary)
        }
    }
}

extension CollectionTreeRow {
    @ViewBuilder
    fileprivate func collectionActions(_ col: OrgCollection) -> some View {
        if org.canEdit(col) {
            Button("Rename…", systemImage: "pencil") {
                collectionRenameText    = col.name
                renamingCollectionId    = col.id
                renamingCollectionOrgId = col.organizationId
                isCollectionRenameFocused = true
            }
            .vaultMutationControl()
        }
        if org.canEdit(col) && org.canDelete(col) { Divider() }
        if org.canDelete(col) {
            Button("Delete Collection…", systemImage: "trash", role: .destructive) {
                onDeleteCollection(col)
            }
            .vaultMutationControl()
        }
    }
}

// MARK: - SidebarRowView

private struct SidebarRowView: View {
    let title:       String
    let systemImage: String
    let selection:   SidebarSelection
    let count:       Int
    /// The complete name when `title` is shortened for the sidebar.
    var fullTitle:   String? = nil

    var body: some View {
        SidebarLabel(title, systemImage: systemImage, tint: SidebarIconTint.color(for: selection))
            .sidebarCount(count)
            .help(fullTitle ?? title)
            .accessibilityLabel(fullTitle ?? title)
            .tag(selection)
    }
}

/// What the sidebar shows from the browser's view model, so `SidebarView` can skip re-rendering
/// when something else changes. The folder and collection trees are rebuilt by the view model
/// exactly when `folders` and `collections` change, which `SidebarView ==` compares already.
struct SidebarInputs: Equatable {
    var tagTree: [ItemTagNode]
    var hiddenCategories: Set<String>
    var archiveAvailable: Bool
    var quietSendErrors: Bool
}

extension SidebarView: Equatable {
    /// Closures are ignored: they call into the view model, which is a stable reference.
    nonisolated static func == (lhs: SidebarView, rhs: SidebarView) -> Bool {
        MainActor.assumeIsolated {
            lhs.selection == rhs.selection && lhs.itemCounts == rhs.itemCounts && lhs.inputs == rhs.inputs
                && lhs.folders == rhs.folders && lhs.organizations == rhs.organizations
                && lhs.collections == rhs.collections && lhs.newFolderRequest == rhs.newFolderRequest
                && lhs.renameRequest == rhs.renameRequest && lhs.deleteRequest == rhs.deleteRequest
                && lhs.sendViewModel === rhs.sendViewModel
        }
    }
}
