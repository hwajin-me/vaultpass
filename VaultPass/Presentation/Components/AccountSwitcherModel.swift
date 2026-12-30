import Foundation
import Observation
import SwiftUI

/// The signed-in accounts for the sidebar footer, the unlock screen and Settings > Accounts.
///
/// `RootViewModel` owns it and performs the actions; views only read it and call the
/// action closures, so the views stay free of session logic.
@MainActor
@Observable
final class AccountSwitcherModel {
    @ObservationIgnored private let namingDefaults: UserDefaults
    @ObservationIgnored private var sourceAccounts: [AccountSummary] = []

    init(namingDefaults: UserDefaults = AppDefaults.store) {
        self.namingDefaults = namingDefaults
    }

    private func accountKey(_ account: AccountSummary) -> String {
        // Length-prefix the host so different server/account pairs cannot collide.
        "\(account.serverHost.utf8.count):\(account.serverHost)\(account.id)"
    }

    private func named(_ account: AccountSummary) -> AccountSummary {
        var result = account
        result.localDisplayName = namingDefaults.dictionary(forKey: "localAccountDisplayNames")?[accountKey(account)] as? String
        result.localServerName = namingDefaults.dictionary(forKey: "localServerDisplayNames")?[account.serverHost] as? String
        return result
    }

    func rename(_ account: AccountSummary, accountName: String, serverName: String) {
        for (key, identity, value) in [
            ("localAccountDisplayNames", accountKey(account), accountName),
            ("localServerDisplayNames", account.serverHost, serverName)
        ] {
            var names = namingDefaults.dictionary(forKey: key) ?? [:]
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            names[identity] = trimmed.isEmpty ? nil : trimmed
            namingDefaults.set(names, forKey: key)
        }
        accounts = sourceAccounts.map(named)
    }

    func forget(_ account: AccountSummary) {
        sourceAccounts.removeAll { accountKey($0) == accountKey(account) }
        var names = namingDefaults.dictionary(forKey: "localAccountDisplayNames") ?? [:]
        names.removeValue(forKey: accountKey(account))
        namingDefaults.set(names, forKey: "localAccountDisplayNames")
        if !sourceAccounts.contains(where: { $0.serverHost == account.serverHost }) {
            var servers = namingDefaults.dictionary(forKey: "localServerDisplayNames") ?? [:]
            servers.removeValue(forKey: account.serverHost)
            namingDefaults.set(servers, forKey: "localServerDisplayNames")
        }
        accounts = sourceAccounts.map(named)
    }

    private(set) var accounts: [AccountSummary] = []
    private(set) var activeID: String?
    /// True while the login screen adds another account (it then offers Cancel).
    private(set) var isAddingAccount = false
    /// The last account action that failed, shown until dismissed.
    var errorMessage: String?

    @ObservationIgnored var onSwitch: (String) -> Void = { _ in }
    @ObservationIgnored var onAdd: () -> Void = {}
    @ObservationIgnored var onCancelAdd: () -> Void = {}
    @ObservationIgnored var onLock: () -> Void = {}
    /// Signs out one account; the caller has already asked for confirmation.
    @ObservationIgnored var onSignOut: (String) -> Void = { _ in }
    /// Opens Settings on the Accounts pane (set by the app scene, which can open Settings).
    @ObservationIgnored var onOpenSettings: () -> Void = {}

    var active: AccountSummary? { accounts.first { $0.id == activeID } }
    var others: [AccountSummary] { accounts.filter { $0.id != activeID } }

    func update(accounts: [AccountSummary], activeID: String?, isAddingAccount: Bool) {
        let removed = sourceAccounts.filter { old in !accounts.contains { accountKey($0) == accountKey(old) } }
        sourceAccounts = accounts
        for account in removed { forget(account) }
        let namedAccounts = accounts.map(named)
        if self.accounts != namedAccounts { self.accounts = namedAccounts }
        if self.activeID != activeID { self.activeID = activeID }
        if self.isAddingAccount != isAddingAccount { self.isAddingAccount = isAddingAccount }
    }

    /// The fill behind an account's initials: the server's avatar color when the profile has
    /// one, otherwise a stable system color picked from the account ID.
    static func avatarColor(for account: AccountSummary) -> Color {
        if let hex = account.avatarColor, let color = color(hex: hex) { return color }
        let palette: [Color] = [.blue, .purple, .indigo, .teal, .green, .orange, .pink]
        let index = account.id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % palette.count
        return palette[index]
    }

    static func color(hex: String) -> Color? {
        guard hex.count == 7, hex.first == "#", let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return Color(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }
}

/// Initials on a tinted circle. Decorative: the surrounding control names the account.
struct AccountAvatar: View {
    let account: AccountSummary
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(AccountSwitcherModel.avatarColor(for: account))
            .frame(width: size, height: size)
            .overlay {
                Text(account.initials)
                    .font(Typography.avatarInitials(diameter: size))
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
            }
            .accessibilityHidden(true)
    }
}

/// Spoken description of an account, shared by the footer, unlock screen and Settings.
extension AccountSummary {
    /// "name@example.com on vault.example.com": the email alone does not identify an account,
    /// since one email can be signed in on two servers.
    var emailAndServer: String { "\(displayName) on \(serverDisplayName)" }
    var switchActionLabel: String { "Switch to \(emailAndServer)" }
    var signOutActionLabel: String { "Sign out of \(emailAndServer)" }

    var accessibilityDescription: String {
        "\(displayName), \(email), \(serverDisplayName), \(serverHost)"
    }
}


/// Local labels do not change authentication or the vault's server identity.
struct AccountNamesEditor: View {
    let account: AccountSummary
    let model: AccountSwitcherModel
    @Environment(\.dismiss) private var dismiss
    @State private var accountName: String
    @State private var serverName: String

    init(account: AccountSummary, model: AccountSwitcherModel) {
        self.account = account
        self.model = model
        _accountName = State(initialValue: account.localDisplayName ?? "")
        _serverName = State(initialValue: account.localServerName ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Account display name", text: $accountName)
                    TextField("Server display name", text: $serverName)
                } footer: {
                    Text("Names are saved only on this device. Leave a name blank to use its default. The server name applies to all accounts on this host.")
                }
                Section("Sign-in details") {
                    LabeledContent("Email", value: account.email)
                    LabeledContent("Server", value: account.serverHost)
                    Text("To use a different server, sign out and add an account with the new server address. Your vault is never moved automatically.")
                        .foregroundStyle(.secondary)
                }
                // TODO: Offer profile-name editing after the auth API exposes a profile update
                // that preserves culture and the optional master-password hint.
            }
            .formStyle(.grouped)
            .navigationTitle("Account Names")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        model.rename(account, accountName: accountName, serverName: serverName)
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 360)
        #endif
    }
}

#if DEBUG
#Preview("Account Switcher Model") {
    AccountAvatar(account: LockedFixture.accounts[0], size: 48)
}
#endif
