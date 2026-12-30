import XCTest
@testable import VaultPass

private nonisolated struct IntegrityTestLocation: EncryptedVaultCacheLocation { let directory: URL }

/// Snapshot authentication and rollback protection of the App Group offline cache, and
/// validation of the shared usage map. Temporary directories and an in-memory Keychain only.
final class OfflineCacheIntegrityTests: XCTestCase {
    private var directory: URL!
    private var keychain: EphemeralKeychain!
    private var cache: EncryptedVaultCache!
    private var file: URL { directory.appendingPathComponent(EncryptedVaultCache.fileName(for: "account")) }

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("Integrity-" + UUID().uuidString)
        keychain = EphemeralKeychain(defaultServerBinding: true)
        cache = EncryptedVaultCache(location: IntegrityTestLocation(directory: directory), keychain: keychain)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func snapshot(_ marker: String, reprompt: Int = 1) -> EncryptedVaultSnapshot {
        let payload = Data(#"{"profile":{"id":"account"},"ciphers":[{"id":"\#(marker)","reprompt":\#(reprompt)}]}"#.utf8)
        return EncryptedVaultSnapshot(authenticatedEnvelope: "2.envelope", accountID: "account",
                                      revisionDate: Date(timeIntervalSince1970: 1_000), payload: payload)
    }

    private func rewriteFile(_ change: (inout [String: Any]) -> Void) throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        change(&object)
        try JSONSerialization.data(withJSONObject: object).write(to: file)
    }

    func testFullWipeWaitsForSnapshotWriter() async throws {
        try await cache.write(snapshot("original"))
        let fd = open(directory.appendingPathComponent("snapshot.lock").path, O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let store = try XCTUnwrap(cache)
        let wipe = Task { try await store.wipe() }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        try await wipe.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testWrittenSnapshotVerifies() async throws {
        try await cache.write(snapshot("a"))
        let read = try await cache.read(accountID: "account")
        XCTAssertEqual(read?.payload, snapshot("a").payload)
        XCTAssertEqual(read?.integrity?.generation, 1)
    }

    func testEditedMetadataIsRejected() async throws {
        try await cache.write(snapshot("a", reprompt: 1))
        // Another process removes the re-prompt flag from the plaintext metadata.
        let unprotected = snapshot("a", reprompt: 0).payload.base64EncodedString()
        try rewriteFile { $0["payload"] = unprotected }
        let read = try await cache.read(accountID: "account")
        XCTAssertNil(read)
    }

    func testMissingTagAndOtherFieldsAreRejected() async throws {
        try await cache.write(snapshot("a"))
        try rewriteFile { $0["integrity"] = nil }
        var read = try await cache.read(accountID: "account")
        XCTAssertNil(read, "Unauthenticated files are never read")
        try await cache.write(snapshot("a"))
        try rewriteFile { $0["authenticatedEnvelope"] = "2.other" }
        read = try await cache.read(accountID: "account")
        XCTAssertNil(read)
    }

    func testRollbackToAnOlderValidSnapshotIsRejected() async throws {
        try await cache.write(snapshot("old"))
        let older = try Data(contentsOf: file)
        try await cache.write(snapshot("new"))
        try older.write(to: file)
        let read = try await cache.read(accountID: "account")
        XCTAssertNil(read)
    }

    func testCrashBetweenFileAndCounterStillReads() async throws {
        try await cache.write(snapshot("one"))
        try await cache.write(snapshot("two"))
        // As if the process died after writing file 2 but before storing counter 2.
        var one = UInt64(1).bigEndian
        try keychain.write(data: Data(bytes: &one, count: 8), key: EncryptedVaultCache.IntegrityKey.generation("account"))
        let read = try await cache.read(accountID: "account")
        XCTAssertEqual(read?.integrity?.generation, 2)
    }

    func testServerChangeAndSignOutInvalidateSnapshots() async throws {
        try keychain.write(data: Data("server-a".utf8), key: EncryptedVaultCache.IntegrityKey.server("account"))
        try await cache.write(snapshot("a"))
        try keychain.write(data: Data("server-b".utf8), key: EncryptedVaultCache.IntegrityKey.server("account"))
        var read = try await cache.read(accountID: "account")
        XCTAssertNil(read, "Bound to the server")

        try keychain.write(data: Data("server-a".utf8), key: EncryptedVaultCache.IntegrityKey.server("account"))
        let copy = try Data(contentsOf: file)
        try await cache.wipe()
        try copy.write(to: file)
        read = try await cache.read(accountID: "account")
        XCTAssertNil(read, "A copy from before sign-out no longer verifies")
    }

    func testMissingServerBindingKeepsTheOldFile() async throws {
        try await cache.write(snapshot("kept"))
        let before = try Data(contentsOf: file)
        let strict = EncryptedVaultCache(location: IntegrityTestLocation(directory: directory), keychain: EphemeralKeychain())
        do {
            try await strict.write(snapshot("new"))
            XCTFail("A snapshot is never signed without its server binding")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testKeychainErrorsAreNotReadAsGenerationZero() async throws {
        try await cache.write(snapshot("a"))
        let failing = FailingKeychain(base: keychain, failingKey: EncryptedVaultCache.IntegrityKey.generation("account"))
        let reader = EncryptedVaultCache(location: IntegrityTestLocation(directory: directory), keychain: failing)
        do {
            _ = try await reader.read(accountID: "account")
            XCTFail("An unreadable counter must not count as 0")
        } catch {}
        let before = try Data(contentsOf: file)
        do {
            try await reader.write(snapshot("b"))
            XCTFail("Writing must stop before touching the file")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testConcurrentWritersGetDistinctGenerations() async throws {
        let second = EncryptedVaultCache(location: IntegrityTestLocation(directory: directory), keychain: keychain)
        let first = cache!, one = snapshot("a"), two = snapshot("b")
        async let a: Void = first.write(one)
        async let b: Void = second.write(two)
        _ = try await (a, b)
        let read = try await cache.read(accountID: "account")
        XCTAssertEqual(read?.integrity?.generation, 2, "Serialised: the later writer used the next generation")
    }

    func testUsageMapIsValidatedOnRead() {
        let store = AppDefaults.ephemeral()
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        store.set(["good-id": 1_900_000_000.0, "future": now.timeIntervalSince1970 + 3_600,
                   "bad id/../": 1_900_000_000.0, "text": "yesterday"] as [String: Any], forKey: LoginUsage.key)
        XCTAssertEqual(LoginUsage.lastUsed(in: store, now: now), ["good-id": Date(timeIntervalSince1970: 1_900_000_000)])
        store.set("not a dictionary", forKey: LoginUsage.key)
        XCTAssertTrue(LoginUsage.lastUsed(in: store, now: now).isEmpty)
    }
}

/// Fails one key with an error other than "not found", like a locked or damaged Keychain.
private nonisolated final class FailingKeychain: KeychainService, @unchecked Sendable {
    private let base: any KeychainService
    private let failingKey: String
    init(base: any KeychainService, failingKey: String) { self.base = base; self.failingKey = failingKey }
    func read(key: String) throws -> Data {
        if key == failingKey { throw KeychainError.unexpectedStatus(-25308) }
        return try base.read(key: key)
    }
    func write(data: Data, key: String) throws { try base.write(data: data, key: key) }
    func delete(key: String) throws { try base.delete(key: key) }
}
