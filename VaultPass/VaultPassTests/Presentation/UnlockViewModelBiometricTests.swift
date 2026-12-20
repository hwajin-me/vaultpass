import XCTest
import Combine
import LocalAuthentication
@testable import VaultPass

@MainActor
final class UnlockViewModelBiometricTests: XCTestCase {

    private var sut:          UnlockViewModel!
    private var mockAuth:     MockAuthRepository!
    private var mockSync:     MockSyncUseCase!
    private var cancellables: Set<AnyCancellable> = []

    private let stubAccount = Account(
        userId:            "user-001",
        email:             "alice@example.com",
        name:              nil,
        serverEnvironment: ServerEnvironment(
            base:      URL(string: "https://vault.example.com")!,
            overrides: nil
        )
    )

    override func setUp() async throws {
        try await super.setUp()
        mockAuth = MockAuthRepository()
        mockSync = MockSyncUseCase()
        sut      = UnlockViewModel(auth: mockAuth, sync: mockSync, account: stubAccount)
        AppDefaults.store.removeObject(forKey: "biometricUnlockEnabled")
        AppDefaults.store.removeObject(forKey: "biometricEnrollmentPromptShown")
    }

    override func tearDown() async throws {
        cancellables.removeAll()
        AppDefaults.store.removeObject(forKey: "biometricUnlockEnabled")
        AppDefaults.store.removeObject(forKey: "biometricEnrollmentPromptShown")
        try await super.tearDown()
    }

    /// "Never lock" opens the vault without Touch ID and without offering to set Touch ID up.
    func testNeverLockOpensTheVaultWithoutAnyPrompt() async {
        mockAuth.canUnlockAutomatically = true
        mockAuth.unlockAutomaticallyResult = .success(stubAccount)
        mockAuth.stubbedDeviceBiometricCapable = true
        mockAuth.stubbedBiometricUnlockAvailable = true
        let opened = expectation(description: "vault")
        sut.$flowState.first { $0 == .vault }.sink { _ in opened.fulfill() }.store(in: &cancellables)
        XCTAssertTrue(sut.unlockAutomaticallyIfAllowed())
        await fulfillment(of: [opened], timeout: 2)
        XCTAssertFalse(sut.showEnrollmentPrompt)
        XCTAssertEqual(mockAuth.unlockWithBiometricsCallCount, 0)
    }

    func testFailedAutomaticUnlockFallsBackToTouchIDOnce() async {
        mockAuth.canUnlockAutomatically = true
        mockAuth.stubbedBiometricUnlockAvailable = true
        XCTAssertTrue(sut.unlockAutomaticallyIfAllowed())
        for _ in 0..<200 where !mockAuth.unlockWithBiometricsCalled { await Task.yield() }
        XCTAssertTrue(mockAuth.unlockWithBiometricsCalled)
        XCTAssertEqual(mockAuth.unlockAutomaticallyCount, 1)
        XCTAssertFalse(sut.unlockAutomaticallyIfAllowed())
    }

    /// The screen appeared while Touch ID could not be used; it must work once the Mac is back.
    func testReturningToTheAppArmsTouchIDThatWasUnavailableBefore() async {
        let provider = SuspendedBiometric()
        sut = UnlockViewModel(auth: mockAuth, sync: mockSync, account: stubAccount, embeddedBiometric: provider)
        mockAuth.stubbedBiometricUnlockAvailable = false
        sut.triggerEmbeddedBiometricIfAvailable()
        mockAuth.stubbedBiometricUnlockAvailable = true
        let version = sut.biometricContextVersion
        sut.resumeBiometrics()
        XCTAssertEqual(sut.biometricContextVersion, version + 1, "the view arms every new version")
        sut.triggerEmbeddedBiometricIfAvailable()
        for _ in 0..<100 where !provider.started { await Task.yield() }
        XCTAssertTrue(provider.started)
        provider.finish()
    }

    func testReturningToTheAppDoesNotDisturbAPasswordUnlock() {
        sut = UnlockViewModel(auth: mockAuth, sync: mockSync, account: stubAccount, embeddedBiometric: SuspendedBiometric())
        sut.password = "password"
        sut.unlock()
        let version = sut.biometricContextVersion
        sut.resumeBiometrics()
        XCTAssertEqual(sut.biometricContextVersion, version)
    }

