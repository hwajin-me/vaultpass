import XCTest
@testable import VaultPass

/// Format kinds are presentation only: every test that changes a display also checks that the
/// stored (wire) value stays the string the user typed, or its documented canonical form.
final class CustomFieldFormatTests: XCTestCase {

    // MARK: - Persistence

    /// Raw values are written to the sections metadata; renaming one would turn saved fields
    /// back into plain text in every vault.
    func testExistingRawValuesAreUnchangedAndNewKindsAreAppended() {
        let original = ["text", "multiline", "password", "oneTimePassword", "email", "phone", "url", "date",
                        "monthYear", "number", "currency", "percentage", "postalCode", "nationalID", "creditCard",
                        "pin", "securityQuestion", "address", "country", "choice", "toggle"]
        XCTAssertEqual(Array(CustomFieldKind.allCases.prefix(original.count).map(\.rawValue)), original)
        let added: [CustomFieldKind] = [.base64, .uuid, .japaneseDate, .apiKey, .hex, .jwt, .ipAddress,
                                        .macAddress, .iban, .isbn, .json, .unixTimestamp,
                                        .appPassword, .gender, .bankAccount]
        XCTAssertEqual(Array(CustomFieldKind.allCases.dropFirst(original.count)), added)
    }

    func testNewKindsRoundTripThroughSectionMetadata() throws {
        for kind in [CustomFieldKind.uuid, .japaneseDate, .apiKey, .jwt, .json] {
            var field = DraftCustomField(name: "Field", type: kind.storageType); field.kind = kind
            let restored = CustomFieldSectionDraft(CustomFieldSectionDraft([field]).fields())
            XCTAssertEqual(restored.entries.first?.field.kind, kind, kind.rawValue)
        }
    }

    func testSecretKindsAreStoredHidden() {
        XCTAssertEqual(CustomFieldKind.apiKey.storageType, .hidden)
        XCTAssertEqual(CustomFieldKind.jwt.storageType, .hidden)
        for kind in [CustomFieldKind.base64, .uuid, .japaneseDate, .hex, .ipAddress, .macAddress, .iban, .isbn, .json, .unixTimestamp] {
            XCTAssertEqual(kind.storageType, .text, kind.rawValue)
        }
    }

    func testValidationMessagesKeepAcronyms() {
        XCTAssertEqual(CustomFieldKind.uuid.validationMessage("nope"), "Enter a valid UUID.")
        XCTAssertEqual(CustomFieldKind.ipAddress.validationMessage("nope"), "Enter a valid IP address.")
        XCTAssertEqual(CustomFieldKind.email.validationMessage("nope"), "Enter a valid email.")
    }

    // MARK: - Base64

    func testBase64() {
        XCTAssertEqual(CustomFieldFormat.base64Text("aMOpbGxvIHfDtnJsZA=="), "héllo wörld")
        XCTAssertEqual(CustomFieldFormat.base64Text("aGVsbG8"), "hello", "Padding is optional")
        XCTAssertEqual(CustomFieldFormat.base64Text("aGVs\nbG8="), "hello", "Line breaks (PEM, MIME) are ignored")
        XCTAssertEqual(CustomFieldFormat.base64Data("-_8")?.map { $0 }, [0xFB, 0xFF], "URL-safe alphabet")
        XCTAssertNil(CustomFieldFormat.base64Text("AAEC"), "Binary data has no text form")
        XCTAssertNil(CustomFieldFormat.base64Data("abc$"))
        XCTAssertNil(CustomFieldFormat.base64Data("a"), "One leftover character encodes no byte")
        XCTAssertNil(CustomFieldFormat.base64Data("ab=c"))
        XCTAssertNil(CustomFieldKind.base64.validationMessage("aGVsbG8="))
        XCTAssertNotNil(CustomFieldKind.base64.validationMessage("not base64!"))
        XCTAssertEqual(CustomFieldKind.base64.canonical("aGVsbG8="), "aGVsbG8=")
        XCTAssertTrue(CustomFieldKind.base64.prefersMonospaced)
    }

    // MARK: - UUID

