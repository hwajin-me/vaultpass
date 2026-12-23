import XCTest
@testable import VaultPass

/// Unit tests for `RootViewModel.lockVault()`.
@MainActor
final class RootViewModelLockTests: XCTestCase {

    private var mockAuth: MockAuthRepository!
    private var mockVault: MockVaultRepository!
    private var sut: RootViewModel!

    private let stubAccount = Account(
        userId: "user-001",
        email: "alice@example.com",
        name: nil,
        serverEnvironment: ServerEnvironment(
            base: URL(string: "https://vault.example.com")!,
            overrides: nil
        )
    )

    override func setUp() async throws {
        try await super.setUp()
        mockAuth = MockAuthRepository()
        mockVault = MockVaultRepository()
        let deps = MockRootDependencies(auth: mockAuth, vault: mockVault)
        sut = RootViewModel(container: deps)
    }

    /// Yields to the main actor run loop until `condition` returns true or timeout.
    /// Replaces fixed `Task.sleep` which is flaky under parallel test execution
    /// when multiple actor hops are involved (e.g. lockVault → authRepo → vaultKeyCache → orgKeyCache).
    private func waitUntil(
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath, line: UInt = #line,
        _ condition: @escaping () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the lock transition", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testVaultScreenRefreshDoesNotUnblockSafariDuringLock() async throws {
        sut.screen = .vault
        sut.lockVault()
        // No actor suspension: the lock task has not yet cleared the vault.
        sut.screen = .vault
        XCTAssertTrue(sut.safariBlocked)
        try await waitUntil { if case .vault = self.sut.screen { return false }; return true }
    }

    // MARK: - Never lock

    func testNeverLockIgnoresSystemEventsButNotALockByHand() async throws {
        mockAuth.stubbedStoredAccount = stubAccount
        mockAuth.neverLockEnabled = true
        mockAuth.canUnlockAutomatically = true
        sut.screen = .vault
        for event in [SystemLockEvent.sleep, .screensaver, .screenLock, .userSwitch] { sut.lock(on: event) }
        guard case .vault = sut.screen else { return XCTFail("A system event locked the vault") }

        sut.lockVault()
        try await waitUntil { self.sut.unlockVM != nil }
        guard case .unlock = sut.screen else { return XCTFail("Expected the unlock screen") }
        XCTAssertGreaterThan(mockAuth.pauseAutomaticUnlockCount, 0)
        XCTAssertEqual(mockAuth.unlockAutomaticallyCount, 0, "A lock by hand must not open again by itself")
    }

    func testOrganizationTimeoutPolicyWinsOverNeverLock() {
        mockAuth.neverLockEnabled = true
        XCTAssertTrue(sut.neverLocks)
        var policies = EffectivePolicies.none
        policies.maximumVaultTimeoutMinutes = 15
        OrganizationPolicyState.shared.update(policies)
        defer { OrganizationPolicyState.shared.clear() }
        XCTAssertFalse(sut.neverLocks)
    }

    func testRepeatedLockKeepsSafariBlockedUntilVaultReopens() async throws {
        mockAuth.stubbedStoredAccount = stubAccount
        sut.screen = .vault
        sut.lockVault()
        sut.lockVault()
        try await waitUntil { self.mockAuth.lockVaultCalledCount == 2 && self.sut.unlockVM != nil }
        XCTAssertEqual(mockAuth.lockVaultCalledCount, 2)
        XCTAssertTrue(sut.safariBlocked)
        guard case .unlock = sut.screen else { return XCTFail("Expected unlock") }
        let model = sut.unlockVM
        sut.lockVault()
        try await waitUntil { self.sut.unlockVM !== model }
        XCTAssertTrue(sut.safariBlocked)
        sut.screen = .vault
        XCTAssertFalse(sut.safariBlocked)
    }

    func testLockThenSignOutCannotRestoreUnlockModel() async throws {
        mockAuth.stubbedStoredAccount = stubAccount
        sut.screen = .vault
        sut.lockVault()
        sut.signOut()
        try await waitUntil { if case .login = self.sut.screen { return true }; return false }
        guard case .login = sut.screen else { return XCTFail("Expected login") }
        XCTAssertNil(sut.unlockVM)
        XCTAssertTrue(sut.safariBlocked)
        XCTAssertTrue(mockAuth.signOutCalled)
    }

    /// With another account still signed in, sign-out ends on that account's unlock screen
    /// (locked), never on the signed-out account.
    func testSignOutWithAnotherAccountLeftShowsItsUnlockScreen() async throws {
        let other = Account(userId: "user-002", email: "bob@example.net", name: nil,
                            serverEnvironment: stubAccount.serverEnvironment)
        let directory = FakeAccountDirectory(auth: mockAuth, before: "user-001", after: "user-002")
        let deps = MockRootDependencies(auth: mockAuth, vault: mockVault)
        deps.directory = directory
        let model = RootViewModel(container: deps)
        mockAuth.stubbedStoredAccount = stubAccount
        model.screen = .vault
        model.signOut()
        // The repository has activated the remaining account by the time the task reads it.
        mockAuth.stubbedStoredAccount = other
        try await waitUntil { if case .unlock = model.screen { return true }; return false }
        XCTAssertEqual(model.unlockVM?.email, "bob@example.net")
        XCTAssertTrue(mockAuth.signOutCalled)
    }

