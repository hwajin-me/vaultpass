import XCTest
@testable import VaultPass

/// Search presentation: highlighting, operator suggestions and link search folding.
@MainActor
final class SearchUITests: XCTestCase {

    func testHighlightWordsDropOperatorsAndKeepPhrases() {
        XCTAssertEqual(ItemRowView.highlightWords(in: "type:login bank \"my card\""), ["my card", "bank"])
        XCTAssertEqual(ItemRowView.highlightWords(in: "  "), [])
    }

    func testEveryWordIsHighlightedAccentInsensitively() {
        let text = ItemRowView.highlightedText("Café Bank", query: "cafe bank")
        let bold = text.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
            .map { String(text[$0.range].characters) }
        XCTAssertEqual(Set(bold), ["Café", "Bank"])
    }

    func testFilterMenuPreservesPhrasesAndReplacesOnlyActualTypes() {
        let query = "type:login \"my type:card phrase\" has:otp"
        let changed = SearchOperators.toggling("type:card", in: query)
        XCTAssertEqual(changed, "type:card \"my type:card phrase\" has:otp")
        XCTAssertEqual(SearchOperators.toggling("type:card", in: changed), "\"my type:card phrase\" has:otp")
    }

    func testSuggestionsOnlyForOperators() {
        XCTAssertTrue(SearchOperators.suggestions(for: "bank", folderNames: []).isEmpty, "plain words get no menu")
        let has = SearchOperators.suggestions(for: "work has:", folderNames: [])
        XCTAssertEqual(has.map(\.completion), ["work has:otp ", "work has:passkey ", "work has:attachment "])
        let folders = SearchOperators.suggestions(for: "folder:W", folderNames: ["Work", "Home Stuff"])
        XCTAssertEqual(folders.map(\.completion), ["folder:Work "])
    }

    func testMetadataSuggestionsAreLazyQuotedAndDeduplicated() {
        func unexpected() -> [String] { XCTFail("Unrelated metadata was requested"); return [] }
        XCTAssertTrue(SearchOperators.suggestions(for: "alice", folderNames: unexpected(), tagNames: unexpected()).isEmpty)
        let result = SearchOperators.suggestions(for: "bank folder:\"Home S", folderNames: ["Home Stuff", "Home Stuff"],
                                                 tagNames: unexpected())
        XCTAssertEqual(result.map(\.completion), ["bank folder:\"Home Stuff\" "])
        XCTAssertEqual(SearchOperators.suggestions(for: "tag:\"New Y", folderNames: unexpected(),
                                                   tagNames: ["New York"]).first?.completion, "tag:\"New York\" ")
    }

    func testTagSuggestionsOfferExistingTags() {
        let tags = ["Work", "Work/Clients", "Home Stuff"]
        XCTAssertEqual(SearchOperators.suggestions(for: "tag:W", folderNames: [], tagNames: tags).map(\.completion),
                       ["tag:Work ", "tag:Work/Clients "])
        XCTAssertEqual(SearchOperators.suggestions(for: "bank tag:h", folderNames: [], tagNames: tags).map(\.completion),
                       ["bank tag:\"Home Stuff\" "], "names with spaces are quoted")
        XCTAssertTrue(SearchOperators.keys.contains("tag"))
        XCTAssertFalse(SearchOperators.suggestions(for: "ta", folderNames: [], tagNames: tags).isEmpty)
    }

    func testResultSectionsApplyTheListFilter() {
        let otp = VaultItem(id: "o", name: "B", isFavorite: false, isDeleted: false, creationDate: .now, revisionDate: .now,
                            content: .login(LoginContent(username: nil, password: nil, uris: [], totp: "JBSWY3DPEHPK3PXP",
                                                         notes: nil, customFields: [])))
        let plain = VaultItem(id: "p", name: "A", isFavorite: false, isDeleted: false, creationDate: .now, revisionDate: .now,
                              content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
        let sections = ItemListBuilder.resultSections(for: [otp, plain], organizations: [], filter: .oneTimeCode, matches: [:])
        XCTAssertEqual(sections.flatMap(\.rows).map(\.id), ["o"])
        XCTAssertTrue(ItemListBuilder.resultSections(for: [], organizations: [], filter: .all, matches: [:]).isEmpty)
    }

    func testLinkSearchFoldsBothSides() {
        let item = VaultItem(id: "1", name: "Ｃafé Login", isFavorite: false, isDeleted: false, creationDate: .now, revisionDate: .now,
                             content: .login(LoginContent(username: nil, password: nil, uris: [], totp: nil, notes: nil, customFields: [])))
        XCTAssertEqual(PickerSearch.filter([.init(id: "a", options: ItemPickerOptions.options([item], excluding: []))], query: "cafe log").flatMap(\.options).map(\.id), ["item:1"])
        XCTAssertTrue(PickerSearch.filter([.init(id: "a", options: ItemPickerOptions.options([item], excluding: []))], query: "cafe bank").isEmpty)
    }
}
