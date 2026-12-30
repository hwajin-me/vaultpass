import SwiftUI

// MARK: - LoginView

/// The initial authentication screen (User Story 1, FR-001–FR-010).
///
/// Collects server URL, email, and master password, then initiates the login flow
/// via `LoginViewModel`. The view itself is stateless — all logic lives in the VM.
struct LoginView: View {

    @ObservedObject var viewModel: LoginViewModel
    /// Present while another account is being added; then the form offers Cancel.
    @Environment(AccountSwitcherModel.self) private var accounts: AccountSwitcherModel?

    /// Focus state used to advance through fields on Return.
    @FocusState private var focusedField: Field?
    @Environment(\.enterDemo) private var enterDemo
    @State private var serverOptionsExpanded = false

    private enum Field: Hashable {
        case serverURL, email, password
    }

    var body: some View {
        VStack(spacing: Spacing.authCardGap) {
            // MARK: Header
            VStack(spacing: Spacing.headerGap) {
                LockAppIcon()
                LockScreenTitle(text: "Sign In to Your Vault")
                    .accessibilityIdentifier(AccessibilityID.Login.headerTitle)
                Text("Use the account on your self-hosted server.")
                    .font(Typography.screenBody)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                // MARK: Server options — FR-001
                // Collapsed once a server is known; the label still says which one is used.
                Button {
                    serverOptionsExpanded.toggle()
                    if serverOptionsExpanded { focusedField = .serverURL }
                } label: {
                    HStack(spacing: Spacing.authHeaderGap) {
                        Image(systemName: "chevron.right")
                            .imageScale(.small)
                            .rotationEffect(.degrees(serverOptionsExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                        Text(serverSummary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(Typography.screenBody)
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Lines the chevron up with the text inside the fields below.
                .padding(.leading, Spacing.lockFieldInset)
                .accessibilityLabel(serverSummary)
                .accessibilityValue(serverOptionsExpanded ? "Expanded" : "Collapsed")
                .accessibilityHint("Shows or hides the server address.")

                // MARK: Server URL, email, master password — FR-001, FR-003, FR-005
                VStack(spacing: Spacing.authHeaderGap) {
                    LockFieldGroup(isError: viewModel.errorMessage != nil) {
                        if serverOptionsExpanded {
                            LockFieldRow {
                                TextField("Server URL", text: $viewModel.serverURL,
                                          prompt: Text(verbatim: "Server URL (https://vault.example.com)"))
                                    .focused($focusedField, equals: .serverURL)
                                    .autocorrectionDisabled()
                                    .onSubmit { focusedField = .email }
                                    .accessibilityLabel("Server URL")
                                    .accessibilityIdentifier(AccessibilityID.Login.serverURLField)
                            }
                            Divider().padding(.leading, Spacing.lockFieldInset)
                        }
                        LockFieldRow {
                            // No `.username` content type: with it, the field and the secure field
                            // below form a login form for macOS Password AutoFill, whose panel
                            // (AutoFillPanelService) then opened under the focused field: an empty
                            // glass panel over the email and password fields when it had nothing to
                            // offer, and one that could fill and submit a saved password unasked.
                            // The master password is typed here, as on the unlock screen.
                            TextField("Email", text: $viewModel.email)
                                .focused($focusedField, equals: .email)
                                .autocorrectionDisabled()
                                .onSubmit { focusedField = .password }
                                .accessibilityLabel("Email")
                                .accessibilityIdentifier(AccessibilityID.Login.emailField)
                        }
                        Divider().padding(.leading, Spacing.lockFieldInset)
                        LockFieldRow {
                            // No `.password` content type, as in AuthSecretInput: macOS would
                            // open its Passwords menu over the field as soon as it took focus.
                            SecureField("Master Password", text: $viewModel.password)
                                .focused($focusedField, equals: .password)
                                .onSubmit { signIn() }
                                .accessibilityLabel("Master password")
                                .accessibilityIdentifier(AccessibilityID.Login.passwordField)
                        }
                    }
                    .rejectionShake(on: viewModel.errorMessage)

                    // MARK: Error message
                    LockErrorLine(message: viewModel.errorMessage, identifier: AccessibilityID.Login.errorMessage)
                }
            }
            .frame(width: Spacing.authContentWidth)
            .disabled(viewModel.flowState == .loading)

            VStack(spacing: Spacing.pageHeaderBottom) {
                // MARK: Sign In button — FR-007
                Button(action: signIn) {
                    AuthPrimaryLabel(title: "Sign In", loading: viewModel.flowState == .loading)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(LockPrimaryButtonStyle())
                .frame(width: Spacing.authContentWidth)
                .disabled(isSignInDisabled)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier(AccessibilityID.Login.signInButton)

                Button {
                    focusedField = nil
                    viewModel.password = ""
                    enterDemo()
                } label: {
                    Label("Try Demo", systemImage: "play.circle").frame(maxWidth: .infinity)
                }
                .buttonStyle(LockPrimaryButtonStyle(prominent: false))
                .frame(width: Spacing.authContentWidth)
                .disabled(viewModel.flowState == .loading)
                .accessibilityIdentifier("login.demo")
                SSOLoginControls(model: viewModel)

                if let accounts, accounts.isAddingAccount {
                    // Returns to the previous account's unlock screen; nothing is signed out.
                    Button("Cancel") { accounts.onCancelAdd() }
                        .buttonStyle(.plain)
                        .font(Typography.screenBody)
                        .foregroundStyle(.secondary)
                        .keyboardShortcut(.cancelAction)
                        .disabled(viewModel.flowState == .loading)
                        .accessibilityHint("Returns to the previous account.")
                }
            }
        }
        .lockScreenLayout()
        .task(id: viewModel.serverURL) { await viewModel.discoverSSO() }
        .onAppear {
            // Expand before focusing: a collapsed field cannot take focus.
            serverOptionsExpanded = viewModel.serverURL.isEmpty
            focusedField = viewModel.serverURL.isEmpty ? .serverURL : (viewModel.email.isEmpty ? .email : .password)
        }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in viewModel.password = "" }
    }

    // MARK: - Private helpers

    private var isSignInDisabled: Bool {
        if case .loading = viewModel.flowState { return true }
        return viewModel.serverURL.isEmpty || viewModel.email.isEmpty || viewModel.password.isEmpty
    }

    private var serverSummary: String {
        let host = URL(string: viewModel.serverURL.trimmingCharacters(in: .whitespaces))?.host
        return host.map { "Server: \($0)" } ?? "Server options"
    }

    private func signIn() {
        // Return in an empty field moves to it instead of doing nothing.
        if viewModel.serverURL.isEmpty {
            serverOptionsExpanded = true
            focusedField = .serverURL
            return
        }
        if viewModel.email.isEmpty { focusedField = .email; return }
        guard !isSignInDisabled else { return }
        viewModel.signIn()
    }
}

#if DEBUG
#Preview("Login View") {
    CanvasPreview { data in
        LoginView(viewModel: data.root.loginVM)
    }
}
#endif

#if DEBUG
#Preview("Offline · Dark") {
    CanvasPreview { _ in LoginView(viewModel: .sample(error: true)) }
        .preferredColorScheme(.dark)
}
#endif
