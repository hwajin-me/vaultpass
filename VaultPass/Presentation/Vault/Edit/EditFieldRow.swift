import SwiftUI

// MARK: - EditFieldRow

/// A single labeled editable text field row, styled consistently with the read-only
/// `FieldRowView` to keep the edit and detail UIs visually aligned.
///
/// Usage:
/// ```swift
/// EditFieldRow(label: "Username", text: $draft.username)
/// EditFieldRow(label: "Notes", text: $draft.notes, isMultiline: true)
/// ```
struct EditFieldRow: View {

    let label:       String
    @Binding var text: String
    /// When `true` the value field expands to a multiline `TextEditor`.
    var isMultiline: Bool = false

    private var example: String {
        switch label {
        case "Username": "name@example.com"
        case "Website or App": "https://example.com"
        case "Cardholder Name", "First Name": "Alex"
        case "Email": "name@example.com"
        default: ""
        }
    }

    var body: some View {
        Group {
            if isMultiline {
                NotesInput(title: label, text: $text)
            } else {
                LabeledTextInput(title: label, text: $text, example: example)
            }
        }
    }
}

// MARK: - OptionalEditFieldRow

/// Like `EditFieldRow` but binds to an `Optional<String>`, treating nil as empty.
struct OptionalEditFieldRow: View {

    let label: String
    @Binding var value: String?

    var body: some View {
        EditFieldRow(
            label: label,
            text: Binding(
                get:  { value ?? "" },
                set:  { value = $0.isEmpty ? nil : $0 }
            ), isMultiline: label == "Notes" || label == "Note"
        )
    }
}

// MARK: - MaskedEditFieldRow

/// An editable field that masks its content by default with a reveal toggle.
///
/// Used for the Login password and SSH Key private key fields, consistent with
/// the app-wide treatment of sensitive values (spec §4.9, Constitution §III).
/// Its actions (generate, reveal, copy, remove) are the detail pane's `RowActionButton`s:
/// small, borderless, faint until the row is hovered or one of them has focus, each with a
/// tooltip. Borderless rather than glass: Liquid Glass belongs to the action layer (the
/// toolbar), not to controls inside form rows.
struct MaskedEditFieldRow: View {
    @FocusState private var inputFocused: Bool

    let label: String
    @Binding var value: String?
    /// When non-nil, a generator wand button is shown that opens the password generator popover.
    /// The binding receives the generated value when the user taps "Use".
    var generatorBinding: Binding<String?>?
    /// Offers Copy while the field has a value. Off for setup keys, which are never pasted
    /// anywhere else.
    var copyable = false
    /// When non-nil, a remove button clears the value from inside the row (e.g. the setup key),
    /// instead of a separate full-width button.
    var onRemove: (() -> Void)? = nil

    @State private var isRevealed = SecretVisibility.initiallyRevealed(
        visibleByDefault: AppDefaults.store.bool(forKey: SecretVisibility.defaultsKey))
    @Preference(SecretVisibility.defaultsKey) private var visibleByDefault = false
    /// Background task that auto-masks after the sensitive-field timeout.
    @State private var maskTask: Task<Void, Never>?
    @State private var showGenerator = false
    @State private var generatorVM: PasswordGeneratorViewModel?
    @State private var isHovered = false
    @Environment(\.randomnessProvider) private var randomness
    @Environment(\.demoPreferences) private var demoPreferences

    @Preference("secretRevealTimeoutSeconds") private var revealTimeoutSeconds = SecretDisplay.revealTimeoutSeconds

