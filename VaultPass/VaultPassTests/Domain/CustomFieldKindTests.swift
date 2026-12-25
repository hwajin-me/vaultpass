import XCTest
@testable import VaultPass

final class CustomFieldKindTests: XCTestCase {
    func testFormats() {
        XCTAssertEqual(CustomFieldKind.monthYear.formatted("2026-12", locale: Locale(identifier: "en_US")), "December 2026")
        XCTAssertEqual(CustomFieldKind.creditCard.formatted("1234567890123456"), "1234 5678 9012 3456")
        XCTAssertEqual(CustomFieldKind.nationalID.formatted("123456789", country: "US"), "123-45-6789")
        XCTAssertTrue(CustomFieldKind.currency.formatted("1234.50 USD", locale: Locale(identifier: "en_US")).contains("1,234.50"))
        XCTAssertTrue(CustomFieldKind.currency.formatted("1234.50 USD", locale: Locale(identifier: "ko_KR")).contains("1,234.50"))
        XCTAssertNotNil(CustomFieldKind.email.validationMessage("invalid"))
        XCTAssertNil(CustomFieldKind.date.validationMessage("2024-02-29"))
        XCTAssertNotNil(CustomFieldKind.date.validationMessage("2023-02-29"))
    }
    func testDatePhoneAndStorage() {
        XCTAssertEqual(CustomFieldKind.date.formatted("2026-12-17", locale: Locale(identifier: "en_US")), "Dec 17, 2026")
        XCTAssertEqual(CustomFieldKind.phone.formatted("+1 415 555 2671"), PhoneNumber(parsing: "+1 415 555 2671")?.formatted)
        XCTAssertEqual(CustomFieldKind.phone.canonical("+1 415 555 2671 ext 42"), "+14155552671 ext 42")
        XCTAssertEqual(CustomFieldKind.creditCard.storageType, .hidden)
        XCTAssertEqual(CustomFieldKind.appPassword.storageType, .hidden)
        XCTAssertEqual(CustomFieldKind.bankAccount.storageType, .hidden)
        XCTAssertEqual(CustomFieldKind.gender.storageType, .text)
        XCTAssertNil(CustomFieldKind.bankAccount.validationMessage("110-123-456789"))
        XCTAssertNotNil(CustomFieldKind.bankAccount.validationMessage("not a number"))
        let everyday = CustomFieldKind.menuGroups[0].kinds
        XCTAssertTrue(everyday.contains(.apiKey) && everyday.contains(.appPassword))
        XCTAssertEqual(CustomFieldKind.toggle.storageType, .boolean)
        XCTAssertEqual(CustomFieldKind.nationalID.canonical("AB-123"), "AB-123")
        XCTAssertNotNil(CustomFieldKind.currency.validationMessage("12 XYZ"))
        XCTAssertNotNil(CustomFieldKind.monthYear.validationMessage("2026-13"))
    }
    func testInvalidNumericInputIsPreserved() {
        for kind in [CustomFieldKind.number, .percentage, .currency] {
            XCTAssertNotNil(kind.validationMessage("12oops"))
            XCTAssertEqual(kind.canonical("12oops"), "12oops")
        }
        XCTAssertEqual(CustomFieldKind.creditCard.canonical("123bad"), "123bad")
        XCTAssertEqual(CustomFieldKind.pin.canonical("12x"), "12x")
        XCTAssertNil(CustomFieldKind.number.validationMessage("12345678901234567890.123456789"))
    }
    func testRegionalDisplay() {
        XCTAssertEqual(CustomFieldKind.postalCode.formatted("123456789", country: "US"), "12345-6789")
        XCTAssertEqual(CustomFieldKind.postalCode.formatted("1234567", country: "JP"), "123-4567")
        XCTAssertEqual(CustomFieldKind.postalCode.formatted("k1a0b1", country: "CA"), "K1A 0B1")
        XCTAssertEqual(CustomFieldKind.nationalID.formatted("123456789", country: "US"), "123-45-6789")
        XCTAssertEqual(CustomFieldKind.nationalID.formatted("1234561234567", country: "KR"), "123456-1234567")
        XCTAssertEqual(CustomFieldKind.percentage.formatted("12.5", locale: Locale(identifier: "en_US")), "12.5%")
    }
    func testFutureMetadataSurvivesSectionEdit() {
        let value = #"{"v":99,"sections":[],"future":true}"#
        var draft = CustomFieldSectionDraft([DraftCustomField(CustomField(name: CustomFieldSections.fieldName, value: value, type: .text, linkedId: nil))])
        _ = draft.addSection(named: "Ignored")
        XCTAssertEqual(draft.fields().first?.value, value)
    }
    func testHiddenLegacyJSONIsNotGuessed() {
        let value = #"{"email_address":"a@b.com","provider":null}"#
        let draft = DraftCustomField(CustomField(name: "Secret", value: value, type: .hidden, linkedId: nil))
        XCTAssertEqual(draft.value, value)
        XCTAssertNil(draft.kind)
    }
    func testEveryKindAcceptsEmptyDraftAndPreservesInvalidText() {
        for kind in CustomFieldKind.allCases {
            XCTAssertNil(kind.validationMessage(""), kind.rawValue)
        }
        for locale in [Locale(identifier: "en_US"), Locale(identifier: "ko_KR")] {
            XCTAssertEqual(CustomFieldKind.currency.formatted("not money", locale: locale), "not money")
            XCTAssertEqual(CustomFieldKind.percentage.formatted("12oops", locale: locale), "12oops")
            XCTAssertFalse(CustomFieldKind.date.formatted("2026-12-17", locale: locale).isEmpty)
        }
        let precise = "12345678901234567890.123456789"
        XCTAssertEqual(CustomFieldKind.currency.canonical(precise + " USD"), precise + " USD")
        XCTAssertEqual(CustomFieldKind.decimal(precise)?.description, precise)
    }
    func testUnknownLegacyShapesStayIntact() {
        for source in [#"{"email_address":"a@b.c","provider":"mail"}"#, #"{"email_address":null,"provider":null}"#, #"{"date":"today"}"#, #"{"password":"secret"}"#] {
            XCTAssertEqual(LegacyCustomFieldNormalizer.normalize(source).value, source)
            XCTAssertNil(LegacyCustomFieldNormalizer.normalize(source).kind)
        }
    }
    func testNormalizer() {
        XCTAssertEqual(LegacyCustomFieldNormalizer.normalize(#"{"email_address":"a@b.com","provider":null}"#).value, "a@b.com")
        XCTAssertEqual(LegacyCustomFieldNormalizer.normalize(#"{"street":"Main","city":"Seoul","state":null,"zip":"123","country":"KR"}"#).value, "Main\nSeoul\n123\nKR")
        XCTAssertEqual(LegacyCustomFieldNormalizer.normalize(#"{"date":0}"#).value, "1970-01-01")
        XCTAssertNil(LegacyCustomFieldNormalizer.normalize(#"{"date":true}"#).kind)
        XCTAssertNil(LegacyCustomFieldNormalizer.normalize("ordinary text").kind)
        let untouched = #"{"email_address":"a@b.com","extra":1}"#
        XCTAssertEqual(LegacyCustomFieldNormalizer.normalize(untouched).value, untouched)
    }
    func testSectionDuplicateAndMove() {
        var draft = CustomFieldSectionDraft([DraftCustomField(name: "A", type: .text)])
        let first = draft.addSection(named: "First")!
        draft.assign(0, to: first)
        draft.duplicateSection(first)
        XCTAssertEqual(draft.sections, ["First", "First Copy"])
        XCTAssertEqual(draft.entries.filter { $0.section == 1 }.count, 1)
        draft.moveSection(1, to: 0)
        XCTAssertEqual(draft.sections.first, "First Copy")
        draft.assign(0, to: nil)
        XCTAssertNil(draft.section(of: 0))
    }
    func testUngroupedKindPreservesGrouping() {
        var field = DraftCustomField(name: "Email", type: .text); field.kind = .email
        let saved = CustomFieldSectionDraft([field]).fields()
        let restored = CustomFieldSectionDraft(saved)
        XCTAssertTrue(restored.sections.isEmpty)
        XCTAssertEqual(restored.entries.first?.field.kind, .email)
    }
    func testMetadataVersions() throws {
        XCTAssertEqual(try CustomFieldSections.decode(#"{"v":1,"sections":[]}"#).sections.count, 0)
        let source = CustomFieldSections(sections: [.init(name: "A", fields: [.init(name: "Email", occurrence: 0, kind: .email)])])
        XCTAssertEqual(try CustomFieldSections.decode(source.encoded()), source)
        let future = try CustomFieldSections.decode(#"{"v":2,"sections":[{"name":"A","fields":[{"field":"x","kind":"future"}]}]}"#)
        XCTAssertEqual(future.sections.first?.fields.first?.kind, .text)
    }
    /// The editor shows importer JSON as plain text; only an edit of that field may replace it.
    func testUntouchedLegacyJSONIsSavedExactlyAsStored() {
        for stored in [#"{"date":0}"#, #"{"email_address":"a@b.com","provider":null}"#] {
            var draft = DraftCustomField(CustomField(name: "Field", value: stored, type: .text, linkedId: nil))
            XCTAssertNotEqual(draft.value, stored)
            XCTAssertEqual(draft.canonicalValue, stored)
            XCTAssertEqual(CustomFieldSectionDraft([draft]).fields().count, 1, "No metadata for an untouched field")
            draft.value = "changed"
            XCTAssertEqual(draft.canonicalValue, "changed")
        }
    }

    func testOnlyFieldsMarkedAsURLSupplyWebsites() {
        let text = CustomField(name: "Memo", value: "confidential.example.com", type: .text, linkedId: nil)
        XCTAssertTrue(CustomFieldSections.urlValues(in: [text]).isEmpty)
        var url = DraftCustomField(CustomField(name: "Site", value: "https://example.com", type: .text, linkedId: nil))
        url.kind = .url
        let fields = CustomFieldSectionDraft([DraftCustomField(text), url]).fields().map(\.customField)
        XCTAssertEqual(CustomFieldSections.urlValues(in: fields), ["https://example.com"])
    }
}
