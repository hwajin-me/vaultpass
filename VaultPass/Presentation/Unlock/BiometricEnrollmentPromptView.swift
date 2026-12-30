import LocalAuthentication
import SwiftUI

/// Sheet prompt offering the user to enable biometric unlock.
///
/// Shown once after the first successful password unlock (`.firstTime`),
/// or after biometric invalidation (`.reEnrollAfterInvalidation`).
/// See spec `biometric-unlock` and design Decision 7.
struct BiometricEnrollmentPromptView: View {

    let reason: EnrollmentReason
    let onEnable: () -> Void
    let onDismiss: () -> Void

    private var biometryName: String {
        switch LAContext().biometryType {
        case .touchID: return "Touch ID"
        case .faceID:  return "Face ID"
        default:       return "Biometrics"
        }
    }

    var body: some View {
        VStack(spacing: Spacing.pageMargin) {
            Image(systemName: biometrySystemImage)
                .font(Typography.screenIcon)
                .foregroundStyle(AccentStyle.text)
                .accessibilityHidden(true)

            Text(heading)
                .font(Typography.fieldLabelProminent)
                .multilineTextAlignment(.center)

            Text(bodyText)
                .font(Typography.screenBody)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: Spacing.authContentWidth)

            VStack(spacing: Spacing.itemRowGap) {
                Button(enableButtonLabel) { onEnable() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [])

                Button("Not now") { onDismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.authCardPadding)
        .frame(maxWidth: Spacing.authCardWidth)
    }

    // MARK: - Copy

    private static var changeDetail: String {
        LAContext().biometryType == .faceID ? "" : " — a fingerprint was added or removed"
    }

    private var heading: String {
        switch reason {
        case .firstTime:
            return "Enable \(biometryName) to unlock faster"
        case .reEnrollAfterInvalidation:
            return "Re-enable \(biometryName)"
        }
    }

    private var bodyText: String {
        switch reason {
        case .firstTime:
            return "You can also enable this in Settings at any time."
        case .reEnrollAfterInvalidation:
            return "Your \(biometryName) settings changed\(Self.changeDetail). For your security, VaultPass disabled \(biometryName) unlock. Would you like to re-enable it?"
        }
    }

    private var enableButtonLabel: String {
        switch reason {
        case .firstTime:
            return "Enable \(biometryName)"
        case .reEnrollAfterInvalidation:
            return "Re-enable \(biometryName)"
        }
    }

    private var biometrySystemImage: String {
        switch LAContext().biometryType {
        case .touchID: return "touchid"
        case .faceID:  return "faceid"
        default:       return "person.badge.key"
        }
    }
}

#if DEBUG
#Preview("Biometric Enrollment Prompt View") {
    BiometricEnrollmentPromptView(reason: .firstTime, onEnable: {}, onDismiss: {})
}
#endif
