import Combine
import SwiftUI

/// One thing about syncing that needs attention. Settings > Sync explains each, and every way
/// into Settings carries an `AlertBadge` while there is at least one.
nonisolated enum SyncAlert: Equatable, Identifiable {
    case failed(String)
    case offline
    /// Credential changes the server refused or could not confirm, and whether some are only waiting.
    case credentialChanges(refused: Int, waiting: Bool)
    case unreadable(Int)
    case newerVersion(Int)
    case settingsSync(String)
    /// Settings from another device name a different server than this one uses.
    case serverConflict(String)
    case applePasswords(toReview: Int)
    case applePasswordsInterrupted

    var id: String {
        switch self {
        case .failed: "failed"
        case .offline: "offline"
        case .credentialChanges: "credentialChanges"
        case .unreadable: "unreadable"
        case .newerVersion: "newerVersion"
        case .settingsSync: "settingsSync"
        case .serverConflict: "serverConflict"
        case .applePasswords: "applePasswords"
        case .applePasswordsInterrupted: "applePasswordsInterrupted"
        }
    }

    var title: String {
        switch self {
        case .failed: "Sync failed"
        case .offline: "Offline"
        case .credentialChanges(let refused, _): refused > 0 ? "Changes not accepted" : "Changes not sent yet"
        case .unreadable: "Unreadable items"
        case .newerVersion: "Items need a newer version"
        case .settingsSync: "iCloud settings not synced"
        case .serverConflict: "Different server on another device"
        case .applePasswords: "Apple Passwords conflicts"
        case .applePasswordsInterrupted: "Apple Passwords sync not finished"
        }
    }

    var message: String {
        switch self {
        case .failed(let detail), .settingsSync(let detail): detail
        case .offline: "You can view and copy items. Changes need a connection."
        case .credentialChanges(let refused, let waiting):
            switch refused {
            case 0: "Some credential changes need another sync."
            case 1: "1 credential change needs your decision." + (waiting ? " Others need another sync." : "")
            default: "\(refused) credential changes need your decision." + (waiting ? " Others need another sync." : "")
            }
        case .unreadable(let count):
            count == 1 ? "1 item could not be fully decrypted." : "\(count) items could not be fully decrypted."
        case .newerVersion(let count):
            count == 1 ? "1 item is of a type this version cannot show." : "\(count) items are of types this version cannot show."
        case .serverConflict(let host): "Your iCloud settings use \(host). This device keeps its own server."
        case .applePasswords(let count):
            count == 1 ? "1 login differs and needs your review." : "\(count) logins differ and need your review."
        case .applePasswordsInterrupted: "The last sync stopped before it was complete."
        }
    }

    var symbol: String {
        switch self {
        case .failed: "exclamationmark.arrow.triangle.2.circlepath"
        case .offline: "wifi.slash"
        case .credentialChanges: "key.slash"
        case .unreadable: "lock.trianglebadge.exclamationmark"
        case .newerVersion: "arrow.up.circle"
        case .settingsSync: "exclamationmark.icloud"
        case .serverConflict: "server.rack"
        case .applePasswords, .applePasswordsInterrupted: "person.badge.key"
        }
    }

    /// `decryptionFailures` lists unsupported types too; they are counted once, as `newerVersion`.
    static func all(errorMessage: String?, accessMode: VaultAccessMode, refusedChanges: Int, waitingChanges: Bool,
                    failedDecryptionCount: Int, decryptionFailures: [CipherDecryptionFailure], unsupportedCount: Int,
                    settingsError: String?, serverConflict: String?, applePasswords: AppleSyncStatus?) -> [SyncAlert] {
        var alerts: [SyncAlert] = []
        if let errorMessage, !errorMessage.isEmpty { alerts.append(.failed(errorMessage)) }
        // Refreshing is brief and solves itself.
        if accessMode == .offlineReadOnly { alerts.append(.offline) }
        if refusedChanges > 0 || waitingChanges { alerts.append(.credentialChanges(refused: refusedChanges, waiting: waitingChanges)) }
        let listed = decryptionFailures.filter { !$0.needsNewerVersion }.count
        let unreadable = max(listed, failedDecryptionCount - unsupportedCount)
        if unreadable > 0 { alerts.append(.unreadable(unreadable)) }
        if unsupportedCount > 0 { alerts.append(.newerVersion(unsupportedCount)) }
        if let settingsError, !settingsError.isEmpty { alerts.append(.settingsSync(settingsError)) }
        if let serverConflict { alerts.append(.serverConflict(serverConflict)) }
        if let applePasswords {
            if applePasswords.toReview > 0 { alerts.append(.applePasswords(toReview: applePasswords.toReview)) }
            // A review left open changed nothing yet; stopped while saving or sending, it may have.
            else if [.saving, .sending].contains(applePasswords.interrupted) { alerts.append(.applePasswordsInterrupted) }
        }
        return alerts
    }
}

