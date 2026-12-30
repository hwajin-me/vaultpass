import SwiftUI

/// Ordered once for the menu bar, rows and detail context menus.
nonisolated enum VaultMenuAction: String, CaseIterable {
    case openWebsite = "Open Website"
    /// Opens the website, then the Safari extension fills this login there (`PendingOpenFill`).
    case openAndFill = "Open & Fill"
    case username = "Copy Username"
    case password = "Copy Password"
    case code = "Copy One-Time Code"
    case website = "Copy Website"
    case showHistory = "Show History"
    case edit = "Edit"
    case duplicate = "Duplicate"
    case favorite = "Favorite"
    case changeIcon = "Change Icon…"
    case removeIcon = "Remove Icon"
    // The case name stays `share` (Bitwarden's API term); the title says what it does: the item
    // leaves the personal vault for an organization and cannot be moved back.
    case share = "Move to Organization…"
    // Archive keeps an item but takes it out of lists, search and AutoFill (Bitwarden
    // `archivedDate`); unlike Trash it is never emptied. Offered only on servers that have it.
    case archive = "Archive"
    case unarchive = "Unarchive"
    case trash = "Move to Trash"
    case restore = "Restore"

    /// Shown only in the menu bar. Repeating them in every row's context menu would register
    /// the same key once per visible row.
    var shortcut: KeyboardShortcut? {
        switch self {
        case .openWebsite: KeyboardShortcut(.return, modifiers: [.command, .shift])
        // ⌥⌘Return: ⌘Return already opens the item in VaultPass from Quick Access.
        case .openAndFill: KeyboardShortcut(.return, modifiers: [.command, .option])
        case .username: KeyboardShortcut("c", modifiers: [.command, .shift])
        case .password: KeyboardShortcut("c", modifiers: [.command, .option])
        case .code: KeyboardShortcut("c", modifiers: [.command, .control])
        case .website: KeyboardShortcut("c", modifiers: [.command, .option, .shift])
        case .edit: KeyboardShortcut("e", modifiers: .command)
        case .duplicate: KeyboardShortcut("d", modifiers: .command)
        // ⌘Y: Safari's and Finder's History shortcut, free in VaultPass.
        case .showHistory: KeyboardShortcut("y", modifiers: .command)
        // ⌘⌫, as in Finder and Mail. Safe as a menu key: Move to Trash always asks first, and
        // the command is disabled while text is being typed (`VaultMenuContext.isEditingText`),
        // so the key reaches the text field there.
        case .trash: KeyboardShortcut(.delete, modifiers: .command)
        default: nil
        }
    }
    var symbol: String {
        switch self {
        case .openWebsite: "safari"
        case .openAndFill: "arrow.up.forward.square"
        case .username: "person"
        case .password: "key"
        case .code: "clock"
        case .website: "link"
        case .showHistory: "clock.arrow.circlepath"
        case .edit: "pencil"
        case .duplicate: "plus.square.on.square"
        case .favorite: "star"
        case .changeIcon: "photo"
        case .removeIcon: "photo.slash"
        case .share: "person.2"
        case .archive: "archivebox"
        case .unarchive: "arrow.up.bin"
        case .trash: "trash"
        case .restore: "arrow.uturn.backward"
        }
    }

    /// Actions that expose a secret (or open it in the editor) ask for the master password
    /// first on re-prompt items. Usernames, websites, favorites and Trash do not.
    var requiresVerification: Bool {
        switch self {
        case .password, .code, .edit, .duplicate: true
        default: false
        }
    }

    /// The copied field's name for the "Copied …" feedback.
    var copiedLabel: String? {
        switch self {
        case .username: "Username"
        case .password: "Password"
        case .code: "One-Time Code"
        case .website: "Website"
        default: nil
        }
    }

    /// Archive and Trash share the last group; Edit starts the middle one.
    static func startsGroup(_ action: Self, after previous: Self) -> Bool {
        let removal: Set<Self> = [.archive, .unarchive, .trash]
        return action == .edit || (removal.contains(action) && !removal.contains(previous))
    }

    static func available(item: VaultItem, readOnly: Bool) -> [Self] {
        if item.isDeleted { return readOnly ? [] : [.restore] }
        var result: [Self] = []
        if case .login(let login) = item.content {
            if let uri = login.uris.first?.uri, let url = URL(string: uri),
               ["http", "https"].contains(url.scheme?.lowercased() ?? "") { result.append(.openWebsite) }
            #if os(macOS) // Needs the Safari extension, which only the Mac app has.
            if PendingOpenFill.website(of: item) != nil { result.append(.openAndFill) }
            #endif
            if login.username?.isEmpty == false { result.append(.username) }
            if login.password?.isEmpty == false { result.append(.password) }
            if item.hasTOTPSeed { result.append(.code) }
            if login.uris.first.map({ !$0.uri.isEmpty }) == true { result.append(.website) }
        }
        // Reading history changes nothing, so it is offered offline and in read-only collections.
        result.append(.showHistory)
        if !readOnly {
            result += [.edit, .duplicate, .favorite]
            if FieldIntegrations.current[.icon].isEnabled {
                result.append(.changeIcon)
                if item.itemMetadata.icon != nil { result.append(.removeIcon) }
            }
            if item.organizationId == nil { result.append(.share) }
            result.append(item.isArchived ? .unarchive : .archive)
            result.append(.trash)
        }
        return result
    }
}