    func testPasswordUnlockWhileBiometricRemainsSuspended() async {
        let biometric = SuspendedBiometric()
        mockAuth.stubbedBiometricUnlockAvailable = true
        let model = UnlockViewModel(auth: mockAuth, sync: mockSync, account: stubAccount, embeddedBiometric: biometric)
        model.triggerEmbeddedBiometricIfAvailable()
        for _ in 0..<100 where !biometric.started { await Task.yield() }
        XCTAssertTrue(biometric.started)
        model.password = "password"
        model.unlock()
        // audit H1: the waiting prompt must not make unlock() a silent no-op.
        XCTAssertEqual(model.flowState, .loading, "Password entry is accepted while Touch ID waits")
        // Password entry invalidates the prompt's LAContext; the system then ends the
        // evaluation (the stub cannot observe invalidation, so the test ends it).
        biometric.finish()
        for _ in 0..<100 where !mockAuth.unlockWithPasswordCalled { await Task.yield() }
        XCTAssertTrue(mockAuth.unlockWithPasswordCalled, "Password unlock runs once the superseded prompt has ended")
        model.invalidate()
        await model.finishInvalidation()
    }

    // MARK: - biometricUnlockAvailable

    func testBiometricUnlockAvailable_reflectsAuthRepository() {
        mockAuth.stubbedBiometricUnlockAvailable = true
        XCTAssertTrue(sut.biometricUnlockAvailable)
        mockAuth.stubbedBiometricUnlockAvailable = false
        XCTAssertFalse(sut.biometricUnlockAvailable)
    }

    // MARK: - unlockWithBiometrics: success

