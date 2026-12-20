import XCTest
@testable import VaultPass

/// Country codes, names and flags; legacy free text; addresses in each country's order; and
/// template country fields on items saved before they existed.
final class CountryRegionTests: XCTestCase {
    private let english = Locale(identifier: "en_US")

    func testCodesAreRecognisedOnlyWhenExact() {
        XCTAssertEqual(CountryRegion.code("kr"), "KR")
        XCTAssertEqual(CountryRegion.code(" JP "), "JP")
        for text in ["Korea", "", "K", "ZZ", "EU", "UN", "001", "KOR", nil] as [String?] {
            XCTAssertNil(CountryRegion.code(text), text ?? "nil")
        }
        XCTAssertTrue(CountryRegion.codes.contains("KR"))
        XCTAssertTrue(CountryRegion.codes.allSatisfy { $0.count == 2 })
    }

    func testNamesAndFlags() {
        XCTAssertEqual(CountryRegion.name("KR", locale: english), "South Korea")
        XCTAssertEqual(CountryRegion.name("jp", locale: Locale(identifier: "ja_JP")), "日本")
        XCTAssertEqual(CountryRegion.name("KR", locale: Locale(identifier: "ko_KR")), "대한민국")
        XCTAssertNil(CountryRegion.name("ZZ", locale: english))
        XCTAssertEqual(CountryRegion.flag("KR"), "🇰🇷")
        XCTAssertEqual(CountryRegion.flag("us"), "🇺🇸")
        XCTAssertEqual(CountryRegion.flag("1"), "")
        let display = CountryRegion.display("JP", locale: english)
        XCTAssertEqual(display, .init(code: "JP", name: "Japan", flag: "🇯🇵"))
        XCTAssertEqual(display.text, "🇯🇵 Japan")
    }

    func testLegacyFreeTextIsShownAsWritten() {
        let display = CountryRegion.display("Republic of Korea", locale: english)
        XCTAssertNil(display.code)
        XCTAssertNil(display.flag)
        XCTAssertEqual(display.text, "Republic of Korea")
        // Resolved for address layout only.
        for (text, code) in [("Korea", "KR"), ("대한민국", "KR"), ("U.S.A.", "US"), ("日本", "JP"), ("Japan", "JP"), ("Deutschland", "DE")] {
            XCTAssertEqual(CountryRegion.resolve(text, locale: english), code, text)
        }
        XCTAssertNil(CountryRegion.resolve("Narnia", locale: english))
        XCTAssertNil(CountryRegion.resolve(nil, locale: english))
    }

    func testSuggestionsAndSearch() {
        XCTAssertEqual(CountryRegion.suggested(recent: ["jp", "XX", "JP"], locale: Locale(identifier: "en_KR")), ["JP", "KR"])
        let found = CountryRegion.search("korea", locale: english)
        XCTAssertTrue(found.contains("KR") && found.contains("KP"))
        XCTAssertTrue(CountryRegion.search("de", locale: english).contains("DE"))
        XCTAssertEqual(CountryRegion.search("", locale: english), CountryRegion.codes)
    }

    // MARK: Addresses

    func testAddressesFollowTheirCountry() {
        let korea = PostalAddress(lines: ["테헤란로 123", "4층"], city: "강남구", state: "서울특별시", postalCode: "06234", country: "KR")
        XCTAssertEqual(korea.formattedLines(locale: english), ["06234", "서울특별시 강남구 테헤란로 123", "4층", "South Korea"])
        let japan = PostalAddress(lines: ["千代田1-1", "ビル2F"], city: "千代田区", state: "東京都", postalCode: "100-0001", country: "日本")
        XCTAssertEqual(japan.formattedLines(locale: english), ["〒100-0001", "東京都 千代田区 千代田1-1", "ビル2F", "日本"])
        let us = PostalAddress(lines: ["1 Infinite Loop"], city: "Cupertino", state: "CA", postalCode: "95014", country: "US")
        XCTAssertEqual(us.formattedLines(locale: english), ["1 Infinite Loop", "Cupertino, CA 95014", "United States"])
        XCTAssertEqual(us.mapsQuery(locale: english), "1 Infinite Loop, Cupertino, CA 95014, United States")
        let other = PostalAddress(lines: ["Rue 1", " "], city: "Paris", postalCode: "75001", country: "Somewhere")
        XCTAssertEqual(other.formattedLines(locale: english), ["Rue 1", "Paris 75001", "Somewhere"])
    }

