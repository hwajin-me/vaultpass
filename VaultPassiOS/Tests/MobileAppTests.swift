import CoreImage
import SwiftUI
import UserNotifications
import XCTest
@testable import VaultPass

/// The auto-lock rule applied when the app returns and while it is open.
final class MobileLifetimeTests: XCTestCase {
    private let left = Date(timeIntervalSince1970: 1_000_000)

    private func mustLock(_ timeout: Double, after seconds: Double) -> Bool {
        MobileLifetime.mustLock(timeout: timeout, lastActivity: left, now: left.addingTimeInterval(seconds))
    }

    func testLocksOnceTheTimeoutHasPassed() {
        XCTAssertFalse(mustLock(60, after: 59))
        XCTAssertTrue(mustLock(60, after: 60))
        XCTAssertTrue(mustLock(60, after: 100_000))
    }

    func testSuspensionAloneDoesNotMeanTheDeviceLocked() {
        XCTAssertFalse(MobileLifetime.shouldLockForDevice(LockTriggers(), protectedDataAvailable: true))
        XCTAssertTrue(MobileLifetime.shouldLockForDevice(LockTriggers(), protectedDataAvailable: false))
        XCTAssertFalse(MobileLifetime.shouldLockForDevice(LockTriggers(screenLock: false), protectedDataAvailable: false))
    }

    func testAnOpenVaultThatNeverLocksIsNotCoveredInTheAppSwitcher() {
        XCTAssertFalse(PrivacyShield.coversOpenVault(neverLocks: true, showsContent: false))
        XCTAssertFalse(PrivacyShield.coversOpenVault(neverLocks: false, showsContent: true))
        XCTAssertTrue(PrivacyShield.coversOpenVault(neverLocks: false, showsContent: false))
    }

    func testNeverIsNeverByTimeAlone() {
        XCTAssertFalse(mustLock(0, after: 1_000_000))
    }

    func testAClockSetBackLocksInsteadOfExtendingTheSession() {
        XCTAssertTrue(mustLock(3600, after: -3600))
        // Small corrections (NTP) are not an attack and must not lock.
        XCTAssertFalse(mustLock(3600, after: -5))
    }
}

/// iOS keeps keychain items when an app is deleted.
@MainActor
final class FreshInstallCleanupTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "FreshInstallCleanupTests"

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    func testAFreshInstallRemovesOldCredentialsOnce() {
        var removals = 0
        for _ in 0..<2 { FreshInstallCleanup.run(defaults: defaults) { removals += 1; return true } }
        XCTAssertEqual(removals, 1)
    }

    func testAFailedRemovalIsRetriedAtOnceButNeverOnALaterLaunch() {
        var removals = 0
        XCTAssertFalse(FreshInstallCleanup.run(defaults: defaults) { removals += 1; return false })
        XCTAssertEqual(removals, FreshInstallCleanup.attempts)
        // A later launch must not delete the session signed in to since.
        XCTAssertTrue(FreshInstallCleanup.run(defaults: defaults) { removals += 1; return true })
        XCTAssertEqual(removals, FreshInstallCleanup.attempts)
    }

    // Fix: a fixture run keeps its marker in memory, so every UI-test launch looked like a
    // fresh install and deleted the simulator's real saved sessions.
    func testAFixtureRunNeverRemovesCredentials() {
        var removals = 0
        XCTAssertTrue(FreshInstallCleanup.run(defaults: defaults, isolated: true) { removals += 1; return true })
        XCTAssertEqual(removals, 0)
    }
}

/// A UI-test launch (`FixtureIsolation`) must never reach the user's keychain, files or server.
@MainActor
final class MobileFixtureStoresTests: XCTestCase {
    // Fix: the iOS container always wired `KeychainServiceImpl`, so `--ui-test-vault` tripped
    // `FixtureIsolation.assertRealKeychainAllowed()` while loading the launch account.
    func testIsolatedStoresAreInMemory() {
        let stores = AppContainer.makeStores(isolated: true)
        XCTAssertTrue(stores.keychain is EphemeralKeychain)
        XCTAssertFalse(stores.biometricKeychain is BiometricKeychainServiceImpl)
        XCTAssertNotNil(stores.network, "fixture runs use the refusing session")
        XCTAssertNotNil(stores.directory)
    }

