import XCTest
@testable import VaultPass

final class ImportedDetailTests: XCTestCase {
    func testImportedIconNames() {
        for name in ["vaultpass-icon.png", "prizm-icon.png"] {
            XCTAssertTrue(attachment(name).isItemIcon, name)
        }
        for name in ["icon.png", "ICON.PNG", "icon.jpeg", "icon.webp", "icon.pdf", "holiday.png", "my-icon.png", "VAULTPASS-ICON.PNG", "PRIZM-ICON.PNG"] {
            XCTAssertFalse(attachment(name).isItemIcon, name)
        }
    }

    func testWiFiNameFallbackRequiresContext() {
        let fields = [CustomField(name: "wifi_password", value: "example", type: .hidden, linkedId: nil)]
        XCTAssertNil(WiFiNetwork(customFields: fields))
        XCTAssertEqual(WiFiNetwork(customFields: fields, itemName: "cafe_행복마루_5G", isSecureNote: true)?.ssid, "cafe_행복마루_5G")
        XCTAssertNil(WiFiNetwork(customFields: fields, itemName: "Ordinary login"))
        let marked = fields + [CustomField(name: "apple_sync_wifi", value: "true", type: .hidden, linkedId: nil)]
        XCTAssertEqual(WiFiNetwork(customFields: marked, itemName: "Cafe")?.ssid, "Cafe")
        let explicit = fields + [CustomField(name: "SSID", value: "Explicit", type: .text, linkedId: nil)]
        XCTAssertEqual(WiFiNetwork(customFields: explicit, itemName: "Fallback", isSecureNote: true)?.ssid, "Explicit")
    }

    /// The Wi-Fi section shows these fields, so the custom field list must not repeat them.
    func testWiFiFieldsAreClaimedByTheWiFiSection() {
        let fields = [CustomField(name: "Note", value: "keep", type: .text, linkedId: nil),
                      CustomField(name: "wifi_password", value: "example", type: .hidden, linkedId: nil),
                      CustomField(name: "apple_sync_wifi", value: "true", type: .hidden, linkedId: nil)]
        XCTAssertEqual(WiFiNetwork.fieldIndices(in: fields, itemName: "Cafe"), [1, 2])
        XCTAssertEqual(WiFiNetwork.fieldIndices(in: Array(fields.prefix(2)), itemName: "Login"), [], "Not a network: nothing is claimed")
        XCTAssertEqual(CustomFieldsSection.visibleIndices(fields, hiding: WiFiNetwork.fieldIndices(in: fields, itemName: "Cafe")), [0])
    }

    func testImportedSectionPathUsesLastSeparator() {
        let fields = [CustomField(name: "Saved on example.com · sign in with · Provider", value: "Example", type: .text, linkedId: nil), CustomField(name: "Saved on example.com · sign in with · Account", value: "Example", type: .text, linkedId: nil)]
        let layout = CustomFieldSections.layout(fields)
        XCTAssertEqual(layout.names, ["Saved on example.com · sign in with"])
        XCTAssertEqual(layout.member, [0, 0])
        XCTAssertEqual(CustomFieldSections.displayLabel(fields[0].name), "Provider")
    }

    @MainActor
    func testIconAttachmentsAreOnlyHiddenInDisplayMode() {
        let files = [attachment("vaultpass-icon.png"), attachment("icon.png"), attachment("holiday.png")]
        XCTAssertEqual(ItemIconAttachment.candidate(in: files)?.fileName, "icon.png")
        XCTAssertEqual(AttachmentsSectionView.visibleAttachments(files, isEditing: false).map(\.fileName), ["vaultpass-icon.png", "holiday.png"])
        XCTAssertEqual(AttachmentsSectionView.visibleAttachments(files, isEditing: true), files)
        XCTAssertEqual(AttachmentsSectionView.visibleAttachments(files, isEditing: false, metadataIcon: .attachment(files[0].id)), Array(files.dropFirst()))
        XCTAssertEqual(AttachmentsSectionView.visibleAttachments(files, isEditing: false, metadataIcon: .attachment("other")), Array(files.dropFirst()),
                       "a reference to a missing attachment draws the uploaded icon, so that file is the hidden one")
    }

