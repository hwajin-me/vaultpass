import XCTest
@testable import VaultPass

/// Fixture runs (`--ui-test…`) never reach the user's real data.
///
/// Regression: a `--ui-test-locked` run used the real stores. Its sign-in form showed the real
/// server and email, macOS AutoFill filled the saved master password, and the sign-in went to
/// the real server from a Debug build.
@MainActor
final class FixtureIsolationTests: XCTestCase {
    /// Fixture folders this test made; each run gets its own under the temporary directory.
    private var folders: [URL] = []

    override func tearDown() async throws {
        for folder in folders where FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        folders = []
        try await super.tearDown()
    }

    private func makeFixtureStores() -> AppContainer.Stores {
        let stores = AppContainer.makeStores(isolated: true)
        if let directory = stores.directory { folders.append(directory) }
        return stores
    }

    func testEveryFixtureArgumentIsRecognized() {
        for argument in ["--ui-test-vault", "--ui-test-locked", "--ui-test-large", "--ui-testing"] {
            XCTAssertTrue(FixtureIsolation.isFixture(arguments: ["VaultPass", argument]), argument)
        }
        XCTAssertFalse(FixtureIsolation.isFixture(arguments: ["VaultPass", "-NSDocumentRevisionsDebugMode", "YES"]))
    }

    func testFixtureContainerUsesInMemoryKeychainAndThrowawayDefaults() throws {
        let stores = makeFixtureStores()

        XCTAssertTrue(stores.keychain is EphemeralKeychain, "fixture keychain must be in memory")
        XCTAssertFalse(stores.keychain is KeychainServiceImpl)
        XCTAssertTrue(stores.biometricKeychain is FixtureBiometricKeychain)
        XCTAssertFalse(stores.defaults === UserDefaults.standard, "fixture defaults must not be .standard")
        XCTAssertTrue(stores.defaults is InMemoryDefaults, "fixture defaults must never reach disk or the App Group")
        XCTAssertTrue(stores.defaults === FixtureIsolation.defaults, "AppDefaults.store and the container must agree")
        XCTAssertTrue(stores.settings is InMemorySettingsStore, "fixture settings must not reach iCloud")
        XCTAssertTrue(stores.identities is FixtureCredentialIdentities, "fixture items must not enter the AutoFill index")
    }

    /// Fix: opening the demo replaced the icon services and clipboard policy of the real vault.
    func testTheDemoLeavesTheSharedServicesOfTheRealVaultAlone() {
        final class Loader: MetadataIconLoading {
            func load(_ url: URL) async -> Data? { nil }
            func fetch(_ url: URL) async throws -> Data { throw MetadataIconError.unavailable }
        }
        let service = AttachmentIconService.shared
        let previous = (service.urlLoader, service.upload, SecretClipboard.shared.policy)
        defer { service.urlLoader = previous.0 }
        let loader = Loader()
        service.urlLoader = loader
        let demo = AppContainer(isolated: true)
        XCTAssertTrue(service.urlLoader as AnyObject === loader)
        XCTAssertTrue(service.upload as AnyObject? === previous.1 as AnyObject?)
        XCTAssertEqual(SecretClipboard.shared.policy, previous.2)
        withExtendedLifetime(demo) {}
    }

    func testAnIsolatedIconLoaderNeverDownloads() async {
        do {
            _ = try await MetadataIconLoader(refusesNetwork: true).fetch(URL(string: "https://example.com/icon.png")!)
            XCTFail("must be refused")
        } catch { XCTAssertEqual(error as? MetadataIconError, .unavailable) }
    }

    func testEachDemoHasPreferencesOfItsOwn() {
        let first = FixtureIsolation.isolatedDefaults(forDemo: true), second = FixtureIsolation.isolatedDefaults(forDemo: true)
        XCTAssertTrue(first is InMemoryDefaults)
        XCTAssertFalse(first === second, "nothing carries over from an earlier demo")
        XCTAssertFalse(first === FixtureIsolation.defaults)
    }

    func testFixtureFilesStayInOneTemporaryFolder() throws {
        let stores = makeFixtureStores()
        let directory = try XCTUnwrap(stores.directory)
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.path
        XCTAssertTrue(directory.standardizedFileURL.path.hasPrefix(temporary))
        XCTAssertTrue(try stores.itemHistory.directory.path.hasPrefix(directory.path))
        XCTAssertTrue(stores.scratch.root.path.hasPrefix(directory.path))
        // A fresh folder per run: nothing an earlier fixture or the real app left is read.
        let next = makeFixtureStores()
        XCTAssertNotEqual(next.directory, directory)
    }

    func testFixtureKeychainKeepsValuesInMemory() throws {
        let stores = makeFixtureStores()
        try stores.keychain.write(data: Data("fixture".utf8), key: "fixture-key")
        XCTAssertEqual(try stores.keychain.read(key: "fixture-key"), Data("fixture".utf8))
        // A second fixture container starts empty: nothing was persisted.
        let next = makeFixtureStores()
        XCTAssertThrowsError(try next.keychain.read(key: "fixture-key"))
    }

    func testFixtureNetworkRefusesEveryRequest() async throws {
        let stores = makeFixtureStores()
        let session = try XCTUnwrap(stores.network)
        let first = try XCTUnwrap(session.configuration.protocolClasses?.first)
        XCTAssertTrue(first == RefusingURLProtocol.self)
        let url = try XCTUnwrap(URL(string: "https://vault.example.com/identity/connect/token"))
        do {
            _ = try await session.data(from: url)
            XCTFail("A fixture request went out")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
    }

    func testFixtureApplePasswordsTransfersAreRefused() async {
        let exchange = FixtureCredentialExchange()
        do {
            _ = try await exchange.send(items: [], expectedGeneration: 0)
            XCTFail("A fixture export reached Apple Passwords")
        } catch {
            XCTAssertEqual(error as? FixtureRunError, .unavailable)
        }
        do {
            _ = try await exchange.receive(token: UUID())
            XCTFail("A fixture import reached Apple Passwords")
        } catch {
            XCTAssertEqual(error as? FixtureRunError, .unavailable)
        }
    }
}
