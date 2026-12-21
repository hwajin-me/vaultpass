import XCTest
@testable import VaultPass

final class FieldIntegrationSettingsTests: XCTestCase {
    func testLegacyDefaultsRemainReadableAndValid() throws {
        let settings = FieldIntegrationSettings()
        for feature in Feature.allCases {
            XCTAssertTrue(settings.readNames(feature).contains(LegacyNames.field(feature.defaultName)))
        }
        XCTAssertNoThrow(try settings.validate())
        XCTAssertNotNil(settings.renameProblem(.icon, to: LegacyNames.field("vaultpass:sections")))
        XCTAssertNotNil(settings.renameProblem(.icon, to: LegacyNames.field("vaultpass:passport.number")))
    }

    private typealias Feature = FieldIntegrationSettings.Feature

    private func text(_ name: String, _ value: String) -> CustomField {
        CustomField(name: name, value: value, type: .text, linkedId: nil)
    }

    private func renamed(_ feature: Feature, to name: String) -> FieldIntegrationSettings {
        var settings = FieldIntegrationSettings()
        settings[feature].fieldName = name
        return settings
    }

    func testDefaultsAreTodaysNamesAllOn() {
        let settings = FieldIntegrationSettings()
        XCTAssertEqual(settings.signIn.fieldName, "vaultpass:sign-in-with")
        XCTAssertEqual(settings.icon.fieldName, "vaultpass:icon")
        XCTAssertEqual(settings.related.fieldName, "vaultpass:related")
        XCTAssertEqual(settings.itemType.fieldName, "vaultpass:template")
        XCTAssertTrue(Feature.allCases.allSatisfy { settings[$0].isEnabled })
        XCTAssertNoThrow(try settings.validate())
    }

