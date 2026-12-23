import SwiftUI

// MARK: - Hideable categories

/// One sidebar category that Settings > Appearance > Sidebar can hide, in sidebar order.
struct SidebarCategoryOption: Identifiable, Equatable {
    /// `HiddenSidebarCategories` key.
    let key: String
    let title: String
    let symbol: String
    var id: String { key }

    static var all: [SidebarCategoryOption] {
        [SidebarCategoryOption(key: HiddenSidebarCategories.favorites, title: "Favorites", symbol: "star"),
         SidebarCategoryOption(key: HiddenSidebarCategories.passkeys, title: "Passkeys", symbol: "person.badge.key"),
         SidebarCategoryOption(key: HiddenSidebarCategories.verificationCodes, title: "Codes", symbol: "clock"),
         SidebarCategoryOption(key: HiddenSidebarCategories.securityCheck, title: "Security Check", symbol: "checkmark.shield")]
            + ItemType.allCases.compactMap { type in
                HiddenSidebarCategories.key(for: .type(type))
                    .map { SidebarCategoryOption(key: $0, title: type.displayName, symbol: type.sfSymbol) }
            }
            + ItemTemplate.allCases.compactMap { template in
                HiddenSidebarCategories.key(for: .template(template))
                    .map { SidebarCategoryOption(key: $0, title: template.title, symbol: template.symbol) }
            }
            + [SidebarCategoryOption(key: HiddenSidebarCategories.tags, title: "Tags", symbol: "tag")]
    }
}

// MARK: - Row label and count

/// Keep the content box independent of the symbol, badge, and hover controls.
/// The native sidebar still supplies row insets and the user's preferred size.
private struct SidebarLine: ViewModifier {
    @Environment(\.sidebarRowSize) private var size

    func body(content: Content) -> some View {
        let height: CGFloat = size == .small ? 18 : size == .large ? 24 : 20
        content.lineLimit(1).frame(height: height)
    }
}

/// A sidebar label whose symbol sits in a fixed column, so names line up whatever the symbol's
/// natural width ("key", "creditcard", "building.2").
struct SidebarLabel: View {
    let title: String
    let symbol: String
    /// A fixed color for the symbol (`SidebarIconTint`); nil keeps the sidebar's accent tint,
    /// as Finder does for user folders.
    var tint: Color? = nil

    init(_ title: String, systemImage symbol: String, tint: Color? = nil) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
    }

    var body: some View {
        Label {
            Text(title)
                .lineLimit(1)
        } icon: {
            if let tint {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                    .frame(width: ControlMetrics.sidebarSymbolWidth)
            } else {
                // No explicit style: the sidebar applies its own tint and selection treatment.
                Image(systemName: symbol)
                    .frame(width: ControlMetrics.sidebarSymbolWidth)
            }
        }
        .modifier(SidebarLine())
    }
}

/// Colors for the fixed sidebar rows, like Apple Passwords' categories, so a row is found by
/// color before its name is read. System colors adapt to light and dark appearance and to
/// Increase Contrast. Yellow is avoided: on the light sidebar it falls well under the 3:1
/// WCAG 1.4.11 asks of graphics. User-made folders, collections and tags keep the accent.
enum SidebarIconTint {
    static func color(for selection: SidebarSelection) -> Color? {
        switch selection {
        case .favorites: .orange
        case .verificationCodes: .green
        case .securityCheck: .red
        case .trash: .gray
        case .archive: .brown
        case .type(let type):
            switch type {
            case .login: .blue
            case .secureNote: .brown
            case .card: .indigo
            case .identity: .teal
            case .sshKey: .purple
            }
        default: nil
        }
    }
}

extension View {
    /// Item count at the trailing edge: secondary, monospaced digits so counts line up, none
    /// for zero (like Mail).
    func sidebarCount(_ count: Int) -> some View {
        badge(count > 0 ? Text(count, format: .number).monospacedDigit().foregroundStyle(.secondary) : nil)
    }
}

