import XCTest
@testable import VaultPass

final class SafariFillTests: XCTestCase {
    private func request(_ changes: [String: Any] = [:]) throws -> SafariFillRequest {
        var value: [String: Any] = ["version": 1, "action": "summaries", "origin": "https://shop.test", "topOrigin": "https://shop.test", "kind": "card", "confirmHTTP": false, "confirmFrame": false]
        value.merge(changes) { _, new in new }
        return try SafariFillRequest.decode(JSONSerialization.data(withJSONObject: value))
    }
    func testOTPOriginAndSeedEligibility() throws {
        XCTAssertNoThrow(try request(["kind": "otp"]))
        XCTAssertThrowsError(try request(["kind": "otp", "origin": "http://shop.test", "topOrigin": "http://shop.test", "confirmHTTP": true]))
        XCTAssertThrowsError(try request(["kind": "otp", "origin": "https://frame.test", "confirmFrame": true]))
        XCTAssertNoThrow(try request(["kind": "otp", "origin": "http://localhost", "topOrigin": "http://localhost"]))
        XCTAssertTrue(LoginContent(username: nil, password: nil, uris: [], totp: "JBSWY3DPEHPK3PXP", notes: nil, customFields: []).hasUsableOneTimeCode)
        XCTAssertFalse(LoginContent(username: nil, password: nil, uris: [], totp: "!", notes: nil, customFields: []).hasUsableOneTimeCode)
    }
    func testProtocolRejectsUnknownMessagesAndOversize() throws {
        XCTAssertNoThrow(try request())
        for change: [String: Any] in [["version": 2], ["action": "unlock"], ["unexpected": true], ["kind": "secret"], ["action": "fill"], ["confirmHTTP": "yes"]] {
            XCTAssertThrowsError(try request(change))
        }
        XCTAssertThrowsError(try SafariFillRequest.decode(Data(repeating: 32, count: 8193)))
    }
    func testOriginPolicy() throws {
        for origin in ["https://user@shop.test", "https://shop.test/path", "file:///tmp", "https://shop.test?x=1"] {
            XCTAssertThrowsError(try request(["origin": origin]))
        }
        // Listing over HTTP names items to the extension only; filling needs the confirmation.
        XCTAssertNoThrow(try request(["origin": "http://shop.test", "topOrigin": "http://shop.test"]))
        XCTAssertThrowsError(try request(["action": "fill", "itemID": "card", "origin": "http://shop.test", "topOrigin": "http://shop.test"]))
        XCTAssertNoThrow(try request(["action": "fill", "itemID": "card", "origin": "http://shop.test", "topOrigin": "http://shop.test", "confirmHTTP": true]))
        XCTAssertThrowsError(try request(["origin": "https://evil.test"]))
        XCTAssertNoThrow(try request(["origin": "https://pay.test", "confirmFrame": true]))
        XCTAssertThrowsError(try request(["origin": "https://pay.test", "kind": "identity", "confirmFrame": true]))
    }
    func testSummaryRedactionAndRepromptExclusion() throws {
        let card = CardContent(cardholderName: "Private Holder", brand: "Visa", number: "4111111111111111", expMonth: "12", expYear: "2030", code: "789", notes: nil, customFields: [])
        func item(_ reprompt: Int) -> VaultItem { VaultItem(id: "card", name: "Personal card", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(), content: .card(card), reprompt: reprompt) }
        let data = try JSONEncoder().encode(SafariFillProjection.summary(item(0)))
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("1111"))
        XCTAssertFalse(json.contains("411111")); XCTAssertFalse(json.contains("789")); XCTAssertFalse(json.contains("Private Holder"))
        XCTAssertTrue(SafariFillProjection.eligible(item(0), request: try request()))
        XCTAssertFalse(SafariFillProjection.eligible(item(1), request: try request()))
        XCTAssertTrue(SafariFillProjection.fields(item(1)).isEmpty)
    }
    func testHTTPPolicy() throws {
        XCTAssertThrowsError(try request(["kind": "login", "origin": "http://shop.test", "topOrigin": "http://shop.test"]))
        XCTAssertThrowsError(try request(["kind": "identity", "action": "fill", "itemID": "i", "origin": "http://shop.test", "topOrigin": "http://shop.test"]))
        XCTAssertThrowsError(try request(["kind": "login", "origin": "http://shop.test", "topOrigin": "http://shop.test", "confirmHTTP": true]))
        XCTAssertNoThrow(try request(["kind": "login", "origin": "http://localhost", "topOrigin": "http://localhost"]))
        XCTAssertNoThrow(try request(["kind": "identity", "origin": "http://shop.test", "topOrigin": "http://shop.test", "confirmHTTP": true]))
    }
    func testCardNameAndBrandProjection() {
        let card = CardContent(cardholderName: "Alice Example", brand: "Visa", number: "4111", expMonth: "03", expYear: "2029", code: "123", notes: nil, customFields: [])
        let item = VaultItem(id: "card", name: "Card", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(), content: .card(card), reprompt: 0)
        let fields = SafariFillProjection.fields(item)
        XCTAssertEqual(fields["cc-given-name"], "Alice")
        XCTAssertEqual(fields["cc-family-name"], "Example")
        XCTAssertEqual(fields["cc-type"], "Visa")
    }
    func testIdentitySensitiveFieldsRequireSeparateProjection() throws {
        let identity = IdentityContent(title: nil, firstName: "Alice", middleName: nil, lastName: "Example", address1: "1 Main", address2: "Unit 2", address3: nil, city: "Town", state: "CA", postalCode: "12345", country: "US", company: "Company", email: "a@example.test", phone: "123", ssn: "private-ssn", username: "alice", passportNumber: "private-passport", licenseNumber: "private-license", notes: nil, customFields: [])
        let item = VaultItem(id: "identity", name: "Person", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(), content: .identity(identity), reprompt: 0)
        let ordinary = SafariFillProjection.fields(item)
        XCTAssertEqual(ordinary["username"], "alice")
        XCTAssertEqual(ordinary["street-address"], "1 Main\nUnit 2")
        for (kind, value) in [("passport-number", "private-passport"), ("license-number", "private-license"), ("ssn", "private-ssn")] {
            XCTAssertNil(ordinary[kind])
            XCTAssertEqual(SafariFillProjection.fields(item, kind: kind), [kind: value])
            XCTAssertTrue(SafariFillProjection.eligible(item, request: try request(["kind": kind])))
            XCTAssertThrowsError(try request(["kind": kind, "origin": "https://frame.test", "confirmFrame": true]))
        }
    }
    func testLoginProjectionDoesNotExportSeedAndMatchesOrigin() throws {
        let login = LoginContent(username: "alice", password: "secret", uris: [.init(uri: "https://shop.test", matchType: .host)], totp: "PRIVATE-SEED", notes: nil, customFields: [])
        let item = VaultItem(id: "login", name: "Login", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(), content: .login(login), reprompt: 0)
        XCTAssertEqual(SafariFillProjection.fields(item), ["username": "alice", "current-password": "secret"])
        XCTAssertTrue(SafariFillProjection.eligible(item, request: try request(["kind": "login"])))
        XCTAssertFalse(SafariFillProjection.eligible(item, request: try request(["kind": "login", "origin": "https://other.test", "topOrigin": "https://other.test"])))
    }
    func testSensitiveKindsRequireConfirmationOnFillOnly() throws {
        for kind in ["passport-number", "license-number", "ssn"] {
            XCTAssertNoThrow(try request(["kind": kind]))
            XCTAssertThrowsError(try request(["kind": kind, "action": "fill", "itemID": "x", "requestID": "r"]))
            XCTAssertThrowsError(try request(["kind": kind, "action": "fill", "itemID": "x", "requestID": "r", "confirmSensitive": false]))
            XCTAssertNoThrow(try request(["kind": kind, "action": "fill", "itemID": "x", "requestID": "r", "confirmSensitive": true]))
        }
        XCTAssertNoThrow(try request(["action": "fill", "itemID": "x", "requestID": "r"]))
    }

    func testDocumentTemplatesFillOnlyTheirOwnNumber() throws {
        func document(_ template: ItemTemplate, _ values: [String: String], license: String? = nil) -> VaultItem {
            let content = IdentityContent(title: nil, firstName: "Ji", middleName: nil, lastName: "Kim", address1: nil, address2: nil, address3: nil,
                                          city: nil, state: nil, postalCode: nil, country: nil, company: nil, email: nil, phone: nil,
                                          ssn: nil, username: nil, passportNumber: nil, licenseNumber: license, notes: nil,
                                          customFields: template.serialize(values))
            return VaultItem(id: template.rawValue, name: "Doc", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(),
                             content: .identity(content))
        }
        func eligible(_ item: VaultItem, _ kind: String) throws -> Bool { SafariFillProjection.eligible(item, request: try request(["kind": kind])) }
        let kinds = ["passport-number", "license-number", "ssn", "kr-rrn", "jp-my-number", "jp-residence-card"]

        let card = document(.krResidentRegistrationCard, ["residentNumber": "900101-1234567", "issuedOn": "2020-01-02"])
        XCTAssertEqual(SafariFillProjection.fields(card, kind: "kr-rrn"), ["kr-rrn": "9001011", "document-issued": "2020-01-02"])
        for kind in kinds { XCTAssertEqual(try eligible(card, kind), kind == "kr-rrn", kind) }
        XCTAssertNil(SafariFillProjection.fields(card)["kr-rrn"], "an ordinary identity fill carries no national number")

        let license = document(.krDriversLicense, ["residentNumber": "900101-1234567", "serial": "A1B2C3", "expiry": "2030-12-31", "issuedOn": "2021-01-01"],
                               license: "11-22-333333-44")
        XCTAssertEqual(SafariFillProjection.fields(license, kind: "license-number"),
                       ["license-number": "11-22-333333-44", "kr-license-serial": "A1B2C3", "document-expiry": "2030-12-31", "document-issued": "2021-01-01"])
        // One national number per fill: the RRN on a licence comes without the licence's dates.
        XCTAssertEqual(SafariFillProjection.fields(license, kind: "kr-rrn"), ["kr-rrn": "9001011"])

        let myNumber = document(.jpMyNumberCard, ["individualNumber": "123456789012", "expiry": "2031-04-01"])
        XCTAssertEqual(SafariFillProjection.fields(myNumber, kind: "jp-my-number"), ["jp-my-number": "123456789012", "document-expiry": "2031-04-01"])
        for kind in kinds { XCTAssertEqual(try eligible(myNumber, kind), kind == "jp-my-number", kind) }

        // Listed only when the number is there.
        let noNumber = document(.jpResidenceCard, ["expiry": "2027-01-01"])
        XCTAssertFalse(try eligible(noNumber, "jp-residence-card"))
        XCTAssertTrue(SafariFillProjection.fields(noNumber, kind: "jp-residence-card").isEmpty)
        let residence = document(.jpResidenceCard, ["cardNumber": "AB12345678CD", "expiry": "2027-01-01"])
        XCTAssertEqual(SafariFillProjection.fields(residence, kind: "jp-residence-card"), ["jp-residence-card": "AB12345678CD", "document-expiry": "2027-01-01"])

        // Every document fill needs the popup's named confirmation.
        for kind in ["kr-rrn", "jp-my-number", "jp-residence-card"] {
            XCTAssertThrowsError(try request(["kind": kind, "action": "fill", "itemID": "x", "requestID": "r"]))
            XCTAssertNoThrow(try request(["kind": kind, "action": "fill", "itemID": "x", "requestID": "r", "confirmSensitive": true]))
            XCTAssertThrowsError(try request(["kind": kind, "origin": "https://frame.test", "confirmFrame": true]))
        }
    }

    func testIdentityProjectionCoversNativeFieldsAndTemplates() {
        let person = IdentityContent(title: "Dr", firstName: "Alice", middleName: nil, lastName: "Example", address1: "1 Main", address2: nil, address3: nil,
                                     city: "Town", state: "CA", postalCode: "12345", country: "US", company: nil, email: "a@example.test", phone: "555",
                                     ssn: nil, username: nil, passportNumber: nil, licenseNumber: nil, notes: nil,
                                     customFields: ItemTemplate.person.serialize([:]))
        let item = VaultItem(id: "person", name: "Me", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(), content: .identity(person))
        let fields = SafariFillProjection.fields(item)
        XCTAssertEqual(fields["honorific-prefix"], "Dr")
        XCTAssertEqual(fields["name"], "Alice Example")
        XCTAssertEqual(fields["street-address"], "1 Main")
        XCTAssertEqual(fields["address-level2"], "Town")
        XCTAssertNil(fields["passport-number"])
        XCTAssertEqual(SafariFillProjection.summary(item).subtitle, "Alice Example · a@example.test")
        for kind in ["passport-number", "license-number", "ssn"] {
            XCTAssertTrue(SafariFillProjection.fields(item, kind: kind).isEmpty, kind)
        }
    }

    func testLoginSummaryShowsUsernameAndEmailProjection() throws {
        let login = LoginContent(username: "alice@example.test", password: "secret", uris: [.init(uri: "https://shop.test", matchType: .host)],
                                 totp: "JBSWY3DPEHPK3PXP", notes: nil, customFields: [])
        let item = VaultItem(id: "login", name: "Shop", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(), content: .login(login))
        let summary = SafariFillProjection.summary(item)
        XCTAssertEqual(summary.subtitle, "alice@example.test")
        XCTAssertTrue(summary.otp)
        XCTAssertEqual(SafariFillProjection.fields(item)["email"], "alice@example.test")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(summary), as: UTF8.self).contains("JBSWY3DPEHPK3PXP"))
    }

    func testPhonePartsOnlyWhenTheNumberCarriesItsCallingCode() {
        let korean = SafariFillProjection.phoneFields("+82 10-1234-5678", country: nil)
        XCTAssertEqual(korean["tel-country-code"], "+82")
        XCTAssertEqual(korean["tel-national"], "01012345678")
        XCTAssertEqual(korean["tel-subscriber"], "1012345678")
        XCTAssertEqual(korean["tel-e164"], "+821012345678")
        XCTAssertEqual(korean["tel-region"], "KR")
        // Stored without a calling code: no country is guessed, even from the identity's country.
        let local = SafariFillProjection.phoneFields("010-1234-5678", country: "KR")
        XCTAssertEqual(local, ["tel-national": "01012345678"])
        // +1 is shared; the identity's own country picks the region, and NANP parts are split.
        let canada = SafariFillProjection.phoneFields("+1 (613) 555-0100 ext. 7", country: "ca")
        XCTAssertEqual(canada["tel-region"], "CA")
        XCTAssertEqual(canada["tel-area-code"], "613")
        XCTAssertEqual(canada["tel-local-prefix"], "555")
        XCTAssertEqual(canada["tel-local-suffix"], "0100")
        XCTAssertEqual(canada["tel-extension"], "7")
        XCTAssertNil(SafariFillProjection.phoneFields("+1 613 555 0100", country: "KR")["tel-region"])
        XCTAssertTrue(SafariFillProjection.phoneFields("call me", country: nil).isEmpty)
        let identity = IdentityContent(title: nil, firstName: nil, middleName: nil, lastName: nil, address1: nil, address2: nil, address3: nil,
                                       city: nil, state: nil, postalCode: nil, country: nil, company: nil, email: nil, phone: "+44 20 7946 0958",
                                       ssn: nil, username: nil, passportNumber: nil, licenseNumber: nil, notes: nil, customFields: [])
        let fields = SafariFillProjection.fields(VaultItem(id: "i", name: "I", isFavorite: false, isDeleted: false, creationDate: Date(),
                                                           revisionDate: Date(), content: .identity(identity)))
        XCTAssertEqual(fields["tel"], "+44 20 7946 0958", "The stored form is kept for single boxes")
        XCTAssertEqual(fields["tel-national"], "02079460958")
        XCTAssertNil(fields["tel-region"], "+44 is shared by GB, GG, IM and JE")
    }
}
