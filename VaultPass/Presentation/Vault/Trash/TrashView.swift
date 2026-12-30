import SwiftUI

// MARK: - TrashView

/// Middle-column list of trashed vault items (items where `isDeleted == true`).
///
/// Provides:
/// - Empty state when no items are in trash.
/// - Multiple selection; the context menu acts on the selection (or the clicked row), like Finder.
/// - "Empty Trash…" in the toolbar while Trash is shown.
///
/// Permanent deletion is only requested here; the browser confirms it with the count, so the
/// list, the detail pane and the menus share one alert.
///
/// No "deleted after 30 days" note: Bitwarden purges Trash after 30 days on its own servers, but
/// self-hosted servers (Vaultwarden) keep it unless configured, and the app cannot tell which.
struct TrashView: View {

    let items:         [VaultItem]
    @Binding var selection: Set<String>
    let faviconLoader: FaviconLoader
    /// Number of items in Trash, also those a search hides; enables "Empty Trash…".
    var trashCount = 0
    let onRestore:          ([String]) -> Void
    /// Asks to delete the items permanently; the caller confirms.
    let onPermanentDelete:  ([String]) -> Void
    let onEmptyTrash:       () -> Void

    @Environment(\.vaultReadOnly) private var readOnly

    var body: some View {
        Group {
            if items.isEmpty {
                emptyState
            } else {
                List(items, id: \.id, selection: $selection) { item in
                    ItemRowView(item: item, faviconLoader: faviconLoader)
                        .tag(item.id)
                        .listRowSeparator(.hidden)
                        .accessibilityIdentifier(AccessibilityID.ItemList.row(item.id))
                }
                // The menu gets the selection when the clicked row is in it, else just that row.
                .contextMenu(forSelectionType: String.self) { ids in
                    if !ids.isEmpty {
                        Button(Self.title("Restore", count: ids.count), systemImage: "arrow.uturn.backward") {
                            onRestore(Array(ids))
                        }
                        .vaultMutationControl()
                        .accessibilityIdentifier(AccessibilityID.Trash.restoreButton)
                        Divider()
                        Button(Self.title("Delete Permanently", count: ids.count) + "…", systemImage: "trash", role: .destructive) {
                            onPermanentDelete(Array(ids))
                        }
                        .vaultMutationControl()
                        .accessibilityIdentifier(AccessibilityID.Trash.permanentDeleteButton)
                    }
                }
                .listStyle(.inset)
                .environment(\.defaultMinListRowHeight, ControlMetrics.listRowMinHeight)
                .scrollEdgeEffectStyle(.soft, for: .top)
                .onDeleteCommand {
                    guard !readOnly, !selection.isEmpty else { return }
                    onPermanentDelete(Array(selection))
                }
                .accessibilityLabel("Trash")
            }
        }
        .toolbar {
            ToolbarItem {
                Button("Empty Trash…", systemImage: "trash.slash", action: onEmptyTrash)
                    .help("Permanently delete every item in Trash")
                    .disabled(trashCount == 0)
                    .vaultMutationControl()
            }
        }
    }

    /// "Restore" for one item, "Restore 3 Items" for several, so the scope is never a surprise.
    static func title(_ action: String, count: Int) -> String {
        count > 1 ? "\(action) \(count) Items" : action
    }

    // MARK: - Empty state

    private var emptyState: some View {
        ContentUnavailableView(
            "No Items in Trash",
            systemImage: "trash",
            description: Text("Items you delete will appear here.")
        )
        .accessibilityIdentifier(AccessibilityID.Trash.emptyState)
    }
}

/// The detail pane while several trashed items are selected: what is selected and the two
/// actions that apply to Trash (the regular multi-selection actions do not).
struct TrashSelectionView: View {
    let count: Int
    let onRestore: () -> Void
    let onPermanentDelete: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("\(count) Items Selected", systemImage: "trash")
        } description: {
            Text("Restore them to your vault, or delete them permanently.")
        } actions: {
            Button(TrashView.title("Restore", count: count), action: onRestore)
                .vaultMutationControl()
            Button(TrashView.title("Delete Permanently", count: count) + "…", role: .destructive, action: onPermanentDelete)
                .vaultMutationControl()
        }
    }
}

/// What a permanent deletion will remove, for its confirmation.
nonisolated enum TrashDeletion: Equatable {
    case items([String])
    case everything(count: Int)

    var count: Int {
        switch self {
        case .items(let ids): ids.count
        case .everything(let count): count
        }
    }

    var isEverything: Bool {
        if case .everything = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .items: count == 1 ? "Delete Permanently?" : "Delete \(count) Items Permanently?"
        case .everything: "Empty Trash?"
        }
    }

    var message: String {
        count == 1
            ? "Permanently delete 1 item? This can't be undone."
            : "Permanently delete \(count) items? This can't be undone."
    }
}

#if DEBUG
#Preview("Trash View") {
    CanvasPreview { data in
        TrashView(items: data.items, selection: .constant([]), faviconLoader: data.container.faviconLoader, trashCount: data.items.count, onRestore: { _ in }, onPermanentDelete: { _ in }, onEmptyTrash: {})
    }
}
#endif
