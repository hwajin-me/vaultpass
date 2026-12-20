import XCTest
@testable import VaultPass

/// "Never lock": a copy of the vault key on this device opens the vault without a prompt.
@MainActor
final class AuthRepositoryImplNeverLockTests: XCTestCase {
    private var crypto: MockVaultPassCryptoService!
    private var keychain: MockKeychainService!
    private var sut: AuthRepositoryImpl!
    private let userID = "never-lock-user"
    private var keyEntry: String { KeychainKey.user(userID, "neverLockKey") }

    override func setUp() async throws {
        try await super.setUp()
        crypto = MockVaultPassCryptoService()
        keychain = MockKeychainService()
        for (suffix, value) in ["email": "a@example.com", "accessToken": "token"] {
            try keychain.write(data: Data(value.utf8), key: KeychainKey.user(userID, suffix))
        }
        try keychain.write(data: JSONEncoder().encode(ServerEnvironment(base: URL(string: "https://vault.example.com")!, overrides: nil)),
                           key: KeychainKey.user(userID, "serverEnvironment"))
        try keychain.write(data: Data(userID.utf8), key: KeychainKey.activeUserId)
        sut = AuthRepositoryImpl(apiClient: MockVaultPassAPIClient(), crypto: crypto, keychain: keychain,
                                 biometricKeychain: MockBiometricKeychainService())
    }

    func testIsOffUntilTurnedOnAndNeedsAnUnlockedVault() async {
        XCTAssertFalse(sut.neverLockEnabled)
        crypto._isUnlocked = false
        do { try await sut.setNeverLock(true); XCTFail("A locked vault has no key to keep") } catch {}
        XCTAssertFalse(sut.neverLockEnabled)
        XCTAssertNil(try? keychain.read(key: keyEntry))
    }

    func testTurnedOnOpensTheVaultAfterRelaunch() async throws {
        crypto._isUnlocked = true
        try await sut.setNeverLock(true)
        XCTAssertTrue(sut.neverLockEnabled)
        XCTAssertEqual(try keychain.read(key: keyEntry).count, 64)

        crypto._isUnlocked = false
        let relaunched = AuthRepositoryImpl(apiClient: MockVaultPassAPIClient(), crypto: crypto, keychain: keychain,
                                            biometricKeychain: MockBiometricKeychainService())
        XCTAssertTrue(relaunched.canUnlockAutomatically)
        let account = try await relaunched.unlockAutomatically()
        XCTAssertEqual(account.userId, userID)
        let unlocked = await crypto.isUnlocked
        XCTAssertTrue(unlocked)
    }

    /// Locking by hand must mean locked, also after a relaunch, until the next real unlock.
    func testPauseRemovesTheKeyAndTheNextUnlockRestoresIt() async throws {
        crypto._isUnlocked = true
        try await sut.setNeverLock(true)
        try sut.pauseAutomaticUnlock()
        XCTAssertTrue(sut.neverLockEnabled)
        XCTAssertFalse(sut.canUnlockAutomatically)
        XCTAssertNil(try? keychain.read(key: keyEntry))

        crypto._isUnlocked = false
        try await sut.resumeAutomaticUnlock()
        XCTAssertFalse(sut.canUnlockAutomatically, "A locked vault must not store a key")
        crypto._isUnlocked = true
        try await sut.resumeAutomaticUnlock()
        XCTAssertTrue(sut.canUnlockAutomatically)
    }

    /// The kept key could not be deleted: the vault must still stay locked in this run.
    func testPauseHoldsEvenWhenTheKeyIsStillThere() async throws {
        crypto._isUnlocked = true
        try await sut.setNeverLock(true)
        let key = try keychain.read(key: keyEntry)
        try sut.pauseAutomaticUnlock()
        try keychain.write(data: key, key: keyEntry)
        XCTAssertFalse(sut.canUnlockAutomatically)
        do { _ = try await sut.unlockAutomatically(); XCTFail("Expected to stay locked") } catch {}
    }

    func testResumeStoresNothingWhenOff() async throws {
        crypto._isUnlocked = true
        try await sut.resumeAutomaticUnlock()
        XCTAssertNil(try? keychain.read(key: keyEntry))
    }

    func testTurningOffAndSigningOutRemoveTheKey() async throws {
        crypto._isUnlocked = true
        try await sut.setNeverLock(true)
        try await sut.setNeverLock(false)
        XCTAssertFalse(sut.neverLockEnabled)
        XCTAssertNil(try? keychain.read(key: keyEntry))

        try await sut.setNeverLock(true)
        try await sut.signOut()
        XCTAssertNil(try? keychain.read(key: keyEntry))
        XCTAssertNil(try? keychain.read(key: KeychainKey.user(userID, "neverLock")))
    }

    func testDamagedKeyIsRemovedInsteadOfRetriedForever() async throws {
        crypto._isUnlocked = true
        try await sut.setNeverLock(true)
        try keychain.write(data: Data([1, 2, 3]), key: keyEntry)
        do { _ = try await sut.unlockAutomatically(); XCTFail("Expected an error") } catch {}
        XCTAssertFalse(sut.canUnlockAutomatically)
    }
}
