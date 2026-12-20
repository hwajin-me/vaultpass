import SwiftUI

/// The login another item signs in with, as one row: its logo, its name and its account.
/// Activating it opens that login.
struct SignInAccountRow: View {
    let target: VaultItem
    let account: String?
    let faviconLoader: FaviconLoader
    var loadMetadataIcon: ((URL) async -> Data?)? = nil
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: Spacing.itemRowGap) {
                VaultItemIcon(row: ItemListRow(item: target, orgName: nil), faviconLoader: faviconLoader,
                              size: ControlMetrics.signInLogo, loadMetadataIcon: loadMetadataIcon)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                    Text("Sign in with").font(Typography.fieldLabel).foregroundStyle(.secondary)
                    Text(target.name).font(Typography.fieldValue.weight(.semibold))
                    if let detail = Self.accountText(account: account, itemName: target.name) {
                        Text(detail).font(Typography.listSubtitle).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: Spacing.headerGap)
                Image(systemName: "chevron.right")
                    .font(Typography.utility).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .padding(.vertical, Spacing.rowVertical)
            .contentShape(Rectangle())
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
