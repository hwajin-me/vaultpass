import SwiftUI

// MARK: - TOTPPromptView

/// Two-factor authentication prompt shown when the server requires an authenticator-app code.
/// (User Story 1, FR-016, FR-050)
///
/// Uses the same `LoginViewModel` as `LoginView`; the VM transitions to `.vault` on success.
struct TOTPPromptView: View {

    @ObservedObject var viewModel: LoginViewModel

    @State private var totpCode:      String = ""
    @State private var rememberDevice: Bool  = false
    @FocusState private var codeFieldFocused: Bool

    var body: some View {
        VStack(spacing: Spacing.authCardGap) {
            // MARK: Header
            VStack(spacing: Spacing.headerGap) {
                LockAppIcon()
                LockScreenTitle(text: "Two-Step Login")
                    .accessibilityIdentifier(AccessibilityID.TOTP.headerTitle)
                Text("Enter the 6-digit code from your authenticator app.")
                    .font(Typography.screenBody)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            // MARK: Code field with inline continue arrow
            VStack(spacing: Spacing.authHeaderGap) {
                LockPillField(
                    isFocused: codeFieldFocused,
                    isBusy: viewModel.flowState == .loading,
                    isError: viewModel.errorMessage != nil,
                    canSubmit: !isSubmitDisabled,
                    submitLabel: "Continue",
                    submitIdentifier: AccessibilityID.TOTP.continueButton,
                    submit: submitIfReady
                ) {
                    TextField("000000", text: $totpCode)
                        .font(Typography.lockCode)
                        .textContentType(.oneTimeCode)
                        .focused($codeFieldFocused)
                        .onChange(of: totpCode) { _, new in
                            // Enforce 6 digits.
                            totpCode = String(new.filter(\.isNumber).prefix(6))
                        }
                        .onSubmit { submitIfReady() }
                        .accessibilityLabel("Authentication code")
                        .accessibilityIdentifier(AccessibilityID.TOTP.codeField)
                }
                .rejectionShake(on: viewModel.errorMessage)

                // MARK: Error message
                LockErrorLine(message: viewModel.errorMessage, identifier: AccessibilityID.TOTP.errorMessage)
            }

            VStack(spacing: Spacing.pageHeaderBottom) {
                // MARK: Remember device — FR-050
                Toggle("Remember this device", isOn: $rememberDevice)
                    .accessibilityIdentifier(AccessibilityID.TOTP.rememberToggle)

                // MARK: Cancel button
                // Cancelling clears in-memory key material (stretched keys + password hash)
                // that was retained from the initial password-login step (Constitution §III).
                Button("Cancel") {
                    viewModel.cancelTOTP()
                }
                .buttonStyle(.plain)
                .font(Typography.screenBody)
                .foregroundStyle(.secondary)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier(AccessibilityID.TOTP.cancelButton)
            }
        }
        .lockScreenLayout()
        .onDisappear { totpCode = "" }
        .onAppear { codeFieldFocused = true }
    }

    // MARK: - Private helpers

    private var isSubmitDisabled: Bool {
        if case .loading = viewModel.flowState { return true }
        return totpCode.count != 6
    }

    private func submitIfReady() {
        guard !isSubmitDisabled else { return }
        viewModel.submitTOTP(code: totpCode, rememberDevice: rememberDevice)
    }
}

#if DEBUG
#Preview("TOTPPrompt View") {
    CanvasPreview { data in
        TOTPPromptView(viewModel: data.root.loginVM)
    }
}
#endif