extension EnvironmentValues {
    @Entry var vaultCanShare = false
    /// False when the server has no Archive (or it is not wired): Archive and Unarchive are hidden.
    @Entry var vaultCanArchive = false
}

struct VaultItemActions: View {
    @Environment(\.vaultCanShare) private var canShare
    @Environment(\.vaultCanArchive) private var canArchive
    let item: VaultItem
    let readOnly: Bool
    var supported: Set<VaultMenuAction> = Set(VaultMenuAction.allCases)
    var showsShortcuts = false
    /// Shortcuts left off even when `showsShortcuts` is on (⌘⌫ while text is being typed).
    var withoutShortcuts: Set<VaultMenuAction> = []
    var permissions: ItemPermissions = .full
    let perform: (VaultMenuAction) -> Void
    var body: some View {
        let actions = VaultMenuAction.available(item: item, readOnly: readOnly)
            .filter { supported.contains($0) && ($0 != .share || canShare)
                      && (![.archive, .unarchive].contains($0) || canArchive) }
        let reasons = Array(Set(actions.compactMap(permissions.blockedReason(for:)))).sorted()
        ForEach(Array(actions.enumerated()), id: \.element) { index, action in
            // Groups: open/copy, then edit/duplicate/favorite/share, then Archive and Trash.
            if index > 0, VaultMenuAction.startsGroup(action, after: actions[index - 1]) { Divider() }
            Button(title(for: action), systemImage: symbol(for: action),
                   role: action == .trash ? .destructive : nil) { perform(action) }
                .keyboardShortcut(showsShortcuts && !withoutShortcuts.contains(action) ? action.shortcut : nil)
                .disabled(permissions.blockedReason(for: action) != nil)
        }
        // Menus show no tooltips, so the reason for disabled items is stated in the menu.
        if !reasons.isEmpty {
            Divider()
            ForEach(reasons, id: \.self) { reason in
                Label(reason, systemImage: "lock").disabled(true)
            }
        }
    }

    private func title(for action: VaultMenuAction) -> String { action.title(for: item) }

    private func symbol(for action: VaultMenuAction) -> String { action.symbol(for: item) }
}

nonisolated extension VaultMenuAction {
    /// Menu title for this item; Favorite names the change it makes.
    func title(for item: VaultItem) -> String {
        if self == .favorite { return item.isFavorite ? "Remove from Favorites" : "Add to Favorites" }
        return rawValue
    }

    func symbol(for item: VaultItem) -> String {
        self == .favorite && item.isFavorite ? "star.slash" : symbol
    }
}

#if DEBUG
#Preview("Vault Menu Action") {
    VaultItemActions(item: CanvasData.samples[0], readOnly: false, perform: { _ in })
}
#endif
