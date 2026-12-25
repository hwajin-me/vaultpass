import AppKit
import SwiftUI
import XCTest
@testable import VaultPass

/// Settings added for background life, auto-lock, secrets, clipboard, updates and the
/// Quick Access shortcut. Nothing here touches real preferences, the pasteboard or Carbon.
@MainActor
final class BackgroundSettingsPolicyTests: XCTestCase {

    func testCommandQDefaultsToBackgroundWithoutPrompting() {
        let controller = AppVisibilityController()
        controller.settingsProvider = { AppSettings() }
        XCTAssertEqual(controller.commandQAction {
            XCTFail("The menu bar already offers Quit Completely")
            return .cancel
        }, .background)
    }

    func testCommandQChecksCurrentMenuBarVisibilityOnEveryPress() {
        let controller = AppVisibilityController()
        var settings = AppSettings()
        controller.settingsProvider = { settings }
        settings.hideMenuBarIcon = true
        XCTAssertEqual(controller.commandQAction { .background }, .background)
        XCTAssertEqual(controller.commandQAction { .quit }, .quit)
        XCTAssertEqual(controller.commandQAction { .cancel }, .cancel)
        settings.hideMenuBarIcon = false
        XCTAssertEqual(controller.commandQAction { .quit }, .background)
    }

    // MARK: Auto-lock

    func testAutoLockOffersExactlyTheAgreedDurations() {
        XCTAssertEqual(AppVisibilityPolicy.lockTimeoutOptions, [60, 300, 600, 1800, 3600, 86_400, 0])
        XCTAssertEqual(AppSettings().lockTimeout, 300, "5 minutes is the default")
    }

    func testStoredAutoLockOutsideTheListStaysSelectable() {
        let rows = AppVisibilityPolicy.lockTimeoutRows(current: 900)
        XCTAssertEqual(rows, [60, 300, 600, 900, 1800, 3600, 86_400, 0])
        XCTAssertEqual(AppVisibilityPolicy.lockTimeoutRows(current: 300), AppVisibilityPolicy.lockTimeoutOptions)
    }

    func testOneDayLockUsesWallClockAndInactivity() {
        let day = 86_400.0
        XCTAssertFalse(AppVisibilityPolicy.shouldLock(timeout: day, idle: day - 1, unlockedFor: day * 2))
        XCTAssertFalse(AppVisibilityPolicy.shouldLock(timeout: day, idle: day, unlockedFor: day - 1))
        XCTAssertTrue(AppVisibilityPolicy.shouldLock(timeout: day, idle: day, unlockedFor: day))
        XCTAssertFalse(AppVisibilityPolicy.shouldLock(timeout: 0, idle: day * 30, unlockedFor: day * 30), "Never")
    }

    func testDurationLabels() {
        XCTAssertEqual(SettingsDurationFormatter.string(seconds: 86_400), "1 day")
        XCTAssertEqual(SettingsDurationFormatter.string(seconds: 1800), "30 minutes")
        XCTAssertEqual(SettingsDurationFormatter.string(seconds: 120), "2 minutes")
    }

    // MARK: Secrets and clipboard settings

    func testRevealAndClipboardDefaultsAreProtective() {
        let settings = AppSettings()
        XCTAssertFalse(settings.revealSecretsByDefault)
        XCTAssertTrue(settings.clearClipboardAutomatically)
        XCTAssertEqual(settings.clipboardClearSeconds, 30)
    }

    func testRemoteMacCannotWeakenSecretProtection() {
        XCTAssertFalse(AppVisibilityPolicy.stricterReveal(local: false, remote: true))
        XCTAssertFalse(AppVisibilityPolicy.stricterReveal(local: true, remote: false))
        XCTAssertTrue(AppVisibilityPolicy.stricterReveal(local: true, remote: true))
        XCTAssertTrue(AppVisibilityPolicy.stricterClipboardClearing(local: true, remote: false))
        XCTAssertTrue(AppVisibilityPolicy.stricterClipboardClearing(local: false, remote: true))
        XCTAssertFalse(AppVisibilityPolicy.stricterClipboardClearing(local: false, remote: false))
    }