/// A quiet line in place of rows ("No Folders"), its text in the label column.
struct SidebarPlaceholder<Accessory: View>: View {
    let text: String
    let accessory: Accessory

    init(_ text: String, @ViewBuilder accessory: () -> Accessory) {
        self.text = text
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: Spacing.headerGap) {
            Label {
                Text(text).foregroundStyle(.secondary)
            } icon: {
                Color.clear.frame(width: ControlMetrics.sidebarSymbolWidth, height: 1)
            }
            Spacer(minLength: Spacing.headerGap)
            accessory
        }
        .modifier(SidebarLine())
        .selectionDisabled()
    }
}

extension SidebarPlaceholder where Accessory == EmptyView {
    init(_ text: String) {
        self.text = text
        accessory = EmptyView()
    }
}

/// Sidebar names for templates: the country moves out of the title (into help and VoiceOver),
/// so "My Number Card (Japan)" does not truncate in a narrow sidebar.
enum SidebarTemplateTitle {
    static func short(_ template: ItemTemplate) -> String {
        switch template {
        case .jpMyNumberCard: "My Number Card"
        case .jpResidenceCard: "Residence Card"
        case .jpDriversLicense: "Driver's License JP"
        case .krDriversLicense: "Driver's License KR"
        case .krResidentRegistrationCard: "Resident Card KR"
        default: template.title
        }
    }
}

// MARK: - Section header with an add button

/// A section title with a "+" that shows while the pointer is over the header or the button has
/// keyboard focus, like Finder's sidebar. Invisible, it stays in the accessibility tree and
/// clickable (clear, not removed), so VoiceOver and keyboard users always reach it.
struct SidebarSectionHeader: View {
    let title: String
    let addLabel: String
    var addHelp: String? = nil
    let onAdd: () -> Void

    @State private var isHovered = false
    @FocusState private var addFocused: Bool

    var body: some View {
        HStack {
            Text(title).accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: onAdd) {
                Label(addLabel, systemImage: "plus")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(isHovered || addFocused ? AnyShapeStyle(HierarchicalShapeStyle.secondary) : AnyShapeStyle(Color.clear))
            }
            .buttonStyle(.borderless)
            .focused($addFocused)
            .accessibilityLabel(addLabel)
            .help(addHelp ?? addLabel)
            .vaultMutationControl()
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}

// MARK: - Tags

/// One tag; tags nested with "/" open like folders.
struct SidebarTagRow: View {
    let node: ItemTagNode
    @Binding var expandedIDs: Set<String>

    var body: some View {
        if node.children.isEmpty {
            label
        } else {
            DisclosureGroup(isExpanded: Binding(
                get: { expandedIDs.contains(node.id) },
                set: { if $0 { expandedIDs.insert(node.id) } else { expandedIDs.remove(node.id) } }
            )) {
                ForEach(node.children) { SidebarTagRow(node: $0, expandedIDs: $expandedIDs) }
            } label: {
                label
            }
        }
    }

    private var label: some View {
        SidebarLabel(node.name, systemImage: "tag")
            .sidebarCount(node.count)
            .tag(SidebarSelection.tag(node.path))
            .help(node.path)
            .accessibilityLabel("Tag \(node.path)")
    }
}

// MARK: - Sends

/// The rows of the Sends section. Creating a Send lives in the section header's "+" and context
/// menu, so expanding the section only reveals rows, never a button popping in.
struct SidebarSendRows: View {
    @ObservedObject var list: SendListViewModel
    /// Offline, or never synced (a new or fixture vault): a failed load says nothing, as there
    /// is nothing the user can do about it then.
    var quietErrors = false
    let onCreate: () -> Void
    let onEdit: (TextSend) -> Void
    let onDelete: (TextSend) -> Void

