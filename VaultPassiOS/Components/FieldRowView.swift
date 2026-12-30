import SwiftUI

// iOS versions of the macOS row components, with the same names and parameters, so the shared
// detail and editor sections (templates, custom fields, linked logins) compile unchanged for
// both apps. Layout and touch behaviour are iOS's own: the whole row copies, like 1Password.

// MARK: - FieldRowView

/// One labeled value: tap to copy, touch and hold for every action, an eye to reveal.
struct FieldRowView: View {
    let label: String
    let value: String?
    let itemId: String
    var isMasked = false
    var isMultiLine = false
    var url: URL?
    var showsLabel = true
    /// Re-prompt items hide this value until the master password is verified. Defaults to
    /// `isMasked`; notes pass `true` because they often hold recovery codes.
    var isSecret: Bool?
    /// Machine values (UUIDs, keys, hex): only the value is fixed-width, never the label.
    var monospacedValue = false
    var onCopy: ((String) -> Void)?

    @Environment(\.openURL) private var openURL
    @Environment(\.secretGate) private var gate
    @State private var showsLargeType = false
    @State private var showCopied = false
    @State private var isRevealed = false
    @Preference("secretRevealTimeoutSeconds") private var revealTimeout = SecretDisplay.revealTimeoutSeconds
    @Preference(SecretVisibility.defaultsKey) private var visibleByDefault = false

    /// Collection policy covers concealed values only, never notes, and nothing unlocks it.
    private var isHidden: Bool { gate.hiddenReason != nil && isMasked }
    private var isLocked: Bool { isHidden || (gate.isLocked && (isSecret ?? isMasked)) }
    private var hasValue: Bool { value?.isEmpty == false }
    private var showsPlaintext: Bool { !isLocked && (!isMasked || isRevealed) }
    private var canCopy: Bool { onCopy != nil && hasValue && !isHidden }
    private var defaultRevealed: Bool { SecretVisibility.initiallyRevealed(visibleByDefault: visibleByDefault) }

