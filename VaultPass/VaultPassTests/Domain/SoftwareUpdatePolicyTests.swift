#if !APP_STORE
import XCTest
@testable import VaultPass

final class SoftwareUpdatePolicyTests: XCTestCase {

    func testSemanticVersionParsesTagsAndShortForms() {
        XCTAssertEqual(SemanticVersion("v1.2.3"), SemanticVersion(major: 1, minor: 2, patch: 3))
        XCTAssertEqual(SemanticVersion("1.2"), SemanticVersion(major: 1, minor: 2, patch: 0))
        XCTAssertEqual(SemanticVersion(" 2 "), SemanticVersion(major: 2, minor: 0, patch: 0))
        XCTAssertEqual(SemanticVersion("1.0.0")?.description, "1.0.0")
    }

    func testSemanticVersionRejectsPrereleasesAndJunk() {
        for text in ["1.0.0-beta", "1.0.0+5", "1..0", "", "v", "1.2.3.4", "a.b.c", "1.-1.0", "１.0.0"] {
            XCTAssertNil(SemanticVersion(text), text)
        }
    }

    func testSemanticVersionComparesNumerically() throws {
        XCTAssertLessThan(try XCTUnwrap(SemanticVersion("1.9.0")), try XCTUnwrap(SemanticVersion("1.10.0")))
        XCTAssertLessThan(try XCTUnwrap(SemanticVersion("1.0.9")), try XCTUnwrap(SemanticVersion("1.1")))
        XCTAssertFalse(try XCTUnwrap(SemanticVersion("2.0.0")) < XCTUnwrap(SemanticVersion("v2")))
    }

    func testOnlyHTTPSGitHubHostsAreTrusted() {
        let trusted = ["https://github.com/o/r/releases/download/v1/VaultPass-1.0.0.zip",
                       "https://objects.githubusercontent.com/x",
                       "https://release-assets.githubusercontent.com/x"]
        for text in trusted { XCTAssertTrue(SoftwareUpdatePolicy.isTrustedDownloadURL(URL(string: text)), text) }
        let untrusted = ["http://github.com/x", "https://github.com.evil.example/x", "https://evil.example/github.com",
                         "https://user:pass@github.com/x", "file:///tmp/VaultPass.zip"]
        for text in untrusted { XCTAssertFalse(SoftwareUpdatePolicy.isTrustedDownloadURL(URL(string: text)), text) }
        XCTAssertFalse(SoftwareUpdatePolicy.isTrustedDownloadURL(nil))
    }

    func testDailyScheduleUsesWallClock() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(SoftwareUpdatePolicy.isDue(lastCheck: nil, now: now))
        XCTAssertFalse(SoftwareUpdatePolicy.isDue(lastCheck: now.addingTimeInterval(-3600), now: now))
        XCTAssertTrue(SoftwareUpdatePolicy.isDue(lastCheck: now.addingTimeInterval(-86_400), now: now))
        // A clock set back must not postpone checks forever.
        XCTAssertTrue(SoftwareUpdatePolicy.isDue(lastCheck: now.addingTimeInterval(3600), now: now))
    }

    func testArchiveMustMatchReleaseVersion() throws {
        let version = try XCTUnwrap(SemanticVersion("1.2.0"))
        let url = URL(string: "https://github.com/a")!
        let assets: [(name: String, url: URL, size: Int)] = [("VaultPass-1.1.0.zip", url, 1), ("VaultPass.dmg", url, 2),
                                                              ("VaultPass-1.2.0.zip", url, 3)]
        XCTAssertEqual(SoftwareUpdatePolicy.archive(in: assets, version: version)?.size, 3)
        XCTAssertNil(SoftwareUpdatePolicy.archive(in: Array(assets.prefix(2)), version: version))
    }

    func testTeamIdentifierIsValidatedBeforeBuildingRequirement() {
        XCTAssertTrue(GitHubSoftwareUpdateService.isValidTeamIdentifier("TEAMID1234"))
        for value in [nil, "", "teamid1234", "TEAMID123", "TEAMID12345", "TEAM\"D1234", "TEAMID 234"] {
            XCTAssertFalse(GitHubSoftwareUpdateService.isValidTeamIdentifier(value), String(describing: value))
        }
        let requirement = GitHubSoftwareUpdateService.designatedRequirement(team: "TEAMID1234")
        XCTAssertTrue(requirement.contains("anchor apple generic"))
        XCTAssertTrue(requirement.contains("identifier \"us.myong.vaultpass\""))
        XCTAssertTrue(requirement.contains("certificate leaf[subject.OU] = \"TEAMID1234\""))
    }

    func testUnsignedBuildCannotVerifyDownloads() async throws {
        let service = GitHubSoftwareUpdateService(teamIdentifier: nil)
        XCTAssertFalse(service.canVerifyUpdates)
        let update = AvailableUpdate(version: SemanticVersion(major: 9, minor: 0, patch: 0), notes: "",
                                     archiveURL: URL(string: "https://github.com/a/VaultPass-9.0.0.zip")!,
                                     archiveSize: 1, releasePage: nil)
        do {
            _ = try await service.prepare(update, current: SemanticVersion(major: 1, minor: 0, patch: 0), progress: { _ in })
            XCTFail("An unsigned build must not download")
        } catch {
            XCTAssertEqual(error as? UpdateError, .unsignedBuild)
        }
        XCTAssertTrue(GitHubSoftwareUpdateService(teamIdentifier: "TEAMID1234").canVerifyUpdates)
    }
}