nonisolated extension CipherDecryptionFailure {
    var needsNewerVersion: Bool { reason.hasPrefix("unsupportedCipherType(") }
}

extension VaultBrowserViewModel {
    var syncAlerts: [SyncAlert] {
        SyncAlert.all(errorMessage: syncErrorMessage, accessMode: accessMode, refusedChanges: pendingPasskeyIssues.count,
                      waitingChanges: pendingPasskeyRetry, failedDecryptionCount: failedDecryptionCount,
                      decryptionFailures: decryptionFailures, unsupportedCount: unsupportedCipherCount,
                      settingsError: settingsSyncError, serverConflict: serverConflict, applePasswords: appleSyncStatus)
    }

    /// Alerts from outside the vault sync, so one object drives every badge. Calling it again
    /// replaces the earlier sources.
    func observeSyncSources(settings: SettingsSyncViewModel, appleSync: AppleSyncViewModel? = nil) {
        syncSources = [
            settings.$syncError.removeDuplicates().sink { [weak self] in self?.settingsSyncError = $0 },
            settings.$serverConflict.removeDuplicates().sink { [weak self] in self?.serverConflict = $0 },
        ]
        if let appleSync {
            // The same phases mark a run still going; only one nobody is running was interrupted.
            syncSources.append(appleSync.$status.combineLatest(appleSync.$busy).sink { [weak self] status, busy in
                var status = status
                if busy { status?.interrupted = nil }
                if self?.appleSyncStatus != status { self?.appleSyncStatus = status }
            })
        }
    }
}

// MARK: - Badge

/// The red circle of a notification, with "!" instead of a number: shape and sign, not color
/// alone. Decorative; the control it sits on says the same in its accessibility value.
struct AlertBadge: View {
    var body: some View {
        // Drawn, not a palette symbol: a selected sidebar row washes a symbol's colors out.
        Text("!")
            .font(Typography.utility.bold())
            .foregroundStyle(Color.white)
            .padding(.horizontal, Spacing.headerGap)
            .background(Color.red, in: Circle())
            .accessibilityHidden(true)
    }
}

extension View {
    /// `AlertBadge` at the top trailing corner of an icon, as on an app icon.
    func alertBadge(_ shown: Bool) -> some View {
        overlay(alignment: .topTrailing) {
            if shown {
                AlertBadge()
                    .scaleEffect(0.7)
                    .offset(x: Spacing.rowHorizontal, y: -Spacing.rowVertical)
            }
        }
        .accessibilityValue(shown ? "Sync needs attention" : "")
    }
}

// MARK: - Settings sections

/// Text actions inside a row: a borderless button is gray text on the Mac and reads as a label.
private struct AlertActionStyle: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content.buttonStyle(.link)
        #else
        content.buttonStyle(.borderless)
        #endif
    }
}

