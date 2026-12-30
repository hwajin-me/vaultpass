import SwiftUI

// MARK: - TOTPCodeRowView

/// The code, its countdown, and a copy button for one item.
///
/// Used by the "Codes" card in the detail pane and by each row of the
/// Verification Codes list (which adds the favicon in front).
///
/// Accessibility (Constitution §VIII, FR-014): the code and countdown form ONE element that
/// speaks the digits individually plus the seconds remaining. It never posts an announcement
/// when the code rotates, so VoiceOver is not flooded every 30 seconds; the value is simply
/// current the next time the user focuses it. The copy button is a separate, labeled control.
struct TOTPCodeRowView: View {

    let itemId: String
    /// The item name, used for accessibility labels and, when `showsName` is true, shown.
    let name: String
    let state: TOTPCodeState
    var showsName: Bool = false
    /// Secondary line under the name in the list (the username); nil in the detail card.
    var subtitle: String? = nil
    /// Field label shown at the leading edge in the detail card (like "Username"); nil in the list.
    var label: String? = nil
    /// When true the whole row copies on tap, like `FieldRowView`. Off in the list, where a tap
    /// selects the row.
    var copiesOnTap: Bool = false
    /// The countdown ring and seconds. Shown in the detail card, hidden in the list where only
    /// the name and code matter.
    var showsCountdown: Bool = true
    /// The code to copy, generated for the moment of the click. The digits on screen can be one
    /// period old for up to a second after the period changes or the Mac wakes.
    let currentCopyValue: @MainActor () async -> String?
    let onCopy: (String) -> Void

    @Environment(\.windowIsCovered) private var windowIsCovered
    @State private var isHovered = false
    @State private var showCopied = false
    @State private var showsLargeType = false

    var body: some View {
        row
    }

    /// Whole seconds, shared by every row: the countdowns tick together, on the second and in
    /// one update, instead of each row waking the window at its own offset.
    private static let secondBoundary = Date(timeIntervalSinceReferenceDate: Date.now.timeIntervalSinceReferenceDate.rounded(.down))

    static func code(_ code: TOTPCode, at date: Date) -> TOTPCode {
        let seconds = max(0, Int(date.timeIntervalSince1970))
        return TOTPCode(digits: code.digits, period: code.period,
                        secondsRemaining: code.period - seconds % max(1, code.period))
    }

    /// The code on screen, concealed, in the detail card only (list rows select on drag). The
    /// card shows this row only once codes may be generated (not hidden, re-prompt verified).
    private var dragPayload: FieldDragPayload? {
        guard label != nil, case .code(let code) = state else { return nil }
        return FieldDragPolicy.payload(value: code.digits, isMasked: true, isSecret: true, hiddenByPolicy: false,
                                       repromptLocked: false, canCopy: true)
    }

    private var row: some View {
        // In the detail card the label sits above the code, like every other field row.
        VStack(alignment: .leading, spacing: Spacing.compact) {
            if let label {
                Text(label)
                    .font(Typography.fieldLabel)
                    .secondaryText()
            }
            line
        }
    }

