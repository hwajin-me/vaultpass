import XCTest
import AppKit
@testable import VaultPass

final class AppSettingsPolicyTests: XCTestCase {
    @MainActor
    func testOrganizationActionsUseActiveWebVaultAndRequireOwnership() throws {
        let base = URL(string: "https://vault.example/team/")!
        let id = UUID().uuidString
        let owner = Organization(id: id, name: "Example", role: .owner)
        let admin = Organization(id: id, name: "Example", role: .admin)
        XCTAssertEqual(OrganizationWebAction.create.url(base)?.absoluteString, "https://vault.example/team/#/create-organization")
        XCTAssertEqual(OrganizationWebAction.delete(owner).url(base)?.fragment, "/organizations/\(id)/settings/account")
        XCTAssertNil(OrganizationWebAction.delete(admin).url(base))
        XCTAssertEqual(OrganizationWebAction.edit(owner).url(base), OrganizationWebAction.delete(owner).url(base))
        XCTAssertNil(OrganizationWebAction.edit(admin).url(base))
        XCTAssertNil(OrganizationWebAction.create.url(URL(string: "file:///tmp")))
        XCTAssertNil(OrganizationWebAction.create.url(nil))
    }

    func testShortSyncPeriods() {
        for seconds in [1.0, 3, 10] {
            XCTAssertEqual(AppVisibilityPolicy.nextCheck(untilLock: .infinity, untilSync: seconds), seconds)
            XCTAssertEqual(VaultSyncPeriod.mobile(seconds), 30)
        }
        XCTAssertEqual(VaultSyncPeriod.mobile(30), 30)
        XCTAssertEqual(VaultSyncPeriod.mobile(0), 0)
        XCTAssertEqual(VaultSyncPeriod.mobile(60), 60)
    }

    @MainActor
    func testOrdinaryLaunchOpensOnceAndLoginStaysHidden() {
        for login in [true, false] {
            let controller = AppVisibilityController()
            var opens = 0
            controller.openMainWindow = { opens += 1 }
            controller.loginEventReader = { login }
            controller.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
            XCTAssertEqual(opens, login ? 0 : 1)
        }
    }

    @MainActor
    func testDetailResizeOnlyUpdatesWhenLayoutChanges() {
        let measure = DetailPaneLayout.measure()
        XCTAssertEqual(measure(CGSize(width: 501, height: 800)), measure(CGSize(width: 502, height: 801)))
        XCTAssertNotEqual(measure(CGSize(width: 300, height: 800)), measure(CGSize(width: 800, height: 800)))
    }

    func testPendingImportExpiresAtFiveMinutes() {
        let start = Date(timeIntervalSince1970: 1000)
        let token = UUID()
        var pending = PendingImportToken()
        pending.store(token, now: start)
        XCTAssertEqual(pending.take(now: start.addingTimeInterval(299)), token)
        XCTAssertNil(pending.take(now: start.addingTimeInterval(299)))
        pending.store(token, now: start)
        XCTAssertNil(pending.take(now: start.addingTimeInterval(300)))
    }
    func testNewImportReplacesPreviousToken() {
        let start = Date(timeIntervalSince1970: 1000)
        var pending = PendingImportToken()
        pending.store(UUID(), now: start)
        let replacement = UUID()
        pending.store(replacement, now: start.addingTimeInterval(5))
        XCTAssertEqual(pending.take(now: start.addingTimeInterval(304)), replacement)
    }

    func testRemoteTimeoutNeverWeakensProtection() {
        XCTAssertEqual(AppVisibilityPolicy.stricterTimeout(local: 60, remote: 0), 60)
        XCTAssertEqual(AppVisibilityPolicy.stricterTimeout(local: 60, remote: 300), 60)
        XCTAssertEqual(AppVisibilityPolicy.stricterTimeout(local: 0, remote: 30), 30)
    }
    @MainActor
    func testLoginEventCapturedOnce() {
        let controller = AppVisibilityController()
        var calls = 0
        controller.loginEventReader = { calls += 1; return true }
        controller.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        controller.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        XCTAssertTrue(controller.isLoginLaunch)
        XCTAssertEqual(calls, 1)
    }
    @MainActor
    func testConcurrentChangesMergePerKey() async throws {
        let store = SettingsSyncRepositoryTests.Store()
        let a = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        let b = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        a.setEnabled(true)
        b.setEnabled(true)
        var local = a.settings
        local.serverURL = "https://example.com"
        try a.update(local)
        try await Task.sleep(for: .seconds(2.2))
        var remote = b.settings
        remote.appearance = .dark
        try b.update(remote)
        try await Task.sleep(for: .seconds(2.2))
        store.onExternalChange?()
        // Explicitly deliver the merged remote envelope to the first device.
        a.setEnabled(true)
        XCTAssertEqual(a.settings.serverURL, "https://example.com")
        XCTAssertEqual(a.settings.appearance, .dark)
    }
    @MainActor
    func testTestHostUsesIsolatedSettingsStore() {
        XCTAssertTrue(AppContainer.isRunningTests)
        XCTAssertTrue(AppContainer.makeSettingsStore() is InMemorySettingsStore)
    }
    @MainActor
    func testLateLoginEventIsDetectedAtDidFinishLaunching() {
        let controller = AppVisibilityController()
        var login = false
        controller.loginEventReader = { login }
        controller.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        XCTAssertFalse(controller.isLoginLaunch)
        login = true
        controller.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        XCTAssertTrue(controller.isLoginLaunch)
    }
    func testIdleLockTimeout() {
        XCTAssertTrue(AppVisibilityPolicy.shouldLock(timeout: 60, idle: 61, unlockedFor: 61))
        XCTAssertFalse(AppVisibilityPolicy.shouldLock(timeout: 60, idle: 61, unlockedFor: 1))
        XCTAssertFalse(AppVisibilityPolicy.shouldLock(timeout: 60, idle: 1, unlockedFor: 61))
        XCTAssertFalse(AppVisibilityPolicy.shouldLock(timeout: 0, idle: 100, unlockedFor: 100))
    }
    func testRecoveryConfirmation() {
        XCTAssertTrue(AppVisibilityPolicy.requiresConfirmation(hideDock: true, hideMenuBar: true))
        XCTAssertFalse(AppVisibilityPolicy.requiresConfirmation(hideDock: true, hideMenuBar: false))
        XCTAssertFalse(AppVisibilityPolicy.requiresConfirmation(hideDock: false, hideMenuBar: true))
    }
    func testSchemaEvolution() throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data("{\"schemaVersion\":99,\"unknown\":true}".utf8))
        XCTAssertEqual(settings.appearance, .system)
        XCTAssertFalse(settings.hideDockIcon)
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)), settings)
    }
    func testNoSecrets() throws {
        let json = String(decoding: try JSONEncoder().encode(AppSettings()), as: UTF8.self)
        for key in ["accessToken", "refreshToken", "masterKey", "biometricUnlockEnabled", "vaultData"] {
            XCTAssertFalse(json.contains(key))
        }
    }
}
