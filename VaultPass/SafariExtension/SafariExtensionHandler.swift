import AppKit
@preconcurrency import SafariServices
import SwiftUI
import os

/// Principal class of the Safari App Extension (Info.plist `NSExtensionPrincipalClass`).
///
/// Safari may create several handler instances and call them off the main thread; all state
/// lives in `SafariExtensionState` on the main actor, so a sign-in flow keeps running after
/// the popover closes.
nonisolated final class SafariExtensionHandler: SFSafariExtensionHandler {
    override func messageReceived(withName messageName: String, from page: SFSafariPage, userInfo: [String: Any]?) {
        // The inline menu's own requests: tiny, and checked again by `SafariInlineMenu`
        // (active page only, rate-limited) before anything is listed or filled.
        if messageName == SafariInlineMessage.request {
            guard let userInfo else { return }
            var budget = SafariJSON.Budget(nodes: SafariInlineMessage.maxNodes, characters: SafariInlineMessage.maxCharacters)
            guard case .object(let info)? = SafariJSON(foundation: userInfo, depth: 2, budget: &budget) else { return }
            Task { @MainActor in SafariInlineMenu.shared.receive(info, from: page) }
            return
        }
        // Cheapest checks first, before any conversion or task: apart from the inline menu, the
        // only message the script sends is a reply, and only to a request still waiting (any page
        // can post messages through a content script it compromised, so everything else is dropped here).
        guard messageName == SafariPageMessage.reply, let userInfo,
              let id = userInfo[SafariPageMessage.idKey] as? String, SafariReplyGate.admit(id) else { return }
        // Converted before the hop, within a node and character budget: only bounded,
        // JSON-shaped values cross to the main actor.
        var budget = SafariJSON.Budget(nodes: SafariPageMessage.maxReplyNodes, characters: SafariPageMessage.maxReplyCharacters)
        guard case .object(let info)? = SafariJSON(foundation: userInfo, depth: 16, budget: &budget) else { return }
        Task { @MainActor in SafariAppChannel.shared.receive(messageName, from: page, userInfo: info) }
    }

    override func page(_ page: SFSafariPage, willNavigateTo url: URL?) {
        Task { @MainActor in
            // First, before the channel forgets the page: the leaving page answers only while it runs.
            SafariExtensionState.shared.pageWillLeave(page)
            await SafariAppChannel.shared.willNavigate(page, to: url)
            await SafariExtensionState.shared.pageWillLoad(page, url: url)
            await SafariExtensionState.shared.updateBadge(navigating: page, to: url)
        }
    }

    /// Open & Fill from the app (`SafariAppBridge.openAndFill`): `itemID` and `url` only.
    override func messageReceivedFromContainingApp(withName messageName: String, userInfo: [String: Any]? = nil) {
        guard messageName == PendingOpenFill.messageName, let itemID = userInfo?["itemID"] as? String, let address = userInfo?["url"] as? String,
              address.utf8.count <= 2048, let url = URL(string: address) else {
            SafariExtensionState.log.error("Message from the app refused: unknown shape")
            return
        }
        Task { @MainActor in
            SafariExtensionState.shared.observeVaultSignal()
            SafariExtensionState.shared.openAndFill.open(itemID: itemID, url: url)
        }
    }

    /// Constant time: Safari gets its answer first, with no page or vault work on its path.
    /// Safari validates on tab switches and navigations, so the badge (`SafariToolbarBadge`)
    /// is updated afterwards, in a task of its own, from a kept count where it can.
    override func validateToolbarItem(in window: SFSafariWindow, validationHandler: @escaping ((Bool, String) -> Void)) {
        validationHandler(true, "")
        // Safari hands the window over for this call; it is only read from the main actor.
        nonisolated(unsafe) let window = window
        Task { @MainActor in await SafariExtensionState.shared.updateBadge(in: window) }
    }

    /// The explicit Fill command follows the keyboard shortcut. The toolbar still browses.
    override func contextMenuItemSelected(withCommand command: String, in page: SFSafariPage, userInfo: [String: Any]? = nil) {
        guard command == Self.openCommand else { return }
        Task { @MainActor in
            let tab = await page.containingTab()
            let state = SafariExtensionState.shared
            let id = state.channel.id(for: tab)
            guard await state.channel.activeTab() == id, let active = await tab.activePage(), active.isEqual(page) else { return }
            let result = await state.model.shortcut(tab: id)
            guard result["status"]?.string != "ok",
                  let window = await tab.containingWindow(), let item = await window.toolbarItem(),
                  await state.channel.activeTab() == id, let current = await tab.activePage(), current.isEqual(page) else { return }
            item.showPopover()
        }
    }

    static let openCommand = "vaultpass.open"

    override func popoverWillShow(in window: SFSafariWindow) {
        Task { @MainActor in
            SafariExtensionState.shared.observeVaultSignal()
            SafariExtensionState.shared.model.perform { await $0.open() }
        }
    }

    override func popoverDidClose(in window: SFSafariWindow) {
        Task { @MainActor in
            SafariExtensionState.shared.model.close()
            SafariExtensionState.shared.rowActions.clear()
            SafariIconStore.shared.clear()
        }
    }

    override func popoverViewController() -> SFSafariExtensionViewController {
        Self.onMain { SafariPopoverController.shared }
    }

    private static func onMain<T: Sendable>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated(body) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }
}

