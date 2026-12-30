import SwiftUI

/// A popover row with its login actions (`SafariRowActions`): the row itself, then a reveal
/// control and a copy menu at its trailing edge, with the shown password and any notice below.
/// Rows of other kinds are shown as they are.
///
/// VoiceOver reads the row, a shown password and a notice as one element, whose named actions
/// are the menu's; the controls themselves are mouse and keyboard affordances.
struct SafariRowWithActions<Content: View>: View {
    let row: SafariPopoverModel.Row
    var actions: SafariRowActions = SafariExtensionState.shared.rowActions
    @ViewBuilder let content: Content
    @Environment(\.safariDisplay) private var display

    /// Lines under the row start where its name does: after the icon when icons are shown.
    private var leading: CGFloat { display.showIcons ? Spacing.itemRowIconSize + Spacing.itemRowGap : Spacing.none }

    var body: some View {
        if row.kind == .login && !row.used {
            VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                HStack(alignment: .top, spacing: Spacing.small) {
                    content
                    Spacer(minLength: Spacing.none)
                    SafariRowActionControls(row: row, actions: actions)
                }
                if let password = actions.revealed[row.id] {
                    Text(verbatim: password)
                        .font(Typography.listSubtitle.monospaced())
                        .lineLimit(2)
                        .padding(.leading, leading)
                        .accessibilityLabel("Password: \(password)")
                }
                if let notice = actions.notice, notice.rowID == row.id {
                    Label(notice.text, systemImage: notice.isError ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(Typography.utility)
                        .foregroundStyle(notice.isError ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                        .padding(.leading, leading)
                        .task(id: notice.text) { AccessibilityNotification.Announcement(notice.text).post() }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityActions {
                Button(actions.isRevealed(row) ? "Hide Password" : "Show Password") { Task { await actions.toggle(row) } }
                ForEach(SafariRowActions.Field.allCases, id: \.self) { field in
                    Button(field.copyTitle) { Task { await actions.copy(row, field) } }
                }
            }
        } else {
            content
        }
    }
}

/// The reveal control and the copy menu. The eye: a click toggles, holding shows the password
/// only while pressed (`SafariRevealPress`); VoiceOver and the menu offer the same as actions,
/// so the keyboard reaches everything through the menu.
private struct SafariRowActionControls: View {
    let row: SafariPopoverModel.Row
    let actions: SafariRowActions
    @State private var pressStart: ContinuousClock.Instant?
    @State private var wasRevealed = false

    var body: some View {
        let shown = actions.isRevealed(row)
        HStack(spacing: Spacing.small) {
            Image(systemName: shown ? "eye.slash" : "eye")
                .foregroundStyle(.secondary)
                .frame(width: ControlMetrics.iconSmall, height: ControlMetrics.iconSmall)
                // The symbol stays small; the area that takes the click is a row action's size.
                .frame(width: ControlMetrics.rowAction, height: ControlMetrics.rowAction)
                .contentShape(Rectangle())
                // A drag of zero distance reports the press and its release, and, being the
                // child's gesture, keeps the row's own tap (which fills the page) from firing.
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { _ in if pressStart == nil { pressed(true) } }
                    .onEnded { _ in pressed(false) })
                .help(shown ? "Hide the password" : "Click to show the password, or hold to show it while pressed")
            Menu {
                Button(shown ? "Hide Password" : "Show Password") { Task { await actions.toggle(row) } }
                Divider()
                ForEach(SafariRowActions.Field.allCases, id: \.self) { field in
                    Button(field.copyTitle) { Task { await actions.copy(row, field) } }
                }
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Show or copy this login’s values")
        }
        .accessibilityHidden(true)
    }

    private func pressed(_ pressing: Bool) {
        if pressing {
            pressStart = .now
            wasRevealed = actions.isRevealed(row)
            if !wasRevealed { Task { await actions.reveal(row) } }
            return
        }
        guard let start = pressStart else { return }
        pressStart = nil
        if !SafariRevealPress.staysRevealed(wasRevealed: wasRevealed, held: .now - start) { actions.conceal(row) }
    }
}

#if DEBUG
#Preview("Login actions") {
    SafariRowWithActions(row: .canvas, actions: SafariRowActions(.init(
        message: { _, _, _ in nil }, request: { _ in [:] }
    ))) { Text("Atlas") }
}
#endif
