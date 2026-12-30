import SwiftUI

// MARK: - FieldRowView

/// A single labeled field row with trailing action buttons (FR-023, FR-025).
///
/// Actions sit in one trailing column (`RowActionButton`): faint at rest, full strength while
/// the row is hovered or an action has keyboard focus, with a visible focus ring. Keyboard and
/// VoiceOver users reach them without hovering.
///
/// For secret fields (password, card number, etc.) pass `isMasked: true` to show
/// a `MaskedFieldView` instead of plain text; the reveal button will be included automatically.
///
/// Usage:
/// ```swift
/// FieldRowView(label: "Username", value: item.username, itemId: item.id)
/// FieldRowView(label: "Password", value: item.password, itemId: item.id, isMasked: true)
/// FieldRowView(label: "Website", value: uri.uri, itemId: item.id, url: URL(string: uri.uri))
/// ```
struct FieldRowView: View {

    let label:    String
    let value:    String?
    let itemId:   String
    var isMasked: Bool  = false
    var isMultiLine: Bool = false
    var url:      URL?  = nil
    /// Hide the visible label when the section header already says it (Notes). VoiceOver
    /// still reads `label`.
    var showsLabel: Bool = true
    /// Re-prompt items hide this value until the master password is verified. Defaults to
    /// `isMasked`; notes pass `true` because they often hold recovery codes.
    var isSecret: Bool? = nil
    /// Machine values (UUIDs, keys, hex): only the value is fixed-width, never the label.
    var monospacedValue = false
    var onCopy:   ((String) -> Void)? = nil

    @FocusState private var focusedAction: RowAction?
    @Environment(\.openURL) private var openURL
    @Environment(\.secretGate) private var gate
    @State private var isHovered = false
    @State private var showCopied = false
    @State private var showsLargeType = false

    /// Collection policy ("hide passwords") covers concealed values only, never notes — the same
    /// line Bitwarden draws. Unlike re-prompt there is nothing the user can do to reveal them.
    private var isHidden: Bool { gate.hiddenReason != nil && isMasked }
    private var isLocked: Bool { isHidden || (gate.isLocked && (isSecret ?? isMasked)) }

    /// Drag into other apps, under the same rules as Copy (`FieldDragPolicy`).
    private var dragPayload: FieldDragPayload? {
        FieldDragPolicy.payload(value: value, isMasked: isMasked, isSecret: isSecret ?? isMasked,
                                hiddenByPolicy: gate.hiddenReason != nil, repromptLocked: gate.isLocked,
                                canCopy: onCopy != nil)
    }

    var body: some View {
        // Label above value, as in 1Password and Contacts: each field reads as its own unit
        // instead of a label and a value at opposite edges of the row.
        VStack(alignment: .leading, spacing: Spacing.compact) {
            if showsLabel {
                Text(label)
                    .font(Typography.fieldLabel)
                    .secondaryText()
                    #if os(iOS)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { activateField() }
                    #endif
            }
            // Actions sit close together in the trailing column; the value keeps its distance.
            HStack(alignment: isMultiLine ? .firstTextBaseline : .center, spacing: Spacing.compactControlGap) {
                if isLocked {
                    HStack(spacing: Spacing.headerGap) { lockedValue }
                    Spacer(minLength: Spacing.none)
                } else if isMasked {
                    // Reveal and Copy share the trailing column, reveal first.
                    MaskedFieldView(label: label, value: value, itemId: itemId, onCopy: copyValue,
                                    focus: $focusedAction, emphasized: actionsEmphasized)
                        .fontDesign(monospacedValue ? .monospaced : nil)
                    hoverActions
                } else {
                    Text(value ?? "—")
                        .font(Typography.fieldValue)
                        .fontDesign(monospacedValue ? .monospaced : nil)
                        .textSelection(.enabled)
                        .lineLimit(isMultiLine ? nil : 1)
                        .truncationMode(.middle)
                        .help(isMultiLine ? "" : value ?? "")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, Spacing.headerGap)
                        #if os(iOS)
                        .contentShape(Rectangle())
                        .onTapGesture { activateField() }
                        #endif
                    hoverActions
                    browserLink
                }
            }
            .fieldDrag(dragPayload)
        }
        .padding(.vertical, Spacing.formRowVertical)
        .contentShape(Rectangle())
        #if os(macOS)
        // A click anywhere in the row (label, value or the space beside it) copies, as the copy
        // button does; a hidden or locked field asks first (`activateField`). Multi-line values
        // (notes) keep plain clicks for selecting text.
        .onTapGesture { if !isMultiLine { activateField() } }
        #endif
        .contextMenu {
            if let reason = isHidden ? gate.hiddenReason : nil {
                Label(reason, systemImage: "eye.slash").disabled(true)
            } else if onCopy != nil, let value, !value.isEmpty {
                Button("Copy \(label)", systemImage: "doc.on.doc", action: copyValue)
            }
            if let url, !isLocked {
                let kind = FieldLinkKind(url)
                Button(kind.menuTitle, systemImage: kind.symbol) { openURL(url) }
            }
            // Every single-line value, as in 1Password: usernames, numbers and codes too.
            if !isHidden, !isMultiLine, value?.isEmpty == false {
                Button("Show in Large Type", systemImage: "textformat.size") {
                    if isLocked { gate.unlock?({ showsLargeType = true }) } else { showsLargeType = true }
                }
            }
        }
        .sheet(isPresented: $showsLargeType) { LargeTypeView(title: label, value: value ?? "") }
        .onHover { hovering in
            optionalAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(AccessibilityID.Field.row(label))
    }

