import XCTest
@testable import VaultPass

/// Local username generation, preferences, and the forwarded-alias use case's checks.
@MainActor
final class UsernameGeneratorTests: XCTestCase {
    private let provider = MockRandomnessProvider()

    // MARK: Plus-addressed and catch-all

    func testPlusAddressedAddsAnEightCharacterTag() throws {
        let address = try UsernameGenerator.plusAddressed("alex@Example.COM", provider: provider)
        let parts = address.split(separator: "@")
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[1], "example.com")
        let local = parts[0].split(separator: "+")
        XCTAssertEqual(local.first, "alex")
        XCTAssertEqual(local.last?.count, UsernameGenerator.tagLength)
        XCTAssertTrue(local.last?.allSatisfy { UsernameGenerator.tagAlphabet.contains($0) } ?? false)
    }

    func testPlusAddressedReplacesAnExistingTag() throws {
        let address = try UsernameGenerator.plusAddressed("alex+shop@example.com", provider: provider)
        XCTAssertTrue(address.hasPrefix("alex+"))
        XCTAssertEqual(address.filter { $0 == "+" }.count, 1, "Tags are not stacked")
    }

    func testPlusAddressedRefusesSomethingThatIsNotAnAddress() {
        for text in ["", "alex", "alex@", "@example.com", "alex@localhost", "a@b@c.com"] {
            XCTAssertThrowsError(try UsernameGenerator.plusAddressed(text, provider: provider), text) {
                XCTAssertEqual($0 as? UsernameGenerator.Problem, .invalidEmail)
            }
        }
    }

    func testCatchAllMakesARandomAddressAtTheDomain() throws {
        let address = try UsernameGenerator.catchAll(domain: " @Example.com ", provider: provider)
        XCTAssertTrue(address.hasSuffix("@example.com"))
        XCTAssertEqual(address.split(separator: "@").first?.count, UsernameGenerator.tagLength)
        XCTAssertThrowsError(try UsernameGenerator.catchAll(domain: "example", provider: provider))
    }

    func testRandomWordOptions() throws {
        let word = try UsernameGenerator.randomWord(capitalize: true, includeNumber: true, words: ["harbor"], provider: provider)
        XCTAssertTrue(word.hasPrefix("Harbor"))
        XCTAssertEqual(word.count, "Harbor".count + 4)
        XCTAssertTrue(word.suffix(4).allSatisfy(\.isNumber))
        XCTAssertEqual(try UsernameGenerator.randomWord(capitalize: false, includeNumber: false, words: ["harbor"],
                                                        provider: provider), "harbor")
        let symbol = try UsernameGenerator.randomWord(capitalize: false, includeNumber: false, includeSymbol: true,
                                                      words: ["harbor"], provider: CryptographicRandomnessProvider())
        XCTAssertTrue(symbol.hasPrefix("harbor") && symbol.count == 7)
        XCTAssertTrue(PasswordGenerator.symbolChars.contains(try XCTUnwrap(symbol.last)))
        XCTAssertThrowsError(try UsernameGenerator.randomWord(capitalize: false, includeNumber: false, words: [],
                                                              provider: provider))
    }

    // MARK: Preferences

    func testPreferencesRoundTripWithoutTheToken() {
        let defaults = InMemoryDefaults()
        var preferences = UsernameGeneratorPreferences()
        preferences.plusAddressEmail = "alex@example.com"
        preferences.forwarder = .addyIO
        preferences.forwarderDomain = "anonaddy.me"
        preferences.save(to: defaults)
        XCTAssertEqual(UsernameGeneratorPreferences.load(from: defaults), preferences)
        XCTAssertFalse(defaults.dictionaryRepresentation().values.contains { ($0 as? String)?.contains("tok") == true })
    }

    // MARK: Forwarded alias use case

    private nonisolated final class Tokens: ForwarderTokenStore, @unchecked Sendable {
        var stored: [EmailForwarderService: String] = [:]
        func token(for service: EmailForwarderService) throws -> String? { stored[service] }
        func setToken(_ token: String, for service: EmailForwarderService) throws { stored[service] = token }
    }

    private nonisolated final class Client: EmailForwarderClient, @unchecked Sendable {
        var received: ForwarderRequest?
        func createAlias(_ request: ForwarderRequest) async throws -> String {
            received = request
            return "alias@example.net"
        }
    }

    func testUseCaseChecksSettingsBeforeCallingTheService() async {
        let tokens = Tokens()
        let client = Client()
        let generator = ForwardedAliasGenerator(clients: [.addyIO: client, .simpleLogin: client], tokens: tokens)
        var preferences = UsernameGeneratorPreferences()

        await assertError(.noServiceChosen) { try await generator.execute(preferences: preferences, website: nil) }
        preferences.forwarder = .addyIO
        await assertError(.missingToken(.addyIO)) { try await generator.execute(preferences: preferences, website: nil) }
        tokens.stored[.addyIO] = "  tok  "
        await assertError(.missingDomain(.addyIO)) { try await generator.execute(preferences: preferences, website: nil) }
        preferences.forwarderDomain = "anonaddy.me"
        preferences.forwarderServer = "http://plain.example"
        await assertError(.invalidServer(.addyIO)) { try await generator.execute(preferences: preferences, website: nil) }
        XCTAssertNil(client.received, "Nothing is sent before the settings are complete")

        preferences.forwarderServer = "https://addy.example.org"
        let alias = try? await generator.execute(preferences: preferences, website: "shop.example")
        XCTAssertEqual(alias, "alias@example.net")
        XCTAssertEqual(client.received, ForwarderRequest(service: .addyIO, token: "tok", domain: "anonaddy.me",
                                                         serverURL: URL(string: "https://addy.example.org"),
                                                         website: "shop.example"))
    }

    private func assertError(_ expected: ForwarderError, _ body: () async throws -> String,
                             file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ForwarderError, expected, file: file, line: line)
        }
    }
}