    func testLaunchRestoresAccountWithoutLoginFlash() async throws {
        mockAuth.stubbedStoredAccount = stubAccount
        let model = RootViewModel(container: MockRootDependencies(auth: mockAuth, vault: mockVault), restoreSession: true)
        guard case .starting = model.screen else { return XCTFail("Expected neutral launch state") }
        model.lockVault()
        try await waitUntil { if case .unlock = model.screen { return true }; return false }
        guard case .unlock = model.screen else { return XCTFail("Expected unlock") }
        XCTAssertNotNil(model.unlockVM)
    }

    func testLaunchWithoutAccountGoesToLogin() async throws {
        let model = RootViewModel(container: MockRootDependencies(auth: mockAuth, vault: mockVault), restoreSession: true)
        guard case .starting = model.screen else { return XCTFail("Expected neutral launch state") }
        try await waitUntil { if case .login = model.screen { return true }; return false }
        guard case .login = model.screen else { return XCTFail("Expected login") }
        XCTAssertNil(model.unlockVM)
    }

    // MARK: - 1.1 lockVault() transitions screen to .unlock

    func testLockVault_transitionsToUnlock() async throws {
        mockAuth.stubbedStoredAccount = stubAccount
        sut.screen = .vault

        sut.lockVault()
        try await waitUntil { if case .unlock = self.sut.screen { return true }; return false }

        guard case .unlock = sut.screen else {
            return XCTFail("Expected .unlock, got \(sut.screen)")
        }
    }

    // MARK: - 1.2 lockVault() is a no-op when screen != .vault

    func testLockVault_noOpWhenLogin() async throws {
        sut.screen = .login
        sut.lockVault()
        // Fixed sleep (not polling) because this is a no-op test — there is no positive
        // state change to poll for. 50ms is enough for the guard-return fast path.
        try await Task.sleep(for: .milliseconds(50))

        guard case .login = sut.screen else {
            return XCTFail("Expected .login, got \(sut.screen)")
        }
    }

    func testLockVault_rebuildsModelWhenAlreadyOnUnlock() async throws {
        mockAuth.stubbedStoredAccount = stubAccount
        sut.screen = .unlock
        sut.lockVault()
        // Fixed sleep (not polling) because this is a no-op test — there is no positive
        // state change to poll for. 50ms is enough for the guard-return fast path.
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(mockAuth.lockVaultCalledCount, 1)
        XCTAssertNotNil(sut.unlockVM)
        guard case .unlock = sut.screen else {
            return XCTFail("Expected .unlock, got \(sut.screen)")
        }
    }

    // MARK: - 1.3 lockVault() calls authRepository.lockVault() and vaultStore.clearVault()

    func testLockVault_callsLockAndClear() async throws {
        sut.screen = .vault

        sut.lockVault()
        try await waitUntil { self.mockAuth.lockVaultCalledCount >= 1 }

        XCTAssertEqual(mockAuth.lockVaultCalledCount, 1)
        XCTAssertTrue(mockVault.clearVaultCalled)
    }

    // MARK: - 1.4 lockVault() creates a new unlockVM from the stored account

    func testLockVault_createsUnlockVM() async throws {
        mockAuth.stubbedStoredAccount = stubAccount
        sut.screen = .vault
        sut.unlockVM = nil

        sut.lockVault()
        try await waitUntil { self.sut.unlockVM != nil }

        XCTAssertNotNil(sut.unlockVM)
    }

    // MARK: - 1.5 lockVault() falls back to .login when storedAccount() returns nil

    func testLockVault_fallsBackToLogin_whenNoStoredAccount() async throws {
        mockAuth.stubbedStoredAccount = nil
        sut.screen = .vault

        sut.lockVault()
        try await waitUntil { if case .login = self.sut.screen { return true }; return false }

        guard case .login = sut.screen else {
            return XCTFail("Expected .login, got \(sut.screen)")
        }
    }

    // MARK: - lockVault() works from .syncing state

    func testLockVault_worksFromSyncing() async throws {
        mockAuth.stubbedStoredAccount = stubAccount
        sut.screen = .syncing(message: "Syncing…")

        sut.lockVault()
        try await waitUntil { if case .unlock = self.sut.screen { return true }; return false }

        guard case .unlock = sut.screen else {
            return XCTFail("Expected .unlock, got \(sut.screen)")
        }
    }
}

// MARK: - Mock Dependencies

@MainActor
final class MockRootDependencies: RootViewModelDependencies {
    /// Replaceable so copy-code tests can inject a deterministic generator.
    var generateTOTPCode: any GenerateTOTPCodeUseCase = UnusedGenerateTOTPCode()
    let authRepo: any AuthRepository
    let vaultRepo: any VaultRepository
    let vaultKeyCache = VaultKeyCache()
    let orgKeyCache   = OrgKeyCache()
    /// Nil: a single-account setup, as before several accounts were supported.
    var directory: (any AccountDirectory)?
    var accountDirectory: (any AccountDirectory)? { directory }