    var body: some View {
        HStack(spacing: MobileMetrics.rowGap) {
            // Notes keep text selection, so a tap there does not copy the whole text.
            if isMultiLine && !isLocked {
                text.textSelection(.enabled)
            } else {
                Button(action: copyValue) { text.contentShape(.rect) }
                    .buttonStyle(.plain)
                    .disabled(!canCopy)
                    .accessibilityHint(canCopy ? (isLocked ? "Asks for your master password, then copies" : "Copies") : "")
            }
            trailing
        }
        .frame(minHeight: MobileMetrics.touchTarget)
        .contextMenu { menu }
        .sheet(isPresented: $showsLargeType) { LargeTypeView(title: label, value: value ?? "") }
        .onAppear { isRevealed = defaultRevealed }
        .onDisappear { isRevealed = false }
        .onSecretsMustHide { isRevealed = defaultRevealed }
        .onChange(of: itemId) { isRevealed = defaultRevealed }
        .onChange(of: value) { isRevealed = defaultRevealed }
        .onChange(of: visibleByDefault) { isRevealed = defaultRevealed }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in isRevealed = false }
        .task(id: isRevealed) {
            guard isRevealed, let delay = SecretVisibility.autoHideDelay(visibleByDefault: visibleByDefault, timeout: revealTimeout)
            else { return }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return } // Hidden by hand first.
            isRevealed = false
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.Field.row(label))
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) {
            if showsLabel {
                Text(label).font(Typography.fieldLabel).foregroundStyle(.secondary)
            }
            Text(showsPlaintext ? (value ?? "—") : MaskedFieldState.maskedPlaceholder)
                .font(isMasked || monospacedValue ? .body.monospaced() : .body)
                .foregroundStyle(isLocked ? .secondary : .primary)
                .lineLimit(isMultiLine || isRevealed ? nil : 1)
                .truncationMode(.middle)
                .multilineTextAlignment(.leading)
                // The value itself is spoken only while it is on screen.
                .accessibilityLabel(showsPlaintext ? (value ?? "Empty") : "\(label) hidden")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var trailing: some View {
        if showCopied {
            Image(systemName: "checkmark").foregroundStyle(.green).accessibilityHidden(true)
        }
        if isHidden, let reason = gate.hiddenReason {
            Image(systemName: "eye.slash").foregroundStyle(.secondary).accessibilityLabel(reason)
        } else if isLocked {
            RowActionButton(symbol: "lock", label: "Show \(label)", id: .reveal) { gate.unlock?({}) }
                .accessibilityHint("Asks for your master password first")
        } else if isMasked && hasValue {
            RowActionButton(symbol: isRevealed ? "eye.slash" : "eye",
                            label: isRevealed ? "Hide \(label)" : "Reveal \(label)", id: .reveal) { isRevealed.toggle() }
                .accessibilityIdentifier(AccessibilityID.Masked.toggle(label))
        }
        if let url, !isLocked {
            let kind = FieldLinkKind(url)
            RowActionButton(symbol: kind.symbol, label: kind == .phone ? "Call \(label)" : "Open \(label)", id: .open) { openURL(url) }
                .accessibilityHint(kind.hint)
        }
    }

    @ViewBuilder private var menu: some View {
        if let reason = isHidden ? gate.hiddenReason : nil {
            Label(reason, systemImage: "eye.slash")
        } else if canCopy {
            Button("Copy \(label)", systemImage: "doc.on.doc", action: copyValue)
        }
        if isMasked, hasValue, !isLocked {
            Button(isRevealed ? "Hide" : "Reveal", systemImage: isRevealed ? "eye.slash" : "eye") { isRevealed.toggle() }
        }
        if !isHidden, !isMultiLine, hasValue {
            Button("Show in Large Type", systemImage: "textformat.size") { whenUnlocked { showsLargeType = true } }
        }
        if let url, !isLocked {
            let kind = FieldLinkKind(url)
            Button(kind.menuTitle, systemImage: kind.symbol) { openURL(url) }
        }
    }

    /// Re-prompt items verify the master password first.
    private func whenUnlocked(_ action: @escaping @MainActor () -> Void) {
        if isLocked { gate.unlock?(action) } else { action() }
    }

    private func copyValue() {
        guard canCopy, let value else { return }
        whenUnlocked {
            onCopy?(value)
            optionalAnimation { showCopied = true }
            Task {
                try? await Task.sleep(for: FeedbackTiming.copiedVisible)
                optionalAnimation { showCopied = false }
            }
        }
    }
}

// MARK: - Row actions

nonisolated enum RowAction: Hashable, Sendable { case reveal, copy, open }

/// A trailing row action with a 44-point touch target.
struct RowActionButton: View {
    let symbol: String
    let label: String
    var help: String?
    var id: RowAction = .copy
    var focus: FocusState<RowAction?>.Binding?
    var emphasized = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .imageScale(.medium)
                .frame(minWidth: MobileMetrics.touchTarget, minHeight: MobileMetrics.touchTarget)
                .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        // The target may overlap the row's padding, so the row does not grow with it.
        .padding(.vertical, -MobileMetrics.touchOverlap)
        .accessibilityLabel(label)
    }
}

/// Attachment actions. Touch has no hover, so they always show at full strength.
struct RowGlassButtonStyle: ButtonStyle {
    var emphasized: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.iconOnly)
            .foregroundStyle(!isEnabled ? Color.secondary : configuration.role == .destructive ? .red : AccentStyle.text)
            .frame(minWidth: MobileMetrics.touchTarget, minHeight: MobileMetrics.touchTarget)
            .opacity(configuration.isPressed ? 0.5 : 1)
            .contentShape(.rect)
    }
}

#if DEBUG
#Preview("Field Row View") {
    FieldRowView(label: "Username", value: "alex@example.com", itemId: "sample")
}

#Preview("Masked · Dark") {
    FieldRowView(label: "Password", value: "Sample", itemId: "sample", isMasked: true).preferredColorScheme(.dark)
}
#endif
