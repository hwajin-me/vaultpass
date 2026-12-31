import XCTest
@testable import VaultPass

/// Custom field sections: the stored format, reading with fallbacks, edits that keep
/// membership, and the detail pane's grouping.
@MainActor
final class CustomFieldSectionsTests: XCTestCase {
    func testDirectoryPresetRoundTripsAndDeletesOnlyItsOwnFields() {
        var draft = CustomFieldSectionDraft(drafts([field("Domain", "original")]))
        draft.addActiveDirectory()
        draft.addActiveDirectory()
        var parsed = CustomFieldSectionDraft(draft.fields())
        XCTAssertEqual(parsed.sections, ["Active Directory (LDAP)"])
        XCTAssertEqual(parsed.entries.filter { $0.section == 0 }.map(\.field.name),
                       ["Domain", "LDAP Server", "Port", "Base DN", "Bind DN", "User Principal Name", "sAMAccountName"])
        parsed.deleteSection(0)
        XCTAssertEqual(parsed.fields().map(\.customField), [field("Domain", "original")])
    }

    private func field(_ name: String, _ value: String? = "v", _ type: CustomFieldType = .text) -> CustomField {
        CustomField(name: name, value: value, type: type, linkedId: nil)
    }
    private func storage(_ value: String) -> CustomField { field(CustomFieldSections.fieldName, value) }
    private func drafts(_ fields: [CustomField]) -> [DraftCustomField] { fields.map(DraftCustomField.init) }
    /// Section name of each non-storage field, by name ("-" when ungrouped).
    private func membership(_ fields: [DraftCustomField]) -> [String] {
        let layout = CustomFieldSections.layout(fields.map(\.customField))
        return fields.indices.filter { $0 != layout.storage }.map { index in
            "\(fields[index].name)=\(layout.member[index].map { layout.names[$0] } ?? "-")"
        }
    }

    func testLegacySectionsStorageIsRecognized() {
        let legacy = field(LegacyNames.field(CustomFieldSections.fieldName), "{}")
        XCTAssertEqual(CustomFieldSections.storageIndex(in: [legacy]), 0)
        XCTAssertEqual(CustomFieldSections.storageIndex(in: drafts([legacy])), 0)
    }

    func testColonNamesAreNotInventedSectionsWithoutMetadata() {
        let fields = [field("Bank: PIN"), field("Work: ID")]
        let groups = CustomFieldsSection.groups(fields, configuration: FieldIntegrationSettings()).groups
        XCTAssertEqual(groups.map(\.title), ["Custom Fields"])
        XCTAssertEqual(groups.first?.fields.map(\.name), ["Bank: PIN", "Work: ID"])
    }

    // MARK: Format

