import XCTest
@testable import VaultPass

final class ListLoadingTests: XCTestCase {
    /// A rebuild that produced the same list keeps the published one (and its ID), so the list
    /// view is not diffed again and does not move while scrolling.
    func testSnapshotsWithTheSameContentAreRecognised() {
        var input = ItemListInput()
        input.source.pane = .allItems
        let first = ItemListSnapshot(input)
        XCTAssertTrue(ItemListSnapshot(input).hasSameContent(as: first))
        var other = input
        other.source.pane = .favorites
        XCTAssertFalse(ItemListSnapshot(other).hasSameContent(as: first))
        var partial = ItemListSnapshot(input)
        partial.isPartial = true
        XCTAssertFalse(partial.hasSameContent(as: first))
    }

    func testPaneCacheEvictsLeastRecentlyUsedEntry() {
        var cache = ItemListPaneCache()
        let options = ItemListOptions()
        for index in 0..<8 {
            var input = ItemListInput()
            input.source.pane = .folder("\(index)")
            cache.store(ItemListSnapshot(input), options: options, generation: cache.generation)
        }
        XCTAssertNotNil(cache.snapshot(for: .folder("0"), options: options))
        var input = ItemListInput()
        input.source.pane = .folder("8")
        cache.store(ItemListSnapshot(input), options: options, generation: cache.generation)
        XCTAssertNotNil(cache.snapshot(for: .folder("0"), options: options))
        XCTAssertNil(cache.snapshot(for: .folder("1"), options: options))
    }

    func testDateSortedPaneExpiresAtMidnight() {
        var cache = ItemListPaneCache()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let evening = Date(timeIntervalSince1970: 1_799_971_200 + 86_000)
        let morning = evening.addingTimeInterval(1_000)
        var input = ItemListInput()
        input.source.pane = .allItems
        let byDate = ItemListOptions(sort: .modified)
        let byName = ItemListOptions()
        cache.store(ItemListSnapshot(input), options: byDate, generation: cache.generation, now: evening, calendar: calendar)
        cache.store(ItemListSnapshot(input), options: byName, generation: cache.generation, now: evening, calendar: calendar)
        XCTAssertNotNil(cache.snapshot(for: .allItems, options: byDate, now: evening, calendar: calendar))
        XCTAssertNil(cache.snapshot(for: .allItems, options: byDate, now: morning, calendar: calendar), "Today is Yesterday now")
        XCTAssertNotNil(cache.snapshot(for: .allItems, options: byName, now: morning, calendar: calendar))
    }

    func testPaneCacheRejectsStaleGenerationAndOptions() {
        var cache = ItemListPaneCache()
        var input = ItemListInput()
        input.source.pane = .allItems
        let snapshot = ItemListSnapshot(input)
        let generation = cache.generation
        cache.store(snapshot, options: input.options, generation: generation)
        XCTAssertNotNil(cache.snapshot(for: .allItems, options: input.options))
        var changed = input.options
        changed.descending = true
        XCTAssertNil(cache.snapshot(for: .allItems, options: changed))
        cache.removeAll()
        cache.store(snapshot, options: input.options, generation: generation)
        XCTAssertNil(cache.snapshot(for: .allItems, options: input.options))
    }

    func testCacheSeparatesPanesAndInvalidatesConfiguration() {
        var cache = ItemListPaneCache()
        var input = ItemListInput()
        input.source.pane = .favorites
        cache.store(ItemListSnapshot(input), options: input.options, generation: cache.generation)
        XCTAssertNil(cache.snapshot(for: .allItems, options: input.options))
        cache.configure(collections: [], organizations: [], revision: 7)
        XCTAssertNil(cache.snapshot(for: .favorites, options: input.options))
    }

    func testFirstBatchPreservesFilterAndBoundsWork() {
        var input = ItemListInput()
        input.source.items = (0..<200).map { index in
            VaultItem(id: "\(index)", name: "Item \(index)", isFavorite: false,
                      isDeleted: false, creationDate: .now, revisionDate: .now,
                      content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
        }
        XCTAssertEqual(input.firstBatch(limit: 40)?.source.items.count, 40)
        input.options.filter = .attachments
        XCTAssertEqual(input.firstBatch(limit: 40)?.source.items.count, 0)
        input.options.descending = true
        XCTAssertNil(input.firstBatch(limit: 40), "Reversed ordering must build the complete order first")
    }
}

extension ListLoadingTests {
    func testPaneReusesExactSourceAcrossOptionChangesAndRejectsStaleData() {
        var cache = ItemListPaneCache()
        var input = ItemListInput()
        input.source.pane = .allItems
        input.source.items = [VaultItem(id: "a", name: "First", isFavorite: false, isDeleted: false,
            creationDate: .now, revisionDate: .now, content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))]
        cache.store(ItemListSnapshot(input), options: input.options, generation: cache.generation, revision: 1)
        var reverse = input
        reverse.options.descending = true
        cache.store(ItemListSnapshot(reverse), options: reverse.options, generation: cache.generation, revision: 1)
        XCTAssertNotNil(cache.reusable(for: input, revision: 1))
        XCTAssertNotNil(cache.reusable(for: reverse, revision: 1))
        XCTAssertNil(cache.reusable(for: input, revision: 2))
        input.source.items[0] = input.source.items[0].with(isFavorite: true)
        XCTAssertNil(cache.reusable(for: input, revision: 1))
        cache.reset()
        XCTAssertNil(cache.reusable(for: reverse, revision: 1))
    }
}

extension ListLoadingTests {
    func testUnchangedRefreshRestoresOnlyValidatedActivePanes() {
        var cache = ItemListPaneCache()
        var input = ItemListInput()
        for pane in [SidebarSelection.allItems, .trash, .archive] {
            input.source.pane = pane
            cache.store(ItemListSnapshot(input), options: input.options, generation: cache.generation, revision: 7)
        }
        cache.beginRefresh()
        XCTAssertNil(cache.snapshot(for: .allItems, options: input.options, revision: 7))
        cache.endRefresh(revision: 7)
        XCTAssertNotNil(cache.snapshot(for: .allItems, options: input.options, revision: 7))
        XCTAssertNil(cache.snapshot(for: .trash, options: input.options, revision: 7))
        XCTAssertNil(cache.snapshot(for: .archive, options: input.options, revision: 7))
        cache.beginRefresh()
        cache.endRefresh(revision: 8)
        XCTAssertNil(cache.snapshot(for: .allItems, options: input.options, revision: 7))
    }
}
