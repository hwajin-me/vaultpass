import LocalAuthentication
import SwiftUI
import UIKit

// Sign-in, two-step login and unlock. Same view models as the Mac; the layout follows
// 1Password's lock screen: mark, account, one field, one button.

/// VaultPass's mark on the lock screen and the privacy cover: the app icon itself.
struct LockMark: View {
    /// iOS has no API for the app's own icon; the file name comes from the built Info.plist.
    private static let icon: UIImage? = {
        let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        return (primary?["CFBundleIconFiles"] as? [String])?.last.flatMap { UIImage(named: $0) }
    }()

    var body: some View {
        Group {
            if let icon = Self.icon { Image(uiImage: icon).resizable() } else { Image(systemName: "lock.fill").resizable() }
        }
        .scaledToFit()
        .frame(width: MobileMetrics.lockIcon, height: MobileMetrics.lockIcon)
        .clipShape(.rect(cornerRadius: MobileMetrics.lockIcon * 0.225, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// Centers a form, keeps it readable on iPad and lets it scroll above the keyboard.
private struct AuthLayout<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.authCardGap) { content }
                .frame(maxWidth: MobileMetrics.formMaxWidth)
                .padding(MobileMetrics.pageMargin)
                .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        // Also behind the keyboard, which shrinks the scroll view.
        .background { Color(uiColor: .systemGroupedBackground).ignoresSafeArea() }
    }
}

/// One glass surface per form group with a high-contrast fallback.
private struct AuthFields<Content: View>: View {
    let isError: Bool
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .glassSurface(shape)
            .overlay { if isError { shape.strokeBorder(.red) } }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: MobileMetrics.cardCorner, style: .continuous) }
}

private extension View {
    func authField() -> some View {
        padding(.horizontal, MobileMetrics.rowGap).frame(minHeight: MobileMetrics.authControl)
    }
}

/// The buttons of the sign-in and unlock forms: full width, the fields' height and corner, so
/// fields and buttons read as one column. The main action is tinted; the others are plain glass.
private struct AuthButtonStyle: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: MobileMetrics.cardCorner, style: .continuous)
        configuration.label
            .font(prominent ? .headline : .body.weight(.medium))
            .foregroundStyle(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
            .frame(maxWidth: .infinity, minHeight: MobileMetrics.authControl)
            .contentShape(shape)
            .glassSurface(shape, interactive: true, tint: prominent && isEnabled ? .accentColor : nil)
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.5)
    }
}

private struct AuthErrorLine: View {
    let message: String?
    var body: some View {
        if let message { InlineNotice(message: message, isError: true).multilineTextAlignment(.leading) }
    }
}

private struct AuthButton: View {
    let title: String
    let busy: Bool
    var symbol: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if busy { ProgressView().tint(.white).accessibilityLabel("Working") }
                else if let symbol { Label(title, systemImage: symbol) }
                else { Text(title) }
            }
        }
        .buttonStyle(AuthButtonStyle(prominent: true))
    }
}

// MARK: - Login

struct LoginScreen: View {
    @State private var demo = false
    @ObservedObject var model: LoginViewModel
    @Environment(AccountSwitcherModel.self) private var accounts
    @FocusState private var focus: Field?
    private enum Field { case server, email, password }

    private var busy: Bool { model.flowState == .loading }
    private var isComplete: Bool { !model.serverURL.isEmpty && !model.email.isEmpty && !model.password.isEmpty }

