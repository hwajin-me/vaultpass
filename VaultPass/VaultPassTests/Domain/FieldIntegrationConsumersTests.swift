import SwiftUI
import XCTest
@testable import VaultPass

/// Every reader of a feature field follows Settings > Custom Fields: renamed names are read,
/// earlier and default names still are, and a feature switched off reads nothing.
@MainActor
final class FieldIntegrationConsumersTests: XCTestCase {
    private typealias Feature = FieldIntegrationSettings.Feature

    private func text(_ name: String, _ value: String) -> CustomField {
        CustomField(name: name, value: value, type: .text, linkedId: nil)
    }

    private func draft(_ name: String, _ value: String) -> DraftCustomField {
        DraftCustomField(text(name, value))
    }

    private func renamed(_ feature: Feature, to name: String) -> FieldIntegrationSettings {
        var settings = FieldIntegrationSettings()
        settings[feature].fieldName = name
        return settings
    }

    private func off(_ feature: Feature) -> FieldIntegrationSettings {
        var settings = FieldIntegrationSettings()
        settings[feature].isEnabled = false
        return settings
    }

    private func note(_ id: String, _ fields: [CustomField], name: String? = nil) -> VaultItem {
        VaultItem(id: id, name: name ?? "Note \(id)", isFavorite: false, isDeleted: false,
                  creationDate: SecurityCheckFixtures.now, revisionDate: SecurityCheckFixtures.now,
                  content: .secureNote(SecureNoteContent(notes: nil, customFields: fields)))
    }

    // MARK: - Item Type

    func testTemplateReadsConfiguredAndDefaultNamesAndNothingWhenOff() {
        let kind = renamed(.itemType, to: "Kind")
        XCTAssertEqual(ItemTemplate.parse([text("Kind", "passport")], configuration: kind), .passport)
        XCTAssertEqual(ItemTemplate.parse([text("vaultpass:template", "passport")], configuration: kind), .passport,
                       "items saved before the rename keep their type")
        XCTAssertNil(ItemTemplate.parse([text("vaultpass:template", "passport")], configuration: off(.itemType)))
    }

    func testTemplateSerializeWritesTheConfiguredNameOnly() {
        let kind = renamed(.itemType, to: "Kind")
        let fields = ItemTemplate.passport.serialize([:], preserving: [text("vaultpass:template", "passport")],
                                                     configuration: kind)
        XCTAssertEqual(fields.filter { $0.name == "Kind" }.map(\.value), ["passport"])
        XCTAssertFalse(fields.contains { $0.name == "vaultpass:template" })
    }

    func testFieldDiffTreatsAnOffMarkerAsAnOrdinaryField() {
        let before = note("n", [])
        let after = note("n", [text("vaultpass:template", "passport")])
        let offDeltas = ItemFieldDiff.deltas(from: before, to: after, configuration: off(.itemType))
        XCTAssertTrue(offDeltas.contains { $0.label == "vaultpass:template" })
        let onDeltas = ItemFieldDiff.deltas(from: before, to: after, configuration: FieldIntegrationSettings())
        XCTAssertFalse(onDeltas.contains { $0.label == "vaultpass:template" }, "the marker is not content while on")
    }

    // MARK: - Expiry

    func testDocumentExpiryFollowsTheConfiguredNameAndSwitch() {
        let calendar = ItemTemplate.dateCalendar
        let item = note("e", [text("Ablauf", "2027-01-31")])
        XCTAssertNotNil(SecurityCheckAnalyzer.documentExpiryDay(item, calendar: calendar,
                                                                configuration: renamed(.expiry, to: "Ablauf")))
        XCTAssertNil(SecurityCheckAnalyzer.documentExpiryDay(item, calendar: calendar,
                                                             configuration: FieldIntegrationSettings()))
        let common = note("c", [text("Valid until", "2027-01-31")])
        XCTAssertNotNil(SecurityCheckAnalyzer.documentExpiryDay(common, calendar: calendar,
                                                                configuration: FieldIntegrationSettings()))
        XCTAssertNil(SecurityCheckAnalyzer.documentExpiryDay(common, calendar: calendar, configuration: off(.expiry)),
                     "switched off, custom fields are not read as expiry dates")
    }

    // MARK: - Export

