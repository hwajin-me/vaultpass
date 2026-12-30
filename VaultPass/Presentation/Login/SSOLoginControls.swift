import SwiftUI

/// Shared controls for macOS and iOS; the container routes success to master-password unlock.
///
/// A server that confirmed SSO (Vaultwarden) gets one button. Otherwise the organization
/// identifier entry sits in a collapsed group, so password sign-in stays the main path.
struct SSOLoginControls: View {
    @ObservedObject var model: LoginViewModel
    @State private var expanded = false

    var body: some View {
        if model.ssoAvailable {
            if model.ssoDirect {
                Button("Sign in with SSO", systemImage: "person.badge.key") { model.signInWithSSO() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(model.flowState != .login)
                    .accessibilityHint(Self.hint)
            } else {
                DisclosureGroup("Enterprise single sign-on", isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: Spacing.rowHorizontal) {
                        TextField("Organization identifier", text: $model.ssoIdentifier)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("SSO organization identifier")
                            .onSubmit { model.signInWithSSO() }
                        Button("Continue with SSO", systemImage: "person.badge.key") { model.signInWithSSO() }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .disabled(model.flowState != .login
                                      || model.ssoIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityHint(Self.hint)
                    }
                    .padding(.top, Spacing.cardTop)
                }
                // A remembered identifier means this person used SSO here before.
                .onAppear { expanded = !model.ssoIdentifier.isEmpty }
            }
        }
    }

    private static let hint = "Authenticates in your browser, then asks for your master password to unlock the vault."
}

#if DEBUG
#Preview("Organization") { SSOLoginControls(model: .sample()) }
#Preview("Direct") { SSOLoginControls(model: .sample(direct: true)) }
#endif
