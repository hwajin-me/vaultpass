import SwiftUI
import UIKit

/// A place inside the vault that a list row or tile can push.
enum VaultRoute: Hashable {
    case list(SidebarSelection)
    case item(String)
    case recommendation(SecurityRecommendation)
    case securityCheck, sends, generator
}

/// Keep the exact report (including optional breach results) while drilling into an item.
struct SecurityRecommendation: Hashable {
    let model: SecurityCheckViewModel
    let kind: SecurityIssueKind
    let filterIDs: Set<String>?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.kind == rhs.kind && lhs.filterIDs == rhs.filterIDs
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(model))
        hasher.combine(kind)
        hasher.combine(filterIDs)
    }
}

/// What a permanent deletion covers, for its confirmation.
enum PermanentDeletion: Identifiable {
    case items([String]), everything
    var id: String { if case .items(let ids) = self { ids.joined(separator: ",") } else { "everything" } }
}

/// Item actions, sheets and confirmations shared by every tab: the iOS counterpart of the
/// action handling in the macOS `VaultBrowserView`, on the same `VaultBrowserViewModel`.
@MainActor
@Observable
final class VaultCoordinator {
    enum Tab: Hashable { case home, items, securityCheck, settings, search }

    @ObservationIgnored let container: AppContainer
    @ObservationIgnored let vault: VaultBrowserViewModel

    var tab: Tab = .home {
        didSet {
            if tab != oldValue { editRequest = nil }
        }
    }
    var paths: [Tab: [VaultRoute]] = [:] {
        didSet {
            // An unconsumed Edit belongs only to the original destination.
            // Both NavigationLink and interactive Back write through the path binding.
            if editRequest != nil, paths[tab] != oldValue[tab] { editRequest = nil }
        }
    }
    var createModel: ItemEditViewModel?
    var choosesNewItem = false
    var sharingItem: VaultItem?
    var trashPending: [String] = []
    var trashConfirmation = 0
    var deletionPending: PermanentDeletion?
    var showsCreateSend = false
    /// The item whose detail screen should open its editor.
    var editRequest: String?
    /// Started by the verification sheet and run after it closes.
    @ObservationIgnored private var afterVerification: (@MainActor () -> Void)?
    @ObservationIgnored private var codeTask: Task<Void, Never>?
    @ObservationIgnored private var leftAt: Date?

    init(container: AppContainer, vault: VaultBrowserViewModel) {
        self.container = container
        self.vault = vault
    }

    func path(_ tab: Tab) -> Binding<[VaultRoute]> {
        Binding(get: { self.paths[tab] ?? [] }, set: { self.paths[tab] = $0 })
    }

    func push(_ route: VaultRoute) { paths[tab, default: []].append(route) }

    // MARK: - Verification

    /// Runs `action` now, or after the master password re-prompt for protected items.
    func withVerification(_ item: VaultItem, _ action: @escaping @MainActor () -> Void) {
        if item.reprompt != 0, vault.verifiedItemID != item.id {
            vault.requestVerification(item) { [weak self] in self?.afterVerification = action }
        } else { action() }
    }

    func verificationSheetClosed() {
        let action = afterVerification
        afterVerification = nil
        action?()
    }

    /// A verified item stays verified for the reveal timeout while the app is away, as on the Mac.
    func left(now: Date = Date()) {
        vault.cancelVerification()
        leftAt = leftAt ?? now
    }

    func returned(now: Date = Date(), timeout: Double) {
        defer { leftAt = nil }
        guard let leftAt, timeout != 0 else { return }
        let away = now.timeIntervalSince(leftAt)
        if away < 0 || away >= (timeout.isFinite ? max(1, timeout) : SecretDisplay.revealTimeoutSeconds) { vault.verifiedItemID = nil }
    }

    /// The first screen of the Home tab.
    func showHome() {
        paths[.home] = []
        tab = .home
    }

    var focusSearch = false

    func performShortcut(_ action: VaultShortcut) {
        // Never replace an editor or interrupt a confirmation in an existing session.
        guard createModel == nil, !vault.editSheetOpen, sharingItem == nil, setupCodes == nil,
              !choosesNewItem, !showsCreateSend, vault.verificationItem == nil,
              trashPending.isEmpty, deletionPending == nil else { return }
        switch action {
        case .newPassword:
            guard !vault.isReadOnly else {
                vault.actionError = "Unlock a writable vault to create a password."
                return
            }
            showHome()
            create(.login)
        case .search:
            paths[.search] = []
            tab = .search
            focusSearch = true
        case .codes:
            paths[.home] = [.list(.verificationCodes)]
            tab = .home
        }
    }

    func vaultClosed() {
        focusSearch = false
        codeTask?.cancel()
        afterVerification = nil
        createModel = nil
        sharingItem = nil
        trashPending = []
        deletionPending = nil
        showsCreateSend = false
        choosesNewItem = false
        editRequest = nil
        paths = [:]
        vault.verifiedItemID = nil
        vault.cancelVerification()
    }

    // MARK: - Verification code setup links

    /// The sheet for an `otpauth:` link another app opened (Settings > Passwords > Set Up Codes In,
    /// or a QR code in Camera). Nothing is saved before the user picks a login and confirms.
    var setupCodes: AuthenticatorImportViewModel?