    private let mockLoginUseCase = MockLoginUseCase()
    private let mockSyncUseCase = MockSyncUseCase()
    private let mockVault: MockVaultRepository

    init(auth: MockAuthRepository, vault: MockVaultRepository) {
        self.authRepo = auth
        self.vaultRepo = vault
        self.mockVault = vault
    }

    func makeLoginViewModel() -> LoginViewModel {
        LoginViewModel(loginUseCase: mockLoginUseCase)
    }

    func makeUnlockViewModel(account: Account) -> UnlockViewModel {
        UnlockViewModel(auth: authRepo as! MockAuthRepository, sync: mockSyncUseCase, account: account)
    }

    func makeVaultBrowserViewModel() -> VaultBrowserViewModel {
        let syncRepo = MockSyncTimestampRepository(storedDate: nil)
        return VaultBrowserViewModel(
            vault:           mockVault,
            search:          StubSearchUseCase(),
            delete:          StubDeleteUseCase(),
            permanentDelete: StubPermanentDeleteUseCase(),
            restore:         StubRestoreUseCase(),
            createFolder:     StubCreateFolder(),
            renameFolder:     StubRenameFolder(),
            deleteFolder:     StubDeleteFolder(),
            moveItem:         StubMoveItem(),
            createCollection: StubCreateCollection(),
            renameCollection: StubRenameCollection(),
            deleteCollection: StubDeleteCollection(),
            syncTimestamp:    syncRepo,
            getLastSyncDate:  GetLastSyncDateUseCaseImpl(repository: syncRepo)
        )
    }

    func makeSyncTimestampDependencies(for email: String) -> (repository: any SyncTimestampRepository, useCase: any GetLastSyncDateUseCase) {
        let repo = MockSyncTimestampRepository(storedDate: nil)
        return (repo, GetLastSyncDateUseCaseImpl(repository: repo))
    }
}

// Minimal stubs for VaultBrowserViewModel dependencies.
@MainActor private final class StubSearchUseCase: SearchVaultUseCase {
    func execute(query: String, in selection: SidebarSelection) throws -> [VaultItem] { [] }
}
@MainActor private final class StubDeleteUseCase: DeleteVaultItemUseCase {
    func execute(id: String) async throws {}
}
@MainActor private final class StubPermanentDeleteUseCase: PermanentDeleteVaultItemUseCase {
    func execute(id: String) async throws {}
}
@MainActor private final class StubRestoreUseCase: RestoreVaultItemUseCase {
    func execute(id: String) async throws {}
}
@MainActor private struct StubCreateFolder: CreateFolderUseCase {
    func execute(name: String) async throws -> Folder { Folder(id: "stub", name: name) }
}
@MainActor private struct StubRenameFolder: RenameFolderUseCase {
    func execute(id: String, name: String) async throws -> Folder { Folder(id: id, name: name) }
}
@MainActor private struct StubDeleteFolder: DeleteFolderUseCase {
    func execute(id: String) async throws {}
}
@MainActor private struct StubMoveItem: MoveItemToFolderUseCase {
    func execute(itemId: String, folderId: String?) async throws {}
    func execute(itemIds: [String], folderId: String?) async throws {}
}
@MainActor private struct StubCreateCollection: CreateCollectionUseCase {
    func execute(name: String, organizationId: String) async throws -> OrgCollection {
        OrgCollection(id: "stub", organizationId: organizationId, name: name)
    }
}
@MainActor private struct StubRenameCollection: RenameCollectionUseCase {
    func execute(collectionId: String, name: String, organizationId: String) async throws -> OrgCollection {
        OrgCollection(id: collectionId, organizationId: organizationId, name: name)
    }
}
@MainActor private struct StubDeleteCollection: DeleteCollectionUseCase {
    func execute(collectionId: String, organizationId: String) async throws {}
}

/// Default generator for tests that never generate a code.
private struct UnusedGenerateTOTPCode: GenerateTOTPCodeUseCase {
    func execute(seed: String, at date: Date) async throws -> TOTPCode {
        throw TOTPError.invalidSecret
    }
}

/// Two accounts: `before` is active until the auth mock reports a sign-out, then `after`.
@MainActor
final class FakeAccountDirectory: AccountDirectory {
    private let auth: MockAuthRepository
    private let before: String
    private let after: String
    init(auth: MockAuthRepository, before: String, after: String) {
        self.auth = auth; self.before = before; self.after = after
    }
    func accounts() -> [AccountSummary] {
        [after].map { AccountSummary(id: $0, email: "\($0)@example.net", name: nil, serverHost: "vault.example.com") }
    }
    var activeAccountID: String? { auth.signOutCalled ? after : before }
    var isAddingAccount: Bool { false }
    func switchAccount(to id: String) async throws {}
    func beginAddingAccount() async {}
    func cancelAddingAccount() async {}
    func signOut(accountID: String) async throws {}
}
