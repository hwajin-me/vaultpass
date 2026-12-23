import XCTest
import LocalAuthentication
@testable import VaultPass

/// Regression tests for the unlock/lock lifecycle audit (audit-unlock H1, H2, H4, M2) and
/// the Touch ID races: a Touch ID result that arrives after a lock or after password entry
/// must never leave keys loaded or start a second sync.
@MainActor
final class UnlockLifecycleRegressionTests: XCTestCase {

    private var auth: MockAuthRepository!
    private var sync: CountingSyncUseCase!
    private let account = Account(
        userId: "user-001", email: "alice@example.com", name: nil,
        serverEnvironment: ServerEnvironment(base: URL(string: "https://vault.example.com")!, overrides: nil)
    )

    override func setUp() async throws {
        try await super.setUp()
        auth = MockAuthRepository()
        auth.stubbedBiometricUnlockAvailable = true
        sync = CountingSyncUseCase()
        // Skip the enrollment prompt so a successful unlock goes straight to sync.
        AppDefaults.store.set(true, forKey: "biometricEnrollmentPromptShown")
    }

    override func tearDown() async throws {
        AppDefaults.store.removeObject(forKey: "biometricEnrollmentPromptShown")
        try await super.tearDown()
    }

    private func waitUntil(_ timeout: Duration = .seconds(1), _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) }
    }

    func testAutoFillDistinguishesCancellationFromMissingOfflineData() {
        XCTAssertNil(AutoFillUnlockFailure.message(for: LAError(.userCancel), biometric: true))
        XCTAssertNil(AutoFillUnlockFailure.message(for: NSError(domain: NSOSStatusErrorDomain, code: Int(errSecUserCanceled)), biometric: true))
        XCTAssertTrue(AutoFillUnlockFailure.message(for: LAError(.biometryLockout), biometric: true)?.contains("locked out") == true)
        XCTAssertTrue(AutoFillUnlockFailure.message(for: OfflineCredentialError.noVaultOnDevice, biometric: true)?.contains("sync") == true)
        XCTAssertFalse(AutoFillUnlockFailure.message(for: LAError(.authenticationFailed), biometric: true)?.contains("sync") == true)
    }

    func testSafariUnlockReplacesWaitingEmbeddedPromptOnce() async {
        let biometric = ControlledBiometric()
        let model = UnlockViewModel(auth: auth, sync: sync, account: account, embeddedBiometric: biometric)
        auth.stubbedLoginResult = .success(account)
        model.triggerEmbeddedBiometricIfAvailable()
        await waitUntil { biometric.attempts == 1 }
        XCTAssertTrue(model.requestSafariUnlock())
        XCTAssertTrue(model.requestSafariUnlock())
        XCTAssertFalse(auth.unlockWithBiometricsCalled)
        biometric.fail(LAError(.appCancel))
        await waitUntil { biometric.attempts == 2 || self.auth.unlockWithBiometricsCalled }
        XCTAssertEqual(biometric.attempts, 2)
        XCTAssertFalse(biometric.context === model.biometricContext)
        biometric.succeed(account)
        await waitUntil { self.sync.executeCount == 1 }
        XCTAssertEqual(auth.unlockWithBiometricsCallCount, 0)
        XCTAssertEqual(sync.executeCount, 1)
    }

    func testSafariUnlockRequiresEnabledBiometricsAndStopsAfterCancellation() async {
        let model = UnlockViewModel(auth: auth, sync: sync, account: account)
        auth.stubbedBiometricUnlockAvailable = false
        XCTAssertFalse(model.requestSafariUnlock())
        auth.stubbedBiometricUnlockAvailable = true
        auth.unlockWithBiometricsError = LAError(.userCancel)
        XCTAssertTrue(model.requestSafariUnlock())
        await waitUntil { model.biometricContextVersion > 0 }
        XCTAssertEqual(auth.unlockWithBiometricsCallCount, 1)
        XCTAssertEqual(sync.executeCount, 0)
        model.invalidate()
        XCTAssertFalse(model.requestSafariUnlock())
    }

    // MARK: - H1: password entry while Touch ID waits

    func testWrongPasswordRearmsTouchIDWithFreshContext() async {
        let biometric = ControlledBiometric()
        let model = UnlockViewModel(auth: auth, sync: sync, account: account, embeddedBiometric: biometric)
        model.triggerEmbeddedBiometricIfAvailable()
        await waitUntil { biometric.attempts == 1 }
        let firstContext = model.biometricContext
        let firstVersion = model.biometricContextVersion

        auth.unlockWithPasswordError = AuthError.invalidCredentials
        model.password = "wrong"
        model.unlock()
        // Password entry ends the waiting prompt (its context is invalidated).
        biometric.fail(LAError(.appCancel))
        await waitUntil { model.errorMessage != nil }

        XCTAssertEqual(model.flowState, .unlock)
        XCTAssertEqual(model.errorMessage, AuthError.invalidCredentials.errorDescription)
        XCTAssertGreaterThan(model.biometricContextVersion, firstVersion, "Touch ID must re-arm after a wrong password")
        XCTAssertFalse(model.biometricContext === firstContext, "An evaluated context cannot be reused")
        // The view's .task(id:) re-triggers on the new version; the new attempt must start.
        model.triggerEmbeddedBiometricIfAvailable()
        await waitUntil { biometric.attempts == 2 }
        XCTAssertEqual(biometric.attempts, 2)
        model.invalidate()
        biometric.fail(LAError(.appCancel))
        await model.finishInvalidation()
    }

    func testTouchIDKeysLoadedBeforePasswordEntryAreAdoptedWithoutSecondSync() async {
        let biometric = ControlledBiometric()
        let model = UnlockViewModel(auth: auth, sync: sync, account: account, embeddedBiometric: biometric)
        model.triggerEmbeddedBiometricIfAvailable()
        await waitUntil { biometric.attempts == 1 }
        model.password = "typed"
        model.unlock()
        // The finger was read just before the password was submitted: keys are loaded.
        biometric.succeed(account)
        await waitUntil { model.flowState == .vault }

        XCTAssertEqual(model.flowState, .vault)
        XCTAssertFalse(auth.unlockWithPasswordCalled, "Keys loaded by Touch ID are adopted, not derived again")
        XCTAssertEqual(sync.executeCount, 1, "Exactly one session sync")
        XCTAssertEqual(auth.lockVaultCalledCount, 0)
    }

    // MARK: - Lock while Touch ID is pending

    func testTouchIDSuccessAfterLockLocksKeysAndNeverSyncs() async {
        let biometric = ControlledBiometric()
        let model = UnlockViewModel(auth: auth, sync: sync, account: account, embeddedBiometric: biometric)
        model.triggerEmbeddedBiometricIfAvailable()
        await waitUntil { biometric.attempts == 1 }

        model.invalidate()
        // The repository loaded keys just before the lock reached it.
        biometric.succeed(account)
        await model.finishInvalidation()

        XCTAssertEqual(auth.lockVaultCalledCount, 1, "Late keys must be locked")
        XCTAssertEqual(sync.executeCount, 0, "A lock must never be followed by a sync")
        XCTAssertNotEqual(model.flowState, .vault)
    }

    func testFinishInvalidationWaitsForPendingTouchID() async {
        let biometric = ControlledBiometric()
        let model = UnlockViewModel(auth: auth, sync: sync, account: account, embeddedBiometric: biometric)
        model.triggerEmbeddedBiometricIfAvailable()
        await waitUntil { biometric.attempts == 1 }
        model.invalidate()
        let finished = Flag()
        let waiter = Task { await model.finishInvalidation(); finished.value = true }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(finished.value, "Shutdown must not finish while Touch ID can still load keys")
        biometric.fail(LAError(.appCancel))
        await waiter.value
        XCTAssertTrue(finished.value)
    }

    func testPasswordWorksWhileTouchIDWaitsAndUnlocksOnce() async {
        let biometric = ControlledBiometric()
        let model = UnlockViewModel(auth: auth, sync: sync, account: account, embeddedBiometric: biometric)
        model.triggerEmbeddedBiometricIfAvailable()
        await waitUntil { biometric.attempts == 1 }
        model.password = "right"
        model.unlock()
        biometric.fail(LAError(.appCancel))
        await waitUntil { model.flowState == .vault }
        XCTAssertTrue(auth.unlockWithPasswordCalled)
        XCTAssertEqual(sync.executeCount, 1)
        XCTAssertEqual(model.password, "")
    }

    // MARK: - M2: account change after a restored cache

    func testSessionChangedWithoutCacheReturnsToUnlockWithKeysLocked() async {
        sync.executeError = SyncError.sessionChanged
        let model = UnlockViewModel(auth: auth, sync: sync, account: account)
        model.password = "right"
        model.unlock()
        await waitUntil { model.errorMessage != nil }
        XCTAssertEqual(model.flowState, .unlock)
        XCTAssertEqual(auth.lockVaultCalledCount, 1)
    }

    func testRevokedSessionReturnsToLoginWithoutSwallowedSignOut() async {
        sync.executeError = SyncError.unauthorized
        let model = UnlockViewModel(auth: auth, sync: sync, account: account)
        model.password = "right"
        model.unlock()
        await waitUntil { model.flowState == .login }
        XCTAssertEqual(model.flowState, .login, "RootViewModel performs the sign-out")
    }

    // MARK: - Root: neutral lock state, browser cleared, lock during sign-in

    func testLockShowsNeutralStateAndClearsDecryptedBrowserState() async {
        let vault = MockVaultRepository()
        auth.stubbedStoredAccount = account
        let root = RootViewModel(container: MockRootDependencies(auth: auth, vault: vault))
        root.screen = .vault
        let item = VaultItem(id: "1", name: "Bank", isFavorite: false, isDeleted: false,
                             creationDate: .now, revisionDate: .now, content: .secureNote(SecureNoteContent(notes: "secret", customFields: [])))
        root.vaultBrowserVM.itemSelection = item
        root.vaultBrowserVM.metadataItems = [item]

        root.lockVault()
        guard case .starting = root.screen else { return XCTFail("Lock must not render the sign-in form") }
        XCTAssertNil(root.vaultBrowserVM.itemSelection)
        XCTAssertTrue(root.vaultBrowserVM.metadataItems.isEmpty)
        XCTAssertTrue(root.vaultBrowserVM.displayedItems.isEmpty)

        await waitUntil { if case .unlock = root.screen { return true }; return false }
        guard case .unlock = root.screen else { return XCTFail("Expected unlock") }
    }

    func testLockDuringSignInCancelsLoginAndEndsOnLogin() async {
        let root = RootViewModel(container: MockRootDependencies(auth: auth, vault: MockVaultRepository()))
        root.screen = .loading
        root.lockVault()
        guard case .starting = root.screen else { return XCTFail("Expected neutral state") }
        await waitUntil { if case .login = root.screen { return true }; return false }
        guard case .login = root.screen else { return XCTFail("Expected login") }
        XCTAssertEqual(auth.lockVaultCalledCount, 1, "Keys loaded by the abandoned login are locked")
        XCTAssertEqual(root.loginVM.flowState, .login, "The sign-in form must not stay on a spinner")
        XCTAssertFalse(root.awaitingTOTP)
    }

    func testLateLoginResultAfterInvalidationIsIgnored() async {
        let login = SuspendedLoginUseCase()
        let model = LoginViewModel(loginUseCase: login)
        model.serverURL = "https://vault.example.com"
        model.email = "alice@example.com"
        model.password = "secret"
        model.signIn()
        await waitUntil { login.started }
        model.invalidate()
        XCTAssertEqual(model.flowState, .login)
        login.finish(.success(account))
        await model.finishInvalidation()
        XCTAssertEqual(model.flowState, .login, "A sign-in finishing after a lock must not open the vault")
    }

    func testAccountChangeAfterRestoredCacheLocksFully() async {
        auth.stubbedStoredAccount = account
        let vault = MockVaultRepository()
        let root = RootViewModel(container: MockRootDependencies(auth: auth, vault: vault))
        root.screen = .vault
        root.unlockVM = UnlockViewModel(auth: auth, sync: sync, account: account)
        root.unlockVM?.errorMessage = "The account changed. Unlock again to retry."
        root.handleUnlockFlow(.unlock)
        await waitUntil { if case .unlock = root.screen { return true }; return false }
        XCTAssertTrue(vault.clearVaultCalled, "Restored items must be cleared, not left behind the unlock screen")
        XCTAssertEqual(root.unlockVM?.errorMessage, "The account changed. Unlock again to retry.")
    }

    func testLockClearsOwnedClipboard() async {
        let root = RootViewModel(container: MockRootDependencies(auth: auth, vault: MockVaultRepository()))
        root.screen = .vault
        SecretClipboard.shared.copy("secret")
        XCTAssertEqual(AppPasteboard.general.string(forType: .string), "secret")
        root.lockVault()
        XCTAssertNil(AppPasteboard.general.string(forType: .string))
    }
}

