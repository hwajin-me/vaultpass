import XCTest
@testable import VaultPass

@MainActor
final class HighlightedTextTests: XCTestCase {

    func testItemGrouping_followsFirstAppearanceWithFallbackLastAndPreservesRowOrder() {
        let names = ["beta", "", "Alpha", "2FA", "apple", "Éclair", "!"]
        let items = names.enumerated().map { index, name in
            VaultItem(
                id: String(index), name: name, isFavorite: false, isDeleted: false,
                creationDate: .distantPast, revisionDate: .distantPast,
                content: .secureNote(SecureNoteContent(notes: nil, customFields: []))
            )
        }
        let sections = ItemListView.groupedSections(for: items)
        // Sections follow the order the (normally sorted) items arrive in; accents fold away.
        XCTAssertEqual(sections.map(\.letter), ["B", "A", "E", "#"])
        XCTAssertEqual(sections.map { $0.items.map(\.id) }, [["0"], ["2", "4"], ["5"], ["1", "3", "6"]])
        XCTAssertTrue(ItemListView.groupedSections(for: []).isEmpty)
        let filtered = ItemListView.groupedSections(for: [items[4]])
        XCTAssertEqual(filtered.map(\.letter), ["A"])
        XCTAssertEqual(filtered.first?.items.map(\.id), ["4"])
    }

    // MARK: - Match applies bold

    func testHighlightedText_matchAppliesBold() {
        let result = ItemRowView.highlightedText("Hello World", query: "World")
        let runs = Array(result.runs)
        XCTAssertEqual(runs.count, 2)
        XCTAssertNil(runs[0].attributes.inlinePresentationIntent)
        XCTAssertEqual(runs[1].attributes.inlinePresentationIntent, .stronglyEmphasized)
    }

    // MARK: - No match returns plain

    func testHighlightedText_noMatch_returnsPlain() {
        let result = ItemRowView.highlightedText("Hello World", query: "xyz")
        let runs = Array(result.runs)
        XCTAssertEqual(runs.count, 1)
        XCTAssertNil(runs[0].attributes.inlinePresentationIntent)
    }

    // MARK: - Case-insensitive matching

    func testHighlightedText_caseInsensitive() {
        let result = ItemRowView.highlightedText("Alice's Bank", query: "alice")
        let runs = Array(result.runs)
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs[0].attributes.inlinePresentationIntent, .stronglyEmphasized)
        XCTAssertEqual(String(result.characters[runs[0].range]), "Alice")
    }

    // MARK: - Empty query returns plain

    func testHighlightedText_emptyQuery_returnsPlain() {
        let result = ItemRowView.highlightedText("Hello World", query: "")
        let runs = Array(result.runs)
        XCTAssertEqual(runs.count, 1)
        XCTAssertNil(runs[0].attributes.inlinePresentationIntent)
    }
}
