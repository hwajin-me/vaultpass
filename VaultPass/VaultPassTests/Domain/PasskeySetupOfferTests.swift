import XCTest
@testable import VaultPass

/// "Set Up Passkey…": offered on every website, not only on sites known to support passkeys.
final class PasskeySetupOfferTests: XCTestCase {
    func testImportedIdentifierIsNotAWebsite() {
        let identifier = UUID().uuidString
        XCTAssertEqual(LoginLink.classify(identifier), .rejected)
        XCTAssertNil(PasskeySetupOffer.website(for: login([identifier])))
        XCTAssertNil(PasskeySetupOffer.website(for: login(["https://" + identifier])))
        XCTAssertEqual(PasskeySetupOffer.website(for: login([identifier, "example.org"])), "example.org")
    }

    private func login(_ uris: [String], passkey: Bool = false) -> LoginContent {
        LoginContent(username: "ann", password: "p", uris: uris.map { LoginURI(uri: $0, matchType: nil) },
                     totp: nil, notes: nil, customFields: [],
                     passkeys: passkey ? [PasskeySummary(rpId: "example.com", userName: nil, creationDate: nil)] : [])
    }

    func testAnyWebsiteGetsTheOffer() {
        XCTAssertEqual(PasskeySetupOffer.website(for: login(["https://news.example.net/login"])), "https://news.example.net/login")
        XCTAssertEqual(PasskeySetupOffer.website(for: login(["example.org"])), "example.org", "a bare host is a website")
    }

    func testTheFirstWebsiteIsUsedNotAnAppLink() {
        XCTAssertEqual(PasskeySetupOffer.website(for: login(["androidapp://com.example", "https://example.com"])), "https://example.com")
        XCTAssertNil(PasskeySetupOffer.website(for: login(["http://plain.example.com"])), "https only")
        XCTAssertEqual(PasskeySetupOffer.host(of: "example.org/login"), "example.org")
    }

    func testNoOfferWithAPasskeyOrWithoutAWebsite() {
        XCTAssertNil(PasskeySetupOffer.website(for: login(["https://example.com"], passkey: true)))
        XCTAssertNil(PasskeySetupOffer.website(for: login([])))
        XCTAssertNil(PasskeySetupOffer.website(for: login(["iosapp://com.example"])))
    }
}

/// Passkeys imported with another spelling of their site still match the request.
final class PasskeyRPIDTests: XCTestCase {
    func testSpellingsOfOneSiteMatch() {
        for stored in ["apple.com", "Apple.com", " apple.com ", "https://apple.com", "apple.com/", "apple.com."] {
            XCTAssertTrue(PasskeyRPID.matches(stored, "apple.com"), stored)
        }
    }

    func testOtherSitesAndEmptyValuesDoNot() {
        XCTAssertFalse(PasskeyRPID.matches("idmsa.apple.com", "apple.com"), "a subdomain is another RP")
        XCTAssertFalse(PasskeyRPID.matches("apple.com.evil.example", "apple.com"))
        XCTAssertFalse(PasskeyRPID.matches(nil, "apple.com"))
        XCTAssertFalse(PasskeyRPID.matches("", ""))
    }
}
