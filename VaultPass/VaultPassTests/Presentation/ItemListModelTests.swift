import XCTest
@testable import VaultPass

@MainActor
final class ItemListModelTests: XCTestCase {

    private func login(_ id: String, _ name: String, reprompt: Int = 0, deleted: Bool = false) -> VaultItem {
        VaultItem(id: id, name: name, isFavorite: false, isDeleted: deleted, creationDate: .now, revisionDate: .now,
                  content: .login(LoginContent(username: "user-\(id)", password: "pw", uris: [], totp: nil,
                                               notes: nil, customFields: [])), reprompt: reprompt)
    }

    private func note(_ id: String, _ body: String, reprompt: Int) -> VaultItem {
        VaultItem(id: id, name: "Note", isFavorite: false, isDeleted: false, creationDate: .now, revisionDate: .now,
                  content: .secureNote(SecureNoteContent(notes: body, customFields: [])), reprompt: reprompt)
    }

    func testSectionsGroupByLetterWithSymbolsLast() {
        let sections = ItemListBuilder.sections(for: [login("1", "alpha"), login("2", "1Password"), login("3", "Beta"), login("4", "Apple")])
        XCTAssertEqual(sections.map(\.letter), ["A", "B", "#"])
        XCTAssertEqual(sections.first?.rows.map(\.id), ["1", "4"], "order inside a group is kept")
    }

    func testLettersFoldAccentsHangulAndKana() {
        XCTAssertEqual(ItemListBuilder.letter(for: "École"), "E")
        XCTAssertEqual(ItemListBuilder.letter(for: "ｂank"), "B")
        XCTAssertEqual(ItemListBuilder.letter(for: "까페"), "ㄱ")
        XCTAssertEqual(ItemListBuilder.letter(for: "하나은행"), "ㅎ")
        XCTAssertEqual(ItemListBuilder.letter(for: "ガス"), "か")
        XCTAssertEqual(ItemListBuilder.letter(for: "ｻｲﾄ"), "さ")
        XCTAssertEqual(ItemListBuilder.letter(for: "ぽち"), "は")
        XCTAssertEqual(ItemListBuilder.letter(for: "42"), "#")
        XCTAssertEqual(ItemListBuilder.letter(for: "\u{1112}\u{1161}\u{11AB}"), "ㅎ", "decomposed Hangul")
        XCTAssertEqual(ItemListBuilder.letter(for: "\u{1101}"), "ㄱ", "a lone initial jamo")
    }

    func testSectionsFollowFirstAppearanceWithSymbolsLast() {
        let sections = ItemListBuilder.sections(for: [login("1", "#tag"), login("2", "Émile"), login("3", "Eve"),
                                                      login("4", "가방"), login("5", "あい")])
        XCTAssertEqual(sections.map(\.letter), ["E", "ㄱ", "あ", "#"])
        XCTAssertEqual(sections.first?.rows.map(\.id), ["2", "3"])
    }

    func testRowsResolveOrganizationNames() {
        let item = VaultItem(id: "o", name: "Shared", isFavorite: false, isDeleted: false, creationDate: .now,
                             revisionDate: .now, content: .secureNote(SecureNoteContent(notes: nil, customFields: [])),
                             organizationId: "org")
        let org = Organization(id: "org", name: "Team", role: .user)
        XCTAssertEqual(ItemListBuilder.sections(for: [item], organizations: [org]).first?.rows.first?.orgName, "Team")
    }

    func testRepromptNoteHasNoPreview() {
        XCTAssertNil(ItemListRow(item: note("n", "recovery codes", reprompt: 1), orgName: nil).subtitle)
        XCTAssertEqual(ItemListRow(item: note("n", "short", reprompt: 0), orgName: nil).subtitle, "short")
    }

    func testMonogramIsStableAndUppercased() {
        XCTAssertEqual(Monogram(name: "github").letter, "G")
        XCTAssertEqual(Monogram(name: "  !bang").letter, "#")
        XCTAssertEqual(Monogram(name: "github").tint, Monogram(name: "github").tint)
        XCTAssertTrue((0..<Monogram.paletteCount).contains(Monogram(name: "Zebra").tint))
    }

