import AppKit
import Combine
import LocalAuthentication
import SwiftUI

// MARK: - UnlockView

/// The vault unlock screen shown to returning users (User Story 2, FR-003, FR-039).
///
/// Modelled after the macOS Passwords lock screen: the app icon (with the inline Touch ID
/// badge), "VaultPass Is Locked", one line naming the account (a menu to switch accounts, add one
/// or sign out), grouped password entry and a prominent unlock action. A rejected password
/// shakes the field and shows one red line under it. Biometric unlock auto-triggers on
/// appearance when enabled; the "Unlock with Touch ID" button retries it.
struct UnlockView: View {

    @ObservedObject var viewModel: UnlockViewModel
    @Environment(AccountSwitcherModel.self) private var accounts: AccountSwitcherModel?

    @FocusState private var passwordFocused: Bool
    @State private var confirmingSignOut: AccountSummary?
    @Environment(\.enterDemo) private var enterDemo

    var body: some View {
        VStack(spacing: Spacing.authCardGap) {
            VStack(spacing: Spacing.headerGap) {
                // MARK: App icon + biometric badge
                ZStack(alignment: .bottomTrailing) {
                    LockAppIcon()

                    // Inline Touch ID badge — LAAuthenticationView routes auth through
                    // the app's own view hierarchy so no system modal dialog appears.
                    // Re-armed via .id(biometricContextVersion) after each attempt.
                    if viewModel.biometricUnlockAvailable {
                        EmbeddedTouchIDView(context: viewModel.biometricContext)
                        .frame(width: Spacing.biometricBadgeSize, height: Spacing.biometricBadgeSize)
                        .offset(x: Spacing.biometricBadgeOffset, y: Spacing.biometricBadgeOffset)
                        .id(viewModel.biometricContextVersion)
                        .accessibilityIdentifier(AccessibilityID.Unlock.biometricBadge)
                    }
                }

                // MARK: Title
                LockScreenTitle(text: "VaultPass Is Locked")
                    .accessibilityIdentifier(AccessibilityID.Unlock.headerTitle)

                // MARK: Account line — FR-003, FR-039
                Text("Enter your master password to access your vault.")
                    .font(Typography.screenBody)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            // MARK: Account, password and actions: one column of equally wide, equally high capsules
            VStack(spacing: Spacing.rowHorizontal) {
                accountLine
                LockFieldGroup(isError: viewModel.errorMessage != nil) {
                    LockFieldRow {
                        SecureField("Master Password", text: $viewModel.password)
                            .focused($passwordFocused)
                            .onSubmit { unlockIfReady() }
                            .accessibilityLabel("Master password")
                            .accessibilityIdentifier(AccessibilityID.Unlock.passwordField)
                    }
                }
                .rejectionShake(on: viewModel.errorMessage)

                if viewModel.biometricPausedForPassword {
                    Text("Enter your master password. Touch ID is available again after that.")
                        .font(Typography.screenBody)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(width: Spacing.authContentWidth)
                }
                Button(action: unlockIfReady) {
                    AuthPrimaryLabel(title: "Unlock", loading: viewModel.flowState == .loading)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(LockPrimaryButtonStyle())
                .frame(width: Spacing.authContentWidth)
                .disabled(isUnlockDisabled)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier(AccessibilityID.Unlock.unlockButton)

                if viewModel.biometricUnlockAvailable {
                    // Re-arms with a fresh LAContext: one that already evaluated cannot run again.
                    Button {
                        viewModel.requestBiometricUnlock()
                    } label: {
                        Label("Unlock with \(biometricMethodName)", systemImage: Self.biometricSymbol)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(LockPrimaryButtonStyle(prominent: false))
                    .frame(width: Spacing.authContentWidth)
                    .disabled(viewModel.flowState != .unlock)
                }

                // Works without the password: sample data in memory, nothing of the locked vault.
                Button {
                    passwordFocused = false
                    viewModel.password = ""
                    enterDemo()
                } label: {
                    Label("Try Demo", systemImage: "play.circle").frame(maxWidth: .infinity)
                }
                .buttonStyle(LockPrimaryButtonStyle(prominent: false))
                .frame(width: Spacing.authContentWidth)
                .disabled(viewModel.flowState != .unlock)
                .accessibilityIdentifier(AccessibilityID.Unlock.demoButton)

                // Last, with its height reserved: a rejection neither moves the controls nor leaves
                // a hole between the field and its button. The field itself turns red and shakes.
                LockErrorLine(message: viewModel.errorMessage, identifier: AccessibilityID.Unlock.errorMessage)
            }
        }
        .frame(width: Spacing.authContentWidth)
        .lockScreenLayout()
        .onAppear { passwordFocused = true }
        .onDisappear { viewModel.password = "" }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in viewModel.password = "" }
        // .task(id:) re-fires whenever biometricContextVersion changes (re-arm).
        // By the time the task runs, SwiftUI has re-rendered EmbeddedTouchIDView
        // with the new LAContext — so evaluatePolicy routes inline, not to a modal.
        .task(id: viewModel.biometricContextVersion) {
            viewModel.triggerEmbeddedBiometricIfAvailable()
        }
        .onReceive(Self.sensorUsableAgain) { _ in viewModel.resumeBiometrics() }
        .sheet(isPresented: $viewModel.showEnrollmentPrompt) {
            BiometricEnrollmentPromptView(
                reason: viewModel.enrollmentReason,
                onEnable: { viewModel.confirmEnrollBiometric() },
                onDismiss: { viewModel.dismissEnrollmentPrompt() }
            )
            .vaultpassWindowChrome()
            .accessibilityIdentifier(AccessibilityID.Unlock.enrollmentPrompt)
        }
    }

    /// The moments after which Touch ID can work although it could not before. Waking posts
    /// several of these in a row; one re-arm is enough.
    private static let sensorUsableAgain = Publishers.MergeMany(
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification),
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification),
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification),
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification),
        // No public constant exists for the end of the macOS lock screen.
        DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))
    )
    .debounce(for: .milliseconds(300), scheduler: RunLoop.main)

    // MARK: - Account line

    /// Avatar, email and server of the locked account. With the account directory it is a
    /// menu that switches to another account, adds one or signs this one out; this account
    /// stays signed in unless Sign Out is confirmed.
    @ViewBuilder private var accountLine: some View {
        if let accounts {
            let active = accounts.active
            Menu {
                ForEach(accounts.others) { other in
                    Button("\(other.displayName) — \(other.serverHost)") { accounts.onSwitch(other.id) }
                        .accessibilityLabel(other.switchActionLabel)
                }
                if !accounts.others.isEmpty { Divider() }
                Button("Add Account…", systemImage: "person.badge.plus") { accounts.onAdd() }
                if let active {
                    Divider()
                    Button("Sign Out of \(active.email)…", systemImage: "rectangle.portrait.and.arrow.right") {
                        confirmingSignOut = active
                    }
                    .accessibilityLabel(active.signOutActionLabel)
                }
            } label: {
                HStack(spacing: Spacing.authHeaderGap) {
                    if let active {
                        AccountAvatar(account: active, size: Spacing.lockAvatarSize)
                    }
                    Text(viewModel.email)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let host = active?.serverHost {
                        Text("· \(host)")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .imageScale(.small)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .font(Typography.screenBody)
                .padding(.horizontal, Spacing.lockFieldInset)
                // The same size, fill and hairline as the password field below.
                .frame(width: Spacing.authContentWidth, height: Spacing.lockFieldHeight)
                .background(Color(nsColor: .textBackgroundColor), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(Color(nsColor: .separatorColor), lineWidth: Spacing.lockFieldBorder)
                }
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help("Switch accounts, add an account or sign out")
            .accessibilityLabel("Account: \(active?.accessibilityDescription ?? viewModel.email)")
            .accessibilityHint("Switch to another account, add an account or sign out.")
            .accessibilityIdentifier(AccessibilityID.Unlock.switchAccount)
            .modifier(SignOutConfirmation(account: $confirmingSignOut, signOut: accounts.onSignOut))
            .alert("Account", isPresented: Binding(
                get: { accounts.errorMessage != nil },
                set: { if !$0 { accounts.errorMessage = nil } }
            )) {
                Button("OK") { accounts.errorMessage = nil }
            } message: {
                Text(accounts.errorMessage ?? "")
            }
        } else {
            // No account directory (previews): the email and the plain way to the sign-in form.
            VStack(spacing: Spacing.authHeaderGap) {
                Text(viewModel.email)
                    .font(Typography.screenBody)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(AccessibilityID.Unlock.emailLabel)
                Button("Sign in with a different account") {
                    viewModel.signInWithDifferentAccount()
                }
                .buttonStyle(.link)
                .font(Typography.screenBody)
                .accessibilityIdentifier(AccessibilityID.Unlock.switchAccount)
            }
        }
    }

    // MARK: - Private

    private var isUnlockDisabled: Bool {
        if case .loading = viewModel.flowState { return true }
        return viewModel.password.isEmpty
    }

    private func unlockIfReady() {
        guard !isUnlockDisabled else { return }
        viewModel.unlock()
    }

    private var biometricMethodName: String { Self.biometricMethodName }

    /// Read once: the hardware does not change while VaultPass runs, and an LAContext per render
    /// is wasted work on every keystroke in the password field.
    private static let biometricMethodName: String = {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .touchID: return "Touch ID"
        case .faceID:  return "Face ID"
        default:       return "Biometrics"
        }
    }()

    private static let biometricSymbol: String = {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return context.biometryType == .faceID ? "faceid" : "touchid"
    }()

}

#if DEBUG
#Preview("Unlock View") {
    CanvasPreview { data in
        UnlockView(viewModel: data.unlock)
    }
}
#endif