    func testEncodingRoundTripsAndIsStable() throws {
        let sections = CustomFieldSections(sections: [
            .init(name: "Bank / Card", fields: [.init(name: "Account", occurrence: 0), .init(name: "PIN", occurrence: 1)]),
            .init(name: "", fields: []),
        ])
        let text = sections.encoded()
        XCTAssertEqual(text, #"{"sections":[{"fields":[{"field":"Account"},{"field":"PIN","n":1}],"name":"Bank / Card"},{"fields":[],"name":""}],"v":2}"#)
        XCTAssertEqual(try CustomFieldSections.decode(text), sections)
    }

    func testUnknownKeysAreIgnoredAndBadReferencesDropped() throws {
        let decoded = try CustomFieldSections.decode(#"{"v":1,"x":true,"sections":[{"name":"A","color":"red","fields":[{"field":"F","n":-1},{"field":"G"}]},{"name":"B"}]}"#)
        XCTAssertEqual(decoded.sections.map(\.name), ["A", "B"])
        XCTAssertEqual(decoded.sections[0].fields, [.init(name: "G", occurrence: 0)])
    }

    func testUnreadableValuesAreRefused() {
        XCTAssertThrowsError(try CustomFieldSections.decode("not json")) { XCTAssertEqual($0 as? CustomFieldSections.ReadProblem, .malformed) }
        XCTAssertThrowsError(try CustomFieldSections.decode(#"{"sections":[]}"#)) { XCTAssertEqual($0 as? CustomFieldSections.ReadProblem, .malformed) }
        XCTAssertThrowsError(try CustomFieldSections.decode(#"{"v":3,"sections":[]}"#)) {
            XCTAssertEqual($0 as? CustomFieldSections.ReadProblem, .unsupportedVersion(3))
        }
        let huge = #"{"v":1,"sections":[{"name":""# + String(repeating: "a", count: CustomFieldSections.maximumBytes) + #""}]}"#
        XCTAssertThrowsError(try CustomFieldSections.decode(huge)) { XCTAssertEqual($0 as? CustomFieldSections.ReadProblem, .tooLarge) }
    }

    // MARK: Reading

    func testLayoutResolvesNamesAndOccurrences() {
        let fields = [field("PIN"), field("Account"), storage(#"{"v":1,"sections":[{"name":"Bank","fields":[{"field":"PIN","n":1},{"field":"Account"},{"field":"Gone"}]},{"name":"Other","fields":[{"field":"Account"},{"field":"PIN"}]}]}"#),
                      field("PIN")]
        let layout = CustomFieldSections.layout(fields)
        XCTAssertNil(layout.problem)
        XCTAssertEqual(layout.storage, 2)
        XCTAssertEqual(layout.names, ["Bank", "Other"])
        // The second PIN and Account are in Bank; Account claimed again by Other stays in Bank.
        XCTAssertEqual(layout.member, [1, 0, nil, 0])
    }

    func testCorruptValueLeavesEveryFieldUngroupedAndIsKeptUntilSectionsChange() {
        let fields = drafts([field("A"), storage("{broken"), field("B")])
        let layout = CustomFieldSections.layout(fields.map(\.customField))
        XCTAssertEqual(layout.problem, .malformed)
        XCTAssertEqual(layout.member, [nil, nil, nil])
        var draft = CustomFieldSectionDraft(fields)
        draft.renameField(0, to: "A2")
        XCTAssertEqual(draft.fields()[1].value, "{broken", "Renaming a field does not replace what could not be read")
        draft.addSection(named: "New")
        draft.assign(2, to: 0)
        XCTAssertEqual(membership(draft.fields()), ["A2=-", "B=New"])
    }

    func testTheSectionsFieldIsHiddenFromCustomFields() {
        let fields = [field("A"), storage("{}"), field(CustomFieldSections.fieldName, "x", .hidden)]
        XCTAssertEqual(ItemMetadata.reservedIndices(in: fields, configuration: FieldIntegrationSettings()), [1])
        XCTAssertEqual(CustomFieldsSection.visibleFields(fields, configuration: FieldIntegrationSettings()).map(\.type), [.text, .hidden])
        XCTAssertNotNil(FieldIntegrationSettings().renameProblem(.icon, to: CustomFieldSections.fieldName))
    }

    // MARK: Editing

    private func grouped() -> [DraftCustomField] {
        var draft = CustomFieldSectionDraft(drafts([field("PIN"), field("Account"), field("PIN"), field("Note")]))
        draft.addSection(named: "Bank")
        draft.addSection(named: "Work")
        draft.assign(1, to: 0)
        draft.assign(2, to: 0)
        draft.assign(3, to: 1)
        return draft.fields()
    }

    func testAddingSectionsStoresThemAndNoSectionsRemovesTheField() {
        let fields = grouped()
        XCTAssertEqual(fields.last?.name, CustomFieldSections.fieldName)
        XCTAssertEqual(membership(fields), ["PIN=-", "Account=Bank", "PIN=Bank", "Note=Work"])
        var draft = CustomFieldSectionDraft(fields)
        draft.deleteSection(0)
        draft.deleteSection(0)
        XCTAssertFalse(draft.fields().contains { $0.name == CustomFieldSections.fieldName })
        XCTAssertEqual(draft.fields().map(\.name), ["PIN"])
    }

    func testRenamingFieldsKeepsMembershipAcrossDuplicateNames() {
        var draft = CustomFieldSectionDraft(grouped())
        // The first PIN becomes Account: the grouped PIN is now the only PIN, and Account occurs twice.
        draft.renameField(0, to: "Account")
        XCTAssertEqual(membership(draft.fields()), ["Account=-", "Account=Bank", "PIN=Bank", "Note=Work"])
        draft.setField(3, DraftCustomField(CustomField(name: "Memo", value: "x", type: .text, linkedId: nil)))
        XCTAssertEqual(membership(draft.fields()), ["Account=-", "Account=Bank", "PIN=Bank", "Memo=Work"])
    }

    func testReorderingAndDeletingFieldsKeepMembership() {
        var draft = CustomFieldSectionDraft(grouped())
        draft.swapFields(0, 2)
        XCTAssertEqual(membership(draft.fields()), ["PIN=Bank", "Account=Bank", "PIN=-", "Note=Work"])
        draft.removeField(0)
        XCTAssertEqual(membership(draft.fields()), ["Account=Bank", "PIN=-", "Note=Work"])
        let reread = CustomFieldSectionDraft(draft.fields())
        XCTAssertEqual(membership(reread.fields()), ["Account=Bank", "PIN=-", "Note=Work"])
    }

    func testSectionsRenameReorderAndDelete() {
        var draft = CustomFieldSectionDraft(grouped())
        draft.renameSection(1, to: "Office")
        draft.moveSection(1, to: 0)
        XCTAssertEqual(draft.sections, ["Office", "Bank"])
        XCTAssertEqual(membership(draft.fields()), ["PIN=-", "Account=Bank", "PIN=Bank", "Note=Office"])
        draft.deleteSection(0)
        XCTAssertEqual(draft.sections, ["Bank"])
        XCTAssertEqual(membership(draft.fields()), ["PIN=-", "Account=Bank", "PIN=Bank"])
        XCTAssertEqual(draft.nextSectionName(), "Section")
        draft.addSection()
        XCTAssertEqual(draft.nextSectionName(), "Section 2")
    }

    func testDeletingSectionRemovesValuesAndRemapsSurvivingDuplicates() {
        var draft = CustomFieldSectionDraft(grouped())
        draft.deleteSection(0)
        XCTAssertEqual(draft.sections, ["Work"])
        XCTAssertEqual(draft.fields().filter { $0.name != CustomFieldSections.fieldName }.map(\.customField),
                       [field("PIN"), field("Note")])
        XCTAssertEqual(membership(CustomFieldSectionDraft(draft.fields()).fields()), ["PIN=-", "Note=Work"])
        let unchanged = draft
        draft.deleteSection(-1)
        draft.deleteSection(1)
        XCTAssertEqual(draft, unchanged)
    }

    func testDeletingSectionPreservesTagsMetadataAndTemplateFields() {
        let configuration = FieldIntegrationSettings()
        let protected = [field("Tags", "keep")]
            + ItemTemplate.bankAccount.serialize(["accountNumber": "1234"], configuration: configuration)
        let source = [field("User", "secret")] + protected
        let metadata = CustomFieldSections(sections: [
            .init(name: "Delete", fields: source.map { .init(name: $0.name, occurrence: 0) }),
        ])
        var draft = CustomFieldSectionDraft(drafts(source + [storage(metadata.encoded())]))
        draft.deleteSection(0, configuration: configuration)
        XCTAssertEqual(draft.fields().map(\.customField), protected)
    }

    func testNewFieldsJoinTheirSectionAndUngroupedEditsChangeNothing() {
        var draft = CustomFieldSectionDraft(grouped())
        draft.appendField(DraftCustomField(name: "Text", type: .text), section: 1)
        XCTAssertEqual(membership(draft.fields()), ["PIN=-", "Account=Bank", "PIN=Bank", "Note=Work", "Text=Work"])
        let plain = drafts([field("A"), field("B")])
        var untouched = CustomFieldSectionDraft(plain)
        untouched.renameField(0, to: "C")
        XCTAssertEqual(untouched.fields().map(\.name), ["C", "B"], "No sections field appears for an item without sections")
    }

    /// Saving and reading share one limit: a layout the editor accepts always reads back.
    func testALayoutTooLargeToReadBackIsRefused() {
        XCTAssertTrue(CustomFieldSections.fits(String(repeating: "a", count: CustomFieldSections.maximumBytes)))
        XCTAssertFalse(CustomFieldSections.fits(String(repeating: "a", count: CustomFieldSections.maximumBytes + 1)))
        let names = (0..<200).map { String(repeating: "n", count: 90) + "\($0)" }
        var draft = CustomFieldSectionDraft(drafts(names.map { field($0) }))
        draft.addSection(named: "Big")
        for index in 0..<100 { draft.assign(index, to: 0) }
        XCTAssertTrue(draft.fitsStorage)
        let accepted = draft.fields()
        XCTAssertNil(CustomFieldSections.layout(accepted.map(\.customField)).problem)
        for index in 100..<200 { draft.assign(index, to: 0) }
        XCTAssertFalse(draft.fitsStorage, "The editor refuses this change and keeps `accepted`")
        XCTAssertTrue(CustomFieldSectionDraft(drafts([field("A")])).fitsStorage)
    }

    // MARK: Detail

    func testGroupedPositionsPreserveDuplicateNamesAndHiddenRows() {
        let fields = [field("Work · Phone", "1"), field("Work · Phone", "2"), field("Other", "3"),
                      field("Home · Phone", "4"), field("Home · Phone", "5")]
        let groups = CustomFieldsSection.groups(fields, hiding: [0, 4], configuration: FieldIntegrationSettings()).groups
        XCTAssertEqual(groups.map(\.positions), [[2], [1], [3]])
        XCTAssertEqual(groups.map(\.inferredLabels), [false, true, true])
        for group in groups { XCTAssertEqual(group.fields, group.positions.map { fields[$0] }) }
    }

    func testDetailGroupsFollowTheSavedOrder() {
        var draft = CustomFieldSectionDraft(grouped())
        draft.addSection(named: "Empty")
        draft.addSection(named: "  ")
        draft.appendField(DraftCustomField(name: "Untitled field", type: .text), section: 3)
        draft.moveSection(1, to: 0)
        let fields = draft.fields().map(\.customField)
        let result = CustomFieldsSection.groups(fields, configuration: FieldIntegrationSettings())
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.groups.map(\.title), ["Custom Fields", "Work", "Bank", CustomFieldSections.untitledName])
        XCTAssertEqual(result.groups.map { $0.fields.map(\.name) }, [["PIN"], ["Note"], ["Account", "PIN"], ["Untitled field"]])
        let corrupt = CustomFieldsSection.groups([field("A"), storage("[]")], configuration: FieldIntegrationSettings())
        XCTAssertEqual(corrupt.problem, .malformed)
        XCTAssertEqual(corrupt.groups.map(\.title), ["Custom Fields"])
    }

    // MARK: Edit sheet helpers

    func testSectionDragPayloadAndTagTokens() {
        XCTAssertEqual(CustomFieldsEditSection.draggedSection("vaultpass-custom-field-section:2"), 2)
        XCTAssertNil(CustomFieldsEditSection.draggedSection("2"))
        XCTAssertEqual(ItemMetadataEditSection.adding(" work, Home ,,WORK\nbank", to: ["home"]), ["home", "work", "bank"])
        let fields = drafts([field("A"), field("tags", "x, y"), field("B")])
        XCTAssertEqual(CustomFieldsEditSection.tagIndices(fields), [1], "The Tags field edits in Item Metadata only")
    }
}

@MainActor
final class ReviewDemoStoreTests: XCTestCase {
    func testCreateEditFavoriteAndRemove() throws {
        let store = ReviewDemoStore()
        let original = store.items
        var draft = DraftVaultItem.blank(type: .secureNote)
        draft.name = "Packing list"
        let created = try store.save(draft)
        XCTAssertEqual(store.items, original + [created])

        var edit = DraftVaultItem(created)
        edit.name = "Weekend packing list"
        let updated = try store.save(edit)
        XCTAssertEqual(updated.id, created.id)
        XCTAssertEqual(updated.name, edit.name)
        XCTAssertEqual(store.items, original + [updated])

        store.toggleFavorite(created.id)
        let favorite = try XCTUnwrap(store.items.first { $0.id == created.id })
        XCTAssertTrue(favorite.isFavorite)
        store.remove(created.id)
        XCTAssertEqual(store.items, original)
    }

    func testResetRestoresFreshSamplesWithoutChangingAnotherSession() throws {
        let store = ReviewDemoStore()
        let other = ReviewDemoStore()
        let untouched = other.items
        let original = store.items
        let atlas = try XCTUnwrap(original.first { $0.name == "Atlas Workspace" })
        store.remove(atlas.id)
        var draft = DraftVaultItem.blank(type: .login)
        draft.name = "Temporary login"
        try store.save(draft)
        XCTAssertEqual(other.items, untouched)

        store.reset()
        XCTAssertEqual(store.items.map(\.name), original.map(\.name))
        XCTAssertTrue(Set(original.map(\.id)).isDisjoint(with: store.items.map(\.id)))
        XCTAssertEqual(other.items, untouched)
    }
}

extension ReviewDemoStoreTests {
    func testServerIsolationSharedEditsAndReadOnlyPermissions() async throws {
        let store = ReviewDemoStore()
        XCTAssertEqual(store.items.count, 100)
        let original = store.items
        let email = store.account.email
        store.login(.home)
        XCTAssertEqual(store.account.email, email)
        XCTAssertEqual(store.items.count, 80)
        store.select(.team)
        XCTAssertEqual(store.scope, .personal)
        let isolated = await store.search("Atlas Workspace", favorites: false)
        XCTAssertTrue(isolated.isEmpty)
        store.login(.alex)
        XCTAssertEqual(store.items, original)
        store.select(.team)
        XCTAssertEqual(store.items.count, 120)
        var draft = DraftVaultItem.blank(type: .secureNote)
        draft.name = "Team handover"
        let saved = try store.save(draft)
        XCTAssertEqual(saved.collectionIds, ["Atlas Team"])
        store.login(.sam)
        XCTAssertEqual(store.items.count, 60)
        store.select(.finance)
        XCTAssertEqual(store.scope, .personal)
        store.select(.team)
        let shared = try XCTUnwrap(store.items.first { $0.id == saved.id })
        XCTAssertFalse(shared.canEdit(in: [OrgCollection]()))
        XCTAssertThrowsError(try store.save(DraftVaultItem(shared)))
        XCTAssertThrowsError(try store.save(draft))
        store.remove(shared.id)
        store.toggleFavorite(shared.id)
        XCTAssertEqual(store.items.last, shared)
        store.signOut()
        XCTAssertFalse(store.signedIn.contains(.sam))
        XCTAssertEqual(store.account, .alex)
        store.select(.team)
        XCTAssertEqual(store.items.last, saved)
        store.remove(saved.id)
        store.login(.sam)
        store.select(.team)
        XCTAssertFalse(store.items.contains { $0.id == saved.id })
        store.reset()
        XCTAssertEqual(store.signedIn, [.alex])
        XCTAssertEqual(store.scope, .personal)
    }

    func testBatchedSearchMatchesSequentialAcrossBoundaries() async throws {
        let rows = DemoSamples.generate(count: 8201, prefix: "Fixture", stableIDs: true)
        var baseline = VaultSearchIndex()
        baseline.rebuild(items: rows, folders: [], collections: [], organizations: [],
                         configuration: .init(), integrationsRevision: 0)
        let batched = await VaultSearchIndex.sampleIndex(rows) { _ in }
        XCTAssertEqual(batched.count, baseline.count)
        for text in ["Fixture 02048", "Fixture 08193", "민서", "Sofia", "카드", "type:login", "missing"] {
            let query = VaultSearchQuery(text)
            let expected = try baseline.search(query, in: rows)
            let actual = try batched.search(query, in: rows)
            XCTAssertTrue(actual == expected, "Result order or matched fields changed for \(text)")
        }
    }

    func testCancelledBatchDoesNotPublishPartialIndex() async {
        let rows = DemoSamples.generate(count: 8201, prefix: "Fixture", stableIDs: true)
        let build = Task {
            await VaultSearchIndex.sampleIndex(rows) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let cancelled = await build.value
        XCTAssertEqual(cancelled.count, 0)
    }

    func testTenThousandSamplesAndSearch() async throws {
        let store = ReviewDemoStore()
        store.select(.bulk)
        let start = ContinuousClock.now
        await store.loadLargeVault()
        _ = await store.prepareSearch()
        let loaded = ContinuousClock.now
        XCTAssertEqual(Set(store.items.map(\.id)).count, 10_000)
        let queries = ["Load 10000", "member9997@", "SERVICE9997", "Seoul", "Sofía", "missing"]
        let beforeSearch = ContinuousClock.now
        var counts = [Int]()
        for _ in 0..<5 {
            counts = []
            for query in queries { counts.append(await store.search(query, favorites: false).count) }
        }
        print("DEMO_BENCH load=\(start.duration(to: loaded)) 30_searches=\(beforeSearch.duration(to: .now))")
        XCTAssertEqual(Array(counts.prefix(3)), [1, 1, 1])
        XCTAssertGreaterThan(counts[3], 0)
        XCTAssertGreaterThan(counts[4], 0)
        XCTAssertEqual(counts.last, 0)
        let favorites = await store.search("", favorites: true)
        XCTAssertEqual(favorites.count, 1429)
        let advanced = await store.search("bank type:login has:otp Load", favorites: false)
        XCTAssertFalse(advanced.isEmpty)
        let note = await store.search("type:note journal 9998", favorites: false)
        XCTAssertTrue(note.contains { $0.name.hasPrefix("Load 09998") })
        let hidden = await store.search("Demo-Orbit-47!Maple", favorites: false)
        XCTAssertTrue(hidden.isEmpty)
        XCTAssertFalse(store.writable)
        store.login(.home)
        let afterSwitch = await store.search("Load 10000", favorites: false)
        XCTAssertTrue(afterSwitch.isEmpty)
    }
}

extension ReviewDemoStoreTests {
    func testOptInHundredThousandSamplesInEachAccessibleVault() async throws {
        guard ProcessInfo.processInfo.environment["VAULTPASS_100K_QA"] == "1" else {
            throw XCTSkip("Set VAULTPASS_100K_QA=1 for sequential 100k-vault QA")
        }
        let store = ReviewDemoStore()
        store.enableHundredThousandQA()
        for account in ReviewDemoStore.Account.allCases {
            store.login(account)
            for scope in store.scopes {
                store.select(scope)
                let baseline = store.items
                let start = ContinuousClock.now
                await store.loadLargeVault()
                let loaded = ContinuousClock.now
                XCTAssertEqual(store.items.count, baseline.count + 100_000)
                XCTAssertEqual(Set(store.items.map(\.id)).count, store.items.count)
                XCTAssertEqual(Array(store.items.prefix(baseline.count)), baseline)
                let indexStart = ContinuousClock.now
                _ = await store.prepareSearch()
                let indexed = ContinuousClock.now
                let found = await store.search("QA 100000", favorites: false)
                let searched = ContinuousClock.now
                XCTAssertEqual(found.count, 1)
                let warm = await store.search("QA 100000", favorites: false)
                let repeated = ContinuousClock.now
                XCTAssertEqual(warm.map(\.id), found.map(\.id))
                let missing = await store.search("missing-qa-sample", favorites: false)
                XCTAssertTrue(missing.isEmpty)
                print("DEMO_100K \(account.rawValue)/\(scope.rawValue) load=\(start.duration(to: loaded)) index=\(indexStart.duration(to: indexed)) scan=\(indexed.duration(to: searched)) cached=\(searched.duration(to: repeated))")
            }
        }
        store.login(.alex)
        await store.loadLargeVault()
        let edited = try XCTUnwrap(store.items.first { $0.id == "review-qa-1" })
        var draft = DraftVaultItem(edited)
        draft.name = "QA preserved edit"
        try store.save(draft)
        store.remove("review-qa-2")
        let count = store.items.count
        await store.loadLargeVault()
        XCTAssertEqual(store.items.count, count, "Loading the same revision is idempotent")
        store.login(.home)
        store.login(.alex)
        await store.loadLargeVault()
        XCTAssertEqual(store.items.first { $0.id == edited.id }?.name, draft.name)
        XCTAssertFalse(store.items.contains { $0.id == "review-qa-2" })
        store.reset()
        XCTAssertFalse(store.hundredThousandQA)
        XCTAssertEqual(store.items.count, 100)
    }

    func testCachedQueryTracksFavoritesDeletionResetAndAccount() async throws {
        let store = ReviewDemoStore()
        let query = "Atlas Workspace"
        let rows = await store.search(query, favorites: false)
        let item = try XCTUnwrap(rows.first)
        let before = await store.search(query, favorites: true)
        store.toggleFavorite(item.id)
        let after = await store.search(query, favorites: true)
        XCTAssertNotEqual(before.map(\.id), after.map(\.id))
        store.remove(item.id)
        let removed = await store.search(query, favorites: false)
        XCTAssertEqual(removed.map(\.id), rows.filter { $0.id != item.id }.map(\.id))
        store.reset()
        let restored = await store.search(query, favorites: false)
        XCTAssertFalse(restored.isEmpty)
        store.login(.home)
        let other = await store.search(query, favorites: false)
        XCTAssertTrue(other.isEmpty)
    }
}
