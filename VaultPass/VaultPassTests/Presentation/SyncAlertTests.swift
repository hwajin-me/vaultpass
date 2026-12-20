import XCTest
@testable import VaultPass

@MainActor
final class SyncAlertTests: XCTestCase {
    private func alerts(error: String? = nil, mode: VaultAccessMode = .online, refused: Int = 0, waiting: Bool = false,
                        failed: Int = 0, failures: [CipherDecryptionFailure] = [], unsupported: Int = 0,
                        settings: String? = nil, server: String? = nil, apple: AppleSyncStatus? = nil) -> [SyncAlert] {
        SyncAlert.all(errorMessage: error, accessMode: mode, refusedChanges: refused, waitingChanges: waiting,
                      failedDecryptionCount: failed, decryptionFailures: failures, unsupportedCount: unsupported,
                      settingsError: settings, serverConflict: server, applePasswords: apple)
    }

    func testNothingNeedsAttentionWhenSyncedRefreshingOrOnlyWaitingToSendToApple() {
        XCTAssertEqual(alerts(), [])
        XCTAssertEqual(alerts(mode: .refreshing), [])
        XCTAssertEqual(alerts(apple: AppleSyncStatus(waitingToSend: 4, awaitingConfirmation: 2)), [])
    }

    func testOnlyAnAppleSyncStoppedWhileWritingIsAProblem() {
        XCTAssertEqual(alerts(apple: AppleSyncStatus(interrupted: .reviewing)), [])
        for phase in [AppleSyncAttempt.Phase.saving, .sending] {
            XCTAssertEqual(alerts(apple: AppleSyncStatus(interrupted: phase)), [.applePasswordsInterrupted])
        }
    }

    func testEveryProblemIsListed() {
        let found = alerts(error: "Server error", mode: .offlineReadOnly, refused: 1, waiting: true, failed: 2,
                           settings: "Quota exceeded", server: "other.example", apple: AppleSyncStatus(toReview: 3))
        XCTAssertEqual(found, [.failed("Server error"), .offline, .credentialChanges(refused: 1, waiting: true), .unreadable(2),
                               .settingsSync("Quota exceeded"), .serverConflict("other.example"), .applePasswords(toReview: 3)])
        XCTAssertEqual(Set(found.map(\.id)).count, found.count)
        XCTAssertFalse(found.contains { $0.title.isEmpty || $0.message.isEmpty })
    }

    /// An unsupported type is in the failure list too; it must not also count as unreadable.
    func testUnsupportedItemsAreCountedOnce() {
        let unsupported = CipherDecryptionFailure(cipherID: "a", cipherType: 9, isOrganization: false,
                                                  reason: "unsupportedCipherType(9)", failedFieldNames: [])
        XCTAssertEqual(alerts(failed: 1, failures: [unsupported], unsupported: 1), [.newerVersion(1)])
        let partial = CipherDecryptionFailure(cipherID: "b", cipherType: 1, isOrganization: false,
                                              reason: "partialDecryption", failedFieldNames: ["notes"])
        XCTAssertEqual(alerts(failures: [unsupported, partial], unsupported: 1), [.unreadable(1), .newerVersion(1)])
    }

    /// Keeping this device's server ends the alert for that server for good, not for another one.
    func testServerConflictStaysDismissedUntilTheRemoteServerChanges() throws {
        let store = SettingsSyncRepositoryTests.Store(), defaults = InMemoryDefaults()
        func propose(_ server: String) throws {
            store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONEncoder().encode(
                SettingsSyncEnvelope(settings: AppSettings(serverURL: server), modifiedAt: .distantFuture, writer: server))
            store.onExternalChange?()
        }
        let model = SettingsSyncViewModel(repository: SettingsSyncRepositoryImpl(store: store, defaults: defaults), defaults: defaults)
        model.edit { $0.serverURL = "https://local.example" }
        model.setEnabled(true)
        XCTAssertNil(model.serverConflict)
        try propose("https://remote.example")
        XCTAssertEqual(model.serverConflict, "remote.example")
        model.keepOwnServer()
        XCTAssertNil(model.serverConflict)
        XCTAssertEqual(model.settings.serverURL, "https://local.example")
        let reopened = SettingsSyncViewModel(repository: SettingsSyncRepositoryImpl(store: store, defaults: defaults), defaults: defaults)
        XCTAssertNil(reopened.serverConflict)
        try propose("https://third.example")
        XCTAssertEqual(reopened.serverConflict, "third.example")
    }
}
