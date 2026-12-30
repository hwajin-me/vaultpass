import SwiftUI

/// Avatar, name, email and server host, as the footer and Settings list show an account.
struct AccountRow: View {
    let account: AccountSummary

    var body: some View {
        HStack(spacing: Spacing.headerGap) {
            AccountAvatar(account: account, size: Spacing.itemRowIconSize)
            VStack(alignment: .leading, spacing: Spacing.compact) {
                Text(account.displayName)
                    .font(Typography.listTitle)
                    .lineLimit(1)
                // Without a custom name the title already is the email: repeat only the server then.
                Text(account.displayName == account.email
                     ? account.serverDisplayName
                     : "\(account.email) · \(account.serverDisplayName)")
                    .font(Typography.listSubtitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

/// Asks before signing an account out.
struct SignOutConfirmation: ViewModifier {
    @Binding var account: AccountSummary?
    let signOut: (String) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            // The server is named too: one email can be signed in on two servers.
            "Sign out of \(account?.emailAndServer ?? "this account")?",
            isPresented: Binding(get: { account != nil }, set: { if !$0 { account = nil } }),
            presenting: account
        ) { entry in
            Button("Sign Out", role: .destructive) { signOut(entry.id) }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("The sign-in, keys and local copy of \(entry.email) on \(entry.serverHost) are removed from \(DeviceWording.thisDevice). Other accounts stay signed in.")
        }
    }
}

#if DEBUG
#Preview("Account Row") {
    AccountRow(account: LockedFixture.accounts[0])
}
#endif
