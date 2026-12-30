import SwiftUI
import AppKit

// MARK: - MaskedFieldView

/// A text field that shows eight bullet dots when masked and the real value when revealed.
///
/// The view accepts an optional `String?` value; nil is treated as an empty string.
/// `itemId` drives the `.onChange` that resets `isRevealed` when the parent item changes (FR-027).
///
/// Usage:
/// ```swift
/// MaskedFieldView(label: "Password", value: item.password, itemId: item.id)
/// ```
struct MaskedFieldView: View {

    let label:  String
    let value:  String?
    /// A stable identifier for the current item; changing this resets the reveal state.
    let itemId: String

    var onCopy: (() -> Void)?
    /// The row's action focus and emphasis, so Reveal joins its trailing action column.
    var focus: FocusState<RowAction?>.Binding?
    var emphasized: Bool

    @State private var peekAllowed = true
    @State private var state: MaskedFieldState
    @Preference("secretRevealTimeoutSeconds") private var revealTimeout = SecretDisplay.revealTimeoutSeconds
    @Preference(SecretVisibility.defaultsKey) private var visibleByDefault = false
    @State private var showsLargeType = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(OptionKeyMonitor.self) private var optionKeyMonitor

    init(label: String, value: String?, itemId: String, onCopy: (() -> Void)? = nil,
         focus: FocusState<RowAction?>.Binding? = nil, emphasized: Bool = true) {
        self.onCopy = onCopy
        self.focus = focus
        self.emphasized = emphasized
        self.label  = label
        self.value  = value
        self.itemId = itemId
        _state = State(initialValue: MaskedFieldState(value: value ?? "",
            isRevealed: SecretVisibility.initiallyRevealed(
                visibleByDefault: AppDefaults.store.bool(forKey: SecretVisibility.defaultsKey))))
    }

    /// The state a secret returns to after navigation or the app going inactive.
    private var defaultRevealed: Bool { SecretVisibility.initiallyRevealed(visibleByDefault: visibleByDefault) }

    /// Plaintext when revealed via toggle OR Option-key peek.
    private var effectiveDisplayValue: String {
        state.displayValue(peeking: peekAllowed && optionKeyMonitor.isOptionHeld)
    }

    var body: some View {
        let masked = effectiveDisplayValue == MaskedFieldState.maskedPlaceholder
        HStack(spacing: Spacing.compactControlGap) {
            Text(effectiveDisplayValue)
                .font(Typography.fieldValue.monospaced())
                // Dots are not worth selecting, and selectable text takes the mouse-down a drag
                // starts with: hidden, the value drags into other apps (`fieldDrag` on the row).
                .modifier(SelectableWhenRevealed(revealed: !masked))
                // Selectable text keeps its first accessibility value, so VoiceOver still read
                // the dots after Reveal. A new identity makes it read what is on screen.
                .id(effectiveDisplayValue == MaskedFieldState.maskedPlaceholder)
                .accessibilityIdentifier(AccessibilityID.Masked.value(label))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, Spacing.headerGap)
                .contentShape(Rectangle())
                .onTapGesture { onCopy?() }
            RowActionButton(symbol: state.isRevealed ? "eye.slash" : "eye",
                            label: state.isRevealed ? "Hide \(label)" : "Reveal \(label)",
                            help: state.isRevealed ? "Hide" : "Reveal",
                            id: .reveal, focus: focus, emphasized: emphasized) { state = state.toggled() }
                .foregroundStyle(AccentStyle.text)
                .accessibilityIdentifier(AccessibilityID.Masked.toggle(label))
        }
        .task(id: state.isRevealed) {
            guard state.isRevealed,
                  let delay = SecretVisibility.autoHideDelay(visibleByDefault: visibleByDefault, timeout: revealTimeout)
            else { return }
            do {
                try await Task.sleep(for: .seconds(delay))
                state.isRevealed = false
            } catch { /* Hidden by hand or navigated away first. */ }
        }
        // Leaving the app hides an explicit reveal; with "show by default" it returns to shown.
        .onChange(of: scenePhase) { _, phase in if phase != .active { state.isRevealed = defaultRevealed } }
        .onChange(of: visibleByDefault) { _, _ in state.isRevealed = defaultRevealed }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in state.isRevealed = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in state.isRevealed = defaultRevealed }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in state.isRevealed = defaultRevealed }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in state.isRevealed = defaultRevealed }
        .contextMenu {
            Button(state.isRevealed ? "Hide" : "Reveal") { state = state.toggled() }
                .accessibilityLabel(ControlLabels.action(state.isRevealed ? "Hide" : "Reveal", field: label))
            if !(value ?? "").isEmpty {
                Button("Show in Large Type", systemImage: "textformat.size") { showsLargeType = true }
            }
        }
        .sheet(isPresented: $showsLargeType) { LargeTypeView(title: label, value: value ?? "") }
        .onDisappear { state.isRevealed = false }
        .onChange(of: optionKeyMonitor.isOptionHeld) { _, held in if !held { peekAllowed = true } }
        // Reset to masked whenever the parent item changes (FR-027).
        .onChange(of: itemId) { _, _ in
            peekAllowed = !optionKeyMonitor.isOptionHeld
            state = MaskedFieldState(value: value ?? "", isRevealed: defaultRevealed)
        }
        // Keep value in sync if the item itself changes while the same itemId is reused.
        .onChange(of: value) { _, newValue in
            state = MaskedFieldState(value: newValue ?? "", isRevealed: defaultRevealed)
        }
    }
}

/// Text selection for a revealed value only (`MaskedFieldView`). The identity changes with it,
/// as it already does on Reveal (`.id` above).
private struct SelectableWhenRevealed: ViewModifier {
    let revealed: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if revealed { content.textSelection(.enabled) } else { content.textSelection(.disabled) }
    }
}

#if DEBUG
#Preview("Masked Field View") {
    MaskedFieldView(label: "Password", value: "Sample only", itemId: "sample")
        .environment(OptionKeyMonitor())
}
#endif