    func testExportUsesDefaultNamesForRenamedFeatureFields() {
        let logo = renamed(.icon, to: "Logo")
        let exported = CredentialExchangeMapper.portableNames([text("Logo", "sf:star"), text("Expiry", "2027-01-31")],
                                                              configuration: logo)
        XCTAssertEqual(exported.map(\.name), ["vaultpass:icon", "Expiry"])
        let both = CredentialExchangeMapper.portableNames([text("Logo", "sf:star"), text("vaultpass:icon", "sf:moon")],
                                                          configuration: logo)
        XCTAssertEqual(both.map(\.name), ["Logo", "vaultpass:icon"], "never two fields with one default name")
        var logoOff = logo
        logoOff.icon.isEnabled = false
        XCTAssertEqual(CredentialExchangeMapper.portableNames([text("Logo", "sf:star")], configuration: logoOff).map(\.name),
                       ["Logo"])
    }

    // MARK: - Editors and detail

    func testEditorHidesControlsOfSwitchedOffFeatures() {
        XCTAssertEqual(ItemMetadataEditSection.visibleFeatures(FieldIntegrationSettings()), [.signIn, .icon, .related])
        XCTAssertEqual(ItemMetadataEditSection.visibleFeatures(off(.icon)), [.signIn, .related])
    }

    func testCustomFieldListHidesOnlyTextFieldsAnEnabledFeatureReads() {
        let hidden = CustomField(name: "vaultpass:icon", value: "x", type: .hidden, linkedId: nil)
        let fields = [text("vaultpass:icon", "sf:star"), hidden, text("Note", "n")]
        XCTAssertEqual(CustomFieldsSection.visibleFields(fields, configuration: FieldIntegrationSettings()).map(\.type),
                       [.hidden, .text])
        XCTAssertEqual(CustomFieldsSection.visibleFields(fields, configuration: off(.icon)).count, 3)
    }

    /// A positive priority is shown by the login's own controls, so the field is hidden; a
    /// value they cannot show (zero, negative, words) stays an ordinary field.
    func testPriorityFieldIsHiddenOnlyWhileTheControlsShowIt() {
        let configuration = FieldIntegrationSettings()
        for (value, hidden) in [("1", true), ("5", true), ("0", false), ("-3", false), ("high", false)] {
            let fields = [text("vaultpass:priority", value), text("Note", "n")]
            XCTAssertEqual(CustomFieldsSection.visibleFields(fields, configuration: configuration).map(\.name),
                           hidden ? ["Note"] : ["vaultpass:priority", "Note"], value)
        }
        XCTAssertEqual(CustomFieldsSection.visibleFields([text("vaultpass:priority", "1")], configuration: off(.priority)).count, 1)
    }

    func testPreferOnThisSiteWritesTheConfiguredPriorityField() {
        let rank = renamed(.priority, to: "Rank")
        var fields = [draft("Other", "x")]
        LoginPreference.setPreferred(true, in: &fields, configuration: rank)
        XCTAssertEqual(fields.first { $0.name == "Rank" }?.value, "1")
        XCTAssertTrue(LoginPreference.isPreferred(fields, configuration: rank))
        LoginPreference.setPreferred(false, in: &fields, configuration: rank)
        XCTAssertFalse(fields.contains { $0.name == "Rank" })
        XCTAssertEqual(fields.map(\.name), ["Other"])

        var manual = [draft("vaultpass:priority", "5")]
        XCTAssertTrue(LoginPreference.isPreferred(manual, configuration: FieldIntegrationSettings()))
        LoginPreference.setPreferred(true, in: &manual, configuration: FieldIntegrationSettings())
        XCTAssertEqual(manual.first?.value, "5", "a hand-set priority is kept while on")
        XCTAssertNil(LoginPreference.binding(for: .constant([]), configuration: off(.priority)))
    }

    func testMetadataIndexReadsWithItsConfiguration() {
        let links = renamed(.related, to: "Links")
        let a = note("a", [text("Links", "b")], name: "A")
        let b = note("b", [], name: "B")
        XCTAssertEqual(ItemMetadataIndex(items: [a, b], configuration: links).related(to: b).map(\.id), ["a"])
        XCTAssertEqual(ItemMetadataIndex(items: [a, b], configuration: FieldIntegrationSettings()).related(to: b), [])
    }

    // MARK: - Renamed fields (review fixes)

