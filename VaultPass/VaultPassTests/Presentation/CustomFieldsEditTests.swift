import XCTest
@testable import VaultPass

final class CustomFieldsEditTests: XCTestCase {
    func testInvalidValueSurvivesRenameAndSave() {
        var field = DraftCustomField(name: "Amount", type: .text)
        field.kind = .currency
        field.value = "12oops USD"
        var draft = CustomFieldSectionDraft([field])
        draft.renameField(0, to: "Renamed")
        let restored = CustomFieldSectionDraft(draft.fields())
        XCTAssertEqual(restored.entries[0].field.canonicalValue, "12oops USD")
        XCTAssertNotNil(restored.entries[0].field.kind?.validationMessage("12oops USD"))
    }

    func testChoiceAndCountryRoundTrip() {
        var field = DraftCustomField(name: "Choice", type: .text)
        field.kind = .choice
        field.choices = ["First", "Second"]
        field.country = "KR"
        let restored = CustomFieldSectionDraft(CustomFieldSectionDraft([field]).fields())
        XCTAssertEqual(restored.entries[0].field.choices, field.choices)
        XCTAssertEqual(restored.entries[0].field.country, "KR")
    }

    func testDuplicatedSecretRetainsConcealment() {
        var secret = DraftCustomField(name: "PIN", type: .hidden)
        secret.kind = .pin
        secret.value = "1234"
        var draft = CustomFieldSectionDraft([secret])
        let section = draft.addSection(named: "Private")!
        draft.assign(0, to: section)
        draft.duplicateSection(section)
        let copy = draft.entries.first { $0.section == 1 }!.field
        XCTAssertEqual(copy.type, .hidden)
        XCTAssertEqual(copy.kind, .pin)
    }

    /// Notes describe a valid value without changing it; invalid values get the warning instead.
    func testValueNotesDescribeValidValuesOnly() {
        XCTAssertEqual(CustomFieldsEditSection.valueNote(kind: .apiKey, value: "sk-ant-x"), "Recognized as Anthropic")
        XCTAssertNil(CustomFieldsEditSection.valueNote(kind: .apiKey, value: "plain"))
        XCTAssertEqual(CustomFieldsEditSection.valueNote(kind: .ipAddress, value: "::1"), "IPv6")
        XCTAssertEqual(CustomFieldsEditSection.valueNote(kind: .japaneseDate, value: "2024-05-01", locale: Locale(identifier: "ja_JP")),
                       "Shows as 令和6年5月1日")
        XCTAssertNil(CustomFieldsEditSection.valueNote(kind: .uuid, value: "nope"))
        XCTAssertNil(CustomFieldsEditSection.valueNote(kind: .text, value: "x"))
    }

    /// A UUID field with a value that fails validation still saves exactly what was typed.
    func testInvalidFormatValuesAreSavedAsTyped() {
        for (kind, value) in [(CustomFieldKind.uuid, "not-a-uuid"), (.japaneseDate, "R6.13.1"), (.iban, "DE00 typo"), (.json, "{oops")] {
            var field = DraftCustomField(name: "Field", type: kind.storageType)
            field.kind = kind
            field.value = value
            XCTAssertEqual(CustomFieldSectionDraft([field]).fields().first?.canonicalValue, value, kind.rawValue)
        }
    }
}
