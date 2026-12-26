import AppKit
import SwiftUI

/// What the main menu can do for several selected items at once.
nonisolated enum VaultBulkAction: Equatable {
    case favorite(Bool)
    case trash
    case merge
}

struct VaultMenuContext {
    var item: VaultItem?
    /// Collection permissions of `item`; blocked actions stay visible, disabled, with a reason.
    var permissions: ItemPermissions = .full
    /// Number of selected list rows; above one the Item menu offers bulk actions instead.
    var selectionCount: Int = 0
    var mergeReason: String? = "Select at least two items."
    var readOnly: Bool
    var canShare: Bool
    /// The server has Archive (see `VaultBrowserViewModel.isArchiveAvailable`).
    var canArchive = false
    var perform: (VaultMenuAction) -> Void
    var performBulk: (VaultBulkAction) -> Void = { _ in }
    var save: () -> Void
    var canSave: Bool
    var find: () -> Void
    var select: (SidebarSelection) -> Void
    var create: (ItemType) -> Void
    var template: (ItemTemplate) -> Void
    var newFolder: () -> Void = {}
    /// The folder or collection selected in the sidebar, for File › Rename… and Delete….
    var sidebarTarget: SidebarEditTarget? = nil
    var renameSidebarTarget: () -> Void = {}
    var deleteSidebarTarget: () -> Void = {}
    /// Folders for Item › Move to Folder, and the selected items that can move (personal items:
    /// organization items live in collections).
    var folders: [Folder] = []
    var movableItemIDs: [String] = []
    var moveToFolder: (_ itemIDs: [String], _ folderID: String?) -> Void = { _, _ in }
    /// The search field or an editor has the keyboard: ⌘⌫ must stay a text-editing key there.
    var isEditingText = false
    /// False while an item is being edited: changing the pane would discard what was typed.
    var canChangePane = true
    /// Nil when the import flow is not wired (previews).
    var importAuthenticator: (() -> Void)? = nil
}
private struct VaultMenuKey: FocusedValueKey { typealias Value = VaultMenuContext }
extension FocusedValues {
    var vaultMenu: VaultMenuContext? {
        get { self[VaultMenuKey.self] }
        set { self[VaultMenuKey.self] = newValue }
    }
}

/// View › Increase Size, Decrease Size and Actual Size (Settings › Appearance › Interface
/// size). ⌘0 and ⌘± are free: the sidebar shortcuts use ⌘1–⌘4 and ⌘9.
struct InterfaceSizeCommands: Commands {
    @ObservedObject var settings: SettingsSyncViewModel

    private var size: InterfaceSize { InterfaceSize(rawValue: settings.settings.interfaceSize) ?? .standard }

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button("Increase Size") { settings.stepInterfaceSize(larger: true) }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(size.larger == nil)
            Button("Decrease Size") { settings.stepInterfaceSize(larger: false) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(size.smaller == nil)
            Button("Actual Size") { settings.resetInterfaceSize() }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(size == .standard)
            Divider()
        }
    }
}