    func testSavingAChangedValueMovesTheFieldThatWasRead() {
        let logo = renamed(.icon, to: "Logo")
        var fields = [draft("vaultpass:icon", "sf:star")]
        ItemMetadata.set("Logo", value: "sf:moon", in: &fields, configuration: logo)
        XCTAssertEqual(fields.map(\.name), ["Logo"], "no stale copy stays under the earlier name")
        XCTAssertEqual(fields.first?.value, "sf:moon")
        ItemMetadata.set("Logo", value: "", in: &fields, configuration: logo)
        XCTAssertTrue(fields.isEmpty, "clearing does not bring the old value back")
    }

    func testOnlyTheFieldAFeatureReadsIsHidden() {
        let logo = renamed(.icon, to: "Logo")
        let fields = [text("Logo", "sf:star"), text("vaultpass:icon", "sf:moon"), text("Note", "n")]
        XCTAssertEqual(ItemMetadata.reservedIndices(in: fields, configuration: logo), [0])
        XCTAssertEqual(ItemMetadata.unreservedFields(fields, configuration: logo).map(\.name), ["vaultpass:icon", "Note"],
                       "an unread copy under an earlier name stays visible")
        XCTAssertEqual(CustomFieldsSection.visibleFields(fields, configuration: logo).map(\.name), ["vaultpass:icon", "Note"])
    }

    func testPreferOffClearsEveryPriorityAlias() {
        let rank = renamed(.priority, to: "Rank")
        var fields = [draft("Rank", "2"), draft("vaultpass:priority", "3"), draft("Other", "x")]
        XCTAssertTrue(LoginPreference.isPreferred(fields, configuration: rank))
        LoginPreference.setPreferred(false, in: &fields, configuration: rank)
        XCTAssertFalse(LoginPreference.isPreferred(fields, configuration: rank))
        XCTAssertEqual(fields.map(\.name), ["Other"])

        var negative = [draft("Rank", "-2"), draft("vaultpass:priority", "3")]
        XCTAssertFalse(LoginPreference.isPreferred(negative, configuration: rank), "read like ranking: configured name first")
        LoginPreference.setPreferred(true, in: &negative, configuration: rank)
        XCTAssertTrue(LoginPreference.isPreferred(negative, configuration: rank))
    }

    func testDuplicateDropsAttachmentIconsEvenWithIconOff() {
        let saved = FieldIntegrations.current
        defer { FieldIntegrations.update(saved) }
        FieldIntegrations.update(off(.icon))
        let item = note("d", [text("vaultpass:icon", "attachment:abc"), text("Note", "n")])
        let copy = ItemDuplicate.draft(from: item)
        XCTAssertEqual(copy.metadataFields.map(\.name), ["Note"])

        let symbol = note("s", [text("vaultpass:icon", "sf:star")])
        XCTAssertEqual(ItemDuplicate.draft(from: symbol).metadataFields.map(\.value), ["sf:star"], "non-attachment icons stay")
    }

    // MARK: - Search

    func testSearchIndexRebuildsWhenTheConfigurationChanges() throws {
        let saved = FieldIntegrations.current
        defer { FieldIntegrations.update(saved) }
        FieldIntegrations.update(FieldIntegrationSettings())
        let items = [note("s", [text("vaultpass:sign-in-with", "Google")])]
        var index = VaultSearchIndex()
        index.rebuild(items: items, folders: [], collections: [], organizations: [])
        XCTAssertEqual(try index.search(VaultSearchQuery("google"), in: items).matches["s"]?.field, .signInWith)

        FieldIntegrations.update(off(.signIn))
        index.rebuild(items: items, folders: [], collections: [], organizations: [])
        let field = try index.search(VaultSearchQuery("google"), in: items).matches["s"]?.field
        XCTAssertNotNil(field)
        XCTAssertNotEqual(field, .signInWith, "switched off, the field is an ordinary custom field")
    }

    // MARK: - Favorites

    func testFavoriteMenuTitleNamesTheChange() {
        let item = note("f", [])
        XCTAssertEqual(VaultMenuAction.favorite.title(for: item), "Add to Favorites")
        XCTAssertEqual(VaultMenuAction.favorite.symbol(for: item), "star")
        let favorite = VaultItem(id: "g", name: "Fav", isFavorite: true, isDeleted: false,
                                 creationDate: SecurityCheckFixtures.now, revisionDate: SecurityCheckFixtures.now,
                                 content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
        XCTAssertEqual(VaultMenuAction.favorite.title(for: favorite), "Remove from Favorites")
        XCTAssertEqual(VaultMenuAction.favorite.symbol(for: favorite), "star.slash")
    }
}
