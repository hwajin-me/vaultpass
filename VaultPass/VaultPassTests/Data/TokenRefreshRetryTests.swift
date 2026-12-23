import os
import XCTest
@testable import VaultPass

/// Refresh-and-retry of `VaultPassAPIClientImpl` with the real `AuthRepositoryImpl` refresh:
/// a write refused with 401 is repeated once, everything else is never sent twice.
@MainActor
final class TokenRefreshRetryTests: XCTestCase {

    private struct Fixture {
        let client: VaultPassAPIClientImpl
        let auth: AuthRepositoryImpl
        let keychain: MockKeychainService
    }

    override func setUp() async throws {
        try await super.setUp()
        TokenServer.reset()
    }

    override func tearDown() async throws {
        TokenServer.reset()
        try await super.tearDown()
    }

    private func makeFixture() async -> Fixture {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TokenServer.self]
        let client = VaultPassAPIClientImpl(session: URLSession(configuration: configuration))
        let crypto = VaultPassCryptoServiceImpl()
        await crypto.unlockWith(keys: CryptoKeys(encryptionKey: Data(repeating: 1, count: 32),
                                                 macKey: Data(repeating: 2, count: 32)))
        let keychain = MockKeychainService()
        keychain.seed(key: KeychainKey.activeUserId, value: "account")
        keychain.seed(key: KeychainKey.user("account", "accessToken"), value: "old")
        keychain.seed(key: KeychainKey.user("account", "refreshToken"), value: "refresh-1")
        let auth = AuthRepositoryImpl(apiClient: client, crypto: crypto, keychain: keychain,
                                      biometricKeychain: MockBiometricKeychainService())
        await client.setBaseURL(URL(string: "https://vault.example.com")!)
        await client.setAccessToken("old")
        await client.setAuthorizationRefresher { [weak auth] rejected in
            guard let auth else { throw SyncError.sessionChanged }
            try await auth.refreshUnlockedSessionToken(rejected: rejected)
        }
        return Fixture(client: client, auth: auth, keychain: keychain)
    }

    func testBulkDeletionRoutesAndIDs() async throws {
        let fixture = await makeFixture()
        await fixture.client.setAccessToken("valid")
        for permanent in [false, true] {
            let sent = try await fixture.client.tryBulkDeleteCiphers(ids: ["a", "b"], permanent: permanent)
            XCTAssertTrue(sent)
        }
        XCTAssertEqual(TokenServer.snapshot.routes, ["PUT /api/ciphers/delete", "DELETE /api/ciphers"])
        for body in TokenServer.snapshot.payloads {
            XCTAssertEqual(try JSONDecoder().decode([String: [String]].self, from: body), ["ids": ["a", "b"]])
        }
    }

    func testBulkDeletionChecksEveryCipherBeforeSending() async {
        let fixture = await makeFixture()
        await fixture.client.setUntrustedOrganizations(["org"], cipherIDs: ["b"])
        let error = await failure {
            _ = try await fixture.client.tryBulkDeleteCiphers(ids: ["a", "b"], permanent: true)
        }
        XCTAssertEqual(error as? APIError, .organizationKeyChanged)
        XCTAssertTrue(TokenServer.snapshot.routes.isEmpty)
    }

    func testBulkDeletionFallsBackOnlyForUnsupportedRoutes() async throws {
        let fixture = await makeFixture()
        for status in [404, 405, 501, 403, 500] {
            TokenServer.update { $0.writeStatus = status }
            do {
                let sent = try await fixture.client.tryBulkDeleteCiphers(ids: ["a", "b"], permanent: false)
                XCTAssertFalse(sent)
                XCTAssertTrue([404, 405, 501].contains(status))
            } catch APIError.httpError(let code, _) {
                XCTAssertEqual(code, status)
                XCTAssertTrue([403, 500].contains(status))
            }
        }
        XCTAssertEqual(TokenServer.snapshot.writeTokens.count, 5)
    }

    private func failure(of operation: () async throws -> Void) async -> (any Error)? {
        do { try await operation(); return nil } catch { return error }
    }

    /// Waits until the server holds `count` refused requests.
    private func waitForHeldRequests(_ count: Int) async throws {
        for _ in 0..<500 {
            if TokenServer.snapshot.held.count >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The server did not receive \(count) request(s)")
    }

    func testConcurrentRejectedWritesShareOneRefreshAndRetryOnce() async throws {
        let fixture = await makeFixture()
        let client = fixture.client
        TokenServer.update { $0.holdsRejections = true }

        let first = Task { try await client.softDeleteCipher(id: "c1") }
        let second = Task { try await client.softDeleteCipher(id: "c2") }
        try await waitForHeldRequests(2)
        TokenServer.releaseHeldRequests()
        try await first.value
        try await second.value

        let server = TokenServer.snapshot
        XCTAssertEqual(server.usedRefreshTokens, ["refresh-1"])
        XCTAssertEqual(server.writeTokens.filter { $0 == "old" }.count, 2)
        XCTAssertEqual(server.writeTokens.filter { $0 == "new-1" }.count, 2)
        XCTAssertEqual(server.writeTokens.count, 4)
        let access = try fixture.keychain.read(key: KeychainKey.user("account", "accessToken"))
        let refresh = try fixture.keychain.read(key: KeychainKey.user("account", "refreshToken"))
        XCTAssertEqual(String(decoding: access, as: UTF8.self), "new-1")
        XCTAssertEqual(String(decoding: refresh, as: UTF8.self), "refresh-2")
    }

    /// A 401 that arrives after another caller finished the refresh must not refresh again:
    /// that would spend the rotated refresh token for nothing.
    func testLateRejectionReusesTheFinishedRefresh() async throws {
        let fixture = await makeFixture()
        try await fixture.auth.refreshUnlockedSessionToken(rejected: "old")
        try await fixture.auth.refreshUnlockedSessionToken(rejected: "old")
        XCTAssertEqual(TokenServer.snapshot.usedRefreshTokens, ["refresh-1"])
    }

    /// The server has already invalidated the old refresh token, so the new one must be used
    /// next time even when the keychain refused to store it.
    func testRotatedTokenSurvivesAFailedKeychainWrite() async throws {
        let fixture = await makeFixture()
        fixture.keychain.failsWrites = true
        try await fixture.auth.refreshSessionToken()
        fixture.keychain.failsWrites = false
        try await fixture.auth.refreshUnlockedSessionToken(rejected: "some newer token")
        let used = TokenServer.snapshot.usedRefreshTokens
        XCTAssertEqual(used.count, 2)
        XCTAssertEqual(used.first, "refresh-1")
        XCTAssertNotEqual(used.last, "refresh-1")
        let stored = String(decoding: try fixture.keychain.read(key: KeychainKey.user("account", "refreshToken")), as: UTF8.self)
        XCTAssertNotEqual(stored, "refresh-1")
    }

    func testSecondRejectionIsReportedWithoutALoop() async throws {
        let fixture = await makeFixture()
        TokenServer.update { $0.rejectsEveryToken = true }
        let error = await failure { try await fixture.client.softDeleteCipher(id: "c1") }
        guard case APIError.httpError(statusCode: 401, body: _)? = error else {
            return XCTFail("Expected the second 401, got \(String(describing: error))")
        }
        XCTAssertEqual(TokenServer.snapshot.writeTokens, ["old", "new-1"])
        XCTAssertEqual(TokenServer.snapshot.usedRefreshTokens.count, 1)
    }

    func testTimeoutIsNeitherRefreshedNorRepeated() async throws {
        let fixture = await makeFixture()
        TokenServer.update { $0.writeFailure = URLError(.timedOut) }
        let error = await failure { try await fixture.client.softDeleteCipher(id: "c1") }
        XCTAssertEqual((error as? URLError)?.code, .timedOut)
        XCTAssertEqual(TokenServer.snapshot.writeTokens, ["old"])
        XCTAssertTrue(TokenServer.snapshot.usedRefreshTokens.isEmpty)
    }

    func testRejectionAfterLockIsNotRefreshed() async throws {
        let fixture = await makeFixture()
        let client = fixture.client
        TokenServer.update { $0.holdsRejections = true }
        let write = Task { try await client.softDeleteCipher(id: "c1") }
        try await waitForHeldRequests(1)
        await fixture.auth.lockVault()
        TokenServer.releaseHeldRequests()
        let error = await failure { try await write.value }
        XCTAssertNotNil(error)
        XCTAssertEqual(TokenServer.snapshot.writeTokens, ["old"])
        XCTAssertTrue(TokenServer.snapshot.usedRefreshTokens.isEmpty)
    }

    func testRejectedRefreshTokenReportsTheExpiredSessionOnce() async throws {
        let fixture = await makeFixture()
        let reports = OSAllocatedUnfairLock(initialState: 0)
        await fixture.client.setSessionExpiredHandler { reports.withLock { $0 += 1 } }
        TokenServer.update { $0.rejectsRefreshToken = true }
        for _ in 0..<2 {
            let error = await failure { try await fixture.client.softDeleteCipher(id: "c1") }
            XCTAssertEqual(error as? SyncError, .unauthorized)
        }
        XCTAssertEqual(reports.withLock { $0 }, 1)
        // The write was never repeated, and the refused refresh did not trigger another one.
        XCTAssertEqual(TokenServer.snapshot.writeTokens, ["old", "old"])
        XCTAssertEqual(TokenServer.snapshot.usedRefreshTokens.count, 2)
    }
}

