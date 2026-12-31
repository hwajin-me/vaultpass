import BackgroundTasks
import Combine
import Network
import SwiftUI
import UIKit
import os

/// Auto-lock, periodic sync and shared preferences on iOS: the counterpart of the macOS
/// `AppLifetimeController`, with the same settings and policies.
///
/// iOS suspends the app soon after it leaves the screen, so timers cannot lock it there. The
/// moment it left is recorded instead, and the timeout is applied before anything is drawn on
/// return. Both use wall-clock time, so time asleep counts.
@MainActor
final class MobileLifetime: ObservableObject {
    private let container: AppContainer
    private let root: RootViewModel
    private var subscriptions = Set<AnyCancellable>()
    private let monitor = NWPathMonitor()
    private var online = false
    private var timer: Timer?
    private var syncTask: Task<Void, Never>?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private(set) var lastActivity = Date()
    private var lastSyncAttempt = Date.distantPast
    private var failures = 0
    private let logger = Logger(subsystem: "com.vaultpass", category: "AppLifetime")
    private let shield = PrivacyShield()

    /// Why a transfer another app started was not received.
    @Published var importNotice: String?
    private var pendingImport = PendingImportToken()

    init(container: AppContainer, root: RootViewModel) {
        self.container = container
        self.root = root
        guard !AppContainer.isRunningTests else { return }
        // Sign-in shows a typed code or address, so it is covered too. The unlock screen is not:
        // the Face ID prompt deactivates the scene and the cover would flash behind it.
        shield.isNeeded = { [weak root] in
            guard let root else { return false }
            // "Never lock" and the app switcher opt-out show the open vault only; sign-in stays covered.
            if root.isVaultUnlocked {
                return PrivacyShield.coversOpenVault(neverLocks: root.neverLocks,
                                                     showsContent: AppDefaults.store.bool(forKey: PrivacyShield.showsContentKey))
            }
            if case .unlock = root.screen { return false }
            return true
        }
        shield.beforeReveal = { [weak self] in
            guard let self, root.isVaultUnlocked else { return false }
            return lockForDeviceIfNeeded() || lockIfDue()
        }
        root.vaultBrowserVM.workEnded = { [weak self] in
            guard let self, self.root.isVaultUnlocked else { return }
            if !self.lockForDeviceIfNeeded() { _ = self.lockIfDue() }
        }
        let settings = container.settingsSyncViewModel.$settings
        settings.map(\.hiddenSidebarCategories).removeDuplicates()
            .sink { [weak root] in root?.vaultBrowserVM.hiddenSidebarCategories = $0 }.store(in: &subscriptions)
        settings.map(\.lockTriggers).removeDuplicates()
            .sink { [weak root] in root?.lockTriggers = $0 }.store(in: &subscriptions)
        settings.map(\.reauthIntervalDays).removeDuplicates()
            .sink { [weak container] in container?.authRepository.masterPasswordIntervalDays = $0 }.store(in: &subscriptions)
        settings.map(\.fieldIntegrations).removeDuplicates().sink { [weak root] integrations in
            guard FieldIntegrations.update(integrations) else { return }
            NotificationCenter.default.post(name: FieldIntegrations.didChangeNotification, object: nil)
            guard let root, root.isVaultUnlocked else { return }
            root.vaultBrowserVM.refreshItems()
            root.vaultBrowserVM.refreshCounts()
        }.store(in: &subscriptions)
        // The AutoFill extension cannot read synced settings; it reads these from the App Group.
        settings.map { SharedChoices(order: $0.loginOrder, fields: $0.fieldIntegrations) }.removeDuplicates()
            .sink { [weak self] choices in
                do { try SharedPreferences.publish(loginOrder: choices.order, fieldIntegrations: choices.fields) }
                catch { self?.logger.error("Sharing AutoFill preferences failed: \(error.localizedDescription, privacy: .public)") }
                guard let refresh = self?.container.refreshAutoFillRanks else { return }
                Task { await refresh() }
            }.store(in: &subscriptions)
        // A transfer usually arrives while VaultPass is locked: it continues once the vault is open
        // and online. Published values arrive before they are stored, hence the next turn.
        root.$screen.map { _ in () }.merge(with: root.vaultBrowserVM.$accessMode.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.resumeImport() }.store(in: &subscriptions)
        root.$screen.map { if case .vault = $0 { true } else { false } }.removeDuplicates()
            .sink { [weak self] in self?.vaultVisible($0) }.store(in: &subscriptions)
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let returned = connected && !online
                online = connected
                if returned, root.isVaultUnlocked, root.vaultBrowserVM.accessMode == .offlineReadOnly { sync() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.vaultpass.connectivity"))
    }

    deinit { monitor.cancel() }

    // MARK: - Transfers from another app

    private var canImport: Bool {
        root.isVaultUnlocked && root.vaultBrowserVM.accessMode == .online && !root.vaultBrowserVM.isReadOnly
    }

    /// The token stands for the sending app's credentials: held in memory only, used once, and
    /// dropped after a few minutes (`PendingImportToken`).
    func receive(token: UUID?) {
        guard let token else {
            importNotice = "The transfer could not be read. Start it again in the sending app."
            return
        }
        pendingImport.store(token, now: Date())
        resumeImport()
    }

    private func resumeImport() {
        guard pendingImport.hasToken, canImport else { return }
        if let token = pendingImport.take(now: Date()) { container.credentialExchange.receive(token: token) }
        else { importNotice = "The transfer expired. Start it again in the sending app." }
    }

    /// The user's choice, shortened to an organization's "Maximum vault timeout" policy.
    private var lockTimeout: Double {
        if root.neverLocks { return 0 }
        return PolicyEvaluator.cappedLockTimeout(container.settingsSyncViewModel.settings.lockTimeout,
                                          maximumMinutes: OrganizationPolicyState.shared.effective.maximumVaultTimeoutMinutes)
    }

    func noteActivity() { lastActivity = Date() }

    func sceneChanged(to phase: ScenePhase) {
        switch phase {
        case .active:
            endBackgroundTask()
            guard root.isVaultUnlocked else { return }
            if lockForDeviceIfNeeded() || lockIfDue() { return }
            lastActivity = Date()
            startTimer()
            syncIfDue()
            // Running again: back to the short, renewed lifetime; the app locks on time itself.
            Task { await container.authRepository.refreshAutoFillGrant(expires: nil) }
        case .background:
            beginBackgroundTask()
            if backgroundTask == .invalid && !root.vaultBrowserVM.isSyncing && !importing { timer?.invalidate() }
            scheduleRefresh()
            if backgroundTask != .invalid { syncIfDue() }
            // Suspended, the app cannot lock on time; AutoFill without verification ends when
            // it would have (`SilentAutoFillGrant.expires`).
            if root.isVaultUnlocked {
                let timeout = lockTimeout
                // Never on time: no end while suspended either; the next launch or lock removes it.
                let deadline = timeout > 0 ? lastActivity.addingTimeInterval(timeout) : Date.distantFuture
                Task { await container.authRepository.refreshAutoFillGrant(expires: deadline) }
            }
        default: break
        }
    }

    private func vaultVisible(_ visible: Bool) {
        timer?.invalidate()
        guard visible else { syncTask?.cancel(); syncTask = nil; return }
        lastActivity = Date()
        // Opening the vault has just synced.
        lastSyncAttempt = Date()
        failures = 0
        startTimer()
    }

    private var importing: Bool { container.credentialExchange.progress?.isRunning == true }

    private func startTimer() {
        timer?.invalidate()
        let interval = VaultSyncPeriod.mobile(container.settingsSyncViewModel.settings.syncInterval)
        let remaining = interval - Date().timeIntervalSince(lastSyncAttempt)
        let delay = remaining > 0 && failures == 0 ? min(15, remaining) : 15
        let timer = Timer(timeInterval: max(0.1, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.root.isVaultUnlocked, !self.lockForDeviceIfNeeded(), !self.lockIfDue() else { return }
                // Continued processing can outlive the short auto-lock grant.
                // Keep enforcing lock deadlines without starting another request.
                if UIApplication.shared.applicationState == .background && self.backgroundTask == .invalid {
                    if self.root.vaultBrowserVM.isSyncing || self.importing { self.startTimer() }
                    return
                }
                self.syncIfDue()
                if self.root.isVaultUnlocked { self.startTimer() }
            }
        }
        timer.tolerance = min(1, delay / 10)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// - Returns: true when the vault was locked.
    private func lockIfDue(now: Date = Date()) -> Bool {
        guard !root.vaultBrowserVM.itemJobs.contains(where: { $0.activeInBackground && $0.running && !$0.paused }) else { return false }
        guard Self.mustLock(timeout: lockTimeout, lastActivity: lastActivity, now: now) else { return false }
        logger.info("Locking: the inactivity timeout passed")
        syncTask?.cancel()
        root.lockVault()
        return true
    }

    /// Fails closed when the clock was set back: a negative absence cannot be trusted.
    nonisolated static func mustLock(timeout: Double, lastActivity: Date, now: Date) -> Bool {
        let idle = now.timeIntervalSince(lastActivity)
        return timeout > 0 && (idle >= timeout || idle < -60)
    }

    // MARK: - Sync

    private func syncIfDue() {
        guard root.isVaultUnlocked, !lockForDeviceIfNeeded(), !lockIfDue(), !importing,
              UIApplication.shared.isProtectedDataAvailable else { return }
        let interval = VaultSyncPeriod.mobile(container.settingsSyncViewModel.settings.syncInterval)
        guard interval > 0 else { return }
        // Consumed only when a sync can start, so an edit made during one still gets its own.
        if online, syncTask == nil, !root.vaultBrowserVM.isSyncing, root.vaultBrowserVM.canSync,
           root.vaultBrowserVM.consumeSnapshotRefresh() { sync(); return }
        let wait = failures == 0 ? interval : min(3600, max(60, interval) * pow(2, Double(failures)))
        if Date().timeIntervalSince(lastSyncAttempt) >= wait { sync() }
    }

    private func sync() {
        guard !importing, online, syncTask == nil, root.vaultBrowserVM.canSync,
              root.isVaultUnlocked, !lockForDeviceIfNeeded(), !lockIfDue(),
              UIApplication.shared.isProtectedDataAvailable else { return }
        lastSyncAttempt = Date()
        syncTask = Task { [weak self, weak browser = root.vaultBrowserVM] in
            let succeeded = await browser?.syncNow() ?? false
            guard let self else { return }
            if Task.isCancelled {
                if syncTask?.isCancelled == true { syncTask = nil }
                return
            }
            syncTask = nil
            lastSyncAttempt = Date()
            failures = succeeded ? 0 : min(failures + 1, 6)
        }
    }

    // MARK: - Background

    static let refreshID = (Bundle.main.bundleIdentifier ?? "com.vaultpass") + ".sync"

    private func scheduleRefresh() {
        let interval = VaultSyncPeriod.mobile(container.settingsSyncViewModel.settings.syncInterval)
        guard root.isVaultUnlocked, interval > 0 else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshID)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        request.earliestBeginDate = Date().addingTimeInterval(interval)
        do { try BGTaskScheduler.shared.submit(request) }
        catch { logger.info("Background refresh unavailable: \(error.localizedDescription, privacy: .private)") }
    }

    func refreshInBackground() async {
        guard !Task.isCancelled, root.isVaultUnlocked, !lockForDeviceIfNeeded(), !lockIfDue() else { return }
        scheduleRefresh()
        guard syncTask == nil else { return }
        syncIfDue()
        guard let refresh = syncTask else { return }
        await withTaskCancellationHandler { await refresh.value } onCancel: { refresh.cancel() }
    }


    /// Keeps the app running for the few seconds iOS allows, so it still hears that the device
    /// locked (`protectedDataWillBecomeUnavailable`) and can clear the vault at once.
    private func beginBackgroundTask() {
        guard root.isVaultUnlocked, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Auto-lock") { [weak self] in
            MainActor.assumeIsolated { self?.backgroundTimeEnded() }
        }
    }

