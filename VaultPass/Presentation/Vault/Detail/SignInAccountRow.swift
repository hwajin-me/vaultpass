import SwiftUI

/// The login another item signs in with, as one row of the Credentials card: its logo, its name
/// and its account. Activating it opens that login.
struct SignInAccountRow: View {
    let target: VaultItem
    let account: String?
    let faviconLoader: FaviconLoader
    var loadMetadataIcon: ((URL) async -> Data?)? = nil
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            SignInRowLayout(name: target.name, account: Self.accountText(account: account, itemName: target.name),
                            showsChevron: true) {
                VaultItemIcon(row: ItemListRow(item: target, orgName: nil), faviconLoader: faviconLoader,
                              size: ControlMetrics.signInLogo, loadMetadataIcon: loadMetadataIcon)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens this login")
        .accessibilityIdentifier(AccessibilityID.Settings.signInAccount)
    }

    /// The account, unless the item is already named after it.
    nonisolated static func accountText(account: String?, itemName: String) -> String? {
        guard let account = account?.trimmingCharacters(in: .whitespacesAndNewlines), !account.isEmpty,
              account.caseInsensitiveCompare(itemName) != .orderedSame else { return nil }
        return account
    }
}

/// A provider named in text ("Sign in with Google"), from VaultPass's own metadata or from
/// imported 1Password fields (`SignInWithFields`). Clicking opens the login it stands for; with
/// several possible logins it offers them in a menu. Without one the row is plain text.
struct SignInProviderRow: View {
    let provider: String
    let account: String?
    let faviconLoader: FaviconLoader
    /// The logins this provider can stand for (`SignInWithFields.logins`).
    var targets: [VaultItem] = []
    var open: ((VaultItem) -> Void)? = nil
    /// Offered in the context menu only: the row hides the imported account field, so this is
    /// the one place to copy it from.
    var onCopy: ((String) -> Void)? = nil

    var body: some View {
        if let account, let onCopy {
            row.contextMenu { Button("Copy Account") { onCopy(account) } }
                .accessibilityAction(named: "Copy Account") { onCopy(account) }
        } else {
            row
        }
    }

    @ViewBuilder private var row: some View {
        if let open, let target = targets.first {
            if targets.count == 1 {
                // A real button, so the keyboard and VoiceOver can open it too (Constitution §8).
                Button { open(target) } label: { layout(opens: true) }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("Opens this login")
                    .accessibilityIdentifier(AccessibilityID.Settings.signInAccount)
            } else {
                Menu {
                    ForEach(targets) { item in
                        Button(Self.menuTitle(item)) { open(item) }
                    }
                } label: { layout(opens: true) }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .accessibilityHint("Shows the logins to open")
                    .accessibilityIdentifier(AccessibilityID.Settings.signInAccount)
            }
        } else {
            layout(opens: false).accessibilityElement(children: .combine)
        }
    }

    /// The username tells several accounts apart; an item that asks for the master password
    /// again does not show it here.
    nonisolated static func menuTitle(_ item: VaultItem) -> String {
        guard item.reprompt == 0, case .login(let login) = item.content,
              let account = SignInAccountRow.accountText(account: login.username, itemName: item.name) else { return item.name }
        return "\(item.name) (\(account))"
    }

    private func layout(opens: Bool) -> some View {
        let domain = SignInWithFields.providerDomain(provider) ?? SignInProviders.website(for: provider)?.host()
        return SignInRowLayout(name: provider, account: account, showsChevron: opens) {
            if let domain {
                FaviconView(domain: domain, itemType: .login, loader: faviconLoader, size: ControlMetrics.signInLogo)
            } else {
                SymbolTile(symbol: "person.crop.circle.badge.checkmark", size: ControlMetrics.signInLogo)
            }
        }
    }
}

/// Shared layout of the "sign in with" rows, like the username and password rows above it:
/// a small label, then the logo beside the name and account.
private struct SignInRowLayout<Logo: View>: View {
    let name: String
    let account: String?
    let showsChevron: Bool
    @ViewBuilder let logo: () -> Logo

    var body: some View {
        // The same frame as `FieldRowView` (label above value, no inset of its own), so the row
        // lines up with Username and Password in the Credentials card.
        VStack(alignment: .leading, spacing: Spacing.compact) {
            Text("Sign in with").font(Typography.fieldLabel).secondaryText()
            HStack(spacing: Spacing.itemRowGap) {
                logo().accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                    Text(name).font(Typography.fieldValue)
                    if let account {
                        Text(account).font(Typography.listSubtitle).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: Spacing.headerGap)
                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(Typography.utility).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }
        }
        .padding(.vertical, Spacing.formRowVertical)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

#if DEBUG
#Preview("Sign In Account Row") {
    CanvasPreview { data in
        SignInAccountRow(target: data.items[0], account: "alex@example.com", faviconLoader: data.container.faviconLoader, open: {})
    }
}
#endif