/// A server with rotating tokens: `old` is expired, every refresh issues `new-N` and `refresh-N+1`.
private nonisolated final class TokenServer: URLProtocol, @unchecked Sendable {

    private nonisolated enum Answer { case fail(URLError), hold, status(Int) }

    nonisolated struct State {
        var routes: [String] = []
        var payloads: [Data] = []
        var writeStatus: Int?
        var holdsRejections = false
        var rejectsEveryToken = false
        var rejectsRefreshToken = false
        var writeFailure: URLError?
        /// Bearer token of every write received, in order.
        var writeTokens: [String] = []
        var usedRefreshTokens: [String] = []
        var held: [TokenServer] = []
    }

    private static let state = OSAllocatedUnfairLock(uncheckedState: State())
    static var snapshot: State { state.withLockUnchecked { $0 } }
    static func reset() { state.withLockUnchecked { $0 = State() } }
    static func update(_ change: (inout State) -> Void) { state.withLockUnchecked { change(&$0) } }

    static func releaseHeldRequests() {
        let held = state.withLockUnchecked { state in
            state.holdsRejections = false
            defer { state.held = [] }
            return state.held
        }
        for request in held { request.respond(401, "{}") }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        if request.url?.path == "/identity/connect/token" { return refresh() }
        let token = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
        let answer: Answer = Self.state.withLockUnchecked { state in
            state.writeTokens.append(token)
            state.routes.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")")
            state.payloads.append(Self.body(of: request))
            if let status = state.writeStatus { return .status(status) }
            if let failure = state.writeFailure { return .fail(failure) }
            guard token == "old" || state.rejectsEveryToken else { return .status(200) }
            guard state.holdsRejections else { return .status(401) }
            state.held.append(self)
            return .hold
        }
        switch answer {
        case .fail(let error): client?.urlProtocol(self, didFailWithError: error)
        case .hold: break
        case .status(let status): respond(status, "{}")
        }
    }

    private func refresh() {
        let form = String(decoding: Self.body(of: request), as: UTF8.self)
        let used = form.split(separator: "&").first { $0.hasPrefix("refresh_token=") }?.dropFirst("refresh_token=".count) ?? ""
        let (rejected, count) = Self.state.withLockUnchecked { state in
            state.usedRefreshTokens.append(String(used))
            return (state.rejectsRefreshToken, state.usedRefreshTokens.count)
        }
        if rejected { return respond(400, #"{"error":"invalid_grant"}"#) }
        respond(200, """
            {"access_token":"new-\(count)","refresh_token":"refresh-\(count + 1)","token_type":"Bearer","expires_in":3600}
            """)
    }

    private func respond(_ status: Int, _ body: String) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