    /// The link stays in the inbox (for its 5 minutes) while it cannot be shown: another sheet is
    /// open, or the vault is read-only and cannot save the code.
    func openSetupLink() {
        // Read-only (also briefly while the vault opens): no alert, which would block the sheet;
        // `VaultTabs` calls again when the vault becomes writable.
        guard OneTimeCodeLinkInbox.shared.hasLink, !vault.isReadOnly, setupCodes == nil, createModel == nil, sharingItem == nil, !choosesNewItem, !showsCreateSend,
              vault.verificationItem == nil, let link = OneTimeCodeLinkInbox.shared.take() else { return }
        let model = AuthenticatorImportViewModel(create: container.createVaultItemUseCase, edit: container.editVaultItemUseCase)
        // Before the link: its matches are looked up as it is added.
        model.items = vault.metadataItems
        model.canEdit = { [vault] in vault.permissions(for: $0).blockedReason(for: .edit) == nil }
        model.add(setupLink: link)
        setupCodes = model
    }

    // MARK: - New items

    func create(_ type: ItemType, template: ItemTemplate? = nil) {
        vault.createTemplate = template
        // The browser rejects requests while read-only.
        vault.createItemType = type
        guard vault.createItemType != nil else { return }
        openEditor(type)
    }

    /// Identity documents are stored as identities so their fields map to Bitwarden's.
    func create(_ template: ItemTemplate) { create(template.isIdentity ? .identity : .secureNote, template: template) }

    private func openEditor(_ type: ItemType) {
        // Home and Search may still have another tab's last list in the shared browser.
        let inList = tab == .items || (tab == .home && paths[.home]?.contains {
            if case .list = $0 { return true }
            return false
        } == true)
        let model = container.makeItemCreateViewModel(
            type: type, template: vault.createTemplate,
            contextID: inList ? (vault.selectedCollectionId ?? vault.selectedFolderId) : nil, browser: vault)
        if let duplicate = vault.pendingDuplicate { model.loadDuplicate(duplicate, notice: DuplicateNotice.text) }
        createModel = model
    }

    func editorClosed() {
        createModel = nil
        vault.createItemType = nil
    }

    // MARK: - Item actions

    /// Menus carry the item as it was when they were built; the action decides on the current one.
    func perform(_ action: VaultMenuAction, on snapshot: VaultItem) {
        guard let item = vault.currentItem(id: snapshot.id) else {
            vault.actionError = "This item is no longer available."
            return
        }
        guard VaultMenuAction.available(item: item, readOnly: vault.isReadOnly).contains(action) else { return }
        if let reason = vault.permissions(for: item).blockedReason(for: action) {
            vault.actionError = "\(action.rawValue) is unavailable: \(reason.lowercased())."
            return
        }
        if action.requiresVerification, item.reprompt != 0, vault.verifiedItemID != item.id {
            withVerification(item) { [weak self] in self?.perform(action, on: item) }
            return
        }
        switch action {
        case .openWebsite:
            if case .login(let login) = item.content, let uri = login.uris.first?.uri, let url = URL(string: uri),
               ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                UIApplication.shared.open(url)
                vault.recordUse(item.id)
            }
        case .openAndFill: break // Safari extension feature of the Mac app; never offered here.
        case .username, .password, .website:
            if case .login(let login) = item.content {
                let value = action == .username ? login.username : (action == .password ? login.password : login.uris.first?.uri)
                if let value { vault.copy(value, label: action.copiedLabel, itemID: item.id) }
            }
        case .code: copyCode(of: item)
        case .edit:
            show(item)
            vault.recordUse(item.id)
            // The detail screen owns the editor and opens it once it is on screen.
            editRequest = item.id
        case .duplicate:
            vault.duplicate(item)
            if let type = vault.createItemType { openEditor(type) }
        case .favorite: vault.toggleFavorite(item: item)
        case .showHistory:
            show(item)
            ItemHistoryCommands.shared.request(itemID: item.id)
        case .changeIcon, .removeIcon:
            show(item)
            ItemIconCommands.shared.request(action == .changeIcon ? .change : .remove, itemID: item.id)
        case .share: if item.organizationId == nil, !vault.organizations.isEmpty { sharingItem = item }
        case .trash: trashPending = [item.id]
        case .restore: Task { await vault.performRestore(id: item.id) }
        case .archive, .unarchive:
            guard vault.isArchiveAvailable else {
                vault.actionError = VaultError.archiveUnsupported.localizedDescription
                return
            }
            Task { await vault.setArchived(action == .archive, ids: [item.id]) }
        }
    }

    /// Pushes the item unless it is already the one on screen.
    private func show(_ item: VaultItem) {
        if paths[tab]?.last != .item(item.id) { push(.item(item.id)) }
        vault.itemSelection = item
    }

    private func copyCode(of item: VaultItem) {
        let codes = container.makeTOTPCodesViewModel()
        codeTask?.cancel()
        // Cancelled when the vault closes, so a lock never leaves a code on the clipboard.
        codeTask = Task { [vault] in
            await codes.refreshNow(items: [item])
            guard !Task.isCancelled else { return }
            let value = await codes.currentCopyValue(for: item.id)
            guard !Task.isCancelled else { return }
            if let value { vault.copy(value, label: VaultMenuAction.code.copiedLabel, itemID: item.id) }
            else { vault.actionError = "A one-time code is not available for this item." }
        }
    }

    func moveToTrash(_ ids: [String]) {
        trashConfirmation &+= 1
        Task {
            if ids.count == 1, let id = ids.first { await vault.performSoftDelete(id: id) }
            else { await vault.moveToTrash(ids: ids) }
        }
    }

    func delete(_ deletion: PermanentDeletion) {
        Task {
            switch deletion {
            case .items(let ids) where ids.count == 1: await vault.performPermanentDelete(id: ids[0])
            case .items(let ids): await vault.permanentlyDelete(ids: ids)
            case .everything: await vault.emptyTrash()
            }
        }
    }
}
