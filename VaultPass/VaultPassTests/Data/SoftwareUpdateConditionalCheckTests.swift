#if !APP_STORE
import XCTest
import os
@testable import VaultPass

/// Answers GitHub release requests without a network and records what was sent.
private nonisolated final class ReleaseServer: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (status: Int, headers: [String: String], body: Data)

    private struct State {
        var handler: Handler?
        var requests: [URLRequest] = []
    }
    private static let state = OSAllocatedUnfairLock(uncheckedState: State())

    static var handler: Handler? {
        get { state.withLockUnchecked { $0.handler } }
        set { state.withLockUnchecked { $0.handler = newValue } }
    }
    static var requests: [URLRequest] { state.withLockUnchecked { $0.requests } }
    static func reset() { state.withLockUnchecked { $0 = State() } }

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReleaseServer.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.state.withLockUnchecked { state -> Handler? in
            state.requests.append(request)
            return state.handler
        }
        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let answer: (status: Int, headers: [String: String], body: Data)
        do { answer = try handler(request) }
        catch {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1",
                                             headerFields: answer.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Conditional requests, rate limits and release selection of `GitHubSoftwareUpdateService.check`.
/// No real network: every request is answered by `ReleaseServer`.
final class SoftwareUpdateConditionalCheckTests: XCTestCase {

    private let current = SemanticVersion(major: 1, minor: 0, patch: 4)
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private static let digest = String(repeating: "0f", count: 32)

    override func setUp() {
        super.setUp()
        ReleaseServer.reset()
    }

    override func tearDown() {
        ReleaseServer.reset()
        super.tearDown()
    }

    private func makeService(defaults: UserDefaults = AppDefaults.ephemeral()) -> GitHubSoftwareUpdateService {
        let now = now
        return GitHubSoftwareUpdateService(session: ReleaseServer.makeSession(), teamIdentifier: "TEAMID1234",
                                           installationSource: .direct, cache: UpdateResponseCache(defaults: defaults),
                                           now: { now })
    }

    private static func release(_ tag: String, prerelease: Bool = false) -> [String: Any] {
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return ["tag_name": tag, "draft": false, "prerelease": prerelease, "body": "Notes for \(tag)",
                "html_url": "https://github.com/hwajin-me/vaultpass/releases/tag/\(tag)",
                "assets": [["name": "VaultPass-\(version).zip", "size": 1000, "digest": "sha256:" + digest,
                            "browser_download_url": "https://github.com/hwajin-me/vaultpass/releases/download/\(tag)/VaultPass-\(version).zip"]]]
    }

    private static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    func testETagIsSentAndA304ReusesTheStoredRelease() async throws {
        let body = Self.json(Self.release("v1.1.0"))
        ReleaseServer.handler = { request in
            request.value(forHTTPHeaderField: "If-None-Match") == "\"r1\""
                ? (304, ["ETag": "\"r1\""], Data())
                : (200, ["ETag": "\"r1\"", "Content-Type": "application/json"], body)
        }
        let service = makeService()
        let first = try await service.check(current: current, includePrereleases: false)
        let second = try await service.check(current: current, includePrereleases: false)
        XCTAssertEqual(first, second, "the 304 answer reuses the stored release")
        guard case .available(let update) = second else { return XCTFail("expected an update, got \(second)") }
        XCTAssertEqual(update.version, SemanticVersion(major: 1, minor: 1, patch: 0))
        XCTAssertEqual(update.archiveDigest, Self.digest)

        let requests = ReleaseServer.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "If-None-Match"))
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "If-None-Match"), "\"r1\"")
        for request in requests {
            XCTAssertEqual(request.url, SoftwareUpdatePolicy.stableManifestURL)
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "VaultPass/1.0.4", "a generic agent only")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        }
    }

    func testManifestSuccessUsesCustomDomain() async throws {
        ReleaseServer.handler = { _ in (200, [:], Self.json(Self.release("v1.1.0"))) }
        _ = try await makeService().check(current: current, includePrereleases: false)
        XCTAssertEqual(ReleaseServer.requests.map(\.url), [SoftwareUpdatePolicy.stableManifestURL])
    }

    func testCustomFeedFailuresFallBackToCDN() async throws {
        for failure in [0, 404, 500, 200] {
            ReleaseServer.reset()
            ReleaseServer.handler = { request in
                if request.url == SoftwareUpdatePolicy.stableManifestURL {
                    if failure == 0 { throw URLError(.cannotFindHost) }
                    return (failure, [:], Data("invalid JSON".utf8))
                }
                return (200, [:], Self.json(Self.release("v1.1.0")))
            }
            let result = try await makeService().check(current: current, includePrereleases: false)
            guard case .available = result else { return XCTFail("expected CDN release") }
            XCTAssertEqual(ReleaseServer.requests.map(\.url),
                           [SoftwareUpdatePolicy.stableManifestURL, SoftwareUpdatePolicy.releaseManifestURL])
        }
    }

    func testCustomFeedCannotAuthorizeNonGitHubArchive() async {
        var release = Self.release("v1.1.0")
        var assets = release["assets"] as! [[String: Any]]
        assets[0]["browser_download_url"] = "https://vaultpass.myong.us/VaultPass-1.1.0.zip"
        release["assets"] = assets
        let body = Self.json(release)
        ReleaseServer.handler = { _ in (200, [:], body) }
        do {
            _ = try await makeService().check(current: current, includePrereleases: false)
            XCTFail("untrusted archive")
        } catch { XCTAssertEqual(error as? UpdateError, .noArchive) }
        XCTAssertEqual(ReleaseServer.requests.count, 2, "validation failure falls back")
    }

    func testCacheDoesNotReuseAnotherURLsETagOrBody() async throws {
        let defaults = AppDefaults.ephemeral()
        let cache = UpdateResponseCache(defaults: defaults)
        cache.store(StoredReleaseResponse(url: SoftwareUpdatePolicy.releaseManifestURL.absoluteString,
                                         etag: "cdn", body: Self.json(Self.release("v9.0.0"))))
        ReleaseServer.handler = { request in
            if request.url == SoftwareUpdatePolicy.stableManifestURL {
                XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
                return (304, [:], Data())
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "cdn")
            return (304, [:], Data())
        }
        let result = try await makeService(defaults: defaults).check(current: current, includePrereleases: false)
        guard case .available(let update) = result else { return XCTFail("expected cached CDN release") }
        XCTAssertEqual(update.version.description, "9.0.0")
    }

    func testGitHubBackoffDoesNotBlockCustomFeed() async throws {
        let defaults = AppDefaults.ephemeral()
        UpdateResponseCache(defaults: defaults).retryAfter = now.addingTimeInterval(3600)
        ReleaseServer.handler = { _ in (200, [:], Self.json(Self.release("v1.1.0"))) }
        _ = try await makeService(defaults: defaults).check(current: current, includePrereleases: false)
        XCTAssertEqual(ReleaseServer.requests.map(\.url), [SoftwareUpdatePolicy.stableManifestURL])
    }

    func testManifest404FallsBackOnceToAPI() async throws {
        ReleaseServer.handler = { request in
            request.url != SoftwareUpdatePolicy.latestReleaseURL
                ? (404, [:], Data()) : (200, [:], Self.json(Self.release("v1.1.0")))
        }
        _ = try await makeService().check(current: current, includePrereleases: false)
        XCTAssertEqual(ReleaseServer.requests.map(\.url),
                       [SoftwareUpdatePolicy.stableManifestURL, SoftwareUpdatePolicy.releaseManifestURL, SoftwareUpdatePolicy.latestReleaseURL])
    }

    func testManifestAndAPIBoth404StopAfterOneFallback() async throws {
        ReleaseServer.handler = { _ in (404, [:], Data()) }
        let result = try await makeService().check(current: current, includePrereleases: false)
        XCTAssertEqual(result, .noReleasePublished)
        XCTAssertEqual(ReleaseServer.requests.count, 3)
    }

    func testStableManifestRejectsDraftPrereleaseAndMalformedTag() async throws {
        var draft = Self.release("v1.1.0")
        draft["draft"] = true
        for release in [draft, Self.release("v1.1.0", prerelease: true), Self.release("invalid")] {
            let body = Self.json(release)
            ReleaseServer.handler = { _ in (200, [:], body) }
            let result = try await makeService().check(current: current, includePrereleases: false)
            XCTAssertEqual(result, .noReleasePublished)
        }
    }

    func testRepositoryURLsAndRedirectHosts() {
        let repo = SoftwareUpdatePolicy.repository
        XCTAssertEqual(SoftwareUpdatePolicy.stableManifestURL.absoluteString,
                       "https://raw.githubusercontent.com/hwajin-me/homebrew-tap/main/updates/vaultpass.json")
        XCTAssertEqual(SoftwareUpdatePolicy.latestReleaseURL.absoluteString,
                       "https://api.github.com/repos/\(repo)/releases/latest")
        XCTAssertEqual(SoftwareUpdatePolicy.releasesListURL.absoluteString,
                       "https://api.github.com/repos/\(repo)/releases?per_page=20")
        for host in ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"] {
            XCTAssertTrue(SoftwareUpdatePolicy.isTrustedDownloadURL(URL(string: "https://\(host)/asset")))
        }
        XCTAssertFalse(SoftwareUpdatePolicy.isTrustedDownloadURL(URL(string: "https://example.com/asset")))
    }

    func testA304WithoutAStoredReleaseIsAnError() async {
        ReleaseServer.handler = { _ in (304, [:], Data()) }
        do {
            _ = try await makeService().check(current: current, includePrereleases: false)
            XCTFail("nothing to reuse")
        } catch {
            XCTAssertEqual(error as? UpdateError, .invalidResponse)
        }
    }

    func testRateLimitStoresTheDeadlineAndSkipsTheNetworkUntilThen() async {
        let reset = now.addingTimeInterval(3600)
        ReleaseServer.handler = { request in
            if request.url == SoftwareUpdatePolicy.stableManifestURL { return (404, [:], Data()) }
            return (403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": String(Int(reset.timeIntervalSince1970))], Data())
        }
        let defaults = AppDefaults.ephemeral()
        for attempt in 1...2 {
            do {
                _ = try await makeService(defaults: defaults).check(current: current, includePrereleases: false)
                XCTFail("attempt \(attempt) should be rate-limited")
            } catch {
                XCTAssertEqual(error as? UpdateError, .rateLimited(until: reset), "attempt \(attempt)")
            }
        }
        XCTAssertEqual(ReleaseServer.requests.count, 3, "custom feed remains reachable during GitHub backoff")
    }

    func testPrereleasesAreOfferedOnlyWhenOptedIn() async throws {
        let list = Self.json([Self.release("v1.2.0-beta.1", prerelease: true), Self.release("v1.1.0")])
        let latest = Self.json(Self.release("v1.1.0"))
        ReleaseServer.handler = { request in
            request.url == SoftwareUpdatePolicy.stableManifestURL ? (200, [:], latest) : (200, [:], list)
        }
        let service = makeService()
        let final = try await service.check(current: current, includePrereleases: false)
        guard case .available(let release) = final else { return XCTFail("expected 1.1.0") }
        XCTAssertEqual(release.version.description, "1.1.0")

        let opted = try await service.check(current: current, includePrereleases: true)
        XCTAssertEqual(ReleaseServer.requests.last?.url, SoftwareUpdatePolicy.releasesListURL)
        guard case .available(let beta) = opted else { return XCTFail("expected the beta") }
        XCTAssertEqual(beta.version.description, "1.2.0-beta.1")
        XCTAssertEqual(beta.archiveURL.lastPathComponent, "VaultPass-1.2.0-beta.1.zip")
    }

    func testPrereleaseTagCountsAsPrereleaseEvenIfNotFlagged() async throws {
        // GitHub's flag says final, the tag says release candidate: the tag wins.
        let latest = Self.json(Self.release("v1.3.0-rc.1", prerelease: false))
        ReleaseServer.handler = { _ in (200, [:], latest) }
        let result = try await makeService().check(current: current, includePrereleases: false)
        XCTAssertEqual(result, .noReleasePublished)
    }

    func testMalformedTagsAreNeverOffered() async throws {
        let list = Self.json([Self.release("release-2"), Self.release("v1.1"), Self.release("v1.1.0")])
        let stable = Self.json(Self.release("v1.0.4"))
        ReleaseServer.handler = { request in
            request.url == SoftwareUpdatePolicy.releasesListURL ? (200, [:], list) : (200, [:], stable)
        }
        let result = try await makeService().check(current: current, includePrereleases: true)
        XCTAssertEqual(ReleaseServer.requests.map(\.url),
                       [SoftwareUpdatePolicy.stableManifestURL, SoftwareUpdatePolicy.releasesListURL])
        guard case .available(let update) = result else { return XCTFail("expected 1.1.0, got \(result)") }
        XCTAssertEqual(update.version.description, "1.1.0", "only the well-formed tag")
    }
}

#endif
