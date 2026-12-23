import Foundation
@preconcurrency import SafariServices
import os

/// Messages of the inline menu (vaultpass-page.js "Inline menu"): VaultPass's icon in a focused page
/// field and the short list it opens.
nonisolated enum SafariInlineMessage {
    /// Page to extension: `{id, action, …}`, the only message the script sends unasked.
    static let request = "vaultpass.inline"
    /// Extension to page: the answer, carrying the request's `id`.
    static let answer = "vaultpass.inlineAnswer"
    /// `popover`: the card and address entry, which opens the toolbar popover instead of filling.
    /// `shortcut`: ⌘\ in the page (`SafariShortcut`), which fills or opens the popover.
    /// `passkey`: the list's "Sign in with passkey" row (`{listing}`), which starts the page's
    /// own passkey sign-in; nothing is filled.
    static let actions: Set<String> = ["state", "list", "fill", "generate", "unlock", "popover", "shortcut", "passkey"]
    /// A request is a handful of short values; anything larger is not one of ours.
    static let maxNodes = 12
    static let maxCharacters = 256
    /// Requests admitted per `window`: a focus, an opening and a choice each ask once, so
    /// even a fast user stays far below this, and a page that triggers focus by script
    /// cannot make VaultPass list or fill without end.
    static let burst = 20
    static let window: Duration = .seconds(10)
}

/// Checks and answers the inline menu's requests.
///
/// Security goal: the page script sends these on its own, so a page can trigger them (a
/// script can focus a field). Here a request only counts when it comes from the active tab's
/// current top page, within a small rate; the answer goes back to that page only. Listing and
/// filling then run through `SafariPopoverModel.inline`, which hands the page names and user
/// names only and fills through the popover's checked path. The page script, not this type,
/// requires a trusted click or key before it asks for a list.
@MainActor
final class SafariInlineMenu {
    static let shared = SafariInlineMenu()
    private let log = Logger(subsystem: "com.vaultpass", category: "safari-inline")
    private var admitted: [ContinuousClock.Instant] = []

    // Only the page that requested authentication can receive this one-shot reply.
    private var pendingUnlock: (id: String, page: SFSafariPage, deadline: ContinuousClock.Instant)?

    func vaultChanged() {
        guard let pending = pendingUnlock else { return }
        pendingUnlock = nil
        guard .now < pending.deadline else { return }
        pending.page.dispatchMessageToScript(withName: SafariInlineMessage.answer,
                                             userInfo: ["id": pending.id, "status": "changed"])
    }

    /// The user's choice in VaultPass's settings, "Show VaultPass in form fields".
    var enabled: () -> Bool = { SafariInlineMenuPreference.isEnabled() }

    func receive(_ info: [String: SafariJSON], from page: SFSafariPage) {
        guard let id = info["id"]?.string, id.count <= 64, let action = info["action"]?.string,
              SafariInlineMessage.actions.contains(action), admit(now: .now) else { return }
        Task {
            let tab = await page.containingTab()
            await answer(info, id: id, page: page, tab: tab)
        }
    }

    /// A sliding window of `SafariInlineMessage.burst` requests.
    func admit(now: ContinuousClock.Instant) -> Bool {
        admitted.removeAll { now - $0 > SafariInlineMessage.window }
        guard admitted.count < SafariInlineMessage.burst else {
            log.error("Inline menu request refused: too many in a short time")
            return false
        }
        admitted.append(now)
        return true
    }

    private func answer(_ info: [String: SafariJSON], id: String, page: SFSafariPage, tab: SFSafariTab) async {
        let state = SafariExtensionState.shared
        let tabID = state.channel.id(for: tab)
        // The active tab's current page only: a background tab or a page being replaced gets
        // no answer, and the script then shows nothing.
        guard await state.channel.activeTab() == tabID, let active = await tab.activePage(), active.isEqual(page) else {
            log.debug("Inline menu request dropped: not the active page")
            return
        }
        var reply: [String: SafariJSON]
        if info["action"]?.string == "popover" {
            // VaultPass's own window, where the fill is confirmed; nothing is filled from the page.
            reply = await showPopover(in: tab) ? ["status": .string("ok")] : ["status": .string("failed")]
        } else if info["action"]?.string == "shortcut" {
            // A keystroke of its own, not the field icon: the inline menu's setting does not
            // turn it off. Anything but a clear fill opens the popover (unlock, choose, HTTP).
            reply = await state.model.shortcut(tab: tabID)
            if reply["status"]?.string != "ok" {
                reply = await showPopover(in: tab) ? ["status": .string("popover")] : ["status": .string("failed")]
            }
        } else {
            if info["action"]?.string == "unlock" && enabled() {
                state.observeVaultSignal()
                pendingUnlock = (id, page, .now + .seconds(60))
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(60))
                    if self?.pendingUnlock?.id == id { self?.pendingUnlock = nil }
                }
            }
            reply = await state.model.inline(info, tab: tabID, enabled: enabled())
            if pendingUnlock?.id == id {
                if reply["status"]?.string == "pending" { return }
                pendingUnlock = nil
            }
            if info["action"]?.string == "state" { reply.merge(Self.displayState()) { current, _ in current } }
        }
        reply["id"] = .string(id)
        page.dispatchMessageToScript(withName: SafariInlineMessage.answer, userInfo: reply.mapValues(\.foundation))
    }

    /// The Safari display settings for the page's inline menu, so it looks like the popover:
    /// `colorScheme` "system"/"light"/"dark", `textSize` "small"/"default"/"large"/"extraLarge",
    /// `showIcons`, `iconSource` "favicon"/"type"/"monogram". Appearance choices only.
    static func displayState(in store: UserDefaults? = SharedPreferences.store) -> [String: SafariJSON] {
        let preferences = SafariDisplayPreferences.load(from: store)
        return [
            "colorScheme": .string(preferences.effectiveAppearance(appColorScheme: store?.string(forKey: InterfaceAppearance.SharedKey.colorScheme)).rawValue),
            "textSize": .string(preferences.effectiveTextSize(appInterfaceSize: store?.string(forKey: InterfaceAppearance.SharedKey.size)).rawValue),
            "showIcons": .bool(preferences.showIcons),
            "iconSource": .string(preferences.iconSource.rawValue),
        ]
    }

    private func showPopover(in tab: SFSafariTab) async -> Bool {
        guard let window = await tab.containingWindow(), let item = await window.toolbarItem() else { return false }
        item.showPopover()
        return true
    }
}