    func testRealStoresUseTheSystemKeychain() {
        let stores = AppContainer.makeStores(isolated: false)
        XCTAssertTrue(stores.keychain is KeychainServiceImpl)
        XCTAssertNil(stores.network)
    }
}

/// Queries for the legacy macOS keychain must never reach the one keychain iOS has: the
/// migration would delete the live session it believes it has just copied.
final class KeychainPlatformTests: XCTestCase {
    private let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: "com.vaultpass.tests", kSecAttrAccount: "legacy-guard",
    ]

    func testLegacyKeychainQueriesFindAndDeleteNothing() throws {
        let client = SystemSecItemClient()
        var item = query
        item[kSecValueData] = Data("secret".utf8)
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        defer { _ = client.delete(query) }
        _ = client.delete(query)
        let added = client.add(item)
        try XCTSkipIf(added == errSecMissingEntitlement, "Unsigned test host has no keychain access")
        XCTAssertEqual(added, errSecSuccess)

        var legacy = query
        legacy[kSecUseDataProtectionKeychain] = false
        XCTAssertEqual(client.copyMatching(legacy).0, errSecItemNotFound)
        XCTAssertEqual(client.delete(legacy), errSecItemNotFound)
        XCTAssertEqual(client.copyMatching(query).0, errSecSuccess, "The live item must survive a legacy delete")
    }
}