    private var line: some View {
        HStack(spacing: Spacing.itemRowGap) {
            if showsName {
                VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                    Text(name)
                        .font(Typography.listTitle)
                        .lineLimit(1)
                        // The row identifier lives on the name, not on the container: SwiftUI
                        // propagates a container's identifier to its children and would
                        // overwrite the code and copy-button identifiers.
                        .accessibilityIdentifier(AccessibilityID.VerificationCodes.row(itemId))
                    // Username under the name, styled like the regular item list.
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(Typography.listSubtitle)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: Spacing.headerGap)
            }
            switch state {
            case .code(let code):
                if label != nil {
                    codeView(code)
                    Spacer(minLength: Spacing.headerGap)
                    copyButton
                } else {
                    if !showsName { Spacer(minLength: Spacing.headerGap) }
                    copyButton
                    codeView(code)
                }
            case .unavailable:
                if label == nil && !showsName { Spacer(minLength: 0) }
                Text("Code unavailable")
                    .font(Typography.fieldValue)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Verification code for \(name): unavailable")
                    .accessibilityIdentifier(AccessibilityID.VerificationCodes.code(itemId))
            }
        }
        .contextMenu {
            if case .code = state {
                Button("Copy Verification Code", systemImage: "doc.on.doc") { copy() }
                Button("Show in Large Type", systemImage: "textformat.size") { showsLargeType = true }
            }
        }
        .sheet(isPresented: $showsLargeType) {
            if case .code(let code) = state { LargeTypeView(title: "One-Time Code for \(name)", value: code.digits) }
        }
        .fieldDrag(dragPayload)
        .contentShape(Rectangle())
        .onHover { hovering in
            optionalAnimation(.easeInOut(duration: 0.15)) { isHovered = hovering }
        }
        .onTapGesture {
            if copiesOnTap, case .code = state { copy() }
        }
    }

    // MARK: - Pieces

    private func codeView(_ code: TOTPCode) -> some View {
        HStack(spacing: Spacing.itemRowGap) {
            if showsCountdown {
                digits(code, warns: false)
                // In the last seconds (FR-001a) the ring turns orange and thickens and the number
                // turns bold, so the cue is not carried by color alone.
                // Larger in the detail card (where `label` is set), so its seconds stay legible.
                let ring = label == nil ? ControlMetrics.countdownRing : ControlMetrics.countdownRingDetail
                CountdownRingView(period: code.period, isRunning: !windowIsCovered)
                    .frame(width: ring, height: ring)
                    .accessibilityHidden(true) // spoken through the code element's value
            } else {
                // Without a ring the code itself warns in the last seconds: orange and semibold
                // (not color alone), matching the ring.
                // It changes twice per period, so a long list does not lay itself out every second.
                warning(code) { digits(code, warns: $0) }
            }
        }
        // One element, no per-rotation announcement. The representation is only built while
        // VoiceOver or another assistive app is reading, so its seconds cost nothing otherwise.
        .accessibilityRepresentation {
            ticking(code) { current in
                Text(code.grouped)
                    .accessibilityLabel("Verification code for \(name)")
                    .accessibilityValue(showsCountdown
                        ? "\(spokenDigits(code)), \(current.secondsRemaining) seconds remaining"
                        : spokenDigits(code))
                    // Tells VoiceOver that the value changes on its own, so it is not news.
                    .accessibilityAddTraits(.updatesFrequently)
                    .accessibilityIdentifier(AccessibilityID.VerificationCodes.code(itemId))
            }
        }
    }

    @ViewBuilder
    private func digits(_ code: TOTPCode, warns: Bool) -> some View {
        // Selectable in the detail card only: selectable text costs a text view per row, which
        // made the Codes list stutter, and there a click selects the row anyway.
        if label == nil { digitsText(code, warns: warns) }
        else { digitsText(code, warns: warns).textSelection(.enabled) }
    }

    private func digitsText(_ code: TOTPCode, warns: Bool) -> some View {
        Text(code.grouped)
            // Larger in the detail card (where `label` is set); tabular digits in both places.
            .font(label == nil ? Typography.fieldValue.monospacedDigit() : Typography.codeHero)
            .fontWeight(warns ? .semibold : nil)
            .foregroundStyle(warns ? Color.orange : Color.primary)
            // Never wrap: an 8-digit code split over two lines reads as two numbers.
            .lineLimit(1)
            .fixedSize()
    }

    @ViewBuilder
    private func ticking<Content: View>(_ code: TOTPCode, @ViewBuilder content: @escaping (TOTPCode) -> Content) -> some View {
        if windowIsCovered {
            content(Self.code(code, at: .now))
        } else {
            TimelineView(.periodic(from: Self.secondBoundary, by: 1)) { context in
                content(Self.code(code, at: context.date))
            }
        }
    }

    @ViewBuilder
    private func warning<Content: View>(_ code: TOTPCode, @ViewBuilder content: @escaping (Bool) -> Content) -> some View {
        if windowIsCovered {
            content(false)
        } else {
            TimelineView(CodeWarningSchedule(period: code.period)) { context in
                content(Self.code(code, at: context.date).isExpiringSoon)
            }
        }
    }

    /// The same trailing action as every other field (`RowActionButton`): faint at rest, full
    /// strength on hover or focus, with a focus ring.
    private var copyButton: some View {
        RowActionButton(symbol: showCopied ? "checkmark" : "doc.on.doc", label: "Copy verification code for \(name)",
                        help: showCopied ? "Copied" : "Copy verification code", emphasized: isHovered || showCopied) { copy() }
            .foregroundStyle(Color.accentColor)
            .accessibilityIdentifier(AccessibilityID.VerificationCodes.copyButton(itemId))
    }

    private func copy() {
        Task {
            // Nil when the code can no longer be generated (the row then says "Code unavailable")
            // or the vault locked meanwhile; nothing is copied.
            guard let value = await currentCopyValue() else { return }
            onCopy(value)
            optionalAnimation(.easeInOut(duration: 0.1)) { showCopied = true }
            try? await Task.sleep(for: FeedbackTiming.inlineCopied)
            optionalAnimation(.easeInOut(duration: 0.1)) { showCopied = false }
        }
    }

    private func spokenDigits(_ code: TOTPCode) -> String {
        code.digits.map(String.init).joined(separator: " ")
    }
}