    var body: some View {
        AuthLayout {
            LockMark()
            VStack(spacing: Spacing.headerGap) {
                Text("Sign In to Your Vault").font(.title.bold()).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(AccessibilityID.Login.headerTitle)
                Text("Use the account on your Bitwarden or Vaultwarden server.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button {
                focus = nil
                model.password = ""
                demo = true
            } label: {
                Label("Try Demo", systemImage: "play.circle")
            }
            .buttonStyle(AuthButtonStyle())
            .disabled(busy)
            .accessibilityIdentifier("login.demo")
            AuthFields(isError: model.errorMessage != nil) {
                TextField("Server URL", text: $model.serverURL, prompt: Text(verbatim: "https://vault.example.com"))
                    .keyboardType(.URL).textContentType(.URL)
                    .focused($focus, equals: .server).submitLabel(.next).onSubmit { focus = .email }
                    .accessibilityLabel("Server URL")
                    .accessibilityIdentifier(AccessibilityID.Login.serverURLField)
                    .authField().contentShape(Rectangle()).onTapGesture { focus = .server }
                Divider().padding(.leading, MobileMetrics.rowGap)
                TextField("Email", text: $model.email)
                    .keyboardType(.emailAddress).textContentType(.username)
                    .focused($focus, equals: .email).submitLabel(.next).onSubmit { focus = .password }
                    .accessibilityIdentifier(AccessibilityID.Login.emailField)
                    .authField().contentShape(Rectangle()).onTapGesture { focus = .email }
                Divider().padding(.leading, MobileMetrics.rowGap)
                SecureField("Master Password", text: $model.password)
                    // System Password AutoFill can fill it with Face ID or Touch ID, also after a reinstall.
                    .textContentType(.password)
                    .focused($focus, equals: .password).submitLabel(.go).onSubmit(signIn)
                    .accessibilityIdentifier(AccessibilityID.Login.passwordField)
                    .authField().contentShape(Rectangle()).onTapGesture { focus = .password }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(busy)
            AuthErrorLine(message: model.errorMessage)
            AuthButton(title: "Sign In", busy: busy, action: signIn)
                .disabled(busy || !isComplete)
                .accessibilityIdentifier(AccessibilityID.Login.signInButton)
            SSOLoginControls(model: model)
                .disabled(busy)
            if accounts.isAddingAccount {
                Button("Cancel") { accounts.onCancelAdd() }
                    .disabled(busy)
                    .accessibilityHint("Returns to the previous account.")
            }
        }
        .fullScreenCover(isPresented: $demo) { ReviewDemoView() }
        .onAppear { focus = model.serverURL.isEmpty ? .server : (model.email.isEmpty ? .email : .password) }
        .task(id: model.serverURL) { await model.discoverSSO() }
        .onDisappear { model.password = "" }
    }

    private func signIn() {
        guard !busy else { return }
        if model.serverURL.isEmpty { focus = .server } else if model.email.isEmpty { focus = .email }
        else if model.password.isEmpty { focus = .password } else { focus = nil; model.signIn() }
    }
}

// MARK: - Two-step login

struct TwoStepScreen: View {
    @ObservedObject var model: LoginViewModel
    @State private var code = ""
    @State private var remember = false
    @FocusState private var focused: Bool

    private var busy: Bool { model.flowState == .loading }

    var body: some View {
        AuthLayout {
            LockMark()
            VStack(spacing: Spacing.headerGap) {
                Text("Two-Step Login").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text("Enter the 6-digit code from your authenticator app.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            AuthFields(isError: model.errorMessage != nil) {
                TextField("Code", text: $code, prompt: Text(verbatim: "000000"))
                    .font(.title2.monospacedDigit())
                    .multilineTextAlignment(.center)
                    .keyboardType(.numberPad).textContentType(.oneTimeCode)
                    .focused($focused)
                    .onChange(of: code) { _, new in
                        let digits = String(new.filter { $0.isASCII && $0.isNumber }.prefix(6))
                        if digits != new { code = digits }
                    }
                    .accessibilityLabel("Authentication code")
                    .accessibilityIdentifier(AccessibilityID.TOTP.codeField)
                    .authField().contentShape(Rectangle()).onTapGesture { focused = true }
                Divider().padding(.leading, MobileMetrics.rowGap)
                Toggle("Remember this device", isOn: $remember).authField()
            }
            .disabled(busy)
            AuthErrorLine(message: model.errorMessage)
            AuthButton(title: "Continue", busy: busy) { model.submitTOTP(code: code, rememberDevice: remember) }
                .disabled(busy || code.count != 6)
                .accessibilityIdentifier(AccessibilityID.TOTP.continueButton)
            // Cancelling also clears the key material kept from the password step.
            Button("Cancel") { model.cancelTOTP() }.disabled(busy)
        }
        .onAppear { focused = true }
        .onDisappear { code = "" }
    }
}

// MARK: - Unlock

struct UnlockScreen: View {
    @ObservedObject var model: UnlockViewModel
    @Environment(AccountSwitcherModel.self) private var accounts
    @Environment(\.scenePhase) private var phase
    @FocusState private var focused: Bool
    @State private var signingOut: AccountSummary?
    /// The prompt already shown: one model asks once by itself. Face ID makes the scene
    /// inactive, so reacting to every activation would ask again right after a cancel.
    @State private var askedVersion: Int?
    @State private var demo = false

    private var busy: Bool { model.flowState != .unlock }

    var body: some View {
        AuthLayout {
            LockMark()
            Text("VaultPass Is Locked").font(.title.bold()).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(AccessibilityID.Unlock.headerTitle)
            Text("Enter your master password to access your vault.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            accountMenu
            AuthFields(isError: model.errorMessage != nil) {
                SecureField("Master Password", text: $model.password)
                    // System Password AutoFill can fill it with Face ID or Touch ID, also after a reinstall.
                    .textContentType(.password)
                    .focused($focused).submitLabel(.go).onSubmit(unlock)
                    .disabled(busy)
                    .accessibilityIdentifier(AccessibilityID.Unlock.passwordField)
                    .authField().contentShape(Rectangle()).onTapGesture { if !busy { focused = true } }
            }
            AuthErrorLine(message: model.errorMessage)
            if model.biometricPausedForPassword {
                Text("Enter your master password. \(Biometry.name) is available again after that.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            VStack(spacing: MobileMetrics.rowGap) {
                AuthButton(title: "Unlock", busy: busy, action: unlock)
                    .disabled(busy || model.password.isEmpty)
                    .accessibilityIdentifier(AccessibilityID.Unlock.unlockButton)
                if model.biometricUnlockAvailable {
                    Button("Unlock with \(Biometry.name)", systemImage: Biometry.symbol) { model.requestBiometricUnlock() }
                        .buttonStyle(AuthButtonStyle())
                        .disabled(busy)
                }
                // Works without the password: sample data in memory, nothing of the locked vault.
                Button {
                    focused = false
                    model.password = ""
                    demo = true
                } label: {
                    Label("Try Demo", systemImage: "play.circle")
                }
                .buttonStyle(AuthButtonStyle())
                .disabled(busy)
                .accessibilityIdentifier(AccessibilityID.Unlock.demoButton)
            }
        }
        .onAppear { if !model.biometricUnlockAvailable { focused = true } }
        .onDisappear { model.password = "" }
        .fullScreenCover(isPresented: $demo, onDismiss: askIfNeeded) { ReviewDemoView() }
        .onChange(of: phase, initial: true) { _, phase in
            switch phase {
            case .active: askIfNeeded()
            case .background: askedVersion = nil; model.password = ""
            default: break
            }
        }
        .onChange(of: model.biometricContextVersion) { askIfNeeded() }
        .sheet(isPresented: $model.showEnrollmentPrompt) {
            BiometricEnrollmentPromptView(reason: model.enrollmentReason, onEnable: { model.confirmEnrollBiometric() },
                                          onDismiss: { model.dismissEnrollmentPrompt() })
                .presentationDetents([.medium])
                // Both buttons continue the unlock; a swipe would leave it waiting.
                .interactiveDismissDisabled()
        }
        .modifier(SignOutConfirmation(account: $signingOut, signOut: accounts.onSignOut))
        .accountErrorAlert(accounts)
    }

    private func askIfNeeded() {
        // Only a prompt that can be shown counts as asked; otherwise the next activation tries again.
        guard !demo, phase == .active, askedVersion != model.biometricContextVersion, model.biometricUnlockAvailable else { return }
        askedVersion = model.biometricContextVersion
        model.triggerEmbeddedBiometricIfAvailable()
    }

    private func unlock() {
        guard !busy, !model.password.isEmpty else { return }
        focused = false
        model.unlock()
    }

    private var accountMenu: some View {
        Menu {
            ForEach(accounts.others) { other in
                Button { accounts.onSwitch(other.id) } label: { Text(other.displayName); Text(other.serverDisplayName) }
                    .accessibilityLabel(other.switchActionLabel)
            }
            Button("Add Account…", systemImage: "person.badge.plus") { accounts.onAdd() }
            if let active = accounts.active {
                Button("Sign Out…", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { signingOut = active }
                    .accessibilityLabel(active.signOutActionLabel)
            }
        } label: {
            HStack(spacing: Spacing.headerGap) {
                if let active = accounts.active { AccountAvatar(account: active, size: 28) }
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.email).lineLimit(1).truncationMode(.middle)
                    if let host = accounts.active?.serverDisplayName {
                        Text(host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: Spacing.headerGap)
                Image(systemName: "chevron.down").imageScale(.small).foregroundStyle(.secondary)
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, MobileMetrics.rowGap)
            .frame(maxWidth: .infinity, minHeight: MobileMetrics.authControl, alignment: .leading)
            .glassSurface(RoundedRectangle(cornerRadius: MobileMetrics.cardCorner, style: .continuous), interactive: true)
        }
        .disabled(busy)
        .accessibilityLabel("Account: \(accounts.active?.accessibilityDescription ?? model.email)")
        .accessibilityHint("Switch to another account, add an account or sign out.")
    }
}

// MARK: - Helpers

/// The device's biometric method, read once: hardware does not change while the app runs.
enum Biometry {
    private static let type: LABiometryType = {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return context.biometryType
    }()
    static var name: String {
        switch type {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        default: "Biometrics"
        }
    }
    static var symbol: String {
        switch type {
        case .faceID: "faceid"
        case .opticID: "opticid"
        default: "touchid"
        }
    }
}

extension View {
    func accountErrorAlert(_ accounts: AccountSwitcherModel) -> some View {
        alert("Account", isPresented: Binding(get: { accounts.errorMessage != nil },
                                              set: { if !$0 { accounts.errorMessage = nil } })) {
            Button("OK") { accounts.errorMessage = nil }
        } message: {
            Text(accounts.errorMessage ?? "")
        }
    }
}

#if DEBUG
#Preview("Login") {
    CanvasPreview { data in
        LoginScreen(model: data.root.loginVM)
    }
}

#Preview("TwoStep") {
    CanvasPreview { data in
        TwoStepScreen(model: data.root.loginVM)
    }
}

#Preview("Unlock") {
    CanvasPreview { data in
        UnlockScreen(model: data.unlock)
    }
}
#endif