/// Lives as long as the extension process: the popover model, the channel and, once the
/// sign-in driver is linked in, the driver (so a flow survives the popover closing).
@MainActor
final class SafariExtensionState {
    static let shared = SafariExtensionState()
    nonisolated static let log = Logger(subsystem: "com.vaultpass", category: "safari-extension")

    let channel: SafariAppChannel = .shared
    private var vaultSignalObserved = false

    /// Registers once, on the first opening, for the app's lock signal (`SafariVaultSignal`):
    /// rows kept for an instant listing are dropped as soon as the vault locks or switches,
    /// not when the next popover asks the app.
    func observeVaultSignal() {
        guard !vaultSignalObserved else { return }
        vaultSignalObserved = true
        // Row icons come from the app's memory caches, checked against each row's listing
        // grant there. The store empties itself on popover close and on this signal.
        SafariIconStore.shared.loader = { itemIDs in await SafariExtensionState.shared.model.icons(for: itemIDs) }
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
                                        { _, _, _, _, _ in
                                            Task { @MainActor in
                                                SafariExtensionState.shared.model.vaultChanged()
                                                SafariInlineMenu.shared.vaultChanged()
                                                SafariExtensionState.shared.openAndFill.forget()
                                                SafariExtensionState.shared.passkeyAutoSignIn.forget()
                                                SafariExtensionState.shared.submissions.forget()
                                                SafariExtensionState.shared.loginSteps.forget()
                                                SafariExtensionState.shared.rowActions.clear()
                                                SafariIconStore.shared.clear()
                                                await SafariExtensionState.shared.badgeVaultChanged()
                                            }
                                        },
                                        SafariVaultSignal.name as CFString, nil, .deliverImmediately)
    }
    let app = SafariAppClient(warm: { SafariConnection.shared.warm() })
    /// The popover's per-row reveal and copy actions; cleared when it closes and on the vault signal.
    lazy var rowActions: SafariRowActions = makeRowActions()

    private func makeRowActions() -> SafariRowActions {
        let app = self.app
        // Typed up front: an untyped async closure literal here is inferred @concurrent.
        let request: @MainActor ([String: SafariJSON]) async throws -> [String: SafariJSON] = { try await app.request($0) }
        let message: @MainActor (SafariRowActions.Row, String, String) -> [String: SafariJSON]? = { [unowned self] row, action, field in
            self.model.rowActionRequest(row, action: action, field: field)
        }
        return SafariRowActions(.init(
        message: message,
        request: request,
        // Passed explicitly: defaults read on the main actor can't be default arguments here.
        revealDuration: .seconds(SecretDisplay.revealTimeoutSeconds), noticeDuration: .seconds(3)))
    }
    lazy var badge: SafariToolbarBadge = SafariToolbarBadge(.init(ask: { [app] origin in await SafariToolbarBadge.ask(app, origin: origin, log: Self.log) }))

    /// The toolbar button shows no count: the number of saved logins said little and cost a
    /// question to the app on every tab switch and page load. Any badge an earlier version set is
    /// cleared; the vault signal is still observed for the popover.
    func updateBadge(in window: SFSafariWindow) async {
        observeVaultSignal()
        guard let item = await window.toolbarItem() else { return }
        item.setBadgeText(nil)
    }

    /// Navigation in the active tab: nothing to count (see `updateBadge(in:)`).
    func updateBadge(navigating page: SFSafariPage, to url: URL?) async {}

    /// Lock, unlock or account switch: every kept count goes, and each window's badge is set again.
    func badgeVaultChanged() async {
        badge.clear()
        for window in await SFSafariApplication.allWindows() {
            await updateBadge(in: window)
        }
    }
    /// Outlives the popover, so a sign-in flow keeps driving the provider's pages.
    lazy var signIn: SafariSignInDriver = SafariSignInDriver(channel: channel, request: { [app] message in await Self.signInReply(app, message) })
    /// Fills the login in the tab it opened for the app's Open & Fill (`PendingOpenFill`).
    lazy var openAndFill: SafariOpenAndFill = makeOpenAndFill()
    /// "Sign in with passkeys automatically"; reads its setting at every page load.
    lazy var passkeyAutoSignIn: SafariPasskeyAutoSignIn = {
        let app = self.app
        // Typed up front: an untyped async closure literal here is inferred @concurrent.
        let request: @MainActor ([String: SafariJSON]) async throws -> [String: SafariJSON] = { try await app.request($0) }
        let enabled: @MainActor () -> Bool = { SafariPasskeyAutoSignInPreference.isEnabled(in: SharedPreferences.store) }
        return SafariPasskeyAutoSignIn(SafariPasskeyAutoSignIn.Dependencies(
            channel: self.channel, request: request, enabled: enabled, now: nil,
            replyTimeout: nil, readyInterval: nil, readyAttempts: 12))
    }()

    /// A top-level page load (`page(_:willNavigateTo:)`): a remembered sign-in step may be on
    /// the new page; with the passkey setting on, its automatic start. With that setting off it
    /// does nothing else: no request, no message.
    func pageWillLoad(_ page: SFSafariPage, url: URL?) async {
        let tab = channel.id(for: await page.containingTab())
        loginSteps.pageWillLoad(tab: tab, url: url)
        guard SafariPasskeyAutoSignInPreference.isEnabled() else { return }
        observeVaultSignal()
        passkeyAutoSignIn.pageWillLoad(tab: tab, url: url)
    }

    /// Offers the app what the user submitted (`SafariSubmissionWatcher`); after a fill, and
    /// when a tab leaves a page (`pageWillLeave`).
    lazy var submissions: SafariSubmissionWatcher = {
        let app = self.app
        // Typed up front: an untyped async closure literal here is inferred @concurrent.
        let request: @MainActor ([String: SafariJSON]) async throws -> [String: SafariJSON] = { try await app.request($0) }
        return SafariSubmissionWatcher(SafariSubmissionWatcher.Dependencies(
            channel: self.channel, request: request, now: nil, pollInterval: nil, watchFor: nil, window: nil))
    }()

    /// Fills the password step of a sign-in whose user name step VaultPass filled (`SafariLoginSteps`).
    lazy var loginSteps: SafariLoginSteps = {
        let app = self.app
        let request: @MainActor ([String: SafariJSON]) async throws -> [String: SafariJSON] = { try await app.request($0) }
        let filled: @MainActor (SafariFilledLogin) -> Void = { SafariExtensionState.shared.submissions.filled(tab: $0.tab) }
        return SafariLoginSteps(SafariLoginSteps.Dependencies(
            channel: self.channel, request: request, now: nil, filled: filled,
            replyTimeout: nil, readyInterval: nil, readyAttempts: 40))
    }()

    /// After every login fill from the popover, the inline menu or ⌘\.
    func loginFilled(_ fill: SafariFilledLogin) {
        observeVaultSignal()
        submissions.filled(tab: fill.tab)
        loginSteps.filled(fill)
    }

    /// The tab leaves `page`: its frames hand over what the user submitted there, if anything.
    /// Never for private windows (unknown counts as private).
    func pageWillLeave(_ page: SFSafariPage) {
        // Where the user was, read now: the channel forgets the page as it navigates.
        let origin = channel.lastOrigin(of: page)
        // A lock while the page answers voids what it hands over (`SafariSubmissionWatcher.forget`).
        let epoch = submissions.currentEpoch
        Task {
            guard let properties = await page.properties(), !properties.usesPrivateBrowsing else { return }
            let replies = await channel.takeSubmissions(fromLeaving: page, window: .milliseconds(400))
            let tab = channel.id(for: await page.containingTab())
            await submissions.tabLeft(tab, replies: replies, topOrigin: origin, isPrivate: false, since: epoch)
        }
    }

    private func makeOpenAndFill() -> SafariOpenAndFill {
        let app = self.app
        let request: @MainActor ([String: SafariJSON]) async throws -> [String: SafariJSON] = { try await app.request($0) }
        let channel = self.channel
        let openTab: @MainActor (URL) async -> SafariTabID? = { url in
            // The tab this extension opens is the only one Open & Fill fills.
            if let window = await SFSafariApplication.activeWindow() {
                // SafariServices' async imports of the completion-handler APIs.
                let tab = await window.openTab(with: url, makeActiveIfPossible: true)
                return tab.map { channel.id(for: $0) }
            }
            let window = await SFSafariApplication.openWindow(with: url)
            guard let tab = await window?.activeTab() else { return nil }
            return channel.id(for: tab)
        }
        return SafariOpenAndFill(SafariOpenAndFill.Dependencies(
            channel: channel, request: request, openTab: openTab,
            replyTimeout: nil, readyInterval: nil, readyAttempts: 40))
    }
    lazy var model: SafariPopoverModel = SafariPopoverModel(.init(
        channel: channel, app: app,
        openApp: { SafariExtensionState.openVaultPass() },
        launchSettingsHost: {
            let host = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            guard host.pathExtension == "app", Bundle(url: host)?.bundleIdentifier == "us.myong.vaultpass" else { return false }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            do {
                _ = try await NSWorkspace.shared.openApplication(at: host, configuration: configuration)
                return true
            } catch {
                SafariExtensionState.log.error("Could not start the host for Safari settings.")
                return false
            }
        },
        dismiss: { SafariPopoverController.shared.dismissPopover() },
        clearRowState: {
            SafariExtensionState.shared.rowActions.clear()
            SafariIconStore.shared.clear()
        },
        recordUse: { LoginUsage.record(itemID: $0) },
        defaults: UserDefaults.standard,
        signIn: signIn,
        bridgeProblem: { SharedPreferences.store?.string(forKey: SafariSocket.failureKey) != nil },
        // The inline menu's icons follow Settings > General > Safari, as the popover's rows do.
        inlineRowFields: { SafariIconStore.shared.inlineFields(for: $0) },
        autoSubmit: { SafariAutoSubmitPreference.isEnabled() },
        loginFilled: { SafariExtensionState.shared.loginFilled($0) }))

    /// Sign-in actions the extension forwards to the app; anything else is refused here, before
    /// the socket. Keep in step with `SafariSignInFlow.actions` in the app.
    static let signInActions: Set<String> = ["signInOptions", "signInStart", "signInBind", "signInStep", "signInCheck", "signInEnd"]
    /// The same bound the web extension handler applied to a forwarded sign-in message.
    static let signInMessageLimit = 4096

    /// The driver's sender never throws: transport failures become the statuses it understands.
    /// A sign-in outlives the popover, so its requests run in a task of their own that closing
    /// the popover does not cancel; only the list of options belongs to the popover.
    static func signInReply(_ app: SafariAppClient, _ message: [String: SafariJSON]) async -> [String: SafariJSON] {
        let status: String
        guard let action = message["action"]?.string, signInActions.contains(action),
              let size = try? JSONSerialization.data(withJSONObject: message.mapValues(\.foundation)).count,
              size <= signInMessageLimit else {
            log.error("Sign-in message refused before the app: unknown action or too large")
            return ["version": .number(1), "status": .string("invalid")]
        }
        do {
            if action == "signInOptions" { return try await app.request(message) }
            return try await Task {
                let reply = try await app.request(message)
                // "appBusy" means the request never ran, so asking once more repeats nothing.
                guard reply["status"]?.string == "appBusy" else { return reply }
                return try await app.request(message)
            }.value
        }
        catch SafariFillError.unavailable { status = "unavailable" }
        catch SafariFillError.untrusted { status = "untrusted" }
        catch SafariFillError.noAnswer {
            log.error("VaultPass did not answer a sign-in request in time")
            status = "appBusy"
        }
        catch {
            log.error("Sign-in request to VaultPass failed: \(String(describing: type(of: error)), privacy: .public)")
            status = "rejected"
        }
        return ["version": .number(1), "status": .string(status)]
    }

    /// Only our enclosing app (VaultPass.app/Contents/PlugIns/X.appex); never a caller-supplied URL.
    static func openVaultPass() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "us.myong.vaultpass") else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
            if error != nil {
                Logger(subsystem: "com.vaultpass", category: "Safari").error("Could not open VaultPass application.")
            }
        }
    }
}

/// The toolbar popover: SwiftUI in `SFSafariExtensionViewController`.
@MainActor
final class SafariPopoverController: SFSafariExtensionViewController {
    static let shared = SafariPopoverController()

    override func loadView() {
        let host = NSHostingController(rootView: SafariPopoverView(model: SafariExtensionState.shared.model))
        host.sizingOptions = [.preferredContentSize]
        addChild(host)
        view = host.view
        preferredContentSize = host.preferredContentSize
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if let host = children.first {
            let size = host.preferredContentSize
            if size.width > 0, size.height > 0, preferredContentSize != size {
                preferredContentSize = size
            }
        }
    }
}