/// Settings > Sync, above its preferences: every current problem with what can be done about it.
/// Nothing is shown while all is well.
struct SyncAlertsSection: View {
    @ObservedObject var vault: VaultBrowserViewModel
    @ObservedObject var settings: SettingsSyncViewModel
    /// Opens the Apple Passwords review; nil where the platform has none.
    var openApplePasswords: (() -> Void)?
    @State private var retrying: PendingPasskeyIssue?
    @State private var discarding: PendingPasskeyIssue?
    /// Opens a partly readable item where it can be fixed; nil where nothing can show it.
    var openItem: ((VaultItem) -> Void)?
    @State private var showsFailures: Bool?
    @State private var deletingUnreadable: String?
    @State private var deleteError: String?

    var body: some View {
        let alerts = vault.syncAlerts
        if !alerts.isEmpty {
            Section("Needs Attention") {
                ForEach(alerts) { alert in
                    VStack(alignment: .leading, spacing: Spacing.headerGap) {
                        HStack(alignment: .firstTextBaseline) {
                            Label {
                                VStack(alignment: .leading, spacing: Spacing.none) {
                                    Text(alert.title).font(Typography.listTitle)
                                    Text(alert.message).font(Typography.listSubtitle).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            } icon: { Image(systemName: alert.symbol).foregroundStyle(.red) }
                            .accessibilityElement(children: .combine)
                            if !failures(for: alert).isEmpty {
                                Spacer(minLength: Spacing.headerGap)
                                Button {
                                    vault.copy(vault.syncIssueDetails, label: "Sync diagnostics")
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                }
                                .buttonStyle(.borderless)
                                .help("Copy details for support (no names or values)")
                                .accessibilityLabel("Copy Details")
                            }
                        }
                        details(alert)
                    }
                    .accessibilityIdentifier(AccessibilityID.Settings.syncAlert(alert.id))
                    // Each item is its own row, so its name, reason and action line up as in a list.
                    failureRows(failures(for: alert))
                }
            }
            .alert("Save this login again?", isPresented: presence($retrying), presenting: retrying) { issue in
                Button("Save Again") { Task { await vault.retryPasswordSave(issue.id) } }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("If the server already saved this login, saving again will create a duplicate.")
            }
            .alert("Discard pending credential change?", isPresented: presence($discarding), presenting: discarding) { issue in
                Button("Discard", role: .destructive) { Task { await vault.discardSyncIssue(issue.id) } }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Delete this item for good?", isPresented: Binding(get: { deletingUnreadable != nil },
                                                                     set: { if !$0 { deletingUnreadable = nil } }),
                   presenting: deletingUnreadable) { id in
                Button("Delete", role: .destructive) {
                    Task { deleteError = await vault.deleteUnreadable(id: id) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("It can’t be read here, so it can’t go to Trash. It is removed from your account on every device and can’t be restored.")
            }
            .alert("Couldn’t delete the item", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(deleteError ?? "") }
        }
    }

    private func presence(_ issue: Binding<PendingPasskeyIssue?>) -> Binding<Bool> {
        Binding(get: { issue.wrappedValue != nil }, set: { if !$0 { issue.wrappedValue = nil } })
    }

    @ViewBuilder private func details(_ alert: SyncAlert) -> some View {
        switch alert {
        case .failed:
            HStack {
                syncButton("Try Again")
                Button("Dismiss") { vault.dismissSyncError() }.modifier(AlertActionStyle())
            }
        case .offline:
            syncButton("Reconnect")
        case .credentialChanges:
            ForEach(vault.pendingPasskeyIssues) { issue in
                Text(issue.displayMessage).font(Typography.listSubtitle)
                HStack {
                    if issue.reason == PendingPasskeyIssue.unconfirmedPassword, vault.retryPasswordSaveAction != nil {
                        Button("Save Again…") { retrying = issue }.modifier(AlertActionStyle()).disabled(!vault.canSync)
                    }
                    Button("Discard…", role: .destructive) { discarding = issue }.modifier(AlertActionStyle())
                }
            }
            syncButton("Sync Now")
        case .unreadable, .newerVersion:
            EmptyView()  // Listed as rows of their own (`failureRows`).
        case .settingsSync:
            EmptyView()
        case .serverConflict:
            Button("Keep This Device’s Server") { settings.keepOwnServer() }.modifier(AlertActionStyle())
        case .applePasswords, .applePasswordsInterrupted:
            if let openApplePasswords { Button("Review…", action: openApplePasswords).modifier(AlertActionStyle()) }
        }
    }

    private func syncButton(_ title: String) -> some View {
        Button(title) { Task { await vault.syncNow(manual: true) } }.modifier(AlertActionStyle()).disabled(!vault.canSync)
    }

    private func failures(for alert: SyncAlert) -> [CipherDecryptionFailure] {
        switch alert {
        case .unreadable: vault.decryptionFailures.filter { !$0.needsNewerVersion }
        case .newerVersion: vault.decryptionFailures.filter(\.needsNewerVersion)
        default: []
        }
    }

    /// Folded when long: a damaged organization key can make hundreds of items unreadable.
    @ViewBuilder private func failureRows(_ list: [CipherDecryptionFailure]) -> some View {
        let expanded = showsFailures ?? (list.count <= Self.foldedCount)
        ForEach(list.prefix(expanded ? Self.shownLimit : Self.foldedCount), id: \.cipherID) { failure in
            failureRow(failure)
        }
        if list.count > Self.foldedCount {
            Button(expanded ? "Show Fewer" : "Show All \(list.count) Items") { showsFailures = !expanded }
                .modifier(AlertActionStyle())
        }
        if expanded, list.count > Self.shownLimit {
            Text("And \(list.count - Self.shownLimit) more.").font(Typography.listSubtitle).foregroundStyle(.secondary)
        }
    }

    private static let foldedCount = 5
    private static let shownLimit = 50

    /// Which item it is and what can be done: a partly readable item opens to be fixed or moved to
    /// Trash; one that cannot be read at all can only be deleted for good.
    private func failureRow(_ failure: CipherDecryptionFailure) -> some View {
        let item = vault.item(withID: failure.cipherID)
        return HStack(spacing: Spacing.rowHorizontal) {
            Image(systemName: SyncIssueDiagnostics.itemType(failure)?.sfSymbol ?? "questionmark.square.dashed")
                .font(Typography.listTitle)
                .foregroundStyle(.secondary)
                .frame(width: Spacing.itemRowIconSize, height: Spacing.itemRowIconSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.compact) {
                Text(item?.name ?? Self.unnamedTitle(failure)).font(Typography.listTitle).lineLimit(1)
                Text(SyncIssueDiagnostics.reason(failure)).font(Typography.listSubtitle).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(Self.identityLine(failure)).font(Typography.utility).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let item, let openItem {
                Button("Open") { openItem(item) }
                    .buttonStyle(.bordered).controlSize(.small)
            } else if item == nil {
                Button("Delete…", role: .destructive) { deletingUnreadable = failure.cipherID }
                    .buttonStyle(.bordered).controlSize(.small).tint(.red)
                    .disabled(vault.isReadOnly)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.Settings.unreadableItem(failure.cipherID))
    }

    /// The start of the server ID (to tell unnamed items apart and to match a support report)
    /// and the fields that could not be read.
    nonisolated static func identityLine(_ failure: CipherDecryptionFailure) -> String {
        (["ID \(failure.cipherID.prefix(8))"] + SyncIssueDiagnostics.affectedFields(failure)).joined(separator: " · ")
    }

    /// The name could not be read either: the type and the start of the server ID tell items apart.
    nonisolated static func unnamedTitle(_ failure: CipherDecryptionFailure) -> String {
        "Unnamed \(SyncIssueDiagnostics.itemType(failure)?.displayName ?? "Item")"
    }
}

#if DEBUG
#Preview("Sync Alert") {
    AlertBadge()
}
#endif