struct VaultCommands: Commands {
    /// The list choices below are the real vault's; the demo has its own in the list's menu.
    var isDemo = false
    @FocusedValue(\.vaultMenu) private var context
    @AppStorage(ItemListSort.descendingKey, store: AppDefaults.store) private var sortDescending = false
    @AppStorage(ItemListSort.defaultsKey, store: AppDefaults.store) private var sortField = ItemListSort.name
    @AppStorage(ItemListFilter.defaultsKey, store: AppDefaults.store) private var listFilter = ItemListFilter.all
    var body: some Commands {
        CommandGroup(after: .newItem) {
            Menu("New Item") {
                ForEach(ItemType.allCases) { type in
                    Button(type.displayName, systemImage: type.sfSymbol) { context?.create(type) }
                        .keyboardShortcut(type == .login ? KeyboardShortcut("n", modifiers: .command) : nil)
                }
                Divider()
                Menu("Identity Documents", systemImage: "person.text.rectangle") {
                    ForEach(DocumentMenu.ordered(region: DocumentMenu.currentRegion), id: \.self) { template in
                        Button(template.title, systemImage: template.symbol) { context?.template(template) }
                    }
                }
                ForEach(DocumentMenu.otherTemplates, id: \.self) { template in
                    Button(template.title, systemImage: template.symbol) { context?.template(template) }
                }
            }.disabled(context == nil || context?.readOnly == true)
            Button("New Folder") { context?.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(context == nil || context?.readOnly == true)
            // The sidebar row's Rename and Delete, for people who never open its menus.
            Button("Rename \(context?.sidebarTarget?.noun ?? "Folder")…") { context?.renameSidebarTarget() }
                .disabled(context?.sidebarTarget?.canRename != true)
            Button("Delete \(context?.sidebarTarget?.noun ?? "Folder")…") { context?.deleteSidebarTarget() }
                .disabled(context?.sidebarTarget?.canDelete != true)
            Divider()
            Button("Save") { context?.save() }.keyboardShortcut("s")
                .disabled(context?.canSave != true || context?.readOnly != false)
            Divider()
            Button("Import Google Authenticator Export…") { context?.importAuthenticator?() }
                .disabled(context?.importAuthenticator == nil || context?.readOnly != false)
        }
        // Replaces the system's Find submenu, whose own ⌘F came first in the menu and went to the
        // focused text view (the find panel) instead of the vault search field.
        CommandGroup(replacing: .textEditing) {
            Button("Find") { context?.find() }.keyboardShortcut("f").disabled(context == nil)
        }
        // Extends the system View menu; CommandMenu("View") would add a second one beside it.
        CommandGroup(before: .sidebar) {
            Group {
                Button("All Items") { context?.select(.allItems) }.keyboardShortcut("1")
                Button("Favorites") { context?.select(.favorites) }.keyboardShortcut("2")
                Button("Codes") { context?.select(.verificationCodes) }.keyboardShortcut("3")
                Button("Passkeys") { context?.select(.passkeys) }
                Button("Security Check") { context?.select(.securityCheck) }.keyboardShortcut("4")
                Menu("Categories") {
                    ForEach(ItemType.allCases) { type in Button(type.displayName) { context?.select(.type(type)) } }
                    Divider()
                    ForEach(ItemTemplate.allCases, id: \.self) { template in Button(template.title) { context?.select(.template(template)) } }
                }
                Button("Trash") { context?.select(.trash) }.keyboardShortcut("9")
                if context?.canArchive == true {
                    Button("Archive") { context?.select(.archive) }.keyboardShortcut("8")
                }
            }.disabled(context?.canChangePane != true)
            Divider()
            Group {
                Picker("Sort By", selection: $sortField) {
                    ForEach(ItemListSort.allCases) { Text($0.title).tag($0) }
                }
                Picker("Order", selection: $sortDescending) {
                    Text(sortField == .name ? "A to Z" : "Newest First").tag(false)
                    Text(sortField == .name ? "Z to A" : "Oldest First").tag(true)
                }
                Picker("Show", selection: $listFilter) {
                    ForEach(ItemListFilter.allCases) { Text($0.title).tag($0) }
                }
            }.disabled(isDemo)
            Divider()
        }
        CommandMenu("Item") {
            if let context, context.selectionCount > 1 {
                Text("\(context.selectionCount) Items Selected")
                Button("Add to Favorites", systemImage: "star") { context.performBulk(.favorite(true)) }
                    .disabled(context.readOnly)
                Button("Remove from Favorites", systemImage: "star.slash") { context.performBulk(.favorite(false)) }
                    .disabled(context.readOnly)
                Button("Merge Items…", systemImage: "arrow.triangle.merge") { context.performBulk(.merge) }
                    .disabled(context.readOnly || context.mergeReason != nil)
                if let reason = context.mergeReason { Text(reason) }
                moveMenu(context)
                Divider()
                Button("Move to Trash", systemImage: "trash") { context.performBulk(.trash) }
                    .keyboardShortcut(context.isEditingText ? nil : VaultMenuAction.trash.shortcut)
                    .disabled(context.readOnly)
            } else if let context, let item = context.item {
                VaultItemActions(item: item, readOnly: context.readOnly, showsShortcuts: true,
                                 withoutShortcuts: context.isEditingText ? [.trash] : [],
                                 permissions: context.permissions, perform: context.perform)
                    .environment(\.vaultCanShare, context.canShare)
                    .environment(\.vaultCanArchive, context.canArchive)
                moveMenu(context)
            } else {
                Button("No Item Selected") {}.disabled(true)
            }
        }
        SidebarCommands()
    }

    /// The list's "Move to Folder" submenu, in the menu bar too.
    @ViewBuilder
    private func moveMenu(_ context: VaultMenuContext) -> some View {
        if !context.readOnly, !context.folders.isEmpty, !context.movableItemIDs.isEmpty {
            Menu("Move to Folder", systemImage: "folder") {
                Button("No Folder") { context.moveToFolder(context.movableItemIDs, nil) }
                Divider()
                ForEach(context.folders) { folder in
                    Button(folder.name) { context.moveToFolder(context.movableItemIDs, folder.id) }
                }
            }
        }
    }
}
