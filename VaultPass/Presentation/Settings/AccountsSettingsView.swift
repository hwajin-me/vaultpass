import SwiftUI

/// Settings > Accounts: every account signed in on this Mac, switching, adding and signing out.
struct AccountsSettingsView: View {
    @Environment(AccountSwitcherModel.self) private var model: AccountSwitcherModel?
    @State private var editingAccount: AccountSummary?
    @State private var confirmingSignOut: AccountSummary?

    var body: some View {
        if let model {
            Form {
                if let message = model.errorMessage {
                    Section {
                        InlineNotice(message: message, isError: true)
                        Button("Dismiss") { model.errorMessage = nil }
                            .modifier(FloatingActionStyle())
                    }
                }
                Section {
                    if model.accounts.isEmpty {
                        ContentUnavailableView("No Accounts", systemImage: "person.crop.circle.badge.plus",
                                               description: Text("Add an account to connect to your vault."))
                    }
                    ForEach(model.accounts) { account in
                        HStack(spacing: Spacing.headerGap) {
                            AccountRow(account: account)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(account.accessibilityDescription)
                            if account.id == model.activeID {
                                Text("Current")
                                    .font(Typography.utility)
                                    .foregroundStyle(.secondary)
                            } else {
                                Button("Switch") { model.onSwitch(account.id) }
                                    .modifier(FloatingActionStyle())
                                    .accessibilityLabel(account.switchActionLabel)
                            }
                            Button("Edit Names…") { editingAccount = account }
                                .modifier(FloatingActionStyle())
                            Button("Sign Out…") { confirmingSignOut = account }
                                .modifier(FloatingActionStyle())
                                .accessibilityLabel(account.signOutActionLabel)
                        }
                        .padding(.vertical, Spacing.compact)
                    }
                } header: {
                    Text("Signed-In Accounts")
                } footer: {
                    Text("Only one vault is unlocked at a time. Switching locks the current vault, and the other account asks for its own master password or Touch ID.")
                        .font(Typography.utility)
                        .foregroundStyle(.secondary)
                }
                Section {
                    // The pane's one forward action; per-account buttons stay neutral glass.
                    Button("Add Account…") { model.onAdd() }
                        .modifier(FloatingActionStyle(prominent: true))
                        .disabled(model.isAddingAccount)
                }
            }
            .sheet(item: $editingAccount) { account in
                AccountNamesEditor(account: account, model: model)
            }
            .formStyle(.grouped)
            .modifier(SignOutConfirmation(account: $confirmingSignOut, signOut: model.onSignOut))
        } else {
            ContentUnavailableView("Accounts Unavailable", systemImage: "person.crop.circle",
                                   description: Text("Open the VaultPass window to manage accounts."))
        }
    }
}

#if DEBUG
#Preview("Accounts", traits: .fixedLayout(width: 880, height: 680)) {
    CanvasPreview { data in
        data.settings(.accounts)
    }
}
#endif
