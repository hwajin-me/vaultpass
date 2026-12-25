import AppKit
import ServiceManagement
import SwiftUI
import Combine
import os.log

/// AppKit is required for activation policy, application reopen events and the
/// close-to-background behaviour of ⌘Q.
///
/// Handle ⌘Q in the app menu, before termination. Leave the Dock's Quit and events from
/// logout, restart, shutdown (`kAEQuitReason`) or an installer alone. Implementing
/// `applicationShouldTerminate` to ask about unsaved edits would block those system quits,
/// so the question is asked before calling `terminate` instead.
@MainActor
final class AppVisibilityController: NSObject, NSApplicationDelegate, ObservableObject {
    var settingsProvider: (() -> AppSettings)?
    /// True while an item editor holds changes that closing its window would discard.
    var hasUnsavedEdit: (() -> Bool)?
    private var windowObservers: [NSObjectProtocol] = []
    private var backgroundActivity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        isLoginLaunch = isLoginLaunch || loginEventReader()
        observeWindows()
        stayResponsiveInBackground()
        if let settings = settingsProvider?() { Self.apply(settings) }
        if !isLoginLaunch {
            openMainWindow?()
        } else {
            // SwiftUI may already have created its default window before this event. Close it
            // (not just order it out) so reopening creates one window, not a second.
            // It may not be visible yet, so this does not use `appWindows`.
            NSApp.windows.filter { $0.canBecomeMain && !($0 is NSPanel) }.forEach { $0.close() }
            Self.scheduleActivationPolicyRefresh()
        }
    }

    /// Keeps App Nap off. With its windows covered, macOS otherwise drops VaultPass to the lowest
    /// priority and delays its timers: the Safari extension and Quick Access waited about two
    /// seconds for an answer, and auto-lock or clearing the clipboard could run late.
    /// VaultPass idles near 0 % CPU, and the Mac may still go to sleep.
    private func stayResponsiveInBackground() {
        guard backgroundActivity == nil, !AppContainer.isRunningTests else { return }
        backgroundActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Answering the Safari extension and locking on time")
    }

    func applicationWillTerminate(_ notification: Notification) { SecretClipboard.shared.clear() }
    var openMainWindow: (() -> Void)?
    static let openNotification = Notification.Name("VaultPassOpenMainWindow")
    @Published private(set) var isLoginLaunch = false
    private var capturedLaunch = false
    var loginEventReader: () -> Bool = {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.paramDescriptor(forKeyword: keyAELaunchedAsLogInItem) != nil
            || (event?.eventID == kAEOpenApplication && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem)
            || ProcessInfo.processInfo.arguments.contains("--background")
    }
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard !capturedLaunch else { return }
        capturedLaunch = true
        isLoginLaunch = loginEventReader()
    }
    static func consentToHideAll() { AppDefaults.store.set(true, forKey: "local.hideAllConsent") }
    static func consentToLogin() { AppDefaults.store.set(true, forKey: "local.loginConsent") }

    /// Finder, Spotlight and the Dock send a reopen event; it always shows the main window,
    /// which is the way back when both the Dock and menu bar icons are hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.showMainWindow(open: openMainWindow)
        // Handled here. With `true`, SwiftUI also opens its default window for the same event.
        return false
    }

    /// `otpauth:` links, when VaultPass is chosen under "Set Up Codes In" in System Settings.
    func application(_ application: NSApplication, open urls: [URL]) {
        // Evaluated for every URL; the last setup link is the one shown.
        let accepted = urls.map { OneTimeCodeLinkInbox.shared.receive($0) }
        if accepted.contains(true) { Self.showMainWindow(open: openMainWindow) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // MARK: - Windows

    /// Document-style windows (main, Settings, About); excludes the menu bar panel and
    /// status item windows, which never become main.
    static var appWindows: [NSWindow] {
        NSApp.windows.filter { ($0.isVisible || $0.isMiniaturized) && $0.canBecomeMain && !($0 is NSPanel) }
    }

    static func isMainWindow(_ window: NSWindow) -> Bool {  // Internal: AppLifetimeController locks on its close.
        // SwiftUI names a scene's window after its id, "main" or "main-AppWindow-<n>".
        window.identifier?.rawValue.hasPrefix("main") == true
    }

    /// Brings an existing main window forward instead of opening a second one.
    static func showMainWindow(open: (() -> Void)?) {
        if let window = appWindows.first(where: isMainWindow) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            open?()
        }
        refreshActivationPolicy()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func observeWindows() {
        guard windowObservers.isEmpty, !AppContainer.isRunningTests else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification,
                     NSWindow.didMiniaturizeNotification] {
            windowObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                // A closing window is still visible during willClose; look again afterwards.
                MainActor.assumeIsolated { Self.scheduleActivationPolicyRefresh() }
            })
        }
    }

    private static func scheduleActivationPolicyRefresh() {
        Task { @MainActor in refreshActivationPolicy() }
    }

    enum CommandQAction { case background, quit, cancel }

    func commandQAction(choose: () -> CommandQAction) -> CommandQAction {
        guard (settingsProvider?() ?? Self.lastSettings)?.hideMenuBarIcon == true else { return .background }
        return choose()
    }

    func handleCommandQ() {
        switch commandQAction(choose: askHowToClose) {
        case .background: closeToBackground()
        case .quit: quitCompletely()
        case .cancel: break
        }
    }

    private func askHowToClose() -> CommandQAction {
        let alert = NSAlert()
        alert.messageText = "Keep VaultPass running in the background?"
        alert.informativeText = "Quick Access and sync stay available. Reopen VaultPass from Finder or Spotlight."
        alert.addButton(withTitle: "Keep Running in Background").keyEquivalent = "\r"
        alert.addButton(withTitle: "Quit Completely")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .background
        case .alertSecondButtonReturn: return .quit
        default: return .cancel
        }
    }

    /// Closes VaultPass's windows and keeps it running in the background (auto-lock,
    /// sync, Quick Access). Asks first when that would discard an open sheet or edit.
    func closeToBackground() {
        guard confirmDiscardingEdits(actionTitle: "Close Windows") else { return }
        Self.appWindows.forEach { $0.close() }
        Self.scheduleActivationPolicyRefresh()
    }

    /// Menu bar Quit or an explicit choice when the icon is hidden.
    func quitCompletely() {
        guard confirmDiscardingEdits(actionTitle: "Quit") else { return }
        NSApp.terminate(nil)
    }

    private func confirmDiscardingEdits(actionTitle: String) -> Bool {
        let sheetWindow = Self.appWindows.first { $0.attachedSheet != nil }
        guard AppVisibilityPolicy.needsDiscardConfirmation(hasSheet: sheetWindow != nil,
                                                          hasUnsavedEdit: hasUnsavedEdit?() == true) else { return true }
        (sheetWindow ?? Self.appWindows.first(where: Self.isMainWindow))?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Discard unsaved changes?"
        alert.informativeText = "A sheet is open in VaultPass. Changes you have not saved there will be lost."
        alert.addButton(withTitle: actionTitle).hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Settings

    private(set) static var loginError: String?
    private static var lastLoginPreference: Bool?
    private static var lastSettings: AppSettings?

    /// Applies Dock, login item and light/dark choices.
    ///
    /// `app` is nil while `VaultPassApp.init()` runs: SwiftUI creates the application object after
    /// it, but mirroring a stored account already changes the settings there. Nothing is lost,
    /// because `applicationDidFinishLaunching` applies the current settings again.
    static func apply(_ settings: AppSettings, app: NSApplication? = NSApp,
                      isRunningTests: Bool = AppContainer.isRunningTests) {
        guard !isRunningTests else { return }
        lastSettings = settings
        guard let app else { return }
        // App-wide appearance covers every window, including Settings, About and the menu
        // bar panel. `preferredColorScheme(nil)` alone does not revert a window to System.
        let appearance: NSAppearance? = switch settings.appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
        if app.appearance?.name != appearance?.name { app.appearance = appearance }
        // A fixture run starts from empty preferences and would unregister the user's login
        // item (same bundle identifier).
        if lastLoginPreference != settings.launchAtLogin, !FixtureIsolation.isActive {
            let consented = AppDefaults.store.bool(forKey: "local.loginConsent")
            let action = AppVisibilityPolicy.loginItemAction(wanted: settings.launchAtLogin, consented: consented,
                                                             registered: SMAppService.mainApp.status == .enabled)
            loginError = nil
            do {
                switch action {
                case .register: try SMAppService.mainApp.register()
                case .unregister: try SMAppService.mainApp.unregister()
                case .none: break
                }
            } catch {
                loginError = error.localizedDescription
                Logger(subsystem: "com.vaultpass", category: "Startup").error("Login item preference could not be applied: \(error.localizedDescription, privacy: .public)")
            }
            // Remember the applied preference (also after a failure, which is shown in
            // Settings) so unrelated settings changes do not retry it. Without consent it
            // stays unapplied, so consenting later registers it.
            if !settings.launchAtLogin || consented { lastLoginPreference = settings.launchAtLogin }
        }
        refreshActivationPolicy()
    }

    /// The Dock icon is shown while any VaultPass window is open (so ⌘Tab and the Dock reach
    /// it) and, with no window open, only when the setting asks for it.
    static func refreshActivationPolicy() {
        guard !AppContainer.isRunningTests, let settings = lastSettings else { return }
        let showDock = AppVisibilityPolicy.showsDockIcon(
            hideDockIcon: settings.hideDockIcon, hideMenuBarIcon: settings.hideMenuBarIcon,
            hideAllConsent: AppDefaults.store.bool(forKey: "local.hideAllConsent"),
            hasOpenWindow: !appWindows.isEmpty)
        let policy: NSApplication.ActivationPolicy = showDock ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }
}