    func testUUIDKeepsTypedCase() {
        let lower = "123e4567-e89b-12d3-a456-426614174000"
        XCTAssertNil(CustomFieldKind.uuid.validationMessage(lower))
        XCTAssertNil(CustomFieldKind.uuid.validationMessage(lower.uppercased()))
        XCTAssertEqual(CustomFieldKind.uuid.canonical(lower.uppercased()), lower.uppercased())
        XCTAssertEqual(CustomFieldKind.uuid.formatted(lower), lower)
        XCTAssertNotNil(CustomFieldKind.uuid.validationMessage("123e4567e89b12d3a456426614174000"))
        XCTAssertNotNil(CustomFieldKind.uuid.validationMessage("123e4567-e89b-12d3-a456-42661417400g"))
        let generated = CustomFieldFormat.newUUID()
        XCTAssertTrue(CustomFieldFormat.isUUID(generated))
        XCTAssertEqual(generated, generated.lowercased(), "RFC 9562 output is lowercase")
    }

    // MARK: - Number

    func testNumberDisplaysGroupedButStoresRaw() {
        XCTAssertEqual(CustomFieldKind.number.formatted("1234567.89", locale: Locale(identifier: "en_US")), "1,234,567.89")
        XCTAssertEqual(CustomFieldKind.number.formatted("1234567.89", locale: Locale(identifier: "de_DE")), "1.234.567,89")
        XCTAssertEqual(CustomFieldKind.number.formatted("-42", locale: Locale(identifier: "en_US")), "-42")
        XCTAssertEqual(CustomFieldKind.number.canonical("1234567.89"), "1234567.89")
        XCTAssertEqual(CustomFieldKind.number.formatted("1,234 apples", locale: Locale(identifier: "en_US")), "1,234 apples")
    }

    // MARK: - Japanese calendar

    func testJapaneseDateParsesISOAndEraForms() {
        let parse = CustomFieldFormat.japaneseDateISO
        XCTAssertEqual(parse("2024-05-01"), "2024-05-01")
        XCTAssertEqual(parse("令和6年5月1日"), "2024-05-01")
        XCTAssertEqual(parse("令和元年5月1日"), "2019-05-01")
        XCTAssertEqual(parse("R6.5.1"), "2024-05-01")
        XCTAssertEqual(parse("r06/05/01"), "2024-05-01")
        XCTAssertEqual(parse("H31.4.30"), "2019-04-30")
        XCTAssertEqual(parse("平成元年1月8日"), "1989-01-08")
        XCTAssertEqual(parse("S64.1.7"), "1989-01-07")
        XCTAssertEqual(parse("昭和 50年 12月 3日"), "1975-12-03")
        XCTAssertEqual(parse("T15.12.24"), "1926-12-24")
        XCTAssertEqual(parse("M45.7.29"), "1912-07-29")
        XCTAssertEqual(parse("令和６年５月１日"), "2024-05-01", "Full-width digits from a Japanese keyboard")
        XCTAssertNil(parse("H31.5.1"), "Heisei ended on 2019-04-30")
        XCTAssertNil(parse("S64.1.8"), "Showa ended on 1989-01-07")
        XCTAssertNil(parse("R6.2.30"))
        XCTAssertNil(parse("R0.5.1"))
        XCTAssertNil(parse("X6.5.1"))
        XCTAssertNil(parse("2024-5-1"))
    }

    func testJapaneseDateStoresISOAndDisplaysEra() {
        XCTAssertEqual(CustomFieldKind.japaneseDate.canonical("R6.5.1"), "2024-05-01")
        XCTAssertEqual(CustomFieldKind.japaneseDate.canonical("someday"), "someday")
        var field = DraftCustomField(name: "Issued", type: .text); field.kind = .japaneseDate; field.value = "R6.5.1"
        XCTAssertEqual(field.canonicalValue, "2024-05-01", "Era input is saved as ISO")
        XCTAssertNil(CustomFieldKind.japaneseDate.validationMessage("令和6年5月1日"))
        XCTAssertNotNil(CustomFieldKind.japaneseDate.validationMessage("someday"))
        let japanese = Locale(identifier: "ja_JP")
        XCTAssertEqual(CustomFieldKind.japaneseDate.formatted("2024-05-01", locale: japanese), "令和6年5月1日")
        XCTAssertEqual(CustomFieldKind.japaneseDate.formatted("R6.5.1", locale: japanese), "令和6年5月1日")
        XCTAssertTrue(CustomFieldKind.japaneseDate.formatted("2024-05-01", locale: Locale(identifier: "en_US")).contains("Reiwa"))
        XCTAssertEqual(CustomFieldKind.japaneseDate.formatted("someday", locale: japanese), "someday")
    }

    // MARK: - API keys

