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

private struct GrantTestLocation: EncryptedVaultCacheLocation { let directory: URL }

/// "Fill without verification": the app keeps a grant for AutoFill only while unlocked and allowed.
@MainActor
final class AuthRepositoryImplAutoFillGrantTests: XCTestCase {
    private var crypto: MockVaultPassCryptoService!
    private var keychain: MockKeychainService!
    private var cache: EncryptedVaultCache!
    private var directory: URL!
    private var sut: AuthRepositoryImpl!
    private let userID = "grant-user"
    private var entry: String { KeychainKey.user(userID, SilentAutoFillGrant.entry) }

    override func setUp() async throws {
        try await super.setUp()
        crypto = MockVaultPassCryptoService()
        keychain = MockKeychainService()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        cache = EncryptedVaultCache(location: GrantTestLocation(directory: directory))
        try keychain.write(data: Data(userID.utf8), key: KeychainKey.activeUserId)
        sut = AuthRepositoryImpl(apiClient: MockVaultPassAPIClient(), crypto: crypto, keychain: keychain,
                                 biometricKeychain: MockBiometricKeychainService(), offlineCache: cache)
        SilentAutoFill.set([], in: AppDefaults.store)
    }

    override func tearDown() async throws {
        SilentAutoFill.set([], in: AppDefaults.store)
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func storedGrant() -> SilentAutoFillGrant? {
        (try? keychain.read(key: entry)).flatMap(SilentAutoFillGrant.decode)
    }

    func testNoGrantUntilAKindIsAllowedAndTheVaultIsUnlocked() async {
        crypto._isUnlocked = true
        await sut.refreshAutoFillGrant(expires: nil)
        XCTAssertNil(storedGrant(), "nothing allowed")
        SilentAutoFill.set([.oneTimeCodes], in: AppDefaults.store)
        crypto._isUnlocked = false
        await sut.refreshAutoFillGrant(expires: nil)
        XCTAssertNil(storedGrant(), "locked")
        crypto._isUnlocked = true
        await sut.refreshAutoFillGrant(expires: nil)
        XCTAssertEqual(storedGrant()?.kinds, [.oneTimeCodes])
        XCTAssertEqual(storedGrant()?.key.count, 64)
    }

    func testLockingRemovesTheGrantAndTurningEverythingOffDoesToo() async throws {
        crypto._isUnlocked = true
        SilentAutoFill.set([.passwords], in: AppDefaults.store)
        await sut.refreshAutoFillGrant(expires: nil)
        XCTAssertNotNil(storedGrant())
        await sut.lockVault()
        XCTAssertNil(storedGrant())

        crypto._isUnlocked = true
        await sut.refreshAutoFillGrant(expires: nil)
        XCTAssertNotNil(storedGrant())
        SilentAutoFill.set([], in: AppDefaults.store)
        await sut.refreshAutoFillGrant(expires: nil)
        XCTAssertNil(storedGrant())
    }

    /// A deadline in the past (iOS suspended beyond its lock timeout) leaves no grant.
    func testAnElapsedDeadlineLeavesNoGrant() async {
        crypto._isUnlocked = true
        SilentAutoFill.set([.passwords], in: AppDefaults.store)
        await sut.refreshAutoFillGrant(expires: Date().addingTimeInterval(-1))
        XCTAssertNil(storedGrant())
        await sut.refreshAutoFillGrant(expires: Date().addingTimeInterval(3_600))
        XCTAssertGreaterThan(storedGrant()?.remaining() ?? 0, 3_000)
    }

    /// Suspended with "never" as lock timeout, the grant still ends: nothing renews it then.
    func testASuspendedGrantIsCapped() async {
        crypto._isUnlocked = true
        SilentAutoFill.set([.passwords], in: AppDefaults.store)
        await sut.refreshAutoFillGrant(expires: .distantFuture)
        let remaining = storedGrant()?.remaining() ?? 0
        XCTAssertGreaterThan(remaining, 0)
        XCTAssertLessThanOrEqual(remaining, AuthRepositoryImpl.autoFillGrantSuspendedLimit)
    }

    /// The app and its extensions must both be able to tell the boot, or no grant ever works.
    func testTheBootCanBeToldInTheSandbox() {
        XCTAssertNotNil(SilentAutoFillClock.system.boot())
    }
}