    func testClipboardRowsKeepStoredValue() {
        XCTAssertEqual(AppVisibilityPolicy.clipboardClearRows(current: 30), [30, 60, 120, 300])
        XCTAssertEqual(AppVisibilityPolicy.clipboardClearRows(current: 90), [30, 60, 90, 120, 300])
    }

    func testRevealSettingIsMirroredForVaultViews() throws {
        let defaults = AppDefaults.ephemeral()
        let repository = SettingsSyncRepositoryImpl(store: SettingsSyncRepositoryTests.Store(), defaults: defaults)
        var next = repository.settings
        next.revealSecretsByDefault = true
        try repository.update(next)
        XCTAssertTrue(defaults.bool(forKey: SettingsSyncRepositoryImpl.secretsVisibleKey))
        XCTAssertEqual(SettingsSyncRepositoryImpl.secretsVisibleKey, "secretsVisibleByDefault")
    }

    func testOlderPayloadsDecodeWithNewDefaults() throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"schemaVersion":2,"lockTimeout":900}"#.utf8))
        XCTAssertEqual(settings.lockTimeout, 900)
        XCTAssertFalse(settings.revealSecretsByDefault)
        XCTAssertTrue(settings.automaticUpdateChecks)
        XCTAssertTrue(settings.quickAccessShortcutEnabled)
        XCTAssertEqual(settings.quickAccessShortcut, .defaultShortcut)
        XCTAssertTrue(settings.clearClipboardAutomatically)
        XCTAssertEqual(settings.clipboardClearSeconds, 30)
        XCTAssertEqual(settings.vaultSortField, "name")
        XCTAssertFalse(settings.vaultSortDescending)
        XCTAssertEqual(settings.vaultListFilter, "all")
        XCTAssertTrue(settings.itemHistoryEnabled)
        XCTAssertNoThrow(try settings.validate())
    }

    func testInvalidShortcutOrClipboardDelayIsRejected() {
        var settings = AppSettings()
        settings.quickAccessModifiers = HotKeyShortcut.Modifier.shift
        XCTAssertThrowsError(try settings.validate())
        settings = AppSettings()
        settings.clipboardClearSeconds = 0
        XCTAssertThrowsError(try settings.validate())
    }

    // MARK: Background life

    func testDockIconFollowsWindowsAndSetting() {
        XCTAssertTrue(AppVisibilityPolicy.showsDockIcon(hideDockIcon: true, hideMenuBarIcon: false, hideAllConsent: false, hasOpenWindow: true))
        XCTAssertFalse(AppVisibilityPolicy.showsDockIcon(hideDockIcon: true, hideMenuBarIcon: false, hideAllConsent: false, hasOpenWindow: false))
        XCTAssertTrue(AppVisibilityPolicy.showsDockIcon(hideDockIcon: false, hideMenuBarIcon: true, hideAllConsent: false, hasOpenWindow: false))
        // Hiding both icons needs consent; without it the Dock icon stays.
        XCTAssertTrue(AppVisibilityPolicy.showsDockIcon(hideDockIcon: true, hideMenuBarIcon: true, hideAllConsent: false, hasOpenWindow: false))
        XCTAssertFalse(AppVisibilityPolicy.showsDockIcon(hideDockIcon: true, hideMenuBarIcon: true, hideAllConsent: true, hasOpenWindow: false))
    }

    func testClosingAsksOnlyWhenWorkWouldBeLost() {
        XCTAssertFalse(AppVisibilityPolicy.needsDiscardConfirmation(hasSheet: false, hasUnsavedEdit: false))
        XCTAssertTrue(AppVisibilityPolicy.needsDiscardConfirmation(hasSheet: true, hasUnsavedEdit: false))
        XCTAssertTrue(AppVisibilityPolicy.needsDiscardConfirmation(hasSheet: false, hasUnsavedEdit: true))
    }

    func testLoginItemIsAppliedOnlyWhenNeeded() {
        typealias Action = AppVisibilityPolicy.LoginItemAction
        XCTAssertEqual(AppVisibilityPolicy.loginItemAction(wanted: true, consented: true, registered: false), Action.register)
        XCTAssertEqual(AppVisibilityPolicy.loginItemAction(wanted: true, consented: true, registered: true), Action.none,
                       "already registered: nothing to redo")
        XCTAssertEqual(AppVisibilityPolicy.loginItemAction(wanted: true, consented: false, registered: false), Action.none,
                       "a preference synced from another Mac needs this Mac's consent")
        XCTAssertEqual(AppVisibilityPolicy.loginItemAction(wanted: false, consented: true, registered: true), Action.unregister)
        XCTAssertEqual(AppVisibilityPolicy.loginItemAction(wanted: false, consented: false, registered: false), Action.none)
    }

    func testMenuBarIconRemovedByMacOSUpdatesSettingOnce() throws {
        var settings = AppSettings()
        settings.hideDockIcon = true
        let removed = try XCTUnwrap(AppVisibilityPolicy.menuBarIconInsertionChanged(false, settings: settings))
        XCTAssertTrue(removed.hideMenuBarIcon)
        XCTAssertNil(AppVisibilityPolicy.menuBarIconInsertionChanged(false, settings: removed), "no loop on re-render")
        XCTAssertNil(AppVisibilityPolicy.menuBarIconInsertionChanged(true, settings: AppSettings()))
        // Without hide-all consent the Dock icon comes back, so VaultPass stays reachable.
        XCTAssertTrue(AppVisibilityPolicy.showsDockIcon(hideDockIcon: removed.hideDockIcon, hideMenuBarIcon: removed.hideMenuBarIcon,
                                                        hideAllConsent: false, hasOpenWindow: false))
    }

    func testMenuBarSetterGoesThroughSettings() {
        let repository = SettingsSyncRepositoryImpl(store: SettingsSyncRepositoryTests.Store(), defaults: AppDefaults.ephemeral())
        let model = SettingsSyncViewModel(repository: repository)
        model.menuBarIconInsertionChanged(false)
        XCTAssertTrue(model.settings.hideMenuBarIcon)
        XCTAssertTrue(repository.settings.hideMenuBarIcon)
        model.menuBarIconInsertionChanged(true)
        XCTAssertFalse(model.settings.hideMenuBarIcon)
    }

    // MARK: Synced view preferences

    func testListAndHistoryPreferencesAreSyncedSettings() throws {
        let defaults = AppDefaults.ephemeral()
        // Choices made before these preferences synced are adopted, not reset.
        defaults.set("modified", forKey: SettingsSyncRepositoryImpl.sortFieldKey)
        defaults.set(true, forKey: SettingsSyncRepositoryImpl.sortDescendingKey)
        defaults.set("passkey", forKey: SettingsSyncRepositoryImpl.listFilterKey)
        defaults.set(false, forKey: AppDefaults.itemHistoryEnabledKey)
        let repository = SettingsSyncRepositoryImpl(store: SettingsSyncRepositoryTests.Store(), defaults: defaults)
        XCTAssertEqual(repository.settings.vaultSortField, "modified")
        XCTAssertTrue(repository.settings.vaultSortDescending)
        XCTAssertEqual(repository.settings.vaultListFilter, "passkey")
        XCTAssertFalse(repository.settings.itemHistoryEnabled)

        var next = repository.settings
        next.vaultSortField = "created"
        next.itemHistoryEnabled = true
        try repository.update(next)
        XCTAssertEqual(defaults.string(forKey: SettingsSyncRepositoryImpl.sortFieldKey), "created")
        XCTAssertTrue(defaults.bool(forKey: AppDefaults.itemHistoryEnabledKey))
        XCTAssertEqual(SettingsSyncRepositoryImpl.sortFieldKey, ItemListSort.defaultsKey)
        XCTAssertEqual(SettingsSyncRepositoryImpl.sortDescendingKey, ItemListSort.descendingKey)
        XCTAssertEqual(SettingsSyncRepositoryImpl.listFilterKey, ItemListFilter.defaultsKey)
    }

    func testOptionNamesRejectFreeText() {
        XCTAssertTrue(AppSettings.isOptionName("oneTimeCode"))
        for value in ["", "a b", "../x", String(repeating: "a", count: 33), "é"] {
            XCTAssertFalse(AppSettings.isOptionName(value), value)
        }
        var invalid = AppSettings()
        invalid.vaultListFilter = "x y"
        XCTAssertThrowsError(try invalid.validate(), "a synced payload cannot carry free text here")
        var itemName = AppSettings()
        itemName.vaultListFilter = "Netflix"
        XCTAssertThrowsError(try itemName.validate(), "only the known filter names are allowed")
    }

    func testSyncedSortAndFilterOptionsMatchTheListEnums() throws {
        XCTAssertEqual(AppSettings.sortFieldOptions, Set(ItemListSort.allCases.map(\.rawValue)))
        XCTAssertEqual(AppSettings.listFilterOptions, Set(ItemListFilter.allCases.map(\.rawValue)))
        var settings = AppSettings()
        settings.vaultListFilter = "passkey"
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        json["vaultListFilter"] = "My Bank Login"
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.vaultListFilter, "all", "an unknown value falls back to the default")
    }

    // MARK: Quick Access shortcut

    func testShortcutValidityAndName() {
        XCTAssertTrue(HotKeyShortcut.defaultShortcut.isValid)
        XCTAssertEqual(HotKeyShortcut.defaultShortcut.displayName, "⇧⌘Space")
        XCTAssertFalse(HotKeyShortcut(keyCode: 49, modifiers: HotKeyShortcut.Modifier.shift).isValid)
        XCTAssertFalse(HotKeyShortcut(keyCode: 200, modifiers: HotKeyShortcut.Modifier.command).isValid)
        XCTAssertFalse(HotKeyShortcut(keyCode: 49, modifiers: HotKeyShortcut.Modifier.command | 0x4000).isValid)
        let all = HotKeyShortcut(keyCode: 49, modifiers: HotKeyShortcut.Modifier.all)
        XCTAssertEqual(all.displayName, "⌃⌥⇧⌘Space")
    }

    func testRecorderOutcomes() {
        XCTAssertEqual(ShortcutRecording.outcome(keyCode: 53, flags: []), .cancel)
        XCTAssertEqual(ShortcutRecording.outcome(keyCode: 49, flags: [.shift]), .needsModifier)
        XCTAssertEqual(ShortcutRecording.outcome(keyCode: 49, flags: [.command, .shift]), .record(.defaultShortcut))
        XCTAssertEqual(ShortcutRecording.carbonModifiers([.control, .option]),
                       HotKeyShortcut.Modifier.control | HotKeyShortcut.Modifier.option)
        // Caps Lock and similar flags are not part of a shortcut.
        XCTAssertEqual(ShortcutRecording.carbonModifiers([.capsLock, .command]), HotKeyShortcut.Modifier.command)
    }

    func testRecorderHandsOverShortcutOnce() {
        let status = QuickAccessShortcutStatus()
        var recorded: [HotKeyShortcut] = []
        status.startRecording { recorded.append($0) }
        XCTAssertTrue(status.isRecording)
        status.handle(.needsModifier)
        XCTAssertTrue(status.isRecording)
        XCTAssertNotNil(status.hint)
        status.handle(.record(.defaultShortcut))
        XCTAssertFalse(status.isRecording)
        XCTAssertNil(status.hint)
        status.handle(.record(.defaultShortcut))
        XCTAssertEqual(recorded, [.defaultShortcut])
    }

    func testRegistrationFailureNamesTheShortcut() {
        let taken = QuickAccessHotKey.failureMessage(OSStatus(-9878), shortcut: .defaultShortcut)
        XCTAssertTrue(taken.contains("⇧⌘Space"))
        XCTAssertTrue(taken.contains("already used"))
        XCTAssertTrue(QuickAccessHotKey.failureMessage(OSStatus(-50), shortcut: .defaultShortcut).contains("-50"))
    }
}