    func testFallbackUsesWiFiSpecificPassword() {
        let fields = [CustomField(name: "Password", value: "account", type: .hidden, linkedId: nil),
                      CustomField(name: "WPA Key", value: "wireless", type: .hidden, linkedId: nil)]
        XCTAssertEqual(WiFiNetwork(customFields: fields, itemName: "Cafe", isSecureNote: true)?.password, "wireless")
    }

    func testNetworkPasswordDoesNotUseNoteTitle() {
        for name in ["Network Password", "Network Key"] {
            let fields = [CustomField(name: name, value: "secret", type: .hidden, linkedId: nil)]
            XCTAssertNil(WiFiNetwork(customFields: fields, itemName: "Private note", isSecureNote: true))
        }
    }

    func testImportedSectionsAreDisplayOnlyAndRequireRepeatedPrefix() {
        let single = [CustomField(name: "Home · Phone", value: "123", type: .text, linkedId: nil)]
        XCTAssertTrue(CustomFieldSections.layout(single).names.isEmpty)
        let fields = single + [CustomField(name: "Home · Email", value: "example", type: .text, linkedId: nil)]
        XCTAssertEqual(CustomFieldSections.layout(fields).names, ["Home"])
        let draft = CustomFieldSectionDraft(fields.map(DraftCustomField.init))
        XCTAssertTrue(draft.sections.isEmpty)
        XCTAssertEqual(draft.fields().map(\.customField), fields)
        let stored = fields + [CustomField(name: CustomFieldSections.fieldName, value: "invalid", type: .text, linkedId: nil)]
        XCTAssertTrue(CustomFieldSections.layout(stored).names.isEmpty)
    }

    func testRebuiltDraftFieldsKeepSourceIndicesAndEqualityIgnoresProvenance() {
        let values = [CustomField(name: "Duplicate", value: "first", type: .text, linkedId: nil),
                      CustomField(name: "Duplicate", value: "second", type: .text, linkedId: nil)]
        let originals = values.enumerated().map { DraftCustomField($0.element, sourceIndex: $0.offset + 4) }
        let rebuilt = DraftCustomField.rebuilding(ItemTags.setting(["tag"], in: values), preserving: originals)
        XCTAssertEqual(Array(rebuilt.prefix(2)).map(\.sourceIndex), [4, 5])
        XCTAssertEqual(originals[0], DraftCustomField(values[0]))
        XCTAssertEqual(Array(rebuilt.prefix(2)), originals)
    }

    func testRebuildingChangedValuePreservesRichDetails() {
        let field = CustomField(name: "Choice", value: "old", type: .text, linkedId: nil)
        var original = DraftCustomField(field, sourceIndex: 3)
        original.kind = .choice
        original.choices = ["old", "new"]
        original.country = "KR"
        let changed = CustomField(name: "Choice", value: "new", type: .hidden, linkedId: nil)
        let rebuilt = DraftCustomField.rebuilding([changed], preserving: [original])[0]
        XCTAssertEqual(rebuilt.kind, original.kind)
        XCTAssertEqual(rebuilt.choices, original.choices)
        XCTAssertEqual(rebuilt.country, original.country)
        XCTAssertEqual(rebuilt.sourceIndex, 3)
        XCTAssertEqual(rebuilt.value, "new")
        XCTAssertEqual(rebuilt.type, .hidden)
    }

    func testStoredSectionsDoNotInferLabels() {
        let fields = [CustomField(name: "Home · Phone", value: "123", type: .text, linkedId: nil)]
        let sections = CustomFieldSections(sections: [.init(name: "Contact", fields: [.init(name: fields[0].name, occurrence: 0)])])
        let stored = fields + [CustomField(name: CustomFieldSections.fieldName, value: sections.encoded(), type: .text, linkedId: nil)]
        let layout = CustomFieldSections.layout(stored)
        XCTAssertFalse(layout.usedFallback)
        XCTAssertEqual(layout.member[0], 0)
    }

    private func attachment(_ name: String) -> Attachment {
        Attachment(id: name, fileName: name, encryptedKey: "", size: 0, sizeName: "", url: nil, isUploadIncomplete: false)
    }
}
