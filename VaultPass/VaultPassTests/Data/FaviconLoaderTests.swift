import XCTest
import AppKit
import os
@testable import VaultPass

/// Favicon privacy and resource limits. Unrun when written (no build allowed in the worker).
final class FaviconLoaderTests: XCTestCase {
    /// Every URL the stub saw, so a test can prove where requests did (not) go.
    private let requested = OSAllocatedUnfairLock<[URL]>(initialState: [])

    override func tearDown() async throws {
        StubURLProtocol.reset()
        try await super.tearDown()
    }

    private func pngBytes() -> Data {
        // 1×1 transparent PNG.
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!
    }

    private func makeLoader(body: Data? = nil) -> FaviconLoader {
        let payload = body ?? pngBytes()
        let requested = self.requested
        StubURLProtocol.requestHandler = { request, _ in
            if let url = request.url { requested.withLock { $0.append(url) } }
            return (200, payload)
        }
        return FaviconLoader(session: StubURLProtocol.makeSession())
    }

    // MARK: - Which icon service

    func testSelfHostedServerUsesItsOwnIconServiceNeverBitwardenNet() async {
        let loader = makeLoader()
        await loader.setServer(ServerEnvironment(base: URL(string: "https://vault.example.org")!))
        let image = await loader.favicon(for: "github.com")
        XCTAssertNotNil(image)
        let urls = requested.withLock { $0 }
        XCTAssertEqual(urls.map(\.absoluteString), ["https://vault.example.org/icons/github.com/icon.png"])
        XCTAssertFalse(urls.contains { $0.host?.hasSuffix("bitwarden.net") == true },
                       "Host names of saved sites must not go to a third party")
    }

    func testIconsOverrideWins() {
        var environment = ServerEnvironment(base: URL(string: "https://vault.example.org")!)
        environment.overrides = ServerURLOverrides(icons: URL(string: "https://icons.example.org")!)
        XCTAssertEqual(FaviconLoader.iconsBase(for: environment)?.absoluteString, "https://icons.example.org")
    }

    func testBitwardenCloudUsesBitwardenIconService() {
        XCTAssertEqual(FaviconLoader.iconsBase(for: ServerEnvironment(base: URL(string: "https://vault.bitwarden.com")!))?
            .absoluteString, "https://icons.bitwarden.net")
        XCTAssertEqual(FaviconLoader.iconsBase(for: ServerEnvironment(base: URL(string: "https://vault.bitwarden.eu")!))?
            .absoluteString, "https://icons.bitwarden.eu")
    }

    func testPlainHTTPServerGetsNoIconRequests() {
        XCTAssertNil(FaviconLoader.iconsBase(for: ServerEnvironment(base: URL(string: "http://nas.lan:8080")!)),
                     "Host names would cross the network unencrypted")
    }

    func testNoServerMeansNoRequest() async {
        let loader = makeLoader()
        let image = await loader.favicon(for: "github.com")
        XCTAssertNil(image)
        XCTAssertTrue(requested.withLock { $0 }.isEmpty)
    }

    func testPrivateOrAddressHostsAreNeverAskedFor() async {
        let loader = makeLoader()
        await loader.setServer(ServerEnvironment(base: URL(string: "https://vault.example.org")!))
        for domain in ["192.168.1.1", "10.0.0.1", "::1", "localhost", "printer.local", "intranet", "nas.home.arpa"] {
            let image = await loader.favicon(for: domain)
            XCTAssertNil(image, domain)
        }
        XCTAssertTrue(requested.withLock { $0 }.isEmpty)
    }

    func testServerChangeClearsCaches() async {
        let loader = makeLoader()
        await loader.setServer(ServerEnvironment(base: URL(string: "https://one.example.org")!))
        _ = await loader.favicon(for: "github.com")
        _ = await loader.favicon(for: "github.com")   // cached
        await loader.setServer(ServerEnvironment(base: URL(string: "https://two.example.org")!))
        _ = await loader.favicon(for: "github.com")
        XCTAssertEqual(requested.withLock { $0 }.map { $0.host ?? "" }, ["one.example.org", "two.example.org"])
        await loader.setServer(nil)
        let afterSignOut = await loader.favicon(for: "github.com")
        XCTAssertNil(afterSignOut, "Nothing cached survives sign-out, and nothing is requested without a server")
    }

