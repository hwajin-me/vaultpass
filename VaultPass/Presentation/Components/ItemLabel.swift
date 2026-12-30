import SwiftUI

// MARK: - Kinds

/// Every label an item can carry, in one place so the detail header, list rows and menus use
/// the same words and symbols.
nonisolated enum ItemLabelKind: Hashable {
    case type(String, symbol: String)
    case folder(String, symbol: String = FolderIcons.standard)
    case collection(String)
    case organization(String)
    case favorite
    case reprompt
    case passkey
    case oneTimeCode
    case attachments
    case readOnly
    case hiddenSecrets

    var title: String {
        switch self {
        case .type(let name, _): name
        case .folder(let name, _), .collection(let name), .organization(let name): name
        case .favorite: "Favorite"
        case .reprompt: "Re-prompt"
        case .passkey: "Passkey"
        case .oneTimeCode: "One-Time Code"
        case .attachments: "Attachments"
        case .readOnly: "Read-only"
        case .hiddenSecrets: "Passwords Hidden"
        }
    }

    var symbol: String {
        switch self {
        case .type(_, let symbol): symbol
        case .folder(_, let symbol): symbol
        case .collection: "square.stack"
        case .organization: "person.2"
        case .favorite: "star.fill"
        case .reprompt: "lock"
        case .passkey: "person.badge.key"
        case .oneTimeCode: "clock"
        case .attachments: "paperclip"
        case .readOnly: "pencil.slash"
        case .hiddenSecrets: "eye.slash"
        }
    }

    /// Tooltip and VoiceOver text, which says what the label means rather than only naming it.
    var explanation: String {
        switch self {
        case .type(let name, _): "Type: \(name)"
        case .folder(let name, _): "In folder \(name)"
        case .collection(let name): "In collection \(name)"
        case .organization(let name): "Shared in \(name)"
        case .favorite: "Favorite"
        case .reprompt: "Asks for your master password before showing secrets"
        case .passkey: "Has a passkey"
        case .oneTimeCode: "Has a one-time code"
        case .attachments: "Has attachments"
        case .readOnly: ItemPermissions.readOnlyReason
        case .hiddenSecrets: ItemPermissions.hiddenSecretsReason
        }
    }

    /// Folder, collection and organization: drawn as quiet outline chips in the detail header.
    var isLocation: Bool {
        switch self {
        case .folder, .collection, .organization: true
        default: false
        }
    }

    var tint: ItemLabelTint {
        switch self {
        case .type, .attachments, .readOnly, .hiddenSecrets: .neutral
        case .folder: .blue
        case .collection: .teal
        case .organization: .indigo
        case .favorite: .yellow
        case .reprompt: .orange
        case .passkey: .green
        case .oneTimeCode: .purple
        }
    }

    /// Labels for the detail header, in a fixed order: what it is, where it lives, what it has.
    static func labels(for item: VaultItem, typeName: String, typeSymbol: String, folderName: String?,
                       folderSymbol: String? = nil,
                       organizationName: String?, collectionNames: [String],
                       permissions: ItemPermissions) -> [ItemLabelKind] {
        var labels: [ItemLabelKind] = [.type(typeName, symbol: typeSymbol)]
        if item.isFavorite { labels.append(.favorite) }
        if let organizationName { labels.append(.organization(organizationName)) }
        labels += collectionNames.map(ItemLabelKind.collection)
        if let folderName { labels.append(.folder(folderName, symbol: folderSymbol ?? FolderIcons.standard)) }
        if item.reprompt != 0 { labels.append(.reprompt) }
        if case .login(let login) = item.content, !login.passkeys.isEmpty { labels.append(.passkey) }
        if item.hasTOTPSeed { labels.append(.oneTimeCode) }
        if !permissions.edit { labels.append(.readOnly) }
        if !permissions.viewSecrets { labels.append(.hiddenSecrets) }
        return labels
    }
}

/// Quiet tints; meaning is always carried by the symbol and text as well.
nonisolated enum ItemLabelTint: Hashable {
    case neutral, blue, teal, indigo, yellow, orange, green, purple
}

// MARK: - View

/// One label. `compact` shows only the symbol (list rows) with the text as tooltip; otherwise
/// symbol and text in a capsule that wraps inside `DetailTagLayout`. With `action` it is a
/// button (for example, a folder label opens the folder). Every label is drawn the same flat
/// capsule; one that is a button shows a link pointer and says so in its tooltip.
struct ItemLabel: View {
    let kind: ItemLabelKind
    var compact = false
    var action: (() -> Void)? = nil

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if compact {
            Image(systemName: kind.symbol)
                .foregroundStyle(symbolStyle)
                .help(kind.explanation)
                .accessibilityLabel(kind.explanation)
        } else if let action {
            // Flat like the other labels: glass made one label look unlike its row. The pointer
            // and tooltip show it can be clicked.
            Button(action: action) { capsule.contentShape(Capsule()) }
                .buttonStyle(.plain)
                #if os(macOS)
                .pointerStyle(.link)
                #endif
                .help("\(kind.explanation). Click to show.")
                .accessibilityLabel(kind.explanation)
                .accessibilityHint("Shows these items in the list")
        } else {
            capsule
                .help(kind.explanation)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(kind.explanation)
        }
    }

    @ViewBuilder
    private var capsule: some View {
        if kind.isLocation {
            // Where the item lives: quieter than what it is, so the title leads.
            HStack(spacing: Spacing.small) {
                Image(systemName: kind.symbol)
                Text(kind.title).lineLimit(1)
            }
            .font(Typography.fieldLabel)
            .padding(.horizontal, Spacing.badgeHorizontal)
            .padding(.vertical, Spacing.badgeVertical)
            .modifier(QuietChip())
        } else {
            HStack(spacing: Spacing.small) {
                Image(systemName: kind.symbol).foregroundStyle(symbolStyle)
                Text(kind.title).foregroundStyle(.primary).lineLimit(1)
            }
            .font(Typography.fieldLabel)
            .padding(.horizontal, Spacing.badgeHorizontal)
            .padding(.vertical, Spacing.badgeVertical)
            .background(fill, in: .capsule)
            .contentShape(.capsule)
        }
    }

    private var color: Color {
        switch kind.tint {
        case .neutral: .secondary
        case .blue: .blue
        case .teal: .teal
        case .indigo: .indigo
        case .yellow: .yellow
        case .orange: .orange
        case .green: .green
        case .purple: .purple
        }
    }

    /// Increased contrast drops the tint from the symbol and strengthens the fill.
    private var symbolStyle: Color {
        contrast == .increased || kind.tint == .neutral ? .primary : color
    }

    private var fill: Color {
        kind.tint == .neutral
            ? Color.secondary.opacity(Opacity.organizationBadge(contrast))
            : color.opacity(Opacity.organizationBadge(contrast))
    }
}

#if DEBUG
#Preview("Item Label") {
    ItemLabel(kind: .organization("Atlas"))
}
#endif
