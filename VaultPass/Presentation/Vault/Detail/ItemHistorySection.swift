import SwiftUI

/// "History" at the end of every item's detail: the synced Password History (logins) and the
/// local Change History, so earlier values are easy to find like in other password managers.
///
/// Opening either one goes through the caller, which verifies re-prompt items first and owns
/// the sheets. Collections that hide passwords show the Password History count with the
/// reason instead of a button.
struct ItemHistorySection: View {
    let item: VaultItem
    /// False when local Change History is switched off or unavailable.
    let hasChangeHistory: Bool
    let onShowPasswordHistory: () -> Void
    let onShowChangeHistory: () -> Void

    @Environment(\.secretGate) private var gate

    /// Visible, not only in help text: the two histories differ in where they live, which
    /// decides what another device or a new Mac will show.
    static let passwordHistorySubtitle = "Synced with your vault"
    static let changeHistorySubtitle = "Stored on \(DeviceWording.thisDevice)"

    static func passwordHistoryCount(_ item: VaultItem) -> Int {
        if case .login(let login) = item.content { return login.passwordHistory.count }
        return 0
    }

    static func isVisible(item: VaultItem, hasChangeHistory: Bool) -> Bool {
        hasChangeHistory || passwordHistoryCount(item) > 0
    }

    var body: some View {
        if Self.isVisible(item: item, hasChangeHistory: hasChangeHistory) {
            ItemDetailSection("History") {
                let count = Self.passwordHistoryCount(item)
                if count > 0 { passwordHistoryRow(count: count) }
                if hasChangeHistory {
                    VStack(alignment: .leading, spacing: Spacing.compact) {
                        Button(action: onShowChangeHistory) {
                            VStack(alignment: .leading, spacing: Spacing.compact) {
                                Label("Change History…", systemImage: "clock.arrow.circlepath")
                                subtitle(Self.changeHistorySubtitle)
                            }
                            .detailActionTarget()
                        }
                        // A row action inside a content card: an accent row, like Settings, not a glass
                        // control (glass is for the layer floating above content, and grey glass read as disabled).
                        .accentLinkButton()
                        .help(gate.isLocked ? "Verify your master password to see earlier values"
                                            : "Show earlier values of this item's fields")
                        .accessibilityHint("Shows earlier values of this item's fields, kept on \(DeviceWording.thisDevice)")
                    }
                    .padding(.vertical, Spacing.formRowVertical)
                }
            }
        }
    }

    @ViewBuilder
    private func passwordHistoryRow(count: Int) -> some View {
        let title = "Password History (\(count))"
        VStack(alignment: .leading, spacing: Spacing.compact) {
            if let reason = gate.hiddenReason {
                LabeledContent(title) {
                    Label(reason, systemImage: "eye.slash").labelStyle(.iconOnly).help(reason)
                }
                .accessibilityElement(children: .combine)
                .accessibilityValue(reason)
                subtitle(Self.passwordHistorySubtitle)
            } else {
                Button(action: onShowPasswordHistory) {
                    VStack(alignment: .leading, spacing: Spacing.compact) {
                        Label(title, systemImage: "key.horizontal")
                        subtitle(Self.passwordHistorySubtitle)
                    }
                    .detailActionTarget()
                }
                .accentLinkButton()
                .help(gate.isLocked ? "Verify your master password to see earlier passwords" : "Show earlier passwords")
                .accessibilityHint("Shows earlier passwords, synced with your vault")
            }
        }
        .padding(.vertical, Spacing.formRowVertical)
    }

    /// Secondary line under a history row; read by VoiceOver as its own short text.
    private func subtitle(_ text: String) -> some View {
        Text(text)
            .font(Typography.listSubtitle)
            .foregroundStyle(.secondary)
    }
}

/// Lets menus outside the detail pane (Item ▸ Show History, the list's context menu) ask the
/// selected item's detail to open its Change History, which owns the sheet and the re-prompt.
@Observable
@MainActor
final class ItemHistoryCommands {
    static let shared = ItemHistoryCommands()

    nonisolated struct Request: Equatable, Sendable {
        let id = UUID()
        let itemID: String
    }

    private(set) var pending: Request?

    func request(itemID: String) {
        pending = Request(itemID: itemID)
    }

    /// True (and cleared) when the pending request is for this item.
    func take(for itemID: String) -> Bool {
        guard let pending, pending.itemID == itemID else { return false }
        self.pending = nil
        return true
    }
}

#if DEBUG
#Preview("Item History Section") {
    ItemHistorySection(item: CanvasData.samples[0], hasChangeHistory: true, onShowPasswordHistory: {}, onShowChangeHistory: {})
}
#endif