    private var hasValue: Bool { !(value ?? "").isEmpty }
    /// As in `LabeledTextInput`: below its label an empty field needs a hint to look editable.
    private var prompt: String {
        #if os(iOS)
        "Add \(label)"
        #else
        ""
        #endif
    }

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: Spacing.headerGap) {
                Group {
                if isRevealed {
                    // The row's LabeledContent already shows the label; inside a macOS Form a field's
                    // own title is drawn as a second label beside the value, so it is hidden here.
                    TextField(
                        text: Binding(
                            get:  { value ?? "" },
                            set:  { value = $0.isEmpty ? nil : $0 }
                        ),
                        prompt: Text(verbatim: prompt)
                    ) { Text(label) }
                    .labelsHidden()
                    .accessibilityLabel(label)
                    .font(Typography.fieldValue.monospaced())
                    .textFieldStyle(.plain)
                } else {
                    // The row's LabeledContent already shows the label; inside a macOS Form a field's
                    // own title is drawn as a second label beside the value, so it is hidden here.
                    SecureField(
                        text: Binding(
                            get:  { value ?? "" },
                            set:  { value = $0.isEmpty ? nil : $0 }
                        ),
                        prompt: Text(verbatim: prompt)
                    ) { Text(label) }
                    .labelsHidden()
                    .accessibilityLabel(label)
                    .font(Typography.fieldValue.monospaced())
                    .textFieldStyle(.plain)
                }
                }
                .focused($inputFocused)
                .multilineTextAlignment(.leading)

            if generatorBinding != nil, let randomness {
                RowActionButton(symbol: "wand.and.stars", label: "Generate \(label.lowercased())",
                                help: "Generate a \(label.lowercased())", emphasized: isHovered || showGenerator) {
                    if generatorVM == nil {
                        generatorVM = PasswordGeneratorViewModel(
                            provider: randomness, defaults: demoPreferences ?? AppDefaults.store)
                    }
                    showGenerator.toggle()
                }
                .accessibilityIdentifier(AccessibilityID.Generator.triggerButton)
                .pickerPresentation(isPresented: $showGenerator, title: "Password Generator") {
                    if let vm = generatorVM {
                        PasswordGeneratorView(
                            viewModel: vm,
                            targetValue: generatorBinding ?? $value
                        )
                    }
                }
            }

            RowActionButton(symbol: isRevealed ? "eye.slash" : "eye",
                            label: isRevealed ? "Hide \(label)" : "Reveal \(label)",
                            help: isRevealed ? "Hide" : "Reveal", id: .reveal, emphasized: isHovered) {
                if isRevealed {
                    maskNow()
                } else {
                    reveal()
                }
            }

            if copyable && hasValue {
                // Through the shared secret clipboard: concealed from clipboard history and
                // cleared after the timeout, like every other copied secret.
                RowActionButton(symbol: "doc.on.doc", label: "Copy \(label)", emphasized: isHovered) {
                    if let value, !value.isEmpty { SecretClipboard.shared.copy(value) }
                }
            }

            if let onRemove, hasValue {
                RowActionButton(symbol: "minus.circle", label: "Remove \(label)", emphasized: isHovered,
                                action: onRemove)
                    .foregroundStyle(.red)
            }
            }
        }
        #if os(iOS)
        // Label above the value: beside it, the buttons leave no room for the value on a phone.
        .labeledContentStyle(.vertical)
        .editorFocusArea($inputFocused)
        #endif
        .onHover { isHovered = $0 }
        .onDisappear { maskNow() }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in maskNow() }
        .onSecretsMustHide { resetToDefault() }
        .onChange(of: visibleByDefault) { resetToDefault() }
    }

    private func reveal() {
        isRevealed = true
        // Cancel any outstanding mask task before scheduling a new one.
        maskTask?.cancel()
        guard let delay = SecretVisibility.autoHideDelay(visibleByDefault: visibleByDefault,
                                                         timeout: revealTimeoutSeconds) else { return }
        maskTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(delay))
                maskNow()
            } catch {
                // Task cancelled (e.g., user manually re-hid) — do nothing.
            }
        }
    }

    /// Back to the user's default: hidden, or shown when secrets are visible by default.
    private func resetToDefault() {
        maskNow()
        isRevealed = SecretVisibility.initiallyRevealed(visibleByDefault: visibleByDefault)
    }

    private func maskNow() {
        isRevealed = false
        maskTask?.cancel()
        maskTask = nil
    }
}

// MARK: - Password strength

/// What the strength bar under a password shows. Built on `PasswordStrengthEstimator`, which
/// only ever claims "weak": a password it does not flag is described as having no common
/// weakness, never as strong.
nonisolated struct PasswordStrengthAssessment: Equatable {
    /// Bar fill, 0...1. `fullBits` fills it, so the weak threshold sits at the middle.
    let fraction: Double
    let isWeak: Bool
    let label: String

    static let fullBits = PasswordStrengthEstimator.weakBelowBits * 2
    /// Even the weakest password shows a sliver, so an empty bar never reads as "no password".
    static let minimumFraction = 0.05

    /// Nil for an empty password: nothing to assess, so no bar.
    static func of(_ password: String) -> PasswordStrengthAssessment? {
        guard !password.isEmpty else { return nil }
        let estimate = PasswordStrengthEstimator.estimate(password)
        let fraction = min(1, max(minimumFraction, estimate.bits / fullBits))
        if estimate.isCommon {
            return PasswordStrengthAssessment(fraction: minimumFraction, isWeak: true,
                                              label: "Weak: a commonly used password")
        }
        if estimate.isWeak {
            return PasswordStrengthAssessment(fraction: fraction, isWeak: true, label: "Weak: easy to guess")
        }
        return PasswordStrengthAssessment(fraction: fraction, isWeak: false, label: "No common weaknesses found")
    }
}

/// Bar and one-line verdict under the editor's password, updated as the user types. Nothing
/// is logged or stored; the estimate runs locally.
struct PasswordStrengthMeter: View {
    let password: String

    var body: some View {
        if let assessment = PasswordStrengthAssessment.of(password) {
            VStack(alignment: .leading, spacing: Spacing.compact) {
                ProgressView(value: assessment.fraction)
                    .progressViewStyle(.linear)
                    .tint(assessment.isWeak ? Color.orange : Color.green)
                    .accessibilityHidden(true)
                // Symbol and words carry the verdict; color only repeats it. An HStack, not a
                // Label: in an iOS List a Label puts its title in the row's text column, far
                // from the symbol.
                HStack(spacing: Spacing.compact) {
                    Image(systemName: assessment.isWeak ? "exclamationmark.triangle" : "checkmark.shield")
                    Text(assessment.label)
                }
                    .font(Typography.utility)
                    .foregroundStyle(assessment.isWeak ? Color.orange : Color.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Password strength")
            .accessibilityValue(assessment.label)
        }
    }
}

#if DEBUG
#Preview("Edit Field Row") {
    EditFieldRow(label: "Name", text: .constant("Alex Reed"))
}
#endif