    var body: some View {
        // Not while an error row is shown: a retry that fails again would add and remove a row,
        // moving every section below it.
        if list.isLoading && list.sends.isEmpty && !list.hasLoaded && list.errorMessage == nil {
            HStack(spacing: Spacing.headerGap) {
                ProgressView().controlSize(.small)
                Text("Loading Sends…").font(Typography.listSubtitle)
            }
            .accessibilityElement(children: .combine)
            .selectionDisabled()
        }
        ForEach(list.sends) { send in
            SidebarActionRow(actionsLabel: "Actions for \(send.name)") {
                SidebarSendRow(send: send) { onEdit(send) }
            } actions: {
                Button("Copy Link", systemImage: "link") { list.copyLink(send) }
                Button("Edit Send…", systemImage: "pencil") { onEdit(send) }
                    .vaultMutationControl()
                Divider()
                Button("Delete Send…", systemImage: "trash", role: .destructive) { onDelete(send) }
                    .vaultMutationControl()
            }
        }
        if !list.isLoading || list.hasLoaded || list.errorMessage != nil, list.sends.isEmpty, list.unreadableCount == 0, list.errorMessage == nil || quietErrors {
            // A quiet empty row with the way forward, not a header with nothing under it.
            // New Send is the section header's + and the toolbar button; a second button here
            // crowded the row until "No Sends" was cut off.
            SidebarPlaceholder("No Sends") { EmptyView() }
        }
        if list.unreadableCount > 0 {
            Label("\(list.unreadableCount) Send(s) could not be read", systemImage: "exclamationmark.triangle")
                .font(Typography.listSubtitle)
                .foregroundStyle(.secondary)
                .help("These Sends were made with a key this vault cannot open, or their data is damaged. Manage them in the Bitwarden web vault.")
                .selectionDisabled()
        }
        if let message = list.errorMessage, !quietErrors {
            // Secondary text and a small symbol: the sidebar is no place for red error text.
            Label {
                Text("Sends unavailable").foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
                    .frame(width: ControlMetrics.sidebarSymbolWidth)
            }
            .help(message)
            .accessibilityValue(message)
            .accessibilityAction(named: "Retry") { Task { await list.refresh() } }
            .contextMenu {
                Button("Retry") { Task { await list.refresh() } }
            }
            .selectionDisabled()
        }
    }
}

private struct SidebarSendRow: View {
    let send: TextSend
    let onOpen: () -> Void

    private var details: [String] {
        var parts: [String] = []
        if send.kind == .file, let size = send.fileSize { parts.append(size) }
        if send.disabled { parts.append("Disabled") }
        if let expiration = send.expirationDate, expiration <= Date() { parts.append("Expired") }
        if let max = send.maxAccessCount, send.accessCount >= max { parts.append("Access limit reached") }
        if send.hasPassword { parts.append("Password") }
        return parts
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: Spacing.itemRowGap) {
                Label(send.name, systemImage: send.kind == .file ? "doc" : "text.alignleft")
                    .lineLimit(1)
                Spacer(minLength: Spacing.none)
                if send.hasPassword {
                    Image(systemName: "lock").imageScale(.small).foregroundStyle(.secondary).accessibilityHidden(true)
                }
                if send.disabled {
                    Image(systemName: "pause.circle").imageScale(.small).foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(details.joined(separator: " · "))
        .accessibilityLabel("\(send.kind == .file ? "File" : "Text") Send \(send.name)")
        .accessibilityValue(details.joined(separator: ", "))
        .accessibilityHint("Opens the Send to edit it")
    }
}

// MARK: - Row actions

/// A sidebar row with its actions behind a trailing "…" button as well as in its context
/// menu. A context menu alone hides rename, delete and copy from people who never
/// right-click, and from keyboard (Full Keyboard Access) users. The button stays clear until
/// the row is hovered, selected or the button has focus, like the section headers' +, so a
/// long list is not a column of identical symbols. The selected row shows it because a keyboard
/// user moves the selection with the arrow keys and never hovers. Always in the accessibility
/// tree under `actionsLabel`, visible or not.
struct SidebarActionRow<Content: View, Actions: View>: View {
    let actionsLabel: String
    /// The row's sidebar tag, compared with the sidebar's selection; nil for rows that are not
    /// selectable (Sends open on click instead).
    let selectionTag: SidebarSelection?
    let content: Content
    let actions: Actions