/// Clipboard clearing follows the policy in force when the value was copied.
@MainActor
final class SecretClipboardPolicyTests: XCTestCase {
    private let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    func testClearingOffKeepsValueThroughLockButStillMarksConcealed() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = SecretClipboard(pasteboard: board, policy: SecretClipboardPolicy(clearsAutomatically: false))
        owner.copy("secret", timeout: .milliseconds(1))
        XCTAssertNotNil(board.string(forType: concealed))
        try await Task.sleep(for: .milliseconds(30))
        owner.clear()
        XCTAssertEqual(board.string(forType: .string), "secret")
    }

    func testTurningClearingOffKeepsProtectionForEarlierCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = SecretClipboard(pasteboard: board, policy: SecretClipboardPolicy(clearsAutomatically: true, clearAfter: .milliseconds(10)))
        owner.copy("secret")
        owner.policy = SecretClipboardPolicy(clearsAutomatically: false)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(board.string(forType: .string))
    }

    func testTurningClearingOnAppliesFromNextCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = SecretClipboard(pasteboard: board, policy: SecretClipboardPolicy(clearsAutomatically: false))
        owner.copy("first")
        owner.policy = SecretClipboardPolicy(clearsAutomatically: true, clearAfter: .milliseconds(10))
        owner.clear()
        XCTAssertEqual(board.string(forType: .string), "first", "an unprotected copy stays")
        owner.copy("second")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(board.string(forType: .string))
    }

    func testPolicyFromSettings() {
        var settings = AppSettings()
        settings.clipboardClearSeconds = 120
        XCTAssertEqual(SecretClipboardPolicy(settings: settings), SecretClipboardPolicy(clearsAutomatically: true, clearAfter: .seconds(120)))
        settings.clearClipboardAutomatically = false
        XCTAssertFalse(SecretClipboardPolicy(settings: settings).clearsAutomatically)
    }

    /// Fix: 1.0.0 crashed at launch with a stored account, because the settings were applied
    /// from `VaultPassApp.init()`, before the application object exists.
    @MainActor func testApplyingSettingsBeforeTheApplicationExistsDoesNotCrash() {
        AppVisibilityController.apply(AppSettings(appearance: .dark), app: nil, isRunningTests: false)
    }

    func testIdleCheckWaitsForTheNextDeadline() {
        XCTAssertEqual(AppVisibilityPolicy.nextCheck(untilLock: 300, untilSync: .infinity), 15, "Never longer than 15 s")
        XCTAssertEqual(AppVisibilityPolicy.nextCheck(untilLock: 6, untilSync: 300), 6)
        XCTAssertEqual(AppVisibilityPolicy.nextCheck(untilLock: .infinity, untilSync: 3), 3)
        XCTAssertEqual(AppVisibilityPolicy.nextCheck(untilLock: -5, untilSync: -5), 1, "No busy loop")
    }

    /// Auto-lock off and no sync due: nothing wakes the app (it used to wake every 15 s).
    func testNothingDueSchedulesNoCheck() {
        XCTAssertNil(AppVisibilityPolicy.nextCheck(untilLock: .infinity, untilSync: .infinity))
    }

    /// Lock-on-time correctness: an enabled timeout is still looked at within 15 s, however
    /// far away a sync is, so input idle time cannot push the lock past its moment.
    func testEnabledLockStillChecksWithinFifteenSeconds() {
        XCTAssertEqual(AppVisibilityPolicy.nextCheck(untilLock: 3600, untilSync: .infinity), 15)
        XCTAssertEqual(AppVisibilityPolicy.nextCheck(untilLock: .infinity, untilSync: 7200), 15)
    }

    func testCodeWarningChangesTwicePerPeriod() {
        let schedule = CodeWarningSchedule(period: 30)
        let dates = Array(schedule.entries(from: Date(timeIntervalSince1970: 60), mode: .normal).prefix(5))
        XCTAssertEqual(dates.map(\.timeIntervalSince1970), [60, 85, 90, 115, 120])
        // A period no longer than the warning still moves forward.
        XCTAssertEqual(CodeWarningSchedule(period: 5).change(after: Date(timeIntervalSince1970: 10)).timeIntervalSince1970, 15)
    }
}