/// The item actions iOS adds on top of the shared view model.
@MainActor
final class VaultCoordinatorTests: XCTestCase {
    func testImportedNetworkAndContactActions() throws {
        let fields = [CustomField(name: "SSID", value: " 카페;5G ", type: .text, linkedId: nil),
                      CustomField(name: "Wi-Fi Password", value: "p;q", type: .hidden, linkedId: nil)]
        let network = try XCTUnwrap(WiFiNetwork(customFields: fields))
        let image = try XCTUnwrap(WiFiQRCode.image(payload: network.payload)?.cgImage)
        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: CIContext(),
                                               options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        let decoded = detector.features(in: CIImage(cgImage: image)).first as? CIQRCodeFeature
        XCTAssertEqual(decoded?.messageString, #"WIFI:T:WPA;S: 카페\;5G ;P:p\;q;;"#)
        XCTAssertEqual(LoginLink.webURL("example.org/?next=https://example.net")?.host, "example.org")
        XCTAssertEqual(CustomFieldKind.email.actionURL("a+tag@example.org")?.absoluteString, "mailto:a+tag@example.org")
        XCTAssertEqual(CustomFieldKind.phone.actionURL("010-1234-5678 내선 42")?.absoluteString, "tel:01012345678")
    }

    private func makeCoordinator() -> VaultCoordinator {
        let container = AppContainer()
        return VaultCoordinator(container: container, vault: container.makeVaultBrowserViewModel())
    }

    func testShortcutRegistrationAndDelivery() throws {
        let entries = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UIApplicationShortcutItems") as? [[String: String]])
        XCTAssertEqual(entries.compactMap { $0["UIApplicationShortcutItemType"] }, VaultShortcut.allCases.map(\.rawValue))
        let inbox = VaultShortcuts()
        XCTAssertFalse(inbox.receive(UIApplicationShortcutItem(type: "unknown", localizedTitle: "Unknown")))
        for entry in entries {
            let symbol = try XCTUnwrap(entry["UIApplicationShortcutItemIconSymbolName"])
            XCTAssertNotNil(UIImage(systemName: symbol), symbol)
            let type = try XCTUnwrap(entry["UIApplicationShortcutItemType"])
            XCTAssertTrue(inbox.receive(UIApplicationShortcutItem(type: type, localizedTitle: type)))
            let pending = try XCTUnwrap(inbox.pending)
            XCTAssertEqual(pending.action.rawValue, type)
            XCTAssertTrue(inbox.consume(pending))
            XCTAssertFalse(inbox.consume(pending))
        }
    }

    func testShortcutDestinationsAndDraftPreservation() throws {
        let coordinator = makeCoordinator()
        coordinator.paths[.search] = [.item("old")]
        coordinator.performShortcut(.search)
        XCTAssertEqual(coordinator.tab, .search)
        XCTAssertEqual(coordinator.paths[.search], [])
        XCTAssertTrue(coordinator.focusSearch)
        coordinator.performShortcut(.codes)
        XCTAssertEqual(coordinator.tab, .home)
        XCTAssertEqual(coordinator.paths[.home], [.list(.verificationCodes)])
        coordinator.vault.isReadOnly = true
        coordinator.performShortcut(.newPassword)
        XCTAssertNil(coordinator.createModel)
        coordinator.vault.isReadOnly = false
        coordinator.performShortcut(.newPassword)
        let draft = try XCTUnwrap(coordinator.createModel)
        XCTAssertEqual(coordinator.vault.createItemType, .login)
        coordinator.performShortcut(.newPassword)
        XCTAssertTrue(coordinator.createModel === draft)
    }

    func testVerificationEndsAfterTheAppWasAwayLongerThanTheRevealTimeout() {
        let coordinator = makeCoordinator(), start = Date()
        for (away, stays) in [(29.0, true), (30.0, false), (-5.0, false)] {
            coordinator.vault.verifiedItemID = "item"
            coordinator.left(now: start)
            coordinator.returned(now: start.addingTimeInterval(away), timeout: 30)
            XCTAssertEqual(coordinator.vault.verifiedItemID != nil, stays, "away \(away)s")
        }
    }

    func testBulkActionsIgnoreFilteredAndRemovedItemsAndPreserveOrder() {
        let snapshot = ItemListSnapshot(ItemListInput(
            source: .init(items: UITestFixtures.items, pane: .allItems),
            options: .init(filter: .oneTimeCode)))
        XCTAssertNotNil(snapshot.indexByID["gamma"])
        XCTAssertTrue(snapshot.visibleSelection(["gamma"]).isEmpty)
        XCTAssertEqual(snapshot.visibleSelection(["alpha"]).map(\.id), ["alpha"])
        XCTAssertEqual(snapshot.visibleSelection(["beta", "gamma", "missing", "alpha"]).map(\.id), ["alpha", "beta"])
    }

    func testEmptyMobileSearchSkipsFullVaultAndRestartsOnExit() {
        let coordinator = makeCoordinator()
        let model = coordinator.vault
        defer { model.clear() }
        model.activateGlobalSearch()
        XCTAssertNil(model.searchTask)
        model.listSource = ItemListInput.Source(items: UITestFixtures.items, pane: .allItems)
        model.searchQuery = "Alpha"
        XCTAssertNil(model.listSource.pane)
        XCTAssertTrue(model.listSource.items.isEmpty)
        let pending = model.searchTask
        XCTAssertNotNil(pending)
        model.searchQuery = "   "
        XCTAssertTrue(pending?.isCancelled == true)
        XCTAssertNil(model.searchTask)
        XCTAssertNil(model.listSource.pane)
        XCTAssertNil(model.list.pane)
        XCTAssertEqual(model.finishedSearchGeneration, model.searchGeneration)
        model.deactivateGlobalSearch()
        XCTAssertNotNil(model.searchTask)
    }

    func testSearchHistoryIsBoundedAndClearedWithVault() {
        let model = makeCoordinator().vault
        for i in 0...12 { model.searchQuery = "term-\(i)"; model.rememberSearch() }
        model.searchQuery = " TERM-8 "
        model.rememberSearch()
        XCTAssertEqual(model.searchHistory.count, 13, "every search is kept, up to 200")
        XCTAssertEqual(model.recentSearchLabels.count, HistoryLimits.shownSearches, "the newest 10 show as labels")
        XCTAssertEqual(model.searchHistory.first, "TERM-8")
        for i in 0..<250 { model.searchQuery = "more-\(i)"; model.rememberSearch() }
        XCTAssertEqual(model.searchHistory.count, HistoryLimits.searches)
        XCTAssertFalse(model.searchHistory.contains("term-8"))
        model.includeConcealedInSearch = true
        model.searchQuery = "excluded"
        model.rememberSearch()
        XCTAssertFalse(model.searchHistory.contains("excluded"))
        model.itemSelection = UITestFixtures.items[0]
        XCTAssertEqual(model.viewedIDs, [UITestFixtures.items[0].id])
        model.clear()
        XCTAssertTrue(model.searchHistory.isEmpty)
        XCTAssertTrue(model.viewedIDs.isEmpty)
    }

    func testClosingTheVaultDropsEverySheetAndPath() {
        let coordinator = makeCoordinator()
        coordinator.push(.item("1"))
        coordinator.trashPending = ["1"]
        coordinator.deletionPending = .everything
        coordinator.editRequest = "1"
        coordinator.vault.verifiedItemID = "1"
        coordinator.vaultClosed()
        XCTAssertTrue(coordinator.paths.isEmpty)
        XCTAssertTrue(coordinator.trashPending.isEmpty)
        XCTAssertNil(coordinator.deletionPending)
        XCTAssertNil(coordinator.editRequest)
        XCTAssertNil(coordinator.vault.verifiedItemID)
    }

    func testActingOnAVanishedItemSaysSo() {
        let coordinator = makeCoordinator()
        let item = UITestFixtures.items[0]
        coordinator.perform(.trash, on: item)
        XCTAssertNotNil(coordinator.vault.actionError)
        XCTAssertTrue(coordinator.trashPending.isEmpty)
    }
}

final class BundledResourceTests: XCTestCase {
    func testWordlistAndPublicSuffixListAreInTheApp() {
        XCTAssertNotNil(Bundle.main.url(forResource: "public_suffix_list", withExtension: "dat"))
        XCTAssertNotNil(Bundle.main.url(forResource: "eff-large-wordlist", withExtension: "txt"))
    }
}

final class PushRegistrationTests: XCTestCase {
    func testRegistrationRequiresOptInAndPermission() {
        XCTAssertFalse(PushPolicy.shouldRegister(enabled: false, status: .authorized))
        XCTAssertFalse(PushPolicy.shouldRegister(enabled: true, status: .denied))
        XCTAssertFalse(PushPolicy.shouldRegister(enabled: true, status: .notDetermined))
        XCTAssertTrue(PushPolicy.shouldRegister(enabled: true, status: .authorized))
        XCTAssertTrue(PushPolicy.shouldRegister(enabled: true, status: .provisional))
    }
}

@MainActor
final class CodeRowLayoutTests: XCTestCase {
    func testLoadingAndReadyRowsHaveEqualHeight() {
        func height(_ view: some View) -> CGFloat {
            UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 320, height: 500)).height
        }
        for size in [DynamicTypeSize.large, .accessibility2] {
            let loading = height(CodeRowSkeleton().dynamicTypeSize(size))
            XCTAssertGreaterThan(loading, 0)
            for digits in ["123456", "12345678"] {
                let code = TOTPCode(digits: digits, period: 30, secondsRemaining: 15)
                let row = TOTPCodeRowView(itemId: "fixture", name: "Test", state: .code(code),
                                          currentCopyValue: { nil }, onCopy: { _ in })
                XCTAssertEqual(loading, height(row.dynamicTypeSize(size)), accuracy: 0.5)
            }
        }
    }
}