// MARK: - Test doubles

@MainActor
private final class Flag { var value = false }

/// Touch ID whose outcome the test decides; one pending evaluation at a time.
@MainActor
private final class ControlledBiometric: EmbeddedBiometricUnlock {
    private(set) var attempts = 0
    private(set) var context: LAContext?
    private var continuation: CheckedContinuation<Account, Error>?
    func unlockWithBiometrics(context: LAContext) async throws -> Account {
        self.context = context
        attempts += 1
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func succeed(_ account: Account) { continuation?.resume(returning: account); continuation = nil }
    func fail(_ error: Error) { continuation?.resume(throwing: error); continuation = nil }
}

/// Counts session syncs; `restoreSnapshot` uses the protocol default (no cache).
private final class CountingSyncUseCase: SyncUseCase {
    private(set) var executeCount = 0
    var executeError: Error?
    func execute(progress: @Sendable @escaping (String) -> Void) async throws -> SyncResult {
        executeCount += 1
        if let executeError { throw executeError }
        return SyncResult(syncedAt: Date(), totalCiphers: 0, failedDecryptionCount: 0)
    }
}

/// A sign-in that stays in flight until the test finishes it.
@MainActor
private final class SuspendedLoginUseCase: LoginUseCase {
    private(set) var started = false
    private var continuation: CheckedContinuation<LoginResult, Error>?
    func execute(serverURL: String, email: String, masterPassword: Data) async throws -> LoginResult {
        started = true
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func finish(_ result: LoginResult) { continuation?.resume(returning: result); continuation = nil }
    func completeTOTP(code: String, rememberDevice: Bool) async throws -> Account { throw AuthError.invalidTwoFactorCode }
    func cancelTOTP() {}
}
