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
/// imported 1Password fields (`SignInWithFields`). Clicking copies the account when there is one.
struct SignInProviderRow: View {
    let provider: String
    let account: String?
    let faviconLoader: FaviconLoader
    var onCopy: ((String) -> Void)? = nil

    var body: some View {
        if let account, let onCopy {
            // A real button, so the keyboard and VoiceOver can copy too (Constitution §8).
            Button { onCopy(account) } label: { layout }
                .buttonStyle(.plain)
                .help("Copy \(account)")
                .accessibilityElement(children: .combine)
                .accessibilityHint("Copies the account")
        } else {
            layout.accessibilityElement(children: .combine)
        }
    }

    private var layout: some View {
        let domain = SignInWithFields.providerDomain(provider) ?? SignInProviders.website(for: provider)?.host()
        return SignInRowLayout(name: provider, account: account, showsChevron: false) {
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