    // MARK: Templates

    func testDocumentCountryFieldsAreCountryKind() {
        let countryKeys: [ItemTemplate: [String]] = [.passport: ["issuingCountry", "nationality"], .idCard: ["issuingCountry", "nationality"],
                                                     .driversLicense: ["issuingCountry"], .jpResidenceCard: ["nationality"],
                                                     .jpMyNumberCard: ["nationality"], .bankAccount: ["branchCountry"]]
        for (template, keys) in countryKeys {
            XCTAssertEqual(template.fields.filter { $0.kind == .country }.map(\.key), keys, "\(template)")
        }
        XCTAssertEqual(ItemTemplate.Field(key: "c", label: "C", country: true).kind, .country)
        XCTAssertEqual(ItemTemplate.Field(key: "c", label: "C", hidden: true, country: true).kind, .masked)
    }

    func testOldItemsKeepTheirFreeTextCountries() {
        // Saved before country fields existed: free text, no "branchCountry".
        let old = [CustomField(name: "vaultpass:template", value: "passport", type: .text, linkedId: nil),
                   CustomField(name: "vaultpass:passport.nationality", value: "Korean", type: .text, linkedId: nil),
                   CustomField(name: "vaultpass:passport.issuingCountry", value: "kr", type: .text, linkedId: nil)]
        XCTAssertEqual(ItemTemplate.parse(old, configuration: FieldIntegrationSettings()), .passport)
        let saved = ItemTemplate.passport.serialize(["expiry": "2030-01-01"], preserving: old, configuration: FieldIntegrationSettings())
        XCTAssertEqual(ItemTemplate.passport.value("nationality", in: saved), "Korean")
        XCTAssertEqual(ItemTemplate.passport.value("issuingCountry", in: saved), "kr")
        XCTAssertEqual(CountryRegion.display("Korean", locale: english).text, "Korean")
        XCTAssertEqual(ItemTemplate.passport.issuingCountryCode(in: saved), "KR")
        XCTAssertEqual(ItemTemplate.krDriversLicense.issuingCountryCode(in: []), "KR")
        XCTAssertNil(ItemTemplate.idCard.issuingCountryCode(in: ItemTemplate.idCard.serialize(["issuingCountry": "Korea"])))
        XCTAssertNil(ItemTemplate.bankAccount.serialize([:]).first { $0.name.hasSuffix("branchCountry") }, "Empty fields are not stored")
    }

    func testIdentityAddressUsesTheStoredCountry() {
        let identity = IdentityContent(title: nil, firstName: nil, middleName: nil, lastName: nil, address1: "1 Infinite Loop", address2: nil,
                                       address3: nil, city: "Cupertino", state: "CA", postalCode: "95014", country: "Freedonia", company: nil,
                                       email: nil, phone: nil, ssn: nil, username: nil, passportNumber: nil, licenseNumber: nil, notes: nil,
                                       customFields: [])
        XCTAssertEqual(identity.formattedAddress, "1 Infinite Loop\nCupertino CA 95014\nFreedonia", "Unknown countries keep the former layout")
    }
}

final class MapLookupQueryTests: XCTestCase {
    private let english = Locale(identifier: "en_US")

    func testFullAddressThenFirstLineThenPostalCode() {
        let address = PostalAddress(lines: ["38-6, Sowol-ro 40-gil"], city: "Yongsan-gu", state: "Seoul",
                                    postalCode: "04342", country: "KR")
        XCTAssertEqual(address.mapLookupQueries(locale: english), [
            "38-6, Sowol-ro 40-gil, Yongsan-gu, Seoul, 04342, South Korea",
            "38-6, Sowol-ro 40-gil, South Korea",
            "04342, South Korea",
        ])
    }

    func testMissingPartsAreSkippedAndRepeatsRemoved() {
        XCTAssertEqual(PostalAddress(lines: ["1 Infinite Loop"]).mapLookupQueries(locale: english), ["1 Infinite Loop"])
        XCTAssertEqual(PostalAddress(postalCode: "10115", country: "DE").mapLookupQueries(locale: english), ["10115, Germany"])
        XCTAssertEqual(PostalAddress(country: "DE").mapLookupQueries(locale: english), [], "A country alone is no address")
    }
}
