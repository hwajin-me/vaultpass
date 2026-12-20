import SwiftUI

/// Password/passphrase generator popover.
/// Receives a binding to write the generated value into the target field.
struct PasswordGeneratorView: View {

    @ObservedObject var viewModel: PasswordGeneratorViewModel
    @Binding var targetValue: String?
    /// False where there is no field to fill (the iOS generator screen): only Copy is offered.
    var showsUseButton = true
    @Environment(\.dismiss) private var dismiss

    @AppStorage("secretRevealTimeoutSeconds", store: AppDefaults.store) private var revealTimeout = SecretDisplay.revealTimeoutSeconds
    @AppStorage(SecretVisibility.defaultsKey, store: AppDefaults.store) private var visibleByDefault = false
    @Environment(\.scenePhase) private var scenePhase
    /// Follows Settings > Security like every other secret: starts revealed only when secrets
    /// are visible by default, hides again after the reveal timeout, and returns to the
    /// default whenever the app stops being active.
    @State private var revealed = SecretVisibility.initiallyRevealed(
        visibleByDefault: AppDefaults.store.bool(forKey: SecretVisibility.defaultsKey))

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.pageMargin) {
            // The result first, large, as 1Password and Apple Passwords show it; the options
            // that shape it follow.
            previewCard

            Picker("Mode", selection: $viewModel.mode) {
                Text("Password").tag(PasswordGeneratorConfig.Mode.password)
                Text("Passphrase").tag(PasswordGeneratorConfig.Mode.passphrase)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Mode")
            .accessibilityIdentifier(AccessibilityID.Generator.modePicker)
            // Says why some controls cannot go lower or be turned off.
            if let notice = viewModel.policyNotice {
                InlineNotice(message: notice)
            }

            VStack(alignment: .leading, spacing: Spacing.rowHorizontal) {
                switch viewModel.mode {
                case .password: passwordControls
                case .passphrase: passphraseControls
                }
            }
            .padding(Spacing.rowHorizontal)
            .modifier(CardBackground())

            actionRow
        }
        .onExitCommand { dismiss() }
        // Restarts on a new value too, so each value gets the full reveal window.
        .task(id: RevealKey(revealed: revealed, value: viewModel.generatedValue)) {
            guard revealed,
                  let delay = SecretVisibility.autoHideDelay(visibleByDefault: visibleByDefault, timeout: revealTimeout)
            else { return }
            do { try await Task.sleep(for: .seconds(delay)); revealed = false }
            catch { /* Concealment timer cancelled when visibility changes. */ }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { revealed = SecretVisibility.initiallyRevealed(visibleByDefault: visibleByDefault) }
        }
        .padding()
        .frame(minWidth: ControlMetrics.compactSheetWidth, idealWidth: ControlMetrics.codesColumnIdeal)
    }

    // MARK: - Password controls

    @ViewBuilder
    private var passwordControls: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            Slider(
                value: Binding(
                    get: { Double(viewModel.length) },
                    set: { viewModel.length = Int($0) }
                ),
                in: Double(viewModel.minimumLength)...Double(PasswordGenerator.lengthRange.upperBound),
                step: 1
            )
            .accessibilityLabel("Password length")
            .accessibilityValue("\(viewModel.length) characters")
            .accessibilityIdentifier(AccessibilityID.Generator.lengthSlider)
            Stepper("Length: \(viewModel.length) characters", value: $viewModel.length,
                    in: viewModel.minimumLength...PasswordGenerator.lengthRange.upperBound)
            Divider()

            NativeToggle(title: "Uppercase (A–Z)", isOn: $viewModel.includeUppercase)
                .disabled(isLastEnabledSet(\.includeUppercase) || viewModel.policy?.useUppercase == true)
                .accessibilityIdentifier(AccessibilityID.Generator.uppercaseToggle)
            NativeToggle(title: "Lowercase (a–z)", isOn: $viewModel.includeLowercase)
                .disabled(isLastEnabledSet(\.includeLowercase) || viewModel.policy?.useLowercase == true)
                .accessibilityIdentifier(AccessibilityID.Generator.lowercaseToggle)
            NativeToggle(title: "Digits (0–9)", isOn: $viewModel.includeDigits)
                .disabled(isLastEnabledSet(\.includeDigits)
                          || viewModel.policy.map { $0.useNumbers || $0.minNumbers > 0 } == true)
                .accessibilityIdentifier(AccessibilityID.Generator.digitsToggle)
            NativeToggle(title: "Symbols (!@#$…)", isOn: $viewModel.includeSymbols)
                .disabled(isLastEnabledSet(\.includeSymbols)
                          || viewModel.policy.map { $0.useSpecial || $0.minSpecial > 0 } == true)
                .accessibilityIdentifier(AccessibilityID.Generator.symbolsToggle)
            NativeToggle(title: "Avoid ambiguous characters", isOn: $viewModel.avoidAmbiguous)
                .accessibilityIdentifier(AccessibilityID.Generator.avoidAmbiguousToggle)
        }
    }

    // MARK: - Passphrase controls

    @ViewBuilder
    private var passphraseControls: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            Stepper("Words: \(viewModel.wordCount)", value: $viewModel.wordCount,
                    in: viewModel.minimumWordCount...PasswordGenerator.wordCountRange.upperBound)
                .accessibilityIdentifier(AccessibilityID.Generator.wordCountStepper)
            Divider()
            LabeledContent("Separator") {
                TextField("Separator", text: $viewModel.separator, prompt: Text("-"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: ControlMetrics.shortFieldWidth)
                    .accessibilityIdentifier(AccessibilityID.Generator.separatorField)
            }
            NativeToggle(title: "Capitalize each word", isOn: $viewModel.capitalize)
                .disabled(viewModel.policy?.capitalize == true)
                .accessibilityIdentifier(AccessibilityID.Generator.capitalizeToggle)
            NativeToggle(title: "Include number", isOn: $viewModel.includeNumber)
                .disabled(viewModel.policy?.includeNumber == true)
                .accessibilityIdentifier(AccessibilityID.Generator.includeNumberToggle)
        }
    }

    // MARK: - Preview

    /// The generated value, colour-coded like 1Password (digits and symbols stand out from
    /// letters, so a value read aloud or typed by hand is easier to check), with its strength.
    private var previewCard: some View {
        VStack(alignment: .leading, spacing: Spacing.rowHorizontal) {
            HStack(alignment: .top, spacing: Spacing.headerGap) {
                if let error = viewModel.errorMessage {
                    InlineNotice(message: error, isError: true)
                } else {
                    Text(revealed ? GeneratedValueStyle.styled(viewModel.generatedValue) : AttributedString("••••••••••••"))
                        .font(Typography.generatedValue)
                        // Grows to show every character: the value must stay checkable by eye.
                        .fixedSize(horizontal: false, vertical: true)
                        .modifier(GeneratedValueSelection(revealed: revealed))
                        .privacySensitive()
                        .frame(maxWidth: .infinity, minHeight: ControlMetrics.generatorPreviewMinHeight, alignment: .leading)
                        .accessibilityIdentifier(AccessibilityID.Generator.preview)
                }
                Toggle("Reveal generated value", systemImage: revealed ? "eye.slash" : "eye", isOn: $revealed)
                    .toggleStyle(.button)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(revealed ? "Hide" : "Show")
                    .accessibilityIdentifier(AccessibilityID.Generator.revealToggle)
                Button {
                    viewModel.generate()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Generate new")
                .accessibilityLabel("Generate new password")
                .accessibilityIdentifier(AccessibilityID.Generator.refreshButton)
            }
            VStack(alignment: .leading, spacing: Spacing.small) {
                ProgressView(value: viewModel.strengthFraction)
                    .tint(GeneratedValueStyle.strengthColor(viewModel.strengthFraction))
                    .accessibilityLabel("Estimated strength")
                    .accessibilityValue(viewModel.strengthLabel)
                Text(viewModel.strengthLabel)
                    .font(Typography.fieldLabel)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(Spacing.rowHorizontal)
        .modifier(CardBackground())
    }

    // MARK: - Actions

    @ViewBuilder
    private var actionRow: some View {
        Group {
            // Touch targets of at least 44 points on iOS.
            HStack {
                Button("Copy", systemImage: "doc.on.doc") {
                    viewModel.copyToClipboard()
                }
                .disabled(viewModel.errorMessage != nil)
                .accessibilityHint("Copies to clipboard")
                .buttonStyle(.bordered)
                .accessibilityIdentifier(AccessibilityID.Generator.copyButton)

                Spacer()

                if showsUseButton {
                    Button(viewModel.mode == .password ? "Use Password" : "Use Passphrase") {
                        targetValue = viewModel.generatedValue
                        dismiss()
                    }
                    .disabled(viewModel.errorMessage != nil)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier(AccessibilityID.Generator.useButton)
                }
            }
        }
        #if os(iOS)
        .controlSize(.large)
        #endif
    }

    // MARK: - Helpers

    /// Returns `true` if the given toggle is the last enabled character set.
    private func isLastEnabledSet(_ keyPath: KeyPath<PasswordGeneratorViewModel, Bool>) -> Bool {
        let enabled = [
            viewModel.includeUppercase,
            viewModel.includeLowercase,
            viewModel.includeDigits,
            viewModel.includeSymbols
        ].filter { $0 }.count
        return enabled == 1 && viewModel[keyPath: keyPath]
    }
}

// MARK: - Randomness injection

/// The CSPRNG behind the generator, injected by the App layer so Presentation never names the
/// Data-layer type. Nil (previews, tests without one) hides the generator buttons rather than
/// falling back to a weaker source.
nonisolated private struct RandomnessProviderKey: EnvironmentKey {
    // Computed, so no shared stored default has to be Sendable.
    static var defaultValue: (any RandomnessProvider)? { nil }
}

extension EnvironmentValues {
    var randomnessProvider: (any RandomnessProvider)? {
        get { self[RandomnessProviderKey.self] }
        set { self[RandomnessProviderKey.self] = newValue }
    }
}

// MARK: - Value styling

/// Colours of the generated value and its strength. Letters keep the text colour; digits and
/// symbols get the two accent colours 1Password uses, so 0/O and l/1 are easier to tell apart.
enum GeneratedValueStyle {
    static func styled(_ value: String) -> AttributedString {
        var result = AttributedString()
        for character in value {
            var piece = AttributedString(String(character))
            if character.isNumber { piece.foregroundColor = .blue }
            else if !character.isLetter && !character.isWhitespace { piece.foregroundColor = .orange }
            result.append(piece)
        }
        return result
    }

    /// Red, orange, then green as the estimate rises (same thresholds as `strengthLabel`).
    static func strengthColor(_ fraction: Double) -> Color {
        let bits = fraction * 128
        return bits < 40 ? .red : bits < 60 ? .orange : bits < 80 ? .mint : .green
    }
}

/// What restarts the auto-hide timer: revealing, or a new value while revealed.
private struct RevealKey: Equatable {
    let revealed: Bool
    let value: String
}

/// Selectable only while revealed, so the bullets never go to the clipboard. The two branches
/// have different types, hence a modifier rather than a ternary.
private struct GeneratedValueSelection: ViewModifier {
    let revealed: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if revealed { content.textSelection(.enabled) } else { content.textSelection(.disabled) }
    }
}
