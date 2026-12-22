import XCTest
@testable import VaultPass

final class ItemMetadataTests: XCTestCase {
    func testAttachmentIconValidation() {
        XCTAssertEqual(ItemMetadata.parseIcon("attachment:abc-123"), .attachment("abc-123"))
        for value in ["attachment:", "attachment:a/b", "attachment:a b", "attachment:../x"] {
            XCTAssertNil(ItemMetadata.parseIcon(value))
        }
    }

    func testSharedDraftMetadataRoundTripsEveryType() {
        for type in [ItemType.login, .card, .identity, .secureNote, .sshKey] {
            var draft = DraftVaultItem.blank(type: type)
            var fields = draft.metadataFields
            ItemMetadata.set(ItemMetadata.iconName, value: "sf:star", in: &fields)
            ItemMetadata.set(ItemMetadata.signInName, value: "Google", in: &fields)
            draft.metadataFields = fields
            XCTAssertEqual(draft.itemMetadata.icon, .symbol("star"))
            XCTAssertEqual(draft.itemMetadata.signInWith, "Google")
        }
    }

    private func field(_ name: String, _ value: String?, _ type: CustomFieldType = .text) -> CustomField {
        CustomField(name: name, value: value, type: type, linkedId: nil)
    }

    func testReservedNamesAreCaseSensitiveAndOnlyTextIsParsed() {
        let metadata = ItemMetadata(fields: [field("VaultPass:icon", "sf:star"), field("vaultpass:sign-in-with", "secret", .hidden)])
        XCTAssertNil(metadata.icon)
        XCTAssertNil(metadata.signInWith)
        XCTAssertFalse(ItemMetadata.isReserved("VaultPass:icon"))
        XCTAssertTrue(ItemMetadata.isReserved("vaultpass:icon"))
    }

    func testParsesProviderSymbolAndStableDeduplicatedRelatedIDs() throws {
        let metadata = ItemMetadata(fields: [field("vaultpass:sign-in-with", " Google "), field("vaultpass:icon", "sf:star.fill"), field("vaultpass:related", " a, b,a, ,c ")])
        XCTAssertEqual(metadata.signInWith, "Google")
        XCTAssertEqual(metadata.icon, .symbol("star.fill"))
        XCTAssertEqual(metadata.relatedIDs, ["a", "b", "c"])
        XCTAssertNoThrow(try metadata.validate(itemID: "self", knownIDs: ["a", "b", "c"]))
    }

    func testIconValidationRejectsUnsafeSchemesAndMalformedURLs() {
        for value in ["http://example.com/icon", "file:///icon", "https:", "https:///icon", "sf:", "https://user:pass@example.com/icon"] {
            let metadata = ItemMetadata(fields: [field("vaultpass:icon", value)])
            XCTAssertNil(metadata.icon, value)
            XCTAssertThrowsError(try metadata.validate(itemID: "self", knownIDs: []), value)
        }
        let metadata = ItemMetadata(fields: [field("vaultpass:icon", "https://example.com/icon.png")])
        XCTAssertEqual(metadata.icon, .url(URL(string: "https://example.com/icon.png")!))
    }

    func testRelatedValidationRejectsUnknownAndOwnID() {
        for value in ["unknown", "self"] {
            let metadata = ItemMetadata(fields: [field("vaultpass:related", value)])
            XCTAssertThrowsError(try metadata.validate(itemID: "self", knownIDs: ["self", "other"]))
        }
    }

    /// Only the field the feature reads changes; an unread duplicate is kept and shows as an
    /// ordinary custom field (`reservedIndices`), so nothing is deleted unseen.
    func testEditingChangesOnlyTheReadFieldAndKeepsDuplicates() {
        var fields = [field("ordinary", "value"), field("vaultpass:icon", "sf:star"), field("vaultpass:icon", "sf:heart")].map(DraftCustomField.init)
        ItemMetadata.set("vaultpass:icon", value: "sf:lock", in: &fields)
        XCTAssertEqual(fields.map(\.name), ["ordinary", "vaultpass:icon", "vaultpass:icon"])
        XCTAssertEqual(fields.map(\.value), ["value", "sf:lock", "sf:heart"])
        ItemMetadata.set("vaultpass:icon", value: "", in: &fields)
        XCTAssertEqual(fields.map(\.value), ["value", "sf:heart"], "clearing removes the read field only")
    }
    func testLinkedSignInResolutionRejectsCyclesAndMissingTargets() throws {
        let a = ItemMetadata(fields: [field("vaultpass:sign-in-with", "item:b")])
        let b = ItemMetadata(fields: [field("vaultpass:sign-in-with", "item:a")])
        XCTAssertEqual(a.signInItemID, "b")
        XCTAssertThrowsError(try a.resolveSignInChain(itemID: "a", metadata: ["a": a, "b": b]))
        XCTAssertThrowsError(try a.resolveSignInChain(itemID: "a", metadata: ["a": a]))
        let provider = ItemMetadata(fields: [field("vaultpass:sign-in-with", "Google")])
        XCTAssertEqual(try a.resolveSignInChain(itemID: "a", metadata: ["a": a, "b": provider]), ["b"])
        XCTAssertNil(provider.signInItemID)
    }


    // MARK: Names of VaultPass's own fields

    func testInternalFieldNamesReadAsWords() {
        var settings = FieldIntegrationSettings()
        XCTAssertEqual(InternalFieldName.label("vaultpass:priority", configuration: settings), "Login Priority")
        XCTAssertEqual(InternalFieldName.label("prizm:related", configuration: settings), "Related Items")
        XCTAssertEqual(InternalFieldName.label("vaultpass:some-new.thing", configuration: settings), "Some New Thing")
        XCTAssertEqual(InternalFieldName.label("My field", configuration: settings), "My field")
        settings.priority.isEnabled = false
        XCTAssertEqual(InternalFieldName.label("vaultpass:priority", configuration: settings), "Login Priority",
                       "also with the feature off")
        for template in ItemTemplate.allCases {
            for field in template.fields {
                let label = InternalFieldName.label(template.prefix + field.key, configuration: settings)
                XCTAssertEqual(label, field.label)
                XCTAssertFalse(label.contains("vaultpass"), label)
            }
        }
    }

    @MainActor
    func testPreferenceSwitchStandsForItsFieldOnlyWhenItSaysItAll() {
        let settings = FieldIntegrationSettings()
        func field(_ value: String) -> [DraftCustomField] {
            [DraftCustomField(CustomField(name: "Note", value: "x", type: .text, linkedId: nil)),
             DraftCustomField(CustomField(name: "vaultpass:priority", value: value, type: .text, linkedId: nil))]
        }
        XCTAssertEqual(LoginPreference.managedIndex(field("1"), configuration: settings), 1)
        XCTAssertNil(LoginPreference.managedIndex(field("10"), configuration: settings), "a number set by hand stays editable")
        var off = settings
        off.priority.isEnabled = false
        XCTAssertNil(LoginPreference.managedIndex(field("1"), configuration: off))
    }
}