// MARK: - CodeWarningSchedule

/// The moments at which a code starts or stops warning that it is about to expire.
nonisolated struct CodeWarningSchedule: TimelineSchedule {
    let period: Int

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        var next: Date? = startDate
        return AnyIterator {
            guard let current = next else { return nil }
            next = change(after: current)
            return current
        }
    }

    func change(after date: Date) -> Date {
        let period = Double(max(1, period))
        let now = date.timeIntervalSince1970
        let start = (now / period).rounded(.down) * period
        let warning = start + period - Double(TOTPCode.warningSeconds)
        return Date(timeIntervalSince1970: now < warning && warning > start ? warning : start + period)
    }
}

/// Reserve the real action, digit and ring footprints without starting a timer or exposing a code.
struct CodeRowSkeleton: View {
    var body: some View {
        HStack(spacing: Spacing.itemRowGap) {
            RowActionButton(symbol: "doc.on.doc", label: "") {}
                .hidden()
                .overlay { Image(systemName: "doc.on.doc").redacted(reason: .placeholder) }
            Text(verbatim: "0000 0000")
                .font(Typography.fieldValue.monospacedDigit())
                .fontWeight(.semibold)
                .lineLimit(1)
                .redacted(reason: .placeholder)
            Circle().strokeBorder(lineWidth: 3)
                .frame(width: ControlMetrics.countdownRing, height: ControlMetrics.countdownRing)
        }
        .padding(.leading, Spacing.headerGap + Spacing.itemRowGap)
        .foregroundStyle(.tertiary)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading code")
    }
}

struct VaultListSkeleton: View {
    let showsCodes: Bool

    var body: some View {
        List(0..<10, id: \.self) { index in
            #if os(iOS)
            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                VaultSkeletonIdentity(index: index).frame(minHeight: MobileMetrics.touchTarget)
                if showsCodes { CodeRowSkeleton() }
            }
            #else
            HStack(spacing: Spacing.itemRowGap) {
                VaultSkeletonIdentity(index: index)
                if showsCodes { CodeRowSkeleton().fixedSize() }
            }
            .frame(minHeight: ControlMetrics.listRowMinHeight)
            #endif
        }
        #if os(iOS)
        .listStyle(.plain)
        #else
        .listStyle(.inset)
        #endif
        .scrollDisabled(true)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading Items…")
    }
}

struct VaultSkeletonIdentity: View {
    let index: Int

    var body: some View {
        #if os(iOS)
        let size = MobileMetrics.listIcon
        let gap = MobileMetrics.rowGap
        #else
        let size = ControlMetrics.listRowMinHeight * 0.7
        let gap = Spacing.itemRowGap
        #endif
        return HStack(spacing: gap) {
            RoundedRectangle(cornerRadius: size / 4).fill(.quaternary).frame(width: size, height: size)
            VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                Text(verbatim: index.isMultiple(of: 2) ? "Account name" : "Login").font(Typography.listTitle)
                Text(verbatim: "account@example.com").font(Typography.listSubtitle)
            }
            .lineLimit(1)
            .redacted(reason: .placeholder)
            Spacer(minLength: 0)
        }
    }
}

#if DEBUG
#Preview("TOTPCode Row View") {
    TOTPCodeRowView(itemId: "sample", name: "Atlas", state: .unavailable, showsName: true, currentCopyValue: { nil }, onCopy: { _ in })
}

#Preview("Loading") {
    VaultListSkeleton(showsCodes: true)
}
#endif

#if DEBUG
#Preview("Expiring") {
    TOTPCodeRowView(itemId: "sample", name: "Atlas", state: .code(.init(digits: "012345", period: 30, secondsRemaining: 3)),
                    showsName: true, currentCopyValue: { nil }, onCopy: { _ in })
}
#endif