    @Environment(\.sidebarSelection) private var sidebarSelection
    @State private var isHovered = false
    @FocusState private var menuFocused: Bool

    init(actionsLabel: String, selectionTag: SidebarSelection? = nil,
         @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions) {
        self.actionsLabel = actionsLabel
        self.selectionTag = selectionTag
        self.content = content()
        self.actions = actions()
    }

    private var isSelected: Bool { selectionTag != nil && selectionTag == sidebarSelection }

    private var showsMenu: Bool { isHovered || menuFocused || isSelected }

    var body: some View {
        HStack(spacing: Spacing.small) {
            content
            Spacer(minLength: Spacing.none)
        }
        // The name makes room for the button, but the button sits over the row rather than in
        // it: a control inside the row changed the row's height when the pointer crossed it,
        // so the sidebar jumped while scrolling.
        .modifier(SidebarLine())
        .padding(.trailing, ControlMetrics.sidebarRowMenuWidth)
        .overlay(alignment: .trailing) {
            // Always built, only hidden: keyboard users (Full Keyboard Access) reach it on every row.
            Menu {
                actions
            } label: {
                Image(systemName: "ellipsis.circle")
                    .imageScale(.small)
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .controlSize(.small)
            .fixedSize()
            .focused($menuFocused)
            .help("Actions")
            .accessibilityLabel(actionsLabel)
            .opacity(showsMenu ? 1 : 0)
            .allowsHitTesting(showsMenu)
            // VoiceOver has the same actions on the row (`accessibilityActions`): no invisible control.
            .accessibilityHidden(!showsMenu)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu { actions }
        // VoiceOver reaches the same actions on every row, shown button or not.
        .accessibilityActions { actions }
    }
}

extension EnvironmentValues {
    /// The sidebar's selection, for rows that show more while selected (`SidebarActionRow`).
    /// Read only by those rows, so a selection change does not redraw the others.
    @Entry var sidebarSelection: SidebarSelection? = nil
}

// MARK: - Edit target

/// What File › Rename… and Delete… act on: the folder or collection selected in the sidebar.
/// Folders follow the vault's write access; collections also need the per-collection rights
/// (`Organization.canEdit(_:)`, `canDelete(_:)`).
nonisolated struct SidebarEditTarget: Equatable {
    enum Kind: Equatable { case folder, collection }

    let kind: Kind
    let id: String
    let organizationId: String?
    let canRename: Bool
    let canDelete: Bool

    /// "Folder" or "Collection", for the menu titles.
    var noun: String { kind == .folder ? "Folder" : "Collection" }

    static func resolve(selection: SidebarSelection?, folders: [Folder], organizations: [Organization],
                        collections: [OrgCollection], readOnly: Bool) -> SidebarEditTarget? {
        switch selection {
        case .folder(let id)?:
            guard folders.contains(where: { $0.id == id }) else { return nil }
            return SidebarEditTarget(kind: .folder, id: id, organizationId: nil,
                                     canRename: !readOnly, canDelete: !readOnly)
        case .collection(let id)?:
            guard let collection = collections.first(where: { $0.id == id }) else { return nil }
            let org = organizations.first { $0.id == collection.organizationId }
            return SidebarEditTarget(kind: .collection, id: id, organizationId: collection.organizationId,
                                     canRename: !readOnly && org?.canEdit(collection) == true,
                                     canDelete: !readOnly && org?.canDelete(collection) == true)
        default:
            return nil
        }
    }
}

/// Keep the original target while a rename prompt is open, even if selection changes.
enum SidebarRename {
    case folder(Folder)
    case collection(OrgCollection)

    var initialName: String {
        switch self {
        case .folder(let folder): folder.name
        case .collection(let collection): collection.name
        }
    }

    var title: String {
        switch self {
        case .folder: "Rename Folder"
        case .collection: "Rename Collection"
        }
    }

    func validated(_ draft: String) -> String? {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != initialName, name.contains(where: { $0 != "/" && !$0.isWhitespace }) else { return nil }
        return name
    }
}