    /// Re-prompt placeholder: the value is never put on screen or into the accessibility tree.
    @ViewBuilder
    private var lockedValue: some View {
        if let reason = isHidden ? gate.hiddenReason : nil {
            Text(MaskedFieldState.maskedPlaceholder)
                .font(Typography.fieldValue.monospaced())
                .foregroundStyle(.secondary)
                .accessibilityLabel("\(label) hidden")
            #if os(iOS)
            .detailActionTarget()
            .onTapGesture { activateField() }
            #endif
            Image(systemName: "eye.slash")
                .foregroundStyle(.secondary)
                .help(reason)
                .accessibilityLabel(reason)
        } else {
            repromptValue
        }
    }

    @ViewBuilder
    private var repromptValue: some View {
        if onCopy != nil, value?.isEmpty == false {
            Button { gate.unlock?({ copyValue() }) } label: {
                Label("Copy \(label)", systemImage: "doc.on.doc").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help("Verify your master password to copy \(label)")
            .accessibilityLabel("Copy \(label)")
            .accessibilityHint("Asks for your master password first")
        }
        Text(MaskedFieldState.maskedPlaceholder)
            .font(Typography.fieldValue.monospaced())
            .foregroundStyle(.secondary)
            .accessibilityLabel("\(label) hidden")
        Button { gate.unlock?({}) } label: {
            Label("Show \(label)", systemImage: "lock").labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help("Verify your master password to show \(label)")
        .accessibilityLabel("Show \(label)")
        .accessibilityHint("Asks for your master password first")
    }

    private func activateField() {
        guard !isHidden else { return }
        if isLocked { gate.unlock?({}) }
        else if onCopy != nil { copyValue() }
        else if let url { openURL(url) }
    }

    private func copyValue() {
        guard let copyValue = value, !copyValue.isEmpty else { return }
        onCopy?(copyValue)
        optionalAnimation(.easeInOut(duration: 0.1)) { showCopied = true }
        Task {
            try? await Task.sleep(for: FeedbackTiming.inlineCopied)
            optionalAnimation(.easeInOut(duration: 0.1)) { showCopied = false }
        }
    }

    /// Hovered, an action focused, or just copied: the row's actions show at full strength.
    private var actionsEmphasized: Bool { isHovered || focusedAction != nil || showCopied }

    @ViewBuilder
    private var hoverActions: some View {
        if let value, !value.isEmpty, onCopy != nil {
            RowActionButton(symbol: showCopied ? "checkmark" : "doc.on.doc", label: "Copy \(label)",
                            id: .copy, focus: $focusedAction, emphasized: actionsEmphasized, action: copyValue)
        }
    }

    @ViewBuilder
    private var browserLink: some View {
        if let link = url, !isLocked {
            let kind = FieldLinkKind(link)
            RowActionButton(symbol: kind.symbol == "safari" ? "arrow.up.right.square" : kind.symbol,
                            label: kind == .phone ? "Call \(label)" : "Open \(label)", help: kind.menuTitle,
                            id: .open, focus: $focusedAction, emphasized: actionsEmphasized) { openURL(link) }
                .foregroundStyle(AccentStyle.text)
                .accessibilityHint(kind.hint)
                .accessibilityIdentifier(AccessibilityID.Field.openButton(label))
        }
    }
}

// MARK: - Row actions

/// The trailing actions of a detail row, in column order: reveal, copy, open.
nonisolated enum RowAction: Hashable, Sendable { case reveal, copy, open }

/// One trailing row action (reveal, copy, open, call). Every row type uses it, so the actions
/// line up in one fixed-width column. Faint at rest (`RowActionOpacity`), never invisible; full
/// strength when `emphasized` (row hovered or focused) or focused itself, with a focus ring
/// drawn here so it shows on borderless buttons too.
///
/// Plain, not Liquid Glass: these actions sit inside a field (detail and editor rows), where
/// glass would read as a second control on the field; glass is for the toolbar and floating
/// controls (Apple HIG, "Materials"). Secondary at rest, a quiet circle while emphasized.
/// Hover changes only how it looks; the button is always there for the keyboard and VoiceOver.
struct RowActionButton: View {
    let symbol: String
    /// VoiceOver label; also the tooltip unless `help` is given.
    let label: String
    var help: String? = nil
    var id: RowAction = .copy
    /// The row's focus state, so the row knows when any of its actions has focus. Without it the
    /// button tracks its own focus.
    var focus: FocusState<RowAction?>.Binding? = nil
    var emphasized = false
    let action: () -> Void

    @FocusState private var ownFocus: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    private var isFocused: Bool { focus.map { $0.wrappedValue == id } ?? ownFocus }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .imageScale(.medium)
                .foregroundStyle(emphasized || isFocused ? HierarchicalShapeStyle.primary : HierarchicalShapeStyle.secondary)
                .frame(width: ControlMetrics.rowAction, height: ControlMetrics.rowAction)
                .background { RowActionGlass(visible: emphasized || isFocused) }
                .contentShape(Circle())
        }
        .buttonStyle(.borderless)
        .focusEffectDisabled()
        .modifier(RowActionFocus(focus: focus, id: id, own: $ownFocus))
        .overlay {
            if isFocused {
                Circle()
                    .strokeBorder(Color.accentColor, lineWidth: ControlMetrics.focusRingWidth)
                    .accessibilityHidden(true)
            }
        }
        .opacity(emphasized || isFocused ? 1 : RowActionOpacity.resting(contrast))
        .help(help ?? label)
        .accessibilityLabel(label)
    }
}

