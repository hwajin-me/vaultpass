import AuthenticationServices
import Combine
import SwiftUI
import UserNotifications

@main
struct VaultPassMobileApp: App {
    @UIApplicationDelegateAdaptor(PushDelegate.self) private var push
    @StateObject private var container: AppContainer
    @StateObject private var root: RootViewModel
    @StateObject private var lifetime: MobileLifetime
    @Environment(\.scenePhase) private var phase

    init() {
        #if DEBUG
        // The Safari extension's test vault for XCUITest (SafariFixture); cleared on any other launch.
        if !FixtureIsolation.isCanvas { SafariFixture.apply() }
        #endif
        let container = AppContainer()
        let root = RootViewModel(container: container)
        SyncVaultIntent.root = root
        container.credentialExchange.onImportCompleted = { [weak browser = root.vaultBrowserVM] in
            // Imports bypass the editor. Request the same coalesced offline/AutoFill refresh.
            browser?.lastLocalEditAt = Date()
            browser?.refreshItems()
            browser?.refreshCounts()
        }
        let browser = root.vaultBrowserVM
        browser.organizationWebVault = { [weak container] in
            container?.authRepository.serverEnvironment?.webVaultURL
        }
        container.credentialExchange.previewServices = .init(faviconLoader: container.faviconLoader,
            loadMetadataIcon: { [loader = container.metadataIconLoader] in await loader.load($0) },
            makeEditViewModel: { [unowned container] in container.makeItemEditViewModel(for: $0, browser: browser) },
            makeCodesViewModel: { [unowned container] in container.makeTOTPCodesViewModel() },
            copy: { [weak browser] in browser?.copy($0) })
        _container = StateObject(wrappedValue: container)
        _root = StateObject(wrappedValue: root)
        _lifetime = StateObject(wrappedValue: MobileLifetime(container: container, root: root))
    }

    var body: some Scene {
        WindowGroup {
            RootScreen(container: container, root: root, settings: container.settingsSyncViewModel)
                .background { ActivityMonitor { lifetime.noteActivity() } }
                .modifier(SecurityPromptPresentation(prompts: container.securityPrompts))
                .environment(root.accountSwitcher)
                .environment(\.oneTimeCodeQRDetector, VisionQRCodeDetector())
                .environment(\.oneTimeCodeGenerator, container.generateTOTPCodeUseCase)
                .environment(\.randomnessProvider, CryptographicRandomnessProvider())
                .environment(\.usernameGeneration, container.usernameGeneration)
                .environment(\.keyFiles, KeyFileConverter())
                .environment(\.loginLinkOpener, LoginLinkOpener())
                .environment(\.passkeySetup, PasskeySetupOpener())
                .environment(\.itemFaviconLoader, container.faviconLoader)
                // `otpauth:` setup links (Set Up Codes In, Camera); shown once the vault is open.
                .onOpenURL { _ = OneTimeCodeLinkInbox.shared.receive($0) }
                // Another password app (1Password, Passwords) hands its items over through iOS.
                .onContinueUserActivity(ASCredentialExchangeActivity) { activity in
                    let raw = activity.userInfo?[ASCredentialImportToken]
                    lifetime.receive(token: raw as? UUID ?? (raw as? String).flatMap(UUID.init(uuidString:)))
                }
                .modifier(CredentialImportPresentation(model: container.credentialExchange))
                .alert("Import Not Started", isPresented: Binding(get: { lifetime.importNotice != nil },
                                                                  set: { if !$0 { lifetime.importNotice = nil } })) {
                    Button("OK") { lifetime.importNotice = nil }
                } message: { Text(lifetime.importNotice ?? "") }
        }
        .backgroundTask(.appRefresh(MobileLifetime.refreshID)) { [lifetime] in
            await lifetime.refreshInBackground()
        }
        .onChange(of: phase) { _, phase in
            lifetime.sceneChanged(to: phase)
            if phase == .active { push.refresh() }
        }
    }
}

enum PushPolicy {
    nonisolated static func shouldRegister(enabled: Bool, status: UNAuthorizationStatus) -> Bool {
        enabled && (status == .authorized || status == .provisional)
    }
}

enum VaultShortcut: String, CaseIterable {
    case newPassword = "us.myong.vaultpass.newPassword"
    case search = "us.myong.vaultpass.search"
    case codes = "us.myong.vaultpass.codes"
}

/// One scene, with a pending destination while the vault is locked. No item data is stored.
@MainActor
final class VaultShortcuts: ObservableObject {
    static let shared = VaultShortcuts()
    struct Request: Equatable {
        let id = UUID()
        let action: VaultShortcut
    }
    @Published private(set) var pending: Request?

    func receive(_ item: UIApplicationShortcutItem) -> Bool {
        guard let action = VaultShortcut(rawValue: item.type) else { return false }
        pending = Request(action: action)
        return true
    }

    func consume(_ request: Request) -> Bool {
        guard pending == request else { return false }
        pending = nil
        return true
    }
}

@MainActor
final class VaultShortcutSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(VaultShortcuts.shared.receive(shortcutItem))
    }
}

@MainActor
final class PushDelegate: NSObject, UIApplicationDelegate, ObservableObject, UNUserNotificationCenterDelegate {
    private static let preference = "pushNotificationsEnabled"
    private static var available: Bool { !AppContainer.isRunningTests && !FixtureIsolation.isActive }
    @Published private(set) var enabled = available && UserDefaults.standard.bool(forKey: preference)
    @Published private(set) var state: State = .idle
    enum State { case idle, pending, denied, failed, registered }
    private var request: Task<Void, Never>?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        if Self.available { UNUserNotificationCenter.current().delegate = self }
        refresh()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let shortcut = options.shortcutItem { _ = VaultShortcuts.shared.receive(shortcut) }
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = VaultShortcutSceneDelegate.self
        return configuration
    }

    func setEnabled(_ value: Bool) {
        guard Self.available else { return }
        enabled = value
        UserDefaults.standard.set(value, forKey: Self.preference)
        if value {
            refresh(prompt: true)
        } else {
            request?.cancel()
            state = .idle
            UIApplication.shared.unregisterForRemoteNotifications()
        }
    }

    func refresh(prompt: Bool = false) {
        guard enabled, Self.available else { return }
        if !prompt && state == .pending && request != nil { return }
        request?.cancel()
        state = .pending
        request = Task {
            defer { if !Task.isCancelled { request = nil } }
            let center = UNUserNotificationCenter.current()
            do {
                if prompt { _ = try await center.requestAuthorization(options: [.alert, .sound]) }
                let settings = await center.notificationSettings()
                guard !Task.isCancelled else { return }
                guard PushPolicy.shouldRegister(enabled: enabled, status: settings.authorizationStatus) else {
                    state = .denied
                    UIApplication.shared.unregisterForRemoteNotifications()
                    return
                }
                UIApplication.shared.registerForRemoteNotifications()
            } catch {
                if !Task.isCancelled { state = .failed }
            }
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        // No provider endpoint configured. Never persist or log the device token.
        if enabled && state == .pending { state = .registered }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        if enabled && state == .pending { state = .failed }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(notification.request.trigger is UNPushNotificationTrigger ? [.banner, .sound] : [])
    }
}