final class MobileHomeMetadataTests: XCTestCase {
    func testFavoritesUseNaturalOrderAndExcludeTrashAndArchive() {
        func item(_ id: String, _ name: String) -> VaultItem {
            VaultItem(id: id, name: name, isFavorite: true, isDeleted: false, creationDate: .now,
                      revisionDate: .now, content: .secureNote(.init(notes: nil, customFields: [])))
        }
        let snapshot = VaultMetadataSnapshot(items: [
            item("b", "Note 2"), item("c", "Note 10"), item("a", "Note 2"),
            item("d", "Trash").with(isDeleted: true), item("e", "Archive").with(archivedDate: .now),
            item("f", "Other").with(isFavorite: false)
        ])
        XCTAssertEqual(snapshot.homeFavorites.map(\.id), ["a", "b", "c"])
        XCTAssertTrue(VaultMetadataSnapshot(items: []).homeFavorites.isEmpty)
    }
}

extension CodeRowLayoutTests {
    func testVisibleCodeRowsCoalesceAndCancelOnExit() async throws {
        let visibility = CodeRowVisibility()
        for i in 0..<100 {
            visibility.update(String(i), visible: true)
            if i < 98 { visibility.update(String(i), visible: false) }
        }
        XCTAssertTrue(visibility.settled.isEmpty)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(visibility.settled, ["98", "99"])
        visibility.update("late", visible: true)
        visibility.reset()
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue(visibility.settled.isEmpty)
    }
}