/// The hover highlight behind a row action: a plain quaternary circle, no longer glass (see
/// `RowActionButton`). The name is kept for the callers. Always in the hierarchy (only its
/// opacity changes), so hovering never inserts views or moves the button's identity.
struct RowActionGlass: View {
    let visible: Bool
    var body: some View {
        Circle()
            .fill(HierarchicalShapeStyle.quaternary)
            .opacity(visible ? 1 : 0)
            .accessibilityHidden(true)
    }
}

/// Icon buttons in a row's trailing column that are not `RowActionButton`s (attachment
/// actions): the same glass circle while the row is hovered or the button pressed.
struct RowGlassButtonStyle: ButtonStyle {
    var emphasized: Bool
    func makeBody(configuration: Configuration) -> some View {
        RowGlassButtonBody(configuration: configuration, emphasized: emphasized)
    }
}

/// A view, not the style itself, so it can read `isEnabled`: custom styles are not dimmed by
/// the system when disabled (offline, read-only).
private struct RowGlassButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let emphasized: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .labelStyle(.iconOnly)
            .imageScale(.medium)
            // Same colors the borderless buttons had: accent, red for destructive actions.
            .foregroundStyle(!isEnabled ? Color.secondary
                             : configuration.role == .destructive ? Color.red : AccentStyle.text)
            .frame(width: ControlMetrics.rowAction, height: ControlMetrics.rowAction)
            .background { RowActionGlass(visible: isEnabled && (emphasized || configuration.isPressed)) }
            .contentShape(Circle())
    }
}

private struct RowActionFocus: ViewModifier {
    let focus: FocusState<RowAction?>.Binding?
    let id: RowAction
    let own: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if let focus { content.focused(focus, equals: id) } else { content.focused(own) }
    }
}

#if DEBUG
#Preview("Field Row View") {
    FieldRowView(label: "Username", value: "alex@example.com", itemId: "sample")
        .environment(OptionKeyMonitor())
}

#Preview("Masked · Dark") {
    FieldRowView(label: "Password", value: "Sample", itemId: "sample", isMasked: true).preferredColorScheme(.dark)
        .environment(OptionKeyMonitor())
}
#endif