    func testRecentItemsDeduplicateAndCap() {
        var ids: [String] = []
        for index in 0..<15 { ids = RecentItems.recording("\(index)", in: ids) }
        ids = RecentItems.recording("10", in: ids)
        XCTAssertEqual(ids.count, RecentItems.limit)
        XCTAssertEqual(ids.first, "10")
        XCTAssertEqual(ids.filter { $0 == "10" }.count, 1)
    }

    func testRecentItemsSkipDeletedAndMissing() {
        let items = ["a": login("a", "A"), "b": login("b", "B", deleted: true)]
        XCTAssertEqual(RecentItems.resolve(["b", "x", "a"], in: items).map(\.id), ["a"])
    }

    func testNewCustomFieldNamesAreUnique() {
        XCTAssertEqual(CustomFieldNaming.nextName(for: .text, existing: []), "Text")
        XCTAssertEqual(CustomFieldNaming.nextName(for: .text, existing: ["Text", "Text 2"]), "Text 3")
        XCTAssertEqual(CustomFieldNaming.nextName(for: .hidden, existing: ["Text"]), "Hidden")
        XCTAssertEqual(CustomFieldNaming.nextName(for: .boolean, existing: []), "Checkbox")
    }

    func testCustomFieldMoveSkipsReservedFields() {
        var fields = [DraftCustomField(name: "A", type: .text),
                      DraftCustomField(name: ItemMetadata.iconName, type: .text),
                      DraftCustomField(name: "B", type: .text)]
        CustomFieldNaming.move(&fields, visible: [0, 2], position: 1, by: -1)
        XCTAssertEqual(fields.map(\.name), ["B", ItemMetadata.iconName, "A"])
        CustomFieldNaming.move(&fields, visible: [0, 2], position: 0, by: -1)
        XCTAssertEqual(fields.map(\.name), ["B", ItemMetadata.iconName, "A"], "out of range is a no-op")
    }

    func testQuickAccessShowsRecentsBeforeFavoritesWithoutDuplicates() {
        let a = login("a", "A"), b = login("b", "B"), c = login("c", "C")
        let entries = QuickAccessPolicy.entries(query: "", recents: [b], results: [a, b, c])
        XCTAssertEqual(entries.map(\.id), ["b", "a", "c"])
        XCTAssertEqual(entries.map(\.section), ["Recently Used", "Favorites", "Favorites"])
        let search = QuickAccessPolicy.entries(query: "x", recents: [b], results: [c])
        XCTAssertEqual(search.map(\.id), ["c"])
        XCTAssertEqual(search.first?.section, "Results")
    }

    private func dated(_ id: String, _ name: String, modified: Date) -> VaultItem {
        VaultItem(id: id, name: name, isFavorite: false, isDeleted: false, creationDate: modified, revisionDate: modified,
                  content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
    }

    func testNameSortDescendingReversesGroupsAndRows() {
        let sections = ItemListBuilder.sections(for: [login("1", "Apple"), login("2", "Avocado"), login("3", "Beta")],
                                                organizations: [], options: ItemListOptions(descending: true))
        XCTAssertEqual(sections.map(\.letter), ["B", "A"])
        XCTAssertEqual(sections.last?.rows.map(\.id), ["2", "1"])
    }

    func testDateSortGroupsByPeriodNewestFirst() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let items = [dated("old", "Old", modified: now.addingTimeInterval(-90 * 86_400)),
                     dated("today", "Today", modified: now.addingTimeInterval(-60)),
                     dated("week", "Week", modified: now.addingTimeInterval(-3 * 86_400))]
        let sections = ItemListBuilder.sections(for: items, organizations: [], options: ItemListOptions(sort: .modified),
                                                now: now, calendar: calendar)
        XCTAssertEqual(sections.flatMap(\.rows).map(\.id), ["today", "week", "old"])
        XCTAssertEqual(Array(sections.map(\.letter).prefix(2)), ["Today", "Previous 7 Days"])
    }

    func testFilterKeepsOnlyMatchingItems() {
        let protected = login("p", "Protected", reprompt: 1)
        let sections = ItemListBuilder.sections(for: [login("a", "A"), protected], organizations: [],
                                                options: ItemListOptions(filter: .reprompt))
        XCTAssertEqual(sections.flatMap(\.rows).map(\.id), ["p"])
    }
}
