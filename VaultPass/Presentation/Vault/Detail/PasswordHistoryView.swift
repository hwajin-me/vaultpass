import SwiftUI

// MARK: - PasswordHistoryView

/// Previous passwords of a login, newest first.
///
/// Each value goes through `FieldRowView(isMasked: true)`, so it follows the same rules as the
/// current password: the "show secrets by default" policy, re-prompt, the collection's
/// "hide passwords" setting, Large Type and copying through the shared clipboard owner.
/// "Restore" never saves on its own: it opens the editor with the old password filled in, so
/// the change can be reviewed or cancelled.
struct PasswordHistoryView: View {

    let item: VaultItem
    let entries: [PasswordHistoryEntry]
    let onCopy: (String) -> Void
    /// Nil when the item cannot be edited (read-only collection, offline); Restore is hidden.
    var onRestore: ((String) -> Void)?

    @Environment(\.secretGate) private var gate
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if entries.isEmpty {
                    ContentUnavailableView("No Password History",
                                           systemImage: "clock.arrow.circlepath",
                                           description: Text("Earlier passwords appear here after you change this one."))
                } else {
                    Section {
                        ForEach(Array(PasswordHistoryList.sorted(entries).enumerated()), id: \.offset) { index, entry in
                            row(entry, index: index)
                        }
                    } footer: {
                        Text("Password history syncs with your vault.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Password History")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: ControlMetrics.editorMinWidth, idealWidth: ControlMetrics.editorIdealWidth,
               minHeight: ControlMetrics.compactSheetWidth)
        #endif
    }

    @ViewBuilder
    private func row(_ entry: PasswordHistoryEntry, index: Int) -> some View {
        let label = PasswordHistoryList.label(for: entry.lastUsedDate)
        HStack(spacing: Spacing.headerGap) {
            FieldRowView(label: label, value: entry.password, itemId: "\(item.id)-history-\(index)",
                         isMasked: true, onCopy: onCopy)
            if let onRestore, gate.hiddenReason == nil {
                Button("Restore") {
                    // Re-prompt items verify first; the editor itself needs verification too.
                    if gate.isLocked {
                        gate.unlock? { restore(entry.password, with: onRestore) }
                    } else {
                        restore(entry.password, with: onRestore)
                    }
                }
                .buttonStyle(.borderless)
                .help("Open the editor with this password filled in")
                .accessibilityLabel("Restore password used \(label)")
                .vaultMutationControl()
            }
        }
    }

    /// The caller opens the editor from this sheet's `onDismiss`, so the two sheets never race.
    private func restore(_ password: String, with onRestore: (String) -> Void) {
        onRestore(password)
        dismiss()
    }
}

// MARK: - PasswordHistoryList

/// Ordering and labels for password history, kept out of the view so they are testable.
nonisolated enum PasswordHistoryList {
    /// Newest first, whatever order the server sent.
    static func sorted(_ entries: [PasswordHistoryEntry]) -> [PasswordHistoryEntry] {
        entries.sorted { $0.lastUsedDate > $1.lastUsedDate }
    }

    /// "Used until 12 Mar 2026, 14:02" — the date the password stopped being current.
    static func label(for date: Date) -> String {
        "Used until \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    static func summary(count: Int) -> String {
        count == 1 ? "1 earlier password" : "\(count) earlier passwords"
    }
}

#if DEBUG
#Preview("Password History View") {
    PasswordHistoryView(item: CanvasData.samples[0], entries: [.init(password: "Sample", lastUsedDate: .now)], onCopy: { _ in })
}
#endif
