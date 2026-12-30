import Combine
import Foundation
import os.log
import SwiftUI

/// The last removal from the item list (Trash, Archive) that can still be taken back:
/// "Moved to Trash · Undo" for a few seconds, like 1Password and Mail.
///
/// The model only holds item IDs and the closures that restore them, never item content. It
/// forgets the offer when it expires, when a newer removal replaces it, when it is used, and
/// when the vault locks or unlocks (no IDs outlive the session). A lock also stops an undo
/// that is running: no restore starts after it, and its outcome is never reported, so a later
/// session (possibly another account) gets neither restores nor a selection from this one. Restoring goes through the caller's
/// closure (the existing restore use case), item by item, past failures; the outcome goes back
/// to the caller, which refreshes, reselects and reports failures.
@MainActor
final class RemovalUndoModel: ObservableObject {

    nonisolated enum Kind: Equatable, Sendable {
        case trashed
        case archived

        func message(count: Int) -> String {
            switch self {
            case .trashed: count == 1 ? "Moved to Trash" : "\(count) items moved to Trash"
            case .archived: count == 1 ? "Archived" : "\(count) items archived"
            }
        }

        /// Edit ▸ Undo title ("Undo Move to Trash").
        var actionName: String {
            switch self {
            case .trashed: "Move to Trash"
            case .archived: "Archive"
            }
        }
    }

    /// What one undo did.
    nonisolated struct Outcome: Equatable, Sendable {
        let kind: Kind
        let restored: [String]
        let failed: [String]
        let firstError: String?
        /// The session ended (lock, sign-out, account switch) before every item was tried; the
        /// owner was not told. `restored` lists what had already come back.
        var interrupted = false
    }

    struct Pending: Identifiable {
        let id = UUID()
        let kind: Kind
        let itemIDs: [String]
        fileprivate let restore: @MainActor (String) async throws -> Void
        fileprivate let finished: @MainActor (Outcome) -> Void

        var message: String { kind.message(count: itemIDs.count) }
    }

    /// Long enough to notice and reach the button, short enough not to linger (Mail uses a few seconds).
    static let visibleFor: Duration = .seconds(6)

    @Published private(set) var pending: Pending?
    @Published private(set) var isUndoing = false

    private let lifetime: Duration
    private var expiry: Task<Void, Never>?
    /// Bumped by `invalidate()`; an undo started under an older value stops.
    private var session = 0
    private nonisolated(unsafe) var lockObserver: NSObjectProtocol?
    private nonisolated(unsafe) var unlockObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: "com.vaultpass", category: "RemovalUndo")

    init(lifetime: Duration = RemovalUndoModel.visibleFor) {
        self.lifetime = lifetime
        // Sign-out and account switches lock first; an unlock starts a session that must not
        // inherit anything either.
        lockObserver = NotificationCenter.default.addObserver(forName: .vaultDidLock, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.invalidate() }
        }
        unlockObserver = NotificationCenter.default.addObserver(forName: .vaultDidUnlock, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.invalidate() }
        }
    }

    deinit {
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }
        if let unlockObserver { NotificationCenter.default.removeObserver(unlockObserver) }
    }

    /// Ends the session's offer and stops a running undo before its next restore.
    func invalidate() {
        session &+= 1
        dismiss()
    }

    /// Offers undo for `itemIDs` (duplicates dropped, order kept), replacing any earlier offer.
    func offer(_ kind: Kind, itemIDs: [String],
               restore: @escaping @MainActor (String) async throws -> Void,
               finished: @escaping @MainActor (Outcome) -> Void) {
        var seen: Set<String> = []
        let ids = itemIDs.filter { seen.insert($0).inserted }
        guard !ids.isEmpty else { return }
        expiry?.cancel()
        let next = Pending(kind: kind, itemIDs: ids, restore: restore, finished: finished)
        pending = next
        AccessibilityNotification.Announcement("\(next.message). Undo is available.").post()
        let token = next.id
        let lifetime = lifetime
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: lifetime) } catch {
                // Replaced, used or dismissed: whoever cancelled owns `pending` now.
                return
            }
            self?.expire(token)
        }
    }

    /// Ends the offer without restoring anything.
    func dismiss() {
        expiry?.cancel()
        expiry = nil
        pending = nil
    }

    /// Restores every item of the offer in order, continuing past failures, then reports the
    /// outcome to the offer's owner. Nil when there was nothing to undo (expired, replaced
    /// by nothing, already used or running). If the session ends meanwhile, the remaining
    /// items are not restored and the owner is not told (`Outcome.interrupted`).
    @discardableResult
    func undo(work: ItemWork? = nil) async -> Outcome? {
        guard let current = pending, !isUndoing else { return nil }
        let started = session
        // Used up before the first await: a second ⌘Z or click cannot restore twice.
        dismiss()
        isUndoing = true
        defer { isUndoing = false }
        var restored: [String] = []
        var failed: [String] = []
        var firstError: String?
        for id in current.itemIDs {
            // Checked before every request: a restore already sent cannot be recalled, but none
            // starts after a lock.
            if let work, !(await work.ready()) { break }
            guard session == started else { break }
            defer { work?.advance() }
            do {
                try await current.restore(id)
                restored.append(id)
            } catch {
                failed.append(id)
                firstError = firstError ?? error.localizedDescription
                logger.error("Undo could not restore an item: \(error.localizedDescription, privacy: .public)")
            }
        }
        var outcome = Outcome(kind: current.kind, restored: restored, failed: failed, firstError: firstError)
        guard session == started else {
            outcome.interrupted = true
            logger.info("Undo stopped by a lock after \(restored.count, privacy: .public) restores")
            return outcome
        }
        current.finished(outcome)
        return outcome
    }

    /// Set by the owner so ⌘Z goes through the same checks as its Undo button (read-only
    /// sessions); without it, ⌘Z undoes directly.
    var requestUndo: (@MainActor () -> Void)?

    /// For synchronous callers (⌘Z through the window's UndoManager).
    func startUndo() {
        if let requestUndo { requestUndo() } else { Task { await undo() } }
    }

    private func expire(_ token: UUID) {
        guard pending?.id == token else { return }
        pending = nil
        expiry = nil
    }
}

