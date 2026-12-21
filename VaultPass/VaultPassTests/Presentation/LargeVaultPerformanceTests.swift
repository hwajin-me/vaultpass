import XCTest
@testable import VaultPass

/// 5,000-item budgets for the paths a user feels: building the list, a search keystroke and
/// re-listing after one. Baselines are set in Xcode after the first run on the owner's Mac;
/// the assertions here check the work is reused, not only how long it takes.
@MainActor
final class LargeVaultPerformanceTests: XCTestCase {
    private static let count = 5_000

    private static let items: [VaultItem] = (0..<count).map { index in
        let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 60)
        let fields = [CustomField(name: "Account \(index % 7)", value: "value \(index)", type: .text, linkedId: nil),
                      CustomField(name: "vaultpass:icon", value: "sf:star", type: .text, linkedId: nil)]
        return VaultItem(id: "item-\(index)", name: "Service \(index) \(["Mail", "Bank", "Shop", "Cloud"][index % 4])",
                         isFavorite: index % 10 == 0, isDeleted: false, creationDate: date, revisionDate: date,
                         content: .login(LoginContent(username: "user\(index)@example.com", password: "pw-\(index)",
                                                      uris: [LoginURI(uri: "https://service\(index).example.com/login", matchType: nil)],
                                                      totp: nil, notes: "note \(index)", customFields: fields)))
    }

    func testIconPrefetchMatchesLargeVaultRows() async {
        let items = Self.items + Self.items
        let start = ContinuousClock.now
        let expected = items.compactMap { ItemListRow(item: $0, orgName: nil).host }
        let full = start.duration(to: .now)
        let begin = ContinuousClock.now
        let hosts = await ItemListRow.iconHosts(items)
        let elapsed = begin.duration(to: .now)
        XCTAssertEqual(hosts, expected)
        XCTContext.runActivity(named: "10k icon hosts: full rows \(full), prefetch \(elapsed)") { _ in }
    }

    func testListBuildFor5000Items() {
        measure {
            let sections = ItemListBuilder.sections(for: Self.items, organizations: [], options: ItemListOptions())
            XCTAssertEqual(sections.reduce(0) { $0 + $1.rows.count }, Self.count)
        }
    }

    func testRebuildReusesRowsAcrossKeystrokes() {
        let cache = ItemListRowCache()
        let session = cache.prepare(collections: [], configurationRevision: FieldIntegrations.revision, itemCount: Self.count)
        let first = ItemListBuilder.sections(for: Self.items, organizations: [], options: ItemListOptions(), cache: session)
        XCTAssertEqual(cache.count, Self.count)
        measure {
            let session = cache.prepare(collections: [], configurationRevision: FieldIntegrations.revision, itemCount: Self.count)
            let again = ItemListBuilder.resultSections(for: Self.items, organizations: [], filter: .all,
                                                       matches: [:], cache: session)
            XCTAssertEqual(again.first?.rows.count, Self.count)
        }
        XCTAssertEqual(first.flatMap(\.rows).first { $0.id == "item-0" }?.subtitle,
                       ItemListRow(item: Self.items[0], orgName: nil).subtitle)
    }

    func testRowCacheDropsRowsWhenPermissionsOrSettingsChange() {
        let cache = ItemListRowCache()
        let old = cache.prepare(collections: [], configurationRevision: 1, itemCount: 10)
        _ = ItemListBuilder.sections(for: Array(Self.items.prefix(10)), cache: old)
        XCTAssertEqual(cache.count, 10)
        let session = cache.prepare(collections: [], configurationRevision: 2, itemCount: 10)
        XCTAssertEqual(cache.count, 0, "field settings change symbols and icons")
        _ = ItemListBuilder.sections(for: Array(Self.items.prefix(10)), cache: old)
        XCTAssertEqual(cache.count, 0, "a late build with the old settings leaves no rows behind")

        _ = ItemListBuilder.sections(for: Array(Self.items.prefix(10)), cache: session)
        let renamed = VaultItem(id: "item-0", name: "Renamed", isFavorite: false, isDeleted: false,
                                creationDate: Self.items[0].creationDate, revisionDate: Self.items[0].revisionDate,
                                content: Self.items[0].content)
        XCTAssertNil(session.row(for: renamed, orgName: nil), "a changed item is rebuilt")
        XCTAssertNotNil(session.row(for: Self.items[1], orgName: nil))
        XCTAssertNil(session.row(for: Self.items[1], orgName: "Team"), "the organization name is part of the row")
    }

    func testRowCacheStaysEmptyAfterALockWhileAListIsBuilt() {
        let cache = ItemListRowCache()
        let session = cache.prepare(collections: [], configurationRevision: 1, itemCount: 10)
        cache.removeAll()
        _ = ItemListBuilder.sections(for: Array(Self.items.prefix(10)), cache: session)
        XCTAssertEqual(cache.count, 0, "decrypted rows must not return after a lock")
    }

    func testRowCacheIsSafeAcrossConcurrentBuilds() async {
        let cache = ItemListRowCache()
        var input = ItemListInput()
        input.source.items = Array(Self.items.prefix(600))
        await withTaskGroup(of: Int.self) { group in
            for revision in 0..<8 {
                let session = cache.prepare(collections: [], configurationRevision: revision / 4, itemCount: 600)
                group.addTask { [input] in
                    await ItemListSnapshot.build(input, cache: session)?.rowsByID.count ?? 0
                }
            }
            for await count in group { XCTAssertEqual(count, 600) }
        }
        XCTAssertEqual(cache.count, 600)
    }

    func testSearchIndexBuildAndKeystrokesFor5000Items() throws {
        var index = VaultSearchIndex()
        measure {
            index = VaultSearchIndex()
            index.rebuild(items: Self.items, folders: [], collections: [], organizations: [])
        }
        // A keystroke after the index exists: no rebuild, only matching.
        let refolded = index.rebuild(items: Self.items, folders: [], collections: [], organizations: [])
        XCTAssertEqual(refolded, 0, "unchanged items are not folded again")
        for query in ["s", "se", "ser", "serv", "service 42"] {
            let results = try index.search(VaultSearchQuery(query), in: Self.items)
            XCTAssertFalse(results.items.isEmpty, query)
        }
    }

    func testSearchKeystrokeFor5000Items() throws {
        var index = VaultSearchIndex()
        index.rebuild(items: Self.items, folders: [], collections: [], organizations: [])
        measure {
            for query in ["b", "ba", "ban", "bank", "bank 4"] {
                _ = try? index.search(VaultSearchQuery(query), in: Self.items)
            }
        }
    }
}

