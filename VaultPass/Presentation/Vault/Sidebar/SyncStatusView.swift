import SwiftUI

// MARK: - SyncStatus

/// What the sidebar footer says about syncing. A vault that never synced (a new account, an
/// offline start, the UI-test fixture) is not a failure, and a failure is not "Never synced".
nonisolated enum SyncStatus: Equatable {
    case syncing
    /// No successful sync yet and nothing failed.
    case notSyncedYet
    /// The last attempt failed; `detail` is the error shown on hover and to VoiceOver.
    case failed(detail: String)
    /// Synced ("Synced 2 minutes ago") or a read-only state ("Offline — read-only vault").
    case status(String)

    static func make(isSyncing: Bool, errorMessage: String?, lastSyncedAt: Date?,
                     accessMode: VaultAccessMode, statusLabel: String) -> SyncStatus {
        if isSyncing { return .syncing }
        if let errorMessage, !errorMessage.isEmpty { return .failed(detail: errorMessage) }
        // Offline and refreshing explain themselves better than "not synced".
        if accessMode != .online { return .status(statusLabel) }
        return lastSyncedAt == nil ? .notSyncedYet : .status(statusLabel)
    }

    var title: String {
        switch self {
        case .syncing: "Syncing…"
        case .notSyncedYet: "Not synced yet"
        case .failed: "Sync failed"
        case .status(let label): label
        }
    }
}

// MARK: - SyncStatusView

/// The sync line at the very bottom of the sidebar.
///
/// Pinned outside the scrollable list so it remains visible regardless of scroll position.
/// Uses `Typography.listSubtitle` to stay visually unobtrusive. A failure adds a warning symbol
/// (shape, not color alone) and a Retry button. The view is only rendered when the vault
/// browser is active — the parent screen state machine (RootViewModel) hides the entire vault
/// browser when locked.
struct SyncStatusView: View {

    let status: SyncStatus
    /// Retry after a failure; nil hides the button (no sync action wired).
    var onRetry: (() -> Void)? = nil

    /// Plain label, kept for callers that format the text themselves.
    init(label: String) {
        status = .status(label)
    }

    init(status: SyncStatus, onRetry: (() -> Void)? = nil) {
        self.status = status
        self.onRetry = onRetry
    }

    /// Reads everything from the vault browser; Retry runs the same sync as ⌘R.
    init(viewModel: VaultBrowserViewModel) {
        status = SyncStatus.make(isSyncing: viewModel.isSyncing, errorMessage: viewModel.syncErrorMessage,
                                 lastSyncedAt: viewModel.lastSyncedAt, accessMode: viewModel.accessMode,
                                 statusLabel: viewModel.accessStatusLabel)
        onRetry = viewModel.canSync ? { Task { await viewModel.syncNow(manual: true) } } : nil
    }

    /// For a screen that does not itself observe the vault browser.
    static func following(_ viewModel: VaultBrowserViewModel) -> some View { FollowingSyncStatus(viewModel: viewModel) }

    private var help: String {
        if case .failed(let detail) = status { return "Sync failed: \(detail)" }
        return status.title
    }

    var body: some View {
        // Padding comes from the sidebar footer, which also holds the sync button.
        HStack(spacing: Spacing.small) {
            if case .failed = status {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .imageScale(.small)
                    .accessibilityHidden(true)
            }
            Text(status.title)
                .font(Typography.listSubtitle)
                .foregroundStyle(isFailed ? AnyShapeStyle(HierarchicalShapeStyle.primary)
                                          : AnyShapeStyle(HierarchicalShapeStyle.secondary))
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityValue(isFailed ? help : "")
                .accessibilityIdentifier(AccessibilityID.Vault.syncStatusLabel)
            if isFailed, let onRetry {
                Button("Retry", action: onRetry)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .font(Typography.listSubtitle)
                    .help("Try to sync again")
                    .accessibilityLabel("Retry sync")
            }
        }
        .help(help)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var isFailed: Bool {
        if case .failed = status { return true }
        return false
    }
}

private struct FollowingSyncStatus: View {
    @ObservedObject var viewModel: VaultBrowserViewModel
    var body: some View { SyncStatusView(viewModel: viewModel) }
}

#Preview("Synced recently") {
    SyncStatusView(label: "Synced 2 minutes ago")
        .frame(width: ControlMetrics.sidebarColumnIdeal)
}

#Preview("Not synced yet") {
    SyncStatusView(status: .notSyncedYet)
        .frame(width: ControlMetrics.sidebarColumnIdeal)
}

#Preview("Failed") {
    SyncStatusView(status: .failed(detail: "The server could not be reached."), onRetry: {})
        .frame(width: ControlMetrics.sidebarColumnIdeal)
}
