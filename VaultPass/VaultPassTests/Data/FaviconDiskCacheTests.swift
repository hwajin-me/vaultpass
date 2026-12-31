import XCTest
@testable import VaultPass

/// The encrypted icon cache: icons survive a relaunch, files name no site, and sign-out
/// leaves nothing behind.
final class FaviconDiskCacheTests: XCTestCase {
    private var directory: URL!
    private let keychain = EphemeralKeychain()

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("icons-" + UUID().uuidString, isDirectory: true)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }

    private func makeCache() -> FaviconDiskCache { FaviconDiskCache(keychain: keychain, directory: directory) }
    private let png = Data("a small icon".utf8)
    private let server = "https://vault.example.org/icons"

    func testPickerReadsCachedWebsiteWithoutCaseOrPathMismatch() {
        makeCache().write(png, host: "github.com", server: server)
        let picker = makeCache()
        XCTAssertEqual(picker.readWebsite(host: "GitHub.COM.", server: server)?.data, png)
        XCTAssertNil(picker.readWebsite(host: "github.com", server: "https://other.example/icons"))
    }

    func testAnIconSurvivesANewInstance() {
        makeCache().write(png, host: "github.com", server: server)
        XCTAssertEqual(makeCache().read(host: "github.com", server: server)?.data, png, "a relaunch reads the saved icon")
    }

    func testFilesNameNoSiteAndHoldNoPlainIcon() throws {
        makeCache().write(png, host: "github.com", server: server)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.count, 1)
        XCTAssertFalse(files[0].contains("github"), "the file name must not reveal the site")
        let stored = try Data(contentsOf: directory.appendingPathComponent(files[0]))
        XCTAssertNil(stored.range(of: png), "the icon is stored sealed")
    }

    func testAnIconBelongsToItsServerAndHost() {
        let cache = makeCache()
        cache.write(png, host: "github.com", server: server)
        XCTAssertNil(cache.read(host: "github.com", server: "https://other.example/icons"))
        XCTAssertNil(cache.read(host: "gitlab.com", server: server))
    }

    func testClearRemovesEveryFileAndTheKey() throws {
        let cache = makeCache()
        cache.write(png, host: "github.com", server: server)
        cache.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertThrowsError(try keychain.read(key: FaviconDiskCache.keychainKey))
        XCTAssertNil(makeCache().read(host: "github.com", server: server))
    }

    func testAWriteBegunBeforeSignOutLeavesNothing() throws {
        let cache = makeCache()
        let epoch = cache.currentEpoch
        cache.clear()
        cache.write(png, host: "github.com", server: server, epoch: epoch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "no file after sign-out")
        XCTAssertThrowsError(try keychain.read(key: FaviconDiskCache.keychainKey), "and no new key")
    }

    /// Fix: an icon older than its lifetime was deleted before a new one had arrived, so it
    /// disappeared whenever the download failed.
    func testAnOldIconStaysAndIsMarkedStale() {
        let cache = makeCache()
        cache.write(png, host: "github.com", server: server)
        let later = Date().addingTimeInterval(FaviconDiskCache.lifetime + 60)
        XCTAssertEqual(cache.read(host: "github.com", server: server, now: later), .init(data: png, isStale: true))
        XCTAssertEqual(cache.read(host: "github.com", server: server), .init(data: png, isStale: false))
    }

    func testTheOldestIconsGoFirstBeyondTheLimit() throws {
        let cache = makeCache()
        cache.write(png, host: "old.example", server: server)
        let old = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: old.path)
        cache.write(png, host: "new.example", server: server)
        cache.performMaintenance(limit: png.count + 40)
        XCTAssertNil(cache.read(host: "old.example", server: server))
        XCTAssertNotNil(cache.read(host: "new.example", server: server))
    }

    func testReducedCopiesOfEarlierReleasesAreRemoved() throws {
        let legacy = directory.appendingPathComponent("legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        FaviconDiskCache(keychain: keychain, directory: directory.appendingPathComponent("new"), legacyDirectory: legacy).performMaintenance()
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testNothingIsReadBeforeAKeyExists() {
        XCTAssertNil(makeCache().read(host: "github.com", server: server))
        XCTAssertThrowsError(try keychain.read(key: FaviconDiskCache.keychainKey), "reading creates no key")
    }
}

/// When the loader keeps or deletes the saved icons.
final class FaviconLoaderDiskLifecycleTests: XCTestCase {
    private let server = ServerEnvironment(base: URL(string: "https://vault.example.org")!)

    private func makeDisk() -> (FaviconDiskCache, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("icons-" + UUID().uuidString, isDirectory: true)
        return (FaviconDiskCache(keychain: EphemeralKeychain(), directory: directory), directory)
    }

    private func seed(_ disk: FaviconDiskCache) -> String {
        let base = FaviconLoader.iconsBase(for: server)!.absoluteString
        disk.write(Data("icon".utf8), host: "github.com", server: base)
        return base
    }

    func testTheFirstServerOfALaunchAndALockKeepTheSavedIcons() async {
        let (disk, directory) = makeDisk()
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = seed(disk)
        let loader = FaviconLoader(disk: disk)
        await loader.setServer(server)
        await loader.clearCache()
        XCTAssertNotNil(disk.read(host: "github.com", server: base), "a launch and a lock keep the icons")
    }

    func testSignOutAndAnotherServerDeleteThem() async {
        let (disk, directory) = makeDisk()
        defer { try? FileManager.default.removeItem(at: directory) }
        var base = seed(disk)
        let loader = FaviconLoader(disk: disk)
        await loader.setServer(server)
        await loader.setServer(ServerEnvironment(base: URL(string: "https://other.example.org")!))
        XCTAssertNil(disk.read(host: "github.com", server: base), "another server deletes them")
        base = seed(disk)
        await loader.clearSavedIcons()
        XCTAssertNil(disk.read(host: "github.com", server: base), "sign-out deletes them")
    }
}
