import SwiftUI

// MARK: - AboutView

/// Custom About window for VaultPass (replaces the default `NSApp.orderFrontStandardAboutPanel`).
///
/// Surfaces app version, tagline, GitHub link, "Built with" summary, and
/// acknowledgements — letting users verify the full dependency chain without
/// digging into source code. Required by CONSTITUTION §VII (Radical Transparency).
struct AboutView: View {

    // Initialized lazily from Bundle.main — safe here because View.body is @MainActor.
    @State private var viewModel = AboutViewModel.forCurrentApp()

    var body: some View {
        Form {
            Section {
                VStack(spacing: Spacing.headerGap) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: Spacing.unlockIconSize, height: Spacing.unlockIconSize)
                        .accessibilityHidden(true)
                    Text(viewModel.appName)
                        .font(Typography.screenHeading)
                        .accessibilityAddTraits(.isHeader)
                    Text(viewModel.tagline)
                        .font(Typography.screenBody)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Spacing.pageMargin)
                LabeledContent("Version", value: viewModel.version)
            }
            Section("Resources") {
                Link(destination: viewModel.gitHubURL) {
                    Label("View on GitHub", systemImage: "arrow.up.right.square")
                }
                Link(destination: viewModel.privacyPolicyURL) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
                .accessibilityLabel("Privacy Policy")
            }
            Section {
                LabeledContent("Built with", value: "Swift 6.2 + SwiftUI")
            } footer: {
                Text("Open source — all crypto is publicly auditable")
            }
            Section("Acknowledgements") {
                ForEach(viewModel.acknowledgements, id: \.self) { entry in
                    Text(entry).font(Typography.fieldLabel)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: Spacing.authWindowWidth, height: ControlMetrics.editorMinHeight)
    }
}

#if DEBUG
#Preview("About View") {
    AboutView()
}
#endif