/// Archive claims are checked before `ditto` runs; saving never deletes before verifying.
final class SoftwareUpdateArchiveTests: XCTestCase {

    /// A central directory with the given entries, preceded by `prefix` bytes of "local" data.
    private func zip(_ entries: [(name: String, compressed: UInt32, uncompressed: UInt32)],
                     prefix: Int = 16, declaredEntries: Int? = nil) -> Data {
        func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)] }
        func le32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(value >> (8 * $0) & 0xFF) } }
        var directory: [UInt8] = []
        for entry in entries {
            let name = Array(entry.name.utf8)
            directory += le32(0x0201_4B50) + [UInt8](repeating: 0, count: 16)
            directory += le32(entry.compressed) + le32(entry.uncompressed)
            directory += le16(name.count) + le16(0) + le16(0) + [UInt8](repeating: 0, count: 12) + name
        }
        let count = declaredEntries ?? entries.count
        var end = le32(0x0605_4B50) + le16(0) + le16(0) + le16(count) + le16(count)
        end += le32(UInt32(directory.count)) + le32(UInt32(prefix)) + le16(0)
        return Data([UInt8](repeating: 0x41, count: prefix) + directory + end)
    }

    private func write(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ziptest-\(UUID().uuidString).zip")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testOrdinaryAppArchivePasses() throws {
        let url = try write(zip([("VaultPass.app/", 0, 0), ("VaultPass.app/Contents/MacOS/VaultPass", 3_000_000, 9_000_000),
                                 ("VaultPass.app/Contents/Frameworks/A.framework/Versions/Current", 1, 1)]))
        let summary = try ZipCentralDirectory.inspect(url)
        XCTAssertEqual(summary.entries, 3)
        XCTAssertEqual(summary.uncompressedBytes, 9_000_001)
    }

    func testBombsAreRefusedBeforeUnpacking() throws {
        let ratio = try write(zip([("VaultPass.app/zeros", 1_000, 200_000_000)]))
        XCTAssertThrowsError(try ZipCentralDirectory.inspect(ratio)) { XCTAssertEqual($0 as? UpdateError, .tooLarge) }
        let huge = try write(zip([("a", 300_000_000, 400_000_000), ("b", 300_000_000, 400_000_000)]))
        XCTAssertThrowsError(try ZipCentralDirectory.inspect(huge)) { XCTAssertEqual($0 as? UpdateError, .tooLarge) }
    }

    func testCraftedDirectoriesAreRefused() throws {
        for name in ["../evil", "/etc/x", "VaultPass.app/../../x", "a\\b"] {
            let url = try write(zip([(name, 1, 1)]))
            XCTAssertThrowsError(try ZipCentralDirectory.inspect(url), name)
        }
        let zip64 = try write(zip([("a", 0xFFFF_FFFF, 1)]))
        XCTAssertThrowsError(try ZipCentralDirectory.inspect(zip64))
        let lyingCount = try write(zip([("a", 1, 1)], declaredEntries: 2))
        XCTAssertThrowsError(try ZipCentralDirectory.inspect(lyingCount))
        let notZip = try write(Data(repeating: 7, count: 100))
        XCTAssertThrowsError(try ZipCentralDirectory.inspect(notZip))
    }

    func testPrivateFolderOnlyMatchesPreparedLayout() {
        let temporary = FileManager.default.temporaryDirectory
        let folder = temporary.appendingPathComponent("VaultPassUpdate-ABC", isDirectory: true)
        let app = folder.appendingPathComponent("Unpacked/VaultPass.app")
        XCTAssertEqual(GitHubSoftwareUpdateService.privateFolder(of: app)?.lastPathComponent, "VaultPassUpdate-ABC")
        XCTAssertNil(GitHubSoftwareUpdateService.privateFolder(of: temporary.appendingPathComponent("Other/Unpacked/VaultPass.app")))
        XCTAssertNil(GitHubSoftwareUpdateService.privateFolder(of: URL(fileURLWithPath: "/Applications/VaultPass.app")))
        XCTAssertNil(GitHubSoftwareUpdateService.privateFolder(of: folder.appendingPathComponent("Unpacked/VaultPass.txt")))
    }

    func testRejectedUpdateNeverTouchesExistingCopy() throws {
        let fileManager = FileManager.default
        let folder = fileManager.temporaryDirectory.appendingPathComponent("VaultPassUpdate-\(UUID().uuidString)")
        let fake = folder.appendingPathComponent("Unpacked/VaultPass.app/Contents", isDirectory: true)
        try fileManager.createDirectory(at: fake, withIntermediateDirectories: true)
        let existing = fileManager.temporaryDirectory.appendingPathComponent("existing-\(UUID().uuidString)/VaultPass.app")
        try fileManager.createDirectory(at: existing, withIntermediateDirectories: true)
        let marker = existing.appendingPathComponent("marker")
        try Data("old".utf8).write(to: marker)
        addTeardownBlock {
            try? fileManager.removeItem(at: folder)
            try? fileManager.removeItem(at: existing.deletingLastPathComponent())
        }
        let service = GitHubSoftwareUpdateService(teamIdentifier: "TEAMID1234")
        XCTAssertThrowsError(try service.save(fake.deletingLastPathComponent(), to: existing,
                                              current: SemanticVersion(major: 1, minor: 0, patch: 0))) {
            XCTAssertEqual($0 as? UpdateError, .signatureInvalid)
        }
        XCTAssertEqual(try Data(contentsOf: marker), Data("old".utf8), "the existing copy must survive")
        XCTAssertThrowsError(try service.save(fake.deletingLastPathComponent(), to: Bundle.main.bundleURL,
                                              current: SemanticVersion(major: 1, minor: 0, patch: 0))) {
            XCTAssertEqual($0 as? UpdateError, .wouldReplaceRunningApp)
        }
    }
    // MARK: - Homebrew

    func testHomebrewCommandUsesTheTapQualifiedCask() {
        XCTAssertEqual(SoftwareUpdatePolicy.homebrewUpgradeCommand,
                       "brew update && brew upgrade --cask hwajin-me/tap/vaultpass")
    }

    func testInstallationSourceFromCaskroomProbe() {
        let caskrooms = SoftwareUpdatePolicy.caskroomPaths
        XCTAssertEqual(caskrooms, ["/opt/homebrew/Caskroom/vaultpass", "/usr/local/Caskroom/vaultpass"])
        func source(_ results: [String: PathProbe], bundle: String = "/Applications/VaultPass.app") -> InstallationSource {
            SoftwareUpdatePolicy.installationSource(bundlePath: bundle) { results[$0] ?? .missing }
        }
        XCTAssertEqual(source([caskrooms[0]: .exists]), .homebrew)
        XCTAssertEqual(source([caskrooms[1]: .exists, caskrooms[0]: .denied]), .homebrew)
        XCTAssertEqual(source([:]), .direct, "both receipts provably absent")
        XCTAssertEqual(source([caskrooms[0]: .denied]), .unknown, "the sandbox hid one location")
        XCTAssertEqual(source([:], bundle: "/opt/homebrew/Caskroom/vaultpass/1.0.0/VaultPass.app"), .homebrew)
    }

    func testProbeDistinguishesMissingFromPresent() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(GitHubSoftwareUpdateService.probe(folder.path), .exists)
        XCTAssertEqual(GitHubSoftwareUpdateService.probe(folder.appendingPathComponent("none").path), .missing)
    }

    // MARK: - Atomic swap

    func testSwapExchangesTwoItemsAtomically() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("swap-\(UUID().uuidString)")
        let a = root.appendingPathComponent("A.app"), b = root.appendingPathComponent("B/B.app")
        try fileManager.createDirectory(at: a, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: b, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: a.appendingPathComponent("marker"))
        try Data("b".utf8).write(to: b.appendingPathComponent("marker"))
        addTeardownBlock { try? fileManager.removeItem(at: root) }

        try GitHubSoftwareUpdateService.swapItems(a, b)
        XCTAssertEqual(try Data(contentsOf: a.appendingPathComponent("marker")), Data("b".utf8))
        XCTAssertEqual(try Data(contentsOf: b.appendingPathComponent("marker")), Data("a".utf8))
        XCTAssertThrowsError(try GitHubSoftwareUpdateService.swapItems(a, root.appendingPathComponent("missing")))
        XCTAssertEqual(try Data(contentsOf: a.appendingPathComponent("marker")), Data("b".utf8), "a failed swap changes nothing")
    }
}

#endif