// MARK: - Toast

/// "Moved to Trash · Undo" at the bottom of the window while an undo is offered.
///
/// ⌘Z: the offer is registered with the window's UndoManager, so Edit ▸ Undo reads "Undo Move
/// to Trash" and ⌘Z restores while the toast is visible; the registration is removed when the
/// offer ends, so ⌘Z never undoes a removal the user can no longer see.
struct RemovalUndoToast: View {
    @ObservedObject var model: RemovalUndoModel
    let onUndo: () -> Void
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        Group {
            if let pending = model.pending {
                HStack(spacing: Spacing.headerGap) {
                    Label(pending.message, systemImage: pending.kind == .trashed ? "trash" : "archivebox")
                        .font(Typography.bannerText)
                    Button("Undo", action: onUndo)
                        .buttonStyle(.borderless)
                        .font(Typography.bannerText.weight(.semibold))
                        .foregroundStyle(AccentStyle.text)
                        .help("Undo \(pending.kind.actionName) (⌘Z)")
                        .accessibilityHint("Restores the items you just removed")
                    Button {
                        model.dismiss()
                    } label: {
                        Label("Dismiss", systemImage: "xmark").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Dismiss")
                }
                .padding(.horizontal, Spacing.rowHorizontal)
                .padding(.vertical, Spacing.headerGap)
                // A transient control floating above the content: Liquid Glass (opaque with
                // Reduce Transparency, `GlassSurface`), like the "Copied" capsule.
                .glassSurface(Capsule(), interactive: true)
                .padding(.bottom, Spacing.pageMargin)
                .transition(.opacity)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(pending.message)
            }
        }
        .onChange(of: model.pending?.id, initial: true) { _, token in
            register(token != nil ? model.pending?.kind : nil)
        }
        .onDisappear { register(nil) }
    }

    /// Replaces this model's registration with one for `kind` (nil: none). The handler captures
    /// nothing but the target, which the UndoManager passes back.
    private func register(_ kind: RemovalUndoModel.Kind?) {
        guard let undoManager else { return }
        undoManager.removeAllActions(withTarget: model)
        guard let kind else { return }
        undoManager.registerUndo(withTarget: model) { target in
            MainActor.assumeIsolated { target.startUndo() }
        }
        undoManager.setActionName(kind.actionName)
    }
}

#if DEBUG
#Preview("Undo removal") {
    let model = RemovalUndoModel(lifetime: .seconds(300))
    RemovalUndoToast(model: model, onUndo: {})
        .onAppear { model.offer(.trashed, itemIDs: ["sample"], restore: { _ in }, finished: { _ in }) }
}
#endif