extension LargeVaultPerformanceTests {
    func testWarmSearchCacheFor5000Items() throws {
        var index = VaultSearchIndex()
        index.rebuild(items: Self.items, folders: [], collections: [], organizations: [])
        let query = VaultSearchQuery("bank 4")
        let result = try index.search(query, in: Self.items)
        XCTAssertFalse(result.items.isEmpty)
        var cache = VaultSearchCache()
        cache.insert(result, for: query, in: .allItems, generation: cache.generation)
        measure {
            var rows = 0
            for _ in 0..<1_000 { rows += cache.lookup(query, in: .allItems)?.items.count ?? 0 }
            XCTAssertEqual(rows, 1_000 * result.items.count)
        }
    }

    func testRowCacheBoundAndGradualShrink() {
        let cache = ItemListRowCache()
        let first = cache.prepare(collections: [], configurationRevision: 0, itemCount: Self.count)
        _ = ItemListBuilder.sections(for: Self.items, cache: first)
        let reduced = cache.prepare(collections: [], configurationRevision: 0, itemCount: 10)
        XCTAssertEqual(cache.count, Self.count - 128)
        XCTAssertNotNil(reduced.row(for: Self.items[0], orgName: nil))
        cache.removeAll()
        let limited = cache.prepare(collections: [], configurationRevision: 0, itemCount: 10)
        _ = ItemListBuilder.sections(for: Self.items, cache: limited)
        XCTAssertEqual(cache.count, 1_000)
        XCTAssertNotNil(limited.row(for: Self.items.last!, orgName: nil))
    }
}
