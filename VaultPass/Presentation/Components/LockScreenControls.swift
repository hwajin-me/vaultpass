import AppKit
import SwiftUI

// Shared pieces of the lock, sign-in, two-step and sync screens. They follow the macOS
// Passwords lock screen: the window background only (no card), the real app icon, a large
// title and one pill-shaped field with its submit arrow inside. These screens are content,
// not the navigation layer, so nothing here uses Liquid Glass.

// MARK: - Layout

/// Centers the screen's content in the window, on the plain window background, with the
/// toolbar hidden and the window kept large enough for the whole stack.
struct LockScreenLayout: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(Spacing.screenHorizontal)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
            .toolbarVisibility(.hidden, for: .windowToolbar)
            .frame(minWidth: Spacing.authWindowWidth, minHeight: Spacing.authWindowHeight)
    }
}

extension View {
    func lockScreenLayout() -> some View { modifier(LockScreenLayout()) }
}

/// The app's own icon, as the Passwords lock screen shows its icon. Decorative: the title
/// under it names the screen.
struct LockAppIcon: View {
    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: Spacing.lockIconSize, height: Spacing.lockIconSize)
            .accessibilityHidden(true)
    }
}

/// The large screen title. Marked as a header so VoiceOver's heading navigation lands on it.
struct LockScreenTitle: View {
    let text: String
    var body: some View {
        Text(text)
            .font(Typography.lockTitle)
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Pill field

/// A large rounded field with a circular submit arrow inside its trailing edge. While
/// `isBusy`, a spinner replaces the arrow. The border turns the accent color while focused and
/// red while `isError`; the error text itself is a `LockErrorLine` under the field, so the
/// state is never shown by color alone.
///
/// `field` is a plain-styled `SecureField` or `TextField`: the pill draws the border, so a
/// rounded-border style inside it would draw a second one.
struct LockPillField<Field: View>: View {
    let isFocused: Bool
    let isBusy: Bool
    let isError: Bool
    let canSubmit: Bool
    /// Spoken and shown on hover for the arrow ("Unlock", "Continue").
    let submitLabel: String
    let submitIdentifier: String
    let submit: () -> Void
    private let field: Field

    init(isFocused: Bool, isBusy: Bool, isError: Bool, canSubmit: Bool,
         submitLabel: String, submitIdentifier: String, submit: @escaping () -> Void,
         @ViewBuilder field: () -> Field) {
        self.isFocused = isFocused
        self.isBusy = isBusy
        self.isError = isError
        self.canSubmit = canSubmit
        self.submitLabel = submitLabel
        self.submitIdentifier = submitIdentifier
        self.submit = submit
        self.field = field()
    }

    var body: some View {
        // The pill is the floating control and carries the glass; the arrow inside it is plain
        // (a glass button inside a glass field would stack two translucent layers).
        GlassEffectContainer(spacing: Spacing.headerGap) {
            HStack(spacing: Spacing.headerGap) {
                field
                    .textFieldStyle(.plain)
                    .font(Typography.lockField)
                    .disabled(isBusy)
                submitControl
            }
            .padding(.leading, Spacing.lockFieldInset)
            .padding(.trailing, Spacing.lockSubmitInset)
            .frame(width: Spacing.lockFieldWidth, height: Spacing.lockFieldHeight)
            .glassSurface(Capsule())
            .overlay {
                // Glass draws its own edge; a colored ring is added only to say "focused" or
                // "wrong password" (the error line below says it in words too).
                if emphasized {
                    Capsule().strokeBorder(borderColor, lineWidth: Spacing.lockFieldBorder * 2)
                }
            }
        }
        .controlSize(.large)
    }

    @ViewBuilder private var submitControl: some View {
        if isBusy {
            ProgressView()
                .controlSize(.small)
                .frame(width: Spacing.lockSubmitSize, height: Spacing.lockSubmitSize)
                .accessibilityLabel("Please wait")
        } else {
            Button(action: submit) {
                // Like the macOS login window: an arrow in a filled circle, accent once a
                // password can be submitted, secondary (and disabled) until then.
                Image(systemName: "arrow.right.circle.fill")
                    .font(Typography.lockField)
                    .foregroundStyle(canSubmit ? AnyShapeStyle(AccentStyle.text) : AnyShapeStyle(HierarchicalShapeStyle.tertiary))
                    .frame(width: Spacing.lockSubmitSize, height: Spacing.lockSubmitSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            // Return in the field submits through its onSubmit; this covers Return when the
            // arrow itself has keyboard focus.
            .keyboardShortcut(.defaultAction)
            .help(submitLabel)
            .accessibilityLabel(submitLabel)
            .accessibilityIdentifier(submitIdentifier)
        }
    }

    private var emphasized: Bool { isError || isFocused }

    private var borderColor: Color {
        if isError { return .red }
        if isFocused { return .accentColor }
        return Color(nsColor: .separatorColor)
    }
}

// MARK: - Primary button

/// The full-width prominent button of the sign-in form (accent capsule, white label).
///
/// Not `.borderedProminent`: disabled, that capsule fades almost into the window
/// background, so an empty form looked like it had no button. Disabled here keeps a visible
/// grey capsule with a hairline and secondary text, which reads as "not yet" in light, dark
/// and Increase Contrast. Use with `.keyboardShortcut(.defaultAction)` as before.
struct LockPrimaryButtonStyle: ButtonStyle {
    /// False draws the quiet variant (Touch ID, Try Demo): same capsule, no accent fill.
    var prominent = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Typography.fieldValue.weight(.semibold))
            .foregroundStyle(!isEnabled ? Color.secondary : prominent ? Color.white : Color.primary)
            .frame(maxWidth: .infinity, minHeight: Spacing.lockFieldHeight)
            .background {
                Capsule().fill(isEnabled && prominent ? AnyShapeStyle(.tint) : AnyShapeStyle(Color(nsColor: .quaternaryLabelColor)))
            }
            .overlay {
                Capsule().strokeBorder(isEnabled && prominent ? Color.clear : Color(nsColor: .separatorColor),
                                       lineWidth: Spacing.lockFieldBorder)
            }
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Capsule())
    }
}

// MARK: - Grouped fields

/// Rows of plain fields in one rounded group, divided by hairlines, as the sign-in form
/// shows email and password.
struct LockFieldGroup<Content: View>: View {
    let isError: Bool
    private let content: Content

