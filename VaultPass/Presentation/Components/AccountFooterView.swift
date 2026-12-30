import SwiftUI

/// The signed-in account at the bottom of the sidebar. Clicking it opens the account menu:
/// the accounts (a check marks the active one), Add Account, Lock, Sign Out and Settings.
///
/// A plain sidebar row, not a field: no surface of its own, only the pointer-hover highlight
/// in a system fill, as the account row at the bottom of other macOS sidebars.
struct AccountFooterView: View {
    @Environment(AccountSwitcherModel.self) private var model: AccountSwitcherModel?
    @State private var confirmingSignOut: AccountSummary?
    @State private var isHovering = false

    var body: some View {
        if let model, let account = model.active {
            Menu {
                if model.accounts.count > 1 {
                    Picker("Accounts", selection: Binding(
                        get: { model.activeID ?? "" },
                        set: { id in if id != model.activeID { model.onSwitch(id) } }
                    )) {
                        ForEach(model.accounts) { entry in
                            Text("\(entry.displayName) — \(entry.serverDisplayName)").tag(entry.id)
                                .accessibilityLabel(entry.accessibilityDescription)
                        }
                    }
                    .pickerStyle(.inline)
                    Divider()
                }
                Button("Add Account…", systemImage: "person.badge.plus") { model.onAdd() }
                Button("Lock", systemImage: "lock") { model.onLock() }
                Divider()
                Button("Sign Out of \(account.displayName)…", systemImage: "rectangle.portrait.and.arrow.right") {
                    confirmingSignOut = account
                }
                .accessibilityLabel(account.signOutActionLabel)
                Button("Account Settings…", systemImage: "gearshape") { model.onOpenSettings() }
            } label: {
                // The up-down chevron says the row opens a menu, as the account switcher
                // in other macOS sidebars does; the hover fill shows it is clickable.
                HStack(spacing: Spacing.headerGap) {
                    AccountRow(account: account)
                    Image(systemName: "chevron.up.chevron.down")
                        .imageScale(.small)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .padding(.vertical, Spacing.compact)
                .padding(.horizontal, Spacing.authHeaderGap)
                .background(isHovering ? AnyShapeStyle(HierarchicalShapeStyle.quaternary) : AnyShapeStyle(Color.clear),
                            in: RoundedRectangle(cornerRadius: Spacing.lockGroupCornerRadius))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .onHover { isHovering = $0 }
            // Pulls the row back by its hover padding so the avatar lines up with the list.
            .padding(.horizontal, -Spacing.authHeaderGap)
            .accessibilityLabel("Account: \(account.accessibilityDescription)")
            .accessibilityHint("Shows your accounts and account actions.")
            .help(account.emailAndServer)
            .modifier(SignOutConfirmation(account: $confirmingSignOut, signOut: model.onSignOut))
            .alert("Account", isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )) {
                Button("OK") { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
        }
    }
}

#if DEBUG
#Preview("Account Footer View") {
    CanvasPreview { data in
        AccountFooterView()
    }
}
#endif