    // Suspension alone says nothing about whether the user locked the device.
    private func backgroundTimeEnded() {
        if !root.vaultBrowserVM.isSyncing && !importing { timer?.invalidate() }
        defer { endBackgroundTask() }
        guard root.isVaultUnlocked, !lockForDeviceIfNeeded() else { return }
        _ = lockIfDue()
    }

    private func lockForDeviceIfNeeded() -> Bool {
        guard !root.vaultBrowserVM.itemJobs.contains(where: { $0.activeInBackground && $0.running && !$0.paused }) else { return false }
        guard !root.neverLocks, Self.shouldLockForDevice(root.lockTriggers, protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
        else { return false }
        syncTask?.cancel()
        root.lockVault()
        return true
    }

    nonisolated static func shouldLockForDevice(_ triggers: LockTriggers, protectedDataAvailable: Bool) -> Bool {
        triggers.screenLock && !protectedDataAvailable
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

private nonisolated struct SharedChoices: Equatable {
    let order: LoginOrder
    let fields: FieldIntegrationSettings
}

// MARK: - Activity

/// Reports touches anywhere in the window without taking part in any gesture.
struct ActivityMonitor: UIViewRepresentable {
    let onTouch: () -> Void

    func makeUIView(context: Context) -> HostView { HostView(onTouch: onTouch) }
    func updateUIView(_ view: HostView, context: Context) {}

    final class HostView: UIView {
        private let recognizer: TouchRecognizer
        init(onTouch: @escaping () -> Void) {
            recognizer = TouchRecognizer(onTouch: onTouch)
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { nil }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            recognizer.view?.removeGestureRecognizer(recognizer)
            window?.addGestureRecognizer(recognizer)
        }
    }

    final class TouchRecognizer: UIGestureRecognizer {
        private let onTouch: () -> Void
        init(onTouch: @escaping () -> Void) {
            self.onTouch = onTouch
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesEnded = false
        }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            onTouch()
            // Failing at once leaves every other recognizer untouched.
            state = .failed
        }
    }
}
