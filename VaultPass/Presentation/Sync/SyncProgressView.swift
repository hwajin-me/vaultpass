import SwiftUI

// MARK: - SyncProgressView

/// Shown while the vault is being fetched and decrypted after login.
/// Displays the current progress message from `SyncUseCase.execute(progress:)`.
///
/// This view is purely informational — there are no user actions.
/// It transitions automatically to the vault browser once syncing completes
/// (state transition driven by `LoginViewModel`).
struct SyncProgressView: View {

    let message: String

    var body: some View {
        // Same language as the lock and sign-in screens: the app icon, then the spinner and
        // the current step, centered on the plain window background.
        VStack(spacing: Spacing.authCardGap) {
            LockAppIcon()

            VStack(spacing: Spacing.rowHorizontal) {
                ProgressView()
                    .controlSize(.regular)

                Text(message)
                    .font(Typography.progressLabel)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .animation(AccessibilityInfo.prefersReducedMotion ? nil : .easeInOut, value: message)
                    .accessibilityIdentifier(AccessibilityID.Sync.progressMessage)
            }
            .frame(width: Spacing.lockFieldWidth)
        }
        .frame(minWidth: ControlMetrics.progressWindowMinWidth, minHeight: ControlMetrics.progressWindowMinHeight)
        .padding(Spacing.screenHorizontal)
        // Fills the window; otherwise the root background shows as a lighter box around it.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#if DEBUG
#Preview("Sync Progress View") {
    SyncProgressView(message: "Syncing vault…")
}
#endif