/// iOS offers VaultPass as a destination for transfers only with both declarations.
final class CredentialExchangeDeclarationTests: XCTestCase {
    func testTheExtensionAndTheAppDeclareCredentialExchange() throws {
        let activities = Bundle.main.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String]
        XCTAssertEqual(activities?.contains("ASCredentialExchangeActivity"), true)
        let plugins = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        let bundles = try FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil).compactMap(Bundle.init(url:))
        let capabilities = bundles.compactMap { bundle -> [String: Any]? in
            let info = bundle.object(forInfoDictionaryKey: "NSExtension") as? [String: Any]
            return (info?["NSExtensionAttributes"] as? [String: Any])?["ASCredentialProviderExtensionCapabilities"] as? [String: Any]
        }
        XCTAssertEqual(capabilities.count, 1)
        XCTAssertEqual(capabilities.first?["SupportsCredentialExchange"] as? Bool, true)
        XCTAssertEqual(capabilities.first?["SupportedCredentialExchangeVersions"] as? [String], ["1.0"])
    }
}

@MainActor
final class ItemWorkTests: XCTestCase {
    func testProgressAndCancellationAreTerminal() {
        let work = ItemWork("Moving items", total: 3)
        var results: [Bool] = []
        work.onFinish = { results.append($0) }
        work.advance()
        XCTAssertEqual(work.completed, 1)
        work.cancel()
        work.advance()
        work.finish(success: true)
        XCTAssertFalse(work.running)
        XCTAssertEqual(work.completed, 1)
        XCTAssertEqual(results, [false])
    }

    func testPartialBatchCannotReportSuccess() {
        let work = ItemWork("Restoring items", total: 2)
        var result: Bool?
        work.onFinish = { result = $0 }
        work.advance()
        work.finish(success: true)
        XCTAssertEqual(result, false)
    }
}

extension ItemWorkTests {
    func testPauseResumeAndStopBetweenRequests() async {
        let work = ItemWork("Deleting", total: 2)
        work.setPaused(true)
        let next = Task { await work.ready() }
        await Task.yield()
        XCTAssertTrue(work.paused)
        work.setPaused(false)
        let resumed = await next.value
        XCTAssertTrue(resumed)
        work.setPaused(true)
        let last = Task { await work.ready() }
        await Task.yield()
        work.stop()
        let allowed = await last.value
        XCTAssertFalse(allowed)
    }
}

extension ItemWorkTests {
    func testOnlyQueuedAndRemoteItemsAreBusy() throws {
        let model = AppContainer(isolated: true).makeVaultBrowserViewModel()
        model.continueItemWork = nil
        model.peerIDs = ["remote"]
        let batch = try XCTUnwrap(model.beginItemWork("Deleting", ids: ["one", "two"]))
        XCTAssertTrue(model.busy("one"))
        XCTAssertFalse(model.busy("other"))
        XCTAssertNil(model.beginItemWork("Editing", ids: ["remote"]))
        XCTAssertNil(model.beginItemWork("Editing", ids: ["two"]))
        let other = try XCTUnwrap(model.beginItemWork("Editing", ids: ["other"]))
        model.endItemWork(other, success: false)
        XCTAssertTrue(model.itemWork === batch)
        XCTAssertFalse(model.busy("other"))
        model.clear()
        XCTAssertFalse(batch.running)
        XCTAssertNil(model.itemWork)
        XCTAssertTrue(model.peerIDs.isEmpty)
    }

    func testStopKeepsGrantUntilTheOutstandingRequestSettles() {
        let work = ItemWork("Moving", total: 3)
        var result: Bool?
        work.onFinish = { result = $0 }
        work.stop()
        XCTAssertNil(result)
        work.finish(success: true)
        XCTAssertEqual(result, false)
    }

    func testSuccessfulQueueCompletesOnce() {
        let work = ItemWork("Moving", total: 2)
        var results: [Bool] = []
        work.onFinish = { results.append($0) }
        work.advance()
        work.advance()
        work.finish(success: true)
        work.cancel()
        XCTAssertEqual(results, [true])
    }
}