    func testAPIKeyProviders() {
        let cases: [(String, String)] = [
            ("sk-ant-api03-abc", "Anthropic"), ("sk-proj-abc", "OpenAI project key"), ("sk-abc123", "OpenAI"),
            ("ghp_abc", "GitHub personal token"), ("gho_abc", "GitHub OAuth token"),
            ("ghu_abc", "GitHub user-to-server token"), ("ghs_abc", "GitHub server-to-server token"),
            ("ghr_abc", "GitHub refresh token"), ("github_pat_abc", "GitHub fine-grained token"),
            ("glpat-abc", "GitLab personal token"), ("AKIAIOSFODNN7EXAMPLE", "AWS access key"),
            ("ASIAIOSFODNN7EXAMPLE", "AWS temporary access key"), ("AIzaSyA-example", "Google API key"),
            ("sk_live_abc", "Stripe secret key (live)"), ("sk_test_abc", "Stripe secret key (test)"),
            ("pk_live_abc", "Stripe publishable key (live)"), ("pk_test_abc", "Stripe publishable key (test)"),
            ("rk_live_abc", "Stripe restricted key (live)"), ("rk_test_abc", "Stripe restricted key (test)"),
            ("xoxb-1-2-abc", "Slack bot token"), ("xoxp-1-2-abc", "Slack user token"),
            ("SK" + String(repeating: "0a", count: 16), "Twilio API key"), ("SG.abc.def", "SendGrid"),
            ("npm_abc", "npm token"), ("pypi-abc", "PyPI token"), ("dop_v1_abc", "DigitalOcean token"),
            ("hf_abc", "Hugging Face token"), ("shpat_abc", "Shopify access token"), ("key-abc", "Mailgun"),
        ]
        for (key, provider) in cases {
            XCTAssertEqual(CustomFieldFormat.apiKeyProvider(key), provider, key)
            XCTAssertEqual(CustomFieldKind.apiKey.valueBadge(key), provider, key)
        }
        XCTAssertNil(CustomFieldFormat.apiKeyProvider("AKIA-too-short"), "AWS keys are exactly 20 characters")
        XCTAssertNil(CustomFieldFormat.apiKeyProvider("SKIP this"), "Twilio keys are SK + 32 hex digits")
        XCTAssertNil(CustomFieldFormat.apiKeyProvider("plainsecret"))
        XCTAssertNil(CustomFieldKind.apiKey.validationMessage("plainsecret"), "Unknown providers are still valid keys")
        XCTAssertNotNil(CustomFieldKind.apiKey.validationMessage("two words"))
        XCTAssertNil(CustomFieldKind.password.valueBadge("sk-abc"), "Only API key fields name a provider")
    }

    // MARK: - Hex

    func testHex() {
        XCTAssertTrue(CustomFieldFormat.isHex("deadBEEF"))
        XCTAssertTrue(CustomFieldFormat.isHex("0xFF"))
        XCTAssertFalse(CustomFieldFormat.isHex("0x"))
        XCTAssertFalse(CustomFieldFormat.isHex("xyz"))
        XCTAssertNotNil(CustomFieldKind.hex.validationMessage("12 34"))
        XCTAssertEqual(CustomFieldKind.hex.validationMessage("12 34"), "Enter a valid hex string.")
    }

    // MARK: - JWT

    private let jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIiwiaWF0IjoxNTE2MjM5MDIyLCJleHAiOjE1MTYyNDI2MjJ9.sig_nature-x"

    func testJWTDecodesWithoutVerifying() throws {
        let token = try XCTUnwrap(CustomFieldFormat.jwt(jwt))
        XCTAssertTrue(token.header.contains("\"alg\" : \"HS256\""), token.header)
        XCTAssertTrue(token.payload.contains("\"name\" : \"John Doe\""), token.payload)
        XCTAssertEqual(token.expiry, Date(timeIntervalSince1970: 1516242622))
        XCTAssertEqual(token.issuedAt, Date(timeIntervalSince1970: 1516239022))
        XCTAssertNil(CustomFieldKind.jwt.validationMessage(jwt))
        XCTAssertNotNil(CustomFieldFormat.jwt("eyJhbGciOiJub25lIn0.eyJzdWIiOiJ4In0."), "Unsigned (alg none) tokens still decode")
    }

