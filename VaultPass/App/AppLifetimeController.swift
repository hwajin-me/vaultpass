import AppKit
import Combine
import Network
import Observation
import os

/// Owns background work independently of the existence of a SwiftUI window.
@MainActor
final class AppLifetimeController: ObservableObject {
    @Published var importNotice: String?
    var openMainWindow: (() -> Void)?
    private var configured = false

    /// Runs `setup` once. The App's scene body is evaluated many times; handler wiring
    /// that needs the scene environment (`openWindow`) belongs in here.
    func configureOnce(_ setup: () -> Void) {
        guard !configured else { return }
        configured = true
        setup()
    }
    private let container: AppContainer
    private weak var root: RootViewModel?
    private var subscriptions = Set<AnyCancellable>()
    private var timer: Timer?
    private var unlockedAt = Date()
    private var nextSync = Date.distantFuture
    private var syncTask: Task<Void, Never>?
    private let monitor = NWPathMonitor()
    private var online = false
    private var failures = 0
    private var pending = PendingImportToken()
    private var expiry: Task<Void, Never>?
    private var hotKey: QuickAccessHotKey?
    private var updateTimer: AnyCancellable?
    private var firstUpdateCheck: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.vaultpass", category: "AppLifetime")

    init(container: AppContainer, root: RootViewModel) {
        self.container = container; self.root = root
        guard !AppContainer.isRunningTests else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let returned = connected && !self.online
                let changed = connected != self.online
                self.online = connected
                // A sync only counts as due while online (see scheduleTick).
                if changed { self.rescheduleIfUnlocked() }
                if returned, self.root?.isVaultUnlocked == true,
                   self.root?.vaultBrowserVM.accessMode == .offlineReadOnly {
                    self.nextSync = .now
                    self.tick(.now)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.vaultpass.connectivity"))
        root.$screen.map { screen in
            switch screen { case .vault, .syncing: return true; default: return false }
        }.removeDuplicates().sink { [weak self] unlocked in
            self?.setUnlocked(unlocked)
            // Lock and account switches clear the browser; the synced choice applies again.
            if unlocked { self?.applyHiddenSidebarCategories() }
        }.store(in: &subscriptions)
        container.settingsSyncViewModel.$settings.map(\.hiddenSidebarCategories).removeDuplicates()
            .sink { [weak self] hidden in self?.root?.vaultBrowserVM.hiddenSidebarCategories = hidden }
            .store(in: &subscriptions)
        root.$screen.sink { [weak self] screen in
            if case .vault = screen { self?.resumeImport() }
        }.store(in: &subscriptions)
        container.settingsSyncViewModel.$settings.map(\.syncInterval).removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] interval in
                self?.scheduleSync(interval)
                self?.rescheduleIfUnlocked()
            }.store(in: &subscriptions)
        // With auto-lock off and no sync due no timer runs, so a new timeout must start one.
        // `$settings` emits before the new value is stored, and scheduleTick() reads the stored
        // settings, so reschedule on the next run-loop turn: otherwise turning auto-lock on from
        // "Never" would read the old timeout and schedule nothing.
        NotificationCenter.default.publisher(for: .neverLockDidChange)
            .sink { [weak self] _ in self?.rescheduleIfUnlocked() }.store(in: &subscriptions)
        container.settingsSyncViewModel.$settings.map(\.lockTimeout).removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rescheduleIfUnlocked() }.store(in: &subscriptions)
        // An organization's maximum can arrive (or go) with any sync, also when the user's own
        // choice is Never and no timer runs.
        observePolicyTimeout()
        // Timers do not count time asleep; the lock deadline is wall-clock, so look at wake.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.tick(Date())
                self.rescheduleIfUnlocked()
            }.store(in: &subscriptions)
        // Settings > Security: which system events lock, and how long Touch ID may unlock
        // before the master password is needed again.
        container.settingsSyncViewModel.$settings.map(\.lockTriggers).removeDuplicates()
            .sink { [weak self] triggers in self?.root?.lockTriggers = triggers }.store(in: &subscriptions)
        container.settingsSyncViewModel.$settings.map(\.reauthIntervalDays).removeDuplicates()
            .sink { [weak self] days in self?.container.authRepository.masterPasswordIntervalDays = days }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .sink { [weak self] note in self?.windowWillClose(note.object as? NSWindow) }
            .store(in: &subscriptions)
        startFieldIntegrations()
        // A fixture run shares this Mac with the user's own VaultPass: no system-wide shortcut, no
        // update check or cleanup of downloaded updates, no App Group preferences for the
        // installed extensions (see `FixtureIsolation`).
        guard !container.isIsolated else { return }
        startQuickAccessShortcut()
        startUpdateChecks()
        publishSharedPreferences()
    }

    /// "Lock when the window is closed": the last main window closing locks the vault.
    /// Settings, About and the menu bar panel are not main windows and never lock it.
    private func windowWillClose(_ window: NSWindow?) {
        guard let window, let root, root.isVaultUnlocked, !root.neverLocks else { return }
        // During willClose the closing window still counts as open; leave it out.
        let others = AppVisibilityController.appWindows.filter { $0 !== window && AppVisibilityController.isMainWindow($0) }
        if AppVisibilityPolicy.shouldLockOnWindowClose(enabled: root.lockTriggers.windowClosed,
                                                       closingIsMain: AppVisibilityController.isMainWindow(window),
                                                       otherMainWindows: others.count) {
            logger.info("Locking: the last main window closed")
            root.lockVault()
        }
    }

    /// Copies the synced "hidden sidebar categories" setting into the vault browser.
    private func applyHiddenSidebarCategories() {
        root?.vaultBrowserVM.hiddenSidebarCategories = container.settingsSyncViewModel.settings.hiddenSidebarCategories
    }

    // MARK: - Custom field integrations

    /// The settings layer is the only writer of `FieldIntegrations.current`. A change is
    /// applied once (duplicates are dropped), announced, and the vault list re-reads items
    /// so rows, search and related items use the new names.
    private func startFieldIntegrations() {
        container.settingsSyncViewModel.$settings
            .map(\.fieldIntegrations)
            .removeDuplicates()
            .sink { [weak self] integrations in
                guard FieldIntegrations.update(integrations) else { return }
                NotificationCenter.default.post(name: FieldIntegrations.didChangeNotification, object: nil)
                guard let browser = self?.root?.vaultBrowserVM, self?.root?.isVaultUnlocked == true else { return }
                browser.refreshItems()
                browser.refreshCounts()
            }
            .store(in: &subscriptions)
    }

    /// The extensions cannot read synced settings; they read these two choices from the
    /// shared App Group defaults (`SharedPreferences`).
    private func publishSharedPreferences() {
        container.settingsSyncViewModel.$settings
            .map { SharedChoices(loginOrder: $0.loginOrder, fieldIntegrations: $0.fieldIntegrations) }
            .removeDuplicates()
            .sink { [weak self] choices in
                do {
                    try SharedPreferences.publish(loginOrder: choices.loginOrder, fieldIntegrations: choices.fieldIntegrations)
                } catch {
                    self?.logger.error("Sharing AutoFill preferences failed: \(error.localizedDescription, privacy: .public)")
                }
                // Runs after `startFieldIntegrations` applied the same change; a no-op when ranks are unaffected.
                guard let refresh = self?.container.refreshAutoFillRanks else { return }
                Task { await refresh() }
            }
            .store(in: &subscriptions)
    }

    // MARK: - Quick Access shortcut

    private func startQuickAccessShortcut() {
        let hotKey = QuickAccessHotKey(status: container.quickAccessStatus)
        hotKey.onPress = { [weak self] in self?.showQuickAccess() }
        self.hotKey = hotKey
        container.settingsSyncViewModel.$settings
            .map { QuickAccessRegistration(enabled: $0.quickAccessShortcutEnabled, shortcut: $0.quickAccessShortcut) }
            .combineLatest(container.quickAccessStatus.$isRecording)
            .sink { [weak self] registration, recording in
                self?.hotKey?.update(enabled: registration.enabled, shortcut: registration.shortcut, paused: recording)
            }
            .store(in: &subscriptions)
    }

    /// Unlocked: the menu bar Quick Access panel. Locked, or with the menu bar icon hidden:
    /// the main window, which shows the unlock screen and never vault content while locked.
    func showQuickAccess() {
        guard let root else { return }
        if root.isVaultUnlocked, !container.settingsSyncViewModel.settings.hideMenuBarIcon,
           QuickAccessHotKey.openMenuBarPanel() { return }
        AppVisibilityController.showMainWindow(open: openMainWindow)
    }

    // MARK: - Update checks

    /// Hourly look at a once-a-day schedule: `checkIfDue` compares wall-clock dates, so a
    /// Mac that slept through the due time checks soon after waking.
    private func startUpdateChecks() {
        #if !APP_STORE
        container.softwareUpdate.removeLeftovers()
        #endif
        updateTimer = Timer.publish(every: 60 * 60, tolerance: 5 * 60, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.checkForUpdatesIfDue() }
        firstUpdateCheck = Task { [weak self] in
            // Let launch and unlock finish before the first network request.
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.checkForUpdatesIfDue()
        }
    }

    private func checkForUpdatesIfDue() {
        #if !APP_STORE
        container.softwareUpdate.checkIfDue(enabled: container.settingsSyncViewModel.settings.automaticUpdateChecks)
        #endif
    }

    deinit { monitor.cancel() }

    private func setUnlocked(_ unlocked: Bool) {
        timer?.invalidate(); timer = nil
        if !unlocked { syncTask?.cancel(); return }
        unlockedAt = Date()
        scheduleSync(container.settingsSyncViewModel.settings.syncInterval)
        scheduleTick()
    }

    /// Wakes when the vault may have to lock or sync next, not every second. Settings and
    /// activity can move that moment, so it looks again after at most 15 seconds.
    private func scheduleTick() {
        timer?.invalidate()
        let now = Date()
        let used = min(Self.secondsSinceLastInput, now.timeIntervalSince(unlockedAt))
        let timeout = lockTimeout
        guard let wait = AppVisibilityPolicy.nextCheck(
            untilLock: timeout > 0 ? timeout - used : .infinity,
            untilSync: online && syncTask == nil ? nextSync.timeIntervalSince(now) : .infinity) else {
            // Nothing can come due; rescheduleIfUnlocked() runs when that changes.
            timer = nil
            return
        }
        let next = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                self.tick(Date())
                if self.root?.isVaultUnlocked == true { self.scheduleTick() }
            }
        }
        next.tolerance = wait / 10
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    /// The auto-lock delay in force: the user's choice, shortened to an organization's
    /// "Maximum vault timeout" policy when one applies.
    private var lockTimeout: Double {
        if root?.neverLocks == true { return 0 }
        return PolicyEvaluator.cappedLockTimeout(container.settingsSyncViewModel.settings.lockTimeout,
                                          maximumMinutes: OrganizationPolicyState.shared.effective.maximumVaultTimeoutMinutes)
    }

    /// Reschedules when the policy maximum changes; observation fires once, so it re-arms.
    private func observePolicyTimeout() {
        withObservationTracking {
            _ = OrganizationPolicyState.shared.effective.maximumVaultTimeoutMinutes
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.rescheduleIfUnlocked()
                self?.observePolicyTimeout()
            }
        }
    }

    private func rescheduleIfUnlocked() {
        guard root?.isVaultUnlocked == true else { return }
        scheduleTick()
    }

    private static var secondsSinceLastInput: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!)
    }

    private func resumeImport() {
        guard root?.vaultBrowserVM.accessMode == .online, root?.vaultBrowserVM.isReadOnly == false else { return }
        if pending.hasToken {
            expiry?.cancel()
            if let token = pending.take(now: Date()) { container.credentialExchange.receive(token: token) }
            else { importNotice = "The credential import expired. Start the transfer again in Apple Passwords." }
        }
    }

    func receive(token: UUID) {
        openMainWindow?()
        if let root, case .vault = root.screen, root.vaultBrowserVM.accessMode == .online, !root.vaultBrowserVM.isReadOnly { container.credentialExchange.receive(token: token); return }
        // Import capabilities are short lived and must never be persisted to disk.
        pending.store(token, now: Date())
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            guard let self, self.pending.hasToken else { return }
            _ = self.pending.take(now: Date())
            self.importNotice = "The credential import expired. Start the transfer again in Apple Passwords."
        }
    }

    private func scheduleSync(_ interval: Double) {
        nextSync = interval > 0 ? Date().addingTimeInterval(interval * Double.random(in: 0.9...1.1)) : .distantFuture
    }

    private func tick(_ now: Date) {
        guard let root, root.isVaultUnlocked else { return }
        let idle = Self.secondsSinceLastInput
        if AppVisibilityPolicy.shouldLock(timeout: lockTimeout,
                                        idle: idle, unlockedFor: now.timeIntervalSince(unlockedAt)) {
            syncTask?.cancel()
            root.lockVault(); return
        }
        let browser = root.vaultBrowserVM
        // Consumed only when a sync can start, so an edit made during one still gets its own.
        if container.settingsSyncViewModel.settings.syncInterval > 0, online, syncTask == nil, !browser.isSyncing, browser.canSync,
           browser.consumeSnapshotRefresh(now: now) {
            nextSync = min(nextSync, now)
        }
        guard online, now >= nextSync, syncTask == nil, !browser.isSyncing else { return }
        scheduleSync(container.settingsSyncViewModel.settings.syncInterval)
        syncTask = Task { [weak self, weak browser] in
            defer {
                self?.syncTask = nil
                // A running sync is never "due"; with auto-lock off no timer may be left.
                self?.rescheduleIfUnlocked()
            }
            let succeeded = await browser?.syncNow() ?? false
            guard let self, !Task.isCancelled, self.root?.isVaultUnlocked == true else { return }
            let interval = self.container.settingsSyncViewModel.settings.syncInterval
            guard interval > 0 else { self.nextSync = .distantFuture; return }
            // Offline and failed syncs back off; reconnection (path monitor) retries at once.
            if !succeeded {
                self.failures = min(self.failures + 1, 6)
                let delay = min(3600, max(60, interval) * pow(2, Double(self.failures)))
                self.nextSync = Date().addingTimeInterval(delay * Double.random(in: 0.9...1.1))
            } else {
                self.failures = 0
                self.resumeImport()
                await self.container.credentialExchange.appleSync?.refresh()
            }
        }
    }
}

private nonisolated struct SharedChoices: Equatable {
    let loginOrder: LoginOrder
    let fieldIntegrations: FieldIntegrationSettings
}

private nonisolated struct QuickAccessRegistration: Equatable {
    let enabled: Bool
    let shortcut: HotKeyShortcut
}

/// Single-use, memory-only capability; replacing it also replaces its deadline.
nonisolated struct PendingImportToken {
    private var value: (UUID, Date)?
    var hasToken: Bool { value != nil }
    mutating func store(_ token: UUID, now: Date) { value = (token, now.addingTimeInterval(300)) }
    mutating func take(now: Date) -> UUID? {
        defer { value = nil }
        guard let (token, deadline) = value, now < deadline else { return nil }
        return token
    }
}