    func testUnlockWithBiometrics_success_callsAuth() {
        mockAuth.stubbedBiometricUnlockAvailable = true
        sut.unlockWithBiometrics()
        let exp = expectation(description: "task runs")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 1.0)
        XCTAssertTrue(mockAuth.unlockWithBiometricsCalled)
    }

    // MARK: - unlockWithBiometrics: cancellation

    func testUnlockWithBiometrics_cancellation_noErrorShown() async {
        let cancelError = NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(errSecUserCanceled),
            userInfo: nil
        )
        mockAuth.unlockWithBiometricsError = cancelError

        let exp = expectation(description: "flow returns to unlock")
        sut.$flowState
            .filter { $0 == .unlock }
            .dropFirst() // skip initial .unlock
            .first()
            .sink { _ in exp.fulfill() }
            .store(in: &cancellables)

        sut.unlockWithBiometrics()
        await fulfillment(of: [exp], timeout: 2.0)
        XCTAssertNil(sut.errorMessage)
    }

    // MARK: - unlockWithBiometrics: re-arm after cancellation

    func testUnlockWithBiometrics_cancellation_rearmsImmediately() async {
        // Cancellation should re-call triggerBiometricUnlockIfAvailable(), which
        // calls unlockWithBiometrics() again — always-armed behaviour (design Decision 2).
        mockAuth.stubbedBiometricUnlockAvailable = true

        let cancelError = NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(errSecUserCanceled),
            userInfo: nil
        )
        // First call cancels; second call also cancels (avoids infinite loop in test).
        // We just need to confirm the second call is made.
        mockAuth.unlockWithBiometricsError = cancelError

        let exp = expectation(description: "re-arm fires second call")
        // Wait for callCount to reach 2.
        var token: AnyCancellable?
        token = Timer.publish(every: 0.05, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                if self.mockAuth.unlockWithBiometricsCallCount >= 2 {
                    exp.fulfill()
                    token?.cancel()
                }
            }

        sut.unlockWithBiometrics()
        await fulfillment(of: [exp], timeout: 3.0)
        XCTAssertGreaterThanOrEqual(mockAuth.unlockWithBiometricsCallCount, 2)
    }

    // MARK: - unlockWithBiometrics: invalidation

    func testUnlockWithBiometrics_invalidated_showsErrorMessage() async {
        mockAuth.unlockWithBiometricsError = AuthError.biometricInvalidated

        let exp = expectation(description: "error message shown")
        sut.$errorMessage
            .compactMap { $0 }
            .first()
            .sink { _ in exp.fulfill() }
            .store(in: &cancellables)

        sut.unlockWithBiometrics()
        await fulfillment(of: [exp], timeout: 2.0)
        XCTAssertNotNil(sut.errorMessage)
    }

    // MARK: - triggerBiometricUnlockIfAvailable

    func testTriggerBiometricUnlock_notAvailable_noOp() async {
        mockAuth.stubbedBiometricUnlockAvailable = false
        sut.triggerBiometricUnlockIfAvailable()
        XCTAssertFalse(mockAuth.unlockWithBiometricsCalled)
    }

    func testTriggerBiometricUnlock_available_callsUnlock() {
        mockAuth.stubbedBiometricUnlockAvailable = true
        sut.triggerBiometricUnlockIfAvailable()
        let exp = expectation(description: "task runs")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 1.0)
        XCTAssertTrue(mockAuth.unlockWithBiometricsCalled)
    }

    // MARK: - Enrollment prompt (modal sheet via showEnrollmentPrompt)

    func testDismissEnrollmentPrompt_transitionsToVault() async {
        // Drive enrollment state through the real unlock flow:
        // biometrics capable + not enabled + prompt never shown → showEnrollmentPrompt = true
        mockAuth.stubbedDeviceBiometricCapable = true
        AppDefaults.store.set(false, forKey: "biometricUnlockEnabled")
        AppDefaults.store.set(false, forKey: "biometricEnrollmentPromptShown")

        let enrollExp = expectation(description: "enrollment prompt shown")
        sut.$showEnrollmentPrompt
            .filter { $0 == true }
            .first()
            .sink { _ in enrollExp.fulfill() }
            .store(in: &cancellables)

        sut.password = "TestPassword1!"
        sut.unlock()
        await fulfillment(of: [enrollExp], timeout: 3.0)

        let vaultExp = expectation(description: "transitions to vault after dismiss")
        sut.$flowState
            .filter { $0 == .vault }
            .first()
            .sink { _ in vaultExp.fulfill() }
            .store(in: &cancellables)

        sut.dismissEnrollmentPrompt()
        await fulfillment(of: [vaultExp], timeout: 3.0)

        XCTAssertFalse(sut.showEnrollmentPrompt)
        XCTAssertTrue(AppDefaults.store.bool(forKey: "biometricEnrollmentPromptShown"))
    }

    func testConfirmEnrollBiometric_transitionsToVault() async {
        mockAuth.stubbedDeviceBiometricCapable = true
        AppDefaults.store.set(false, forKey: "biometricUnlockEnabled")
        AppDefaults.store.set(false, forKey: "biometricEnrollmentPromptShown")

        let enrollExp = expectation(description: "enrollment prompt shown")
        sut.$showEnrollmentPrompt
            .filter { $0 == true }
            .first()
            .sink { _ in enrollExp.fulfill() }
            .store(in: &cancellables)

        sut.password = "TestPassword1!"
        sut.unlock()
        await fulfillment(of: [enrollExp], timeout: 3.0)

        let vaultExp = expectation(description: "transitions to vault after confirm")
        sut.$flowState
            .filter { $0 == .vault }
            .first()
            .sink { _ in vaultExp.fulfill() }
            .store(in: &cancellables)

        sut.confirmEnrollBiometric()
        await fulfillment(of: [vaultExp], timeout: 3.0)

        XCTAssertFalse(sut.showEnrollmentPrompt)
        XCTAssertTrue(AppDefaults.store.bool(forKey: "biometricEnrollmentPromptShown"))
    }

    func testEnrollmentPrompt_reason_isFirstTime_onInitialUnlock() async {
        mockAuth.stubbedDeviceBiometricCapable = true
        AppDefaults.store.set(false, forKey: "biometricUnlockEnabled")
        AppDefaults.store.set(false, forKey: "biometricEnrollmentPromptShown")

        let exp = expectation(description: "enrollment prompt shown with .firstTime reason")
        sut.$showEnrollmentPrompt
            .filter { $0 == true }
            .first()
            .sink { _ in exp.fulfill() }
            .store(in: &cancellables)

        sut.password = "TestPassword1!"
        sut.unlock()
        await fulfillment(of: [exp], timeout: 3.0)

        XCTAssertEqual(sut.enrollmentReason, .firstTime)
    }
}

@MainActor
private final class SuspendedBiometric: EmbeddedBiometricUnlock {
    var started = false
    private var continuation: CheckedContinuation<Account, Error>?
    func unlockWithBiometrics(context: LAContext) async throws -> Account {
        started = true
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func finish() { continuation?.resume(throwing: CancellationError()); continuation = nil }
}