    func testMalformedJWT() {
        XCTAssertNil(CustomFieldFormat.jwt("a.b"))
        XCTAssertNil(CustomFieldFormat.jwt("a.b.c"), "Segments must decode to JSON objects")
        XCTAssertNil(CustomFieldFormat.jwt("eyJ0eXAiOiJKV1QifQ.eyJzdWIiOiJ4In0.sig"), "A header without alg is not a JWS")
        XCTAssertNil(CustomFieldFormat.jwt(jwt + " "), "Whitespace is not allowed in a compact token")
        XCTAssertNotNil(CustomFieldKind.jwt.validationMessage("not.a.token"))
    }

    // MARK: - Network addresses

    func testIPAddresses() {
        for v4 in ["192.168.0.1", "0.0.0.0", "255.255.255.255", "10.0.0.0/8"] {
            XCTAssertEqual(CustomFieldFormat.ipVersion(v4), 4, v4)
        }
        for v6 in ["::1", "::", "2001:db8::1", "fe80::1%en0", "2001:0db8:0000:0000:0000:ff00:0042:8329",
                   "::ffff:192.0.2.128", "2001:db8::/32", "1:2:3:4:5:6:7::"] {
            XCTAssertEqual(CustomFieldFormat.ipVersion(v6), 6, v6)
        }
        for bad in ["256.1.1.1", "1.2.3", "01.2.3.4", "1.2.3.4/33", "1::2::3", ":1::", "1:::2", "12345::1",
                    "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7", "2001:db8::/129", "::1%", "fe80::g", "1.2.3.4.5"] {
            XCTAssertNil(CustomFieldFormat.ipVersion(bad), bad)
        }
        XCTAssertEqual(CustomFieldKind.ipAddress.valueBadge("::1"), "IPv6")
        XCTAssertEqual(CustomFieldKind.ipAddress.valueBadge("10.0.0.1"), "IPv4")
        XCTAssertNil(CustomFieldKind.ipAddress.valueBadge("nope"))
    }

    func testHugeValuesGetNoDecodedForm() {
        let huge = String(repeating: "QUJD", count: CustomFieldFormat.decodableBytes / 4 + 1)
        XCTAssertNil(CustomFieldFormat.base64Text(huge), "a shared item's huge value must not stall every render")
        XCTAssertEqual(CustomFieldFormat.base64Text("QUJD"), "ABC")
    }

    func testMACAddresses() {
        for mac in ["00:1A:2b:3C:4d:5E", "00-1A-2B-3C-4D-5E", "001a.2b3c.4d5e", "001A2B3C4D5E"] {
            XCTAssertTrue(CustomFieldFormat.isMACAddress(mac), mac)
        }
        for bad in ["00:1A-2B:3C:4D:5E", "00:1A:2B:3C:4D", "00:1A:2B:3C:4D:5G", "001A2B3C4D5", "00:1A:2B:3C:4D:5E\n"] {
            XCTAssertFalse(CustomFieldFormat.isMACAddress(bad), bad)
        }
    }

    // MARK: - Check-digit identifiers

    func testIBAN() {
        XCTAssertTrue(CustomFieldFormat.isValidIBAN("GB82 WEST 1234 5698 7654 32"))
        XCTAssertTrue(CustomFieldFormat.isValidIBAN("de89370400440532013000"))
        XCTAssertFalse(CustomFieldFormat.isValidIBAN("GB82 WEST 1234 5698 7654 33"), "Mod-97 catches a typo")
        XCTAssertFalse(CustomFieldFormat.isValidIBAN("GB82"))
        XCTAssertEqual(CustomFieldKind.iban.formatted("de89370400440532013000"), "DE89 3704 0044 0532 0130 00")
        XCTAssertEqual(CustomFieldKind.iban.canonical("de89 3704 0044 0532 0130 00"), "DE89370400440532013000")
        XCTAssertEqual(CustomFieldKind.iban.canonical("DE89 typo"), "DE89 typo")
        XCTAssertEqual(CustomFieldKind.iban.formatted("DE89 typo"), "DE89 typo")
    }

    func testISBN() {
        XCTAssertEqual(CustomFieldFormat.isbnVariant("0-306-40615-2"), "ISBN-10")
        XCTAssertEqual(CustomFieldFormat.isbnVariant("0-8044-2957-X"), "ISBN-10")
        XCTAssertEqual(CustomFieldFormat.isbnVariant("978-0-306-40615-7"), "ISBN-13")
        XCTAssertNil(CustomFieldFormat.isbnVariant("0-306-40615-3"))
        XCTAssertNil(CustomFieldFormat.isbnVariant("978-0-306-40615-8"))
        XCTAssertNil(CustomFieldFormat.isbnVariant("123-0-306-40615-7"), "ISBN-13 starts with 978 or 979")
        XCTAssertNil(CustomFieldFormat.isbnVariant("X-306-40615-2"))
        XCTAssertEqual(CustomFieldKind.isbn.valueBadge("9780306406157"), "ISBN-13")
        XCTAssertEqual(CustomFieldKind.isbn.canonical("978-0-306-40615-7"), "978-0-306-40615-7")
    }