    func testDecodingIsTolerant() throws {
        let empty = try JSONDecoder().decode(FieldIntegrationSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, FieldIntegrationSettings())
        let partial = try JSONDecoder().decode(FieldIntegrationSettings.self,
                                               from: Data(#"{"icon":{"isEnabled":false},"future":{"x":1}}"#.utf8))
        XCTAssertFalse(partial.icon.isEnabled)
        XCTAssertEqual(partial.icon.fieldName, "vaultpass:icon")
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"schemaVersion":2}"#.utf8))
        XCTAssertEqual(settings.fieldIntegrations, FieldIntegrationSettings())
        let roundTrip = try JSONDecoder().decode(FieldIntegrationSettings.self,
                                                 from: JSONEncoder().encode(renamed(.icon, to: "Logo")))
        XCTAssertEqual(roundTrip.icon.fieldName, "Logo")
    }

    func testRenamedFeatureReadsNewNameThenOldName() {
        let config = renamed(.signIn, to: "Sign in via")
        let old = ItemMetadata(fields: [text("vaultpass:sign-in-with", "Google")], configuration: config)
        XCTAssertEqual(old.signInWith, "Google", "data saved under the default name keeps working")
        let both = ItemMetadata(fields: [text("vaultpass:sign-in-with", "Google"), text("Sign in via", "Apple")], configuration: config)
        XCTAssertEqual(both.signInWith, "Apple")
        XCTAssertTrue(ItemMetadata.isReserved("Sign in via", configuration: config))
        XCTAssertTrue(ItemMetadata.isReserved("vaultpass:sign-in-with", configuration: config))
    }

    func testFeatureOffIgnoresFieldAndShowsItAsOrdinary() {
        var config = FieldIntegrationSettings()
        config.icon.isEnabled = false
        let metadata = ItemMetadata(fields: [text("vaultpass:icon", "sf:star")], configuration: config)
        XCTAssertNil(metadata.icon)
        XCTAssertFalse(ItemMetadata.isReserved("vaultpass:icon", configuration: config))
        config.icon.isEnabled = true
        XCTAssertEqual(ItemMetadata(fields: [text("vaultpass:icon", "sf:star")], configuration: config).icon, .symbol("star"),
                       "turning it on again restores the feature")
    }

    func testPlainValuesWork() {
        let metadata = ItemMetadata(fields: [text("vaultpass:sign-in-with", "Google"),
                                             text("vaultpass:icon", "https://example.com/logo.png")],
                                    configuration: FieldIntegrationSettings())
        XCTAssertEqual(metadata.signInWith, "Google")
        XCTAssertEqual(metadata.icon, .url(URL(string: "https://example.com/logo.png")!))
    }

    func testSavingMovesOnlyCarriedOverValues() {
        let config = renamed(.icon, to: "Logo")
        var carried = [DraftCustomField(text("vaultpass:icon", "sf:star"))]
        ItemMetadata.set("Logo", value: "sf:star", in: &carried, configuration: config)
        XCTAssertEqual(carried.map(\.name), ["Logo"])

        var cleared = [DraftCustomField(text("vaultpass:icon", "sf:star"))]
        ItemMetadata.set("Logo", value: "", in: &cleared, configuration: config)
        XCTAssertTrue(cleared.isEmpty, "the editor showed the fallback value and the user cleared it")

        var replaced = [DraftCustomField(text("vaultpass:icon", "sf:star")), DraftCustomField(text("Logo", "sf:key"))]
        ItemMetadata.set("Logo", value: "sf:bolt", in: &replaced, configuration: config)
        XCTAssertEqual(Set(replaced.map(\.name)), ["vaultpass:icon", "Logo"], "a value that was not carried over is kept")

        var unrelated = [DraftCustomField(text("Notes", "x"))]
        ItemMetadata.set("Logo", value: "sf:star", in: &unrelated, configuration: config)
        XCTAssertEqual(Set(unrelated.map(\.name)), ["Notes", "Logo"])
    }

    func testEditorValueFallsBack() {
        let config = renamed(.related, to: "See also")
        let fields = [DraftCustomField(text("vaultpass:related", "a, b"))]
        XCTAssertEqual(ItemMetadata.storedValue(.related, in: fields, configuration: config), "a, b")
    }

    func testValidationMessages() {
        XCTAssertNotNil(renamed(.icon, to: "").problem(for: .icon))
        XCTAssertNotNil(renamed(.icon, to: " Logo").problem(for: .icon))
        XCTAssertNotNil(renamed(.icon, to: String(repeating: "a", count: 65)).problem(for: .icon))
        XCTAssertNotNil(renamed(.icon, to: "VAULTPASS:RELATED").problem(for: .icon), "names must differ between features")
        let templatePrefix = ItemTemplate.allCases[0].prefix + "number"
        XCTAssertNotNil(renamed(.icon, to: templatePrefix).problem(for: .icon), "no clash with a template field")
        XCTAssertNil(renamed(.icon, to: "Logo").problem(for: .icon))
        XCTAssertThrowsError(try renamed(.icon, to: "").validate())
        var settings = AppSettings()
        settings.fieldIntegrations = renamed(.icon, to: "")
        XCTAssertThrowsError(try settings.validate(), "an invalid synced payload is refused")
    }

    func testExpiryNameIsConfigurable() {
        var config = renamed(.expiry, to: "Renew by")
        XCTAssertTrue(config.isExpiryFieldName("renew by"))
        config.expiry.isEnabled = false
        XCTAssertFalse(config.isExpiryFieldName("renew by"))
    }

    func testSharedConfigurationChangesOnce() {
        let original = FieldIntegrations.current
        defer { FieldIntegrations.update(original) }
        let revision = FieldIntegrations.revision
        let next = renamed(.icon, to: "Logo \(UUID().uuidString.prefix(4))")
        XCTAssertTrue(FieldIntegrations.update(next))
        XCTAssertFalse(FieldIntegrations.update(next), "the same configuration is not applied twice")
        XCTAssertEqual(FieldIntegrations.revision, revision &+ 1)
        XCTAssertEqual(ItemMetadata.iconName, next.icon.fieldName)
    }

    func testParsingFiveThousandItemsWithExplicitConfiguration() {
        let config = renamed(.related, to: "See also")
        let fields = (0..<5_000).map { [text("See also", "item-\($0)"), text("vaultpass:icon", "sf:star")] }
        measure {
            XCTAssertEqual(fields.map { ItemMetadata(fields: $0, configuration: config) }.count, 5_000)
        }
    }

    // MARK: Review fixes

    func testSetKeepsOtherFieldTypesWithTheSameName() {
        let config = renamed(.icon, to: "Password")
        var fields = [DraftCustomField(CustomField(name: "Password", value: "hunter2", type: .hidden, linkedId: nil)),
                      DraftCustomField(CustomField(name: "Password", value: "true", type: .boolean, linkedId: nil))]
        ItemMetadata.set("Password", value: "sf:star", in: &fields, configuration: config)
        XCTAssertEqual(fields.count, 3)
        XCTAssertEqual(fields.first { $0.type == .hidden }?.value, "hunter2")
        XCTAssertFalse(ItemMetadata.isReserved(CustomField(name: "Password", value: "x", type: .hidden, linkedId: nil), configuration: config))
        XCTAssertTrue(ItemMetadata.isReserved(CustomField(name: "Password", value: "x", type: .text, linkedId: nil), configuration: config))
    }

    func testMigrationRemovesOnlyTheCarriedField() {
        let config = renamed(.icon, to: "Logo")
        var fields = [DraftCustomField(text("vaultpass:icon", "sf:star")), DraftCustomField(text("vaultpass:icon", "sf:bolt"))]
        ItemMetadata.set("Logo", value: "sf:star", in: &fields, configuration: config)
        XCTAssertEqual(fields.map(\.name), ["vaultpass:icon", "Logo"])
        XCTAssertEqual(fields.first?.value, "sf:bolt", "a duplicate that was not read is kept")
    }

    func testNoTwoFeaturesReadTheSameField() {
        let base = FieldIntegrationSettings()
        XCTAssertNotNil(base.renameProblem(.signIn, to: "vaultpass:icon"), "another feature's default is always read")
        let logo = base.renaming(.icon, to: "Logo").settings
        XCTAssertNotNil(logo.renameProblem(.signIn, to: "logo"), "configured names are owned, any case")
        XCTAssertNotNil(logo.renameProblem(.icon, to: "vaultpass:sign-in-with"))
        XCTAssertNil(logo.renameProblem(.icon, to: "vaultpass:icon"), "back to its own default is fine")
    }

    func testCaseOnlyRenamesAreAcceptedAndSaved() {
        let base = FieldIntegrationSettings()
        XCTAssertNil(base.renameProblem(.icon, to: "VAULTPASS:ICON"))
        XCTAssertNoThrow(try base.renaming(.icon, to: "VAULTPASS:ICON").settings.validate(),
                         "what the rename field accepts must also save")
        let logo = base.renaming(.icon, to: "Logo").settings
        let lower = logo.renaming(.icon, to: "logo").settings
        XCTAssertNoThrow(try lower.validate())
        XCTAssertEqual(ItemMetadata(fields: [text("Logo", "sf:star")], configuration: lower).icon, .symbol("star"),
                       "the earlier spelling keeps working")
        var clash = renamed(.signIn, to: "Logo")
        clash.icon.fieldName = "logo"
        XCTAssertThrowsError(try clash.validate(), "two features still may not share a name in any case")
    }

    func testEarlierNamesKeepWorkingAndAreBounded() {
        var config = FieldIntegrationSettings().renaming(.icon, to: "Logo").settings
        config = config.renaming(.icon, to: "Badge").settings
        XCTAssertEqual(config.icon.previousNames, ["Logo"])
        XCTAssertEqual(ItemMetadata(fields: [text("Logo", "sf:star")], configuration: config).icon, .symbol("star"))
        XCTAssertEqual(config.ownedNames(.icon), ["Badge", "Logo", "vaultpass:icon", LegacyNames.field("vaultpass:icon")])
        for index in 0..<8 { config = config.renaming(.icon, to: "Name \(index)").settings }
        XCTAssertEqual(config.icon.previousNames.count, FieldIntegrationSettings.maximumPreviousNames)
        XCTAssertNoThrow(try config.validate())
    }

    func testTakingAnEarlierNameMovesOwnershipWithNotice() throws {
        var config = FieldIntegrationSettings().renaming(.icon, to: "Logo").settings
        config = config.renaming(.icon, to: "Badge").settings
        XCTAssertNil(config.renameProblem(.signIn, to: "Logo"))
        let (next, notice) = config.renaming(.signIn, to: "Logo")
        XCTAssertFalse(next.icon.previousNames.contains("Logo"))
        XCTAssertNotNil(notice)
        XCTAssertNoThrow(try next.validate())
        XCTAssertEqual(next.feature(reading: "Logo"), .signIn)
    }

    func testSyncedPayloadWithSharedNamesIsRefused() {
        var config = FieldIntegrationSettings()
        config.icon.previousNames = ["vaultpass:related"]
        XCTAssertThrowsError(try config.validate())
        config = FieldIntegrationSettings()
        config.icon.previousNames = Array(repeating: "x", count: 6).enumerated().map { "Old \($0.offset)" }
        XCTAssertThrowsError(try config.validate(), "earlier names are bounded")
    }

    func testPriorityFeatureDefaults() {
        let config = FieldIntegrationSettings()
        XCTAssertEqual(config.priority.fieldName, "vaultpass:priority")
        XCTAssertTrue(config.priority.isEnabled)
        XCTAssertTrue(ItemMetadata.isReserved(text("vaultpass:priority", "10"), configuration: config),
                      "a positive priority is shown by Prefer on this site")
        XCTAssertFalse(ItemMetadata.isReserved(text("vaultpass:priority", "-2"), configuration: config),
                       "a priority no control shows stays visible and editable")
    }

    // MARK: AutoFill order

    func testLoginOrderIsTolerantAndShared() throws {
        XCTAssertEqual(LoginOrder(storedValue: nil), .bestMatch)
        XCTAssertEqual(LoginOrder(storedValue: "future"), .bestMatch)
        XCTAssertEqual(LoginOrder(storedValue: "name"), .name)
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).loginOrder, .bestMatch)
        XCTAssertNil(SharedPreferences.store, "tests never touch the shared App Group")

        let shared = AppDefaults.ephemeral()
        let config = FieldIntegrationSettings().renaming(.icon, to: "Logo").settings
        try SharedPreferences.publish(loginOrder: .recentlyUsed, fieldIntegrations: config, to: shared)
        XCTAssertEqual(SharedPreferences.loginOrder(in: shared), .recentlyUsed)
        XCTAssertEqual(SharedPreferences.fieldIntegrations(in: shared), config)
        XCTAssertEqual(SharedPreferences.fieldIntegrations(in: AppDefaults.ephemeral()), FieldIntegrationSettings())
    }
}