    init(isError: Bool, @ViewBuilder content: () -> Content) {
        self.isError = isError
        self.content = content()
    }

    var body: some View {
        VStack(spacing: Spacing.none) { content }
            .textFieldStyle(.plain)
            .font(Typography.fieldValue)
            .frame(width: Spacing.lockFieldWidth)
            .background(Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: Spacing.lockGroupCornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: Spacing.lockGroupCornerRadius)
                    .strokeBorder(isError ? Color.red : Color(nsColor: .separatorColor),
                                  lineWidth: isError ? Spacing.lockFieldBorder * 2 : Spacing.lockFieldBorder)
            }
    }
}

/// One row of a `LockFieldGroup`.
struct LockFieldRow<Field: View>: View {
    private let field: Field
    init(@ViewBuilder field: () -> Field) { self.field = field() }

    var body: some View {
        field
            .padding(.horizontal, Spacing.lockFieldInset)
            .frame(height: Spacing.lockGroupRowHeight)
    }
}

// MARK: - Error line

/// The one red line under a lock-screen field. Without an error it keeps its height
/// (hidden), so the field does not jump when a rejection appears. VoiceOver hears each new
/// message, since the shake that accompanies it is visual only.
struct LockErrorLine: View {
    let message: String?
    let identifier: String

    var body: some View {
        ZStack {
            if let message {
                Text(message)
                    .font(Typography.lockError)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(identifier)
                    .onAppear { AccessibilityNotification.Announcement(message).post() }
                    .onChange(of: message) { _, new in AccessibilityNotification.Announcement(new).post() }
            } else {
                Text(" ").font(Typography.lockError).hidden().accessibilityHidden(true)
            }
        }
        .frame(width: Spacing.lockFieldWidth)
    }
}

// MARK: - Rejection shake

/// When a rejection shakes the field. Pure so it can be tested without a view.
nonisolated enum LockScreenFeedback {
    /// A new, non-empty error shakes the field, unless Reduce Motion is on: then the red line
    /// and the VoiceOver announcement carry the rejection alone.
    static func shouldShake(previous: String?, current: String?, reduceMotion: Bool) -> Bool {
        guard !reduceMotion, let current, !current.isEmpty else { return false }
        return current != previous
    }

    /// Sideways offsets of one shake, in multiples of the travel token: out, back past
    /// center, smaller, and at rest. It ends at 0 so the field always settles in place.
    static let shakePattern: [CGFloat] = [1, -1, 0.6, -0.3, 0]
}

/// Shakes the view sideways each time `error` changes to a new message, as a macOS login
/// window shakes on a wrong password. Respects Reduce Motion.
struct RejectionShake: ViewModifier {
    let error: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shakes = 0

    func body(content: Content) -> some View {
        let offsets = LockScreenFeedback.shakePattern.map { $0 * Spacing.lockShakeTravel }
        content
            .keyframeAnimator(initialValue: CGFloat.zero, trigger: shakes) { view, offset in
                view.offset(x: offset)
            } keyframes: { _ in
                KeyframeTrack {
                    LinearKeyframe(offsets[0], duration: 0.05)
                    LinearKeyframe(offsets[1], duration: 0.1)
                    LinearKeyframe(offsets[2], duration: 0.09)
                    LinearKeyframe(offsets[3], duration: 0.08)
                    LinearKeyframe(offsets[4], duration: 0.07)
                }
            }
            .onChange(of: error) { old, new in
                if LockScreenFeedback.shouldShake(previous: old, current: new, reduceMotion: reduceMotion) {
                    shakes += 1
                }
            }
    }
}

extension View {
    func rejectionShake(on error: String?) -> some View { modifier(RejectionShake(error: error)) }
}

#if DEBUG
#Preview("Lock Screen Controls") {
    LockAppIcon()
}
#endif