    // MARK: - JSON

    func testJSONIsPrettyPrintedForDisplayOnly() {
        let raw = #"{"b":[1,2],"a":"x/y"}"#
        XCTAssertEqual(CustomFieldKind.json.formatted(raw), "{\n  \"a\" : \"x/y\",\n  \"b\" : [\n    1,\n    2\n  ]\n}")
        XCTAssertEqual(CustomFieldKind.json.canonical(raw), raw)
        XCTAssertEqual(CustomFieldKind.json.formatted("42"), "42")
        XCTAssertEqual(CustomFieldKind.json.formatted("{oops"), "{oops")
        XCTAssertNotNil(CustomFieldKind.json.validationMessage("{oops"))
        XCTAssertTrue(CustomFieldKind.json.isMultiLine)
    }

    /// A JSON field that happens to look like importer JSON must show and save verbatim.
    func testJSONKindKeepsImporterShapedJSONVerbatim() throws {
        let stored = #"{"date":0}"#
        let metadata = CustomFieldSections(sections: [], ungrouped: [.init(name: "Payload", occurrence: 0, kind: .json)])
        let fields = [CustomField(name: "Payload", value: stored, type: .text, linkedId: nil),
                      CustomField(name: CustomFieldSections.fieldName, value: metadata.encoded(), type: .text, linkedId: nil)]
        let draft = CustomFieldSectionDraft(fields.map(DraftCustomField.init))
        let entry = try XCTUnwrap(draft.entries.first)
        XCTAssertEqual(entry.field.kind, .json)
        XCTAssertEqual(entry.field.value, stored)
        XCTAssertEqual(draft.fields().first?.canonicalValue, stored)
    }

    // MARK: - Unix timestamp

    func testUnixTimestamp() {
        XCTAssertEqual(CustomFieldFormat.unixDate("0"), Date(timeIntervalSince1970: 0))
        XCTAssertEqual(CustomFieldFormat.unixDate("1700000000"), Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(CustomFieldFormat.unixDate("1700000000000"), Date(timeIntervalSince1970: 1_700_000_000), "13 digits are milliseconds")
        XCTAssertEqual(CustomFieldFormat.unixDate("-86400"), Date(timeIntervalSince1970: -86_400))
        XCTAssertEqual(CustomFieldFormat.unixDate("1.5"), Date(timeIntervalSince1970: 1.5))
        XCTAssertNil(CustomFieldFormat.unixDate("12:00"))
        XCTAssertNil(CustomFieldFormat.unixDate("99999999999999999"))
        let utc = TimeZone(secondsFromGMT: 0)!
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US"); formatter.timeZone = utc
        formatter.dateStyle = .medium; formatter.timeStyle = .medium
        XCTAssertEqual(CustomFieldKind.unixTimestamp.formatted("0", locale: Locale(identifier: "en_US"), timeZone: utc),
                       formatter.string(from: Date(timeIntervalSince1970: 0)))
        XCTAssertEqual(CustomFieldKind.unixTimestamp.canonical("1700000000000"), "1700000000000")
        XCTAssertEqual(CustomFieldKind.unixTimestamp.formatted("soon"), "soon")
    }

    func testEveryNewKindAcceptsEmptyValueAndHasAName() {
        for kind in CustomFieldKind.allCases {
            XCTAssertNil(kind.validationMessage(""), kind.rawValue)
            XCTAssertFalse(kind.displayName.isEmpty, kind.rawValue)
        }
        for kind in CustomFieldKind.allCases.drop(while: { $0 != .base64 }) {
            XCTAssertEqual(kind.formatted("§ not valid §"), "§ not valid §", kind.rawValue)
        }
    }

    func testMenuGroupsListEveryKindOnce() {
        let listed = CustomFieldKind.menuGroups.flatMap(\.kinds)
        XCTAssertEqual(listed.count, CustomFieldKind.allCases.count)
        XCTAssertEqual(Set(listed), Set(CustomFieldKind.allCases))
    }
}