    // MARK: - Decoding

    /// A large icon is decoded off the actor at display size only (64 px), and the loader
    /// hands out a ready NSImage of half that in points (2x).
    func testLargeIconIsDecodedAtDisplaySize() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 256,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let thumbnail = try XCTUnwrap(FaviconLoader.thumbnail(png))
        XCTAssertEqual(thumbnail.width, FaviconLoader.thumbnailPixels)
        XCTAssertEqual(thumbnail.height, FaviconLoader.thumbnailPixels / 2)

        let loader = makeLoader(body: png)
        await loader.setServer(ServerEnvironment(base: URL(string: "https://vault.example.org")!))
        let loaded = await loader.favicon(for: "wide.example.com")
        let image = try XCTUnwrap(loaded)
        XCTAssertEqual(image.size, NSSize(width: FaviconLoader.thumbnailPixels / 2, height: FaviconLoader.thumbnailPixels / 4))
        let again = await loader.favicon(for: "wide.example.com")
        XCTAssertTrue(again === image, "served from the cache")
        XCTAssertEqual(requested.withLock { $0 }.count, 1)
    }

    func testUndecodableBodyIsRememberedAsMissing() async {
        let loader = makeLoader(body: Data("not an image".utf8))
        await loader.setServer(ServerEnvironment(base: URL(string: "https://vault.example.org")!))
        let first = await loader.favicon(for: "broken.example.com")
        let second = await loader.favicon(for: "broken.example.com")
        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(requested.withLock { $0 }.count, 1, "a missing icon is not requested again")
    }

    // MARK: - Limits

    func testOversizedBodyWithoutContentLengthIsRefused() async {
        let loader = makeLoader(body: Data(count: FaviconLoader.maximumBytes + 1))
        await loader.setServer(ServerEnvironment(base: URL(string: "https://vault.example.org")!))
        let image = await loader.favicon(for: "big.example.com")
        XCTAssertNil(image)
    }

    func testGateLimitsParallelFetchesAndDropsTheOldestWaiter() async {
        let gate = FaviconFetchGate(limit: 2, queueLimit: 1)
        let first = await gate.acquire()
        let second = await gate.acquire()
        XCTAssertTrue(first && second)
        let third = Task { await gate.acquire() }
        try? await Task.sleep(for: .milliseconds(50))
        let fourth = Task { await gate.acquire() }
        try? await Task.sleep(for: .milliseconds(50))
        let thirdResult = await third.value
        XCTAssertFalse(thirdResult, "With the queue full, the oldest waiting row gives way to the newest")
        await gate.release()
        let fourthResult = await fourth.value
        XCTAssertTrue(fourthResult)
        let running = await gate.running
        XCTAssertEqual(running, 2)
    }

    func testGateCancelAllReleasesWaiters() async {
        let gate = FaviconFetchGate(limit: 1, queueLimit: 4)
        _ = await gate.acquire()
        let waiting = Task { await gate.acquire() }
        try? await Task.sleep(for: .milliseconds(50))
        await gate.cancelAll()
        let result = await waiting.value
        XCTAssertFalse(result)
    }
}

extension FaviconLoaderTests {
    func testFastScrollCancelsMissAndReturningRowUsesMemory() async {
        let loader = makeLoader()
        await loader.setServer(ServerEnvironment(base: URL(string: "https://vault.example.org")!))
        let flick = Task { await loader.favicon(for: "example.org", deferMiss: true) }
        flick.cancel()
        _ = await flick.value
        XCTAssertTrue(requested.withLock { $0.isEmpty })
        let initial = await loader.favicon(for: "example.org", deferMiss: true)
        let cached = await loader.favicon(for: "example.org", deferMiss: true)
        XCTAssertNotNil(initial)
        XCTAssertTrue(initial === cached)
        XCTAssertEqual(requested.withLock { $0.count }, 1)
    }
}

extension FaviconLoaderTests {
    func testIconSessionStoresNoHTTPResponsesOnDisk() {
        XCTAssertNil(FaviconLoader.defaultSession.configuration.urlCache)
    }
}
