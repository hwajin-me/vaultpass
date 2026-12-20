import XCTest
@testable import VaultPass

/// Speed budgets for the Safari path (unrun here; budgets are generous for CI machines).
/// Targets: first rows under 100 ms and a fill under 150 ms with 5,000 items.
final class SafariPerformanceTests: XCTestCase {
    /// 4,000 logins on 1,000 sites, 500 cards and 500 identities.
    private static let vault: [VaultItem] = (0..<5000).map { i in
        let content: ItemContent
        switch i % 10 {
        case 8:
            content = .card(CardContent(cardholderName: "Holder \(i)", brand: "Visa", number: "4111111111\(String(format: "%06d", i))",
                                        expMonth: "12", expYear: "2030", code: "123", notes: nil, customFields: []))
        case 9:
            content = .identity(IdentityContent(title: nil, firstName: "Ann", middleName: nil, lastName: "Lee \(i)", address1: nil, address2: nil,
                                                address3: nil, city: nil, state: nil, postalCode: nil, country: nil, company: nil, email: nil,
                                                phone: nil, ssn: nil, username: nil, passportNumber: nil, licenseNumber: nil, notes: nil, customFields: []))
        default:
            content = .login(LoginContent(username: "user\(i)", password: "pw\(i)",
                                          uris: [.init(uri: "https://www.site\(i % 1000).com/login", matchType: nil)],
                                          totp: i % 7 == 0 ? "JBSWY3DPEHPK3PXP" : nil, notes: nil, customFields: []))
        }
        return VaultItem(id: "item-\(i)", name: "Item \(i)", isFavorite: i % 13 == 0, isDeleted: false,
                         creationDate: Date(timeIntervalSince1970: 0), revisionDate: Date(timeIntervalSince1970: Double(i)), content: content)
    }

    /// The 100 ms target is for Release builds; unoptimised Debug code runs a few times slower.
    #if DEBUG
    private static let slowdown = 3
    #else
    private static let slowdown = 1
    #endif
    private static let firstListingBudget: Duration = .milliseconds(100) * slowdown

    private func summaries(_ kind: String, host: String = "site42.com") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "action": "summaries", "kind": kind, "origin": "https://\(host)",
                                                    "topOrigin": "https://\(host)", "confirmHTTP": false, "confirmFrame": false,
                                                    "tabID": 1, "frameID": 0])
    }

    func testHundredThousandSafariListing() async throws {
        guard ProcessInfo.processInfo.environment["VAULTPASS_100K_QA"] == "1" else {
            throw XCTSkip("Opt-in Safari 100k performance run")
        }
        let items = DemoSamples.generate(count: 100_000, prefix: "QA", stableIDs: true)
        let session = SafariFillSession()
        let start = ContinuousClock.now
        await session.prewarm(items, revision: 1, ticket: await session.forgotten)
        let indexed = ContinuousClock.now
        let message = try summaries("login", host: "service1.atlas.example")
        _ = try await session.handle(message, peerTrusted: true, generation: 1, items: items, revision: 1)
        let first = ContinuousClock.now
        _ = try await session.handle(message, peerTrusted: true, generation: 1, items: items, revision: 1)
        let repeated = ContinuousClock.now
        let hits = await session.orderingHits
        XCTAssertEqual(hits, 1)
        print("SAFARI_100K index=\(start.duration(to: indexed)) first=\(indexed.duration(to: first)) repeat=\(first.duration(to: repeated))")
        await session.forget()
    }

    func testIndexBuildAndLookup() throws {
        let items = Self.vault
        let fingerprint = SafariItemIndex.fingerprint(items)
        measure {
            let index = SafariItemIndex(items: items, fingerprint: fingerprint)
            XCTAssertEqual(index.logins[SafariItemIndex.site("site42.com")]?.count, 5)
        }
        let index = SafariItemIndex(items: items, fingerprint: fingerprint)
        let request = try SafariFillRequest.decode(summaries("login"))
        let clock = ContinuousClock()
        let elapsed = clock.measure { for _ in 0..<1000 { _ = index.candidates(for: request, in: items) } }
        XCTAssertLessThan(elapsed, .milliseconds(50) * Self.slowdown, "1,000 lookups")
    }

    func testSummariesWithFiveThousandItemsStayUnderBudget() async throws {
        let items = Self.vault
        let session = SafariFillSession()
        let clock = ContinuousClock()
        // First request builds the index; the budget includes it.
        let first = try await clock.measure {
            _ = try await session.handle(summaries("login"), peerTrusted: true, generation: 1, items: items)
        }
        XCTAssertLessThan(first, Self.firstListingBudget, "First listing, index included")
        for kind in ["login", "card", "identity", "otp"] {
            let elapsed = try await clock.measure {
                _ = try await session.handle(summaries(kind), peerTrusted: true, generation: 1, items: items)
            }
            XCTAssertLessThan(elapsed, .milliseconds(30) * Self.slowdown, kind)
        }
        // The fingerprint check alone, per request.
        let check = clock.measure { _ = SafariItemIndex.fingerprint(items) }
        XCTAssertLessThan(check, .milliseconds(10) * Self.slowdown)
    }

    func testIndexFindsExactlyWhatFullMatchingFinds() throws {
        let items = Self.vault
        let index = SafariItemIndex(items: items, fingerprint: 0)
        for host in ["site42.com", "www.site7.com", "login.site999.com", "other.test"] {
            let request = try SafariFillRequest.decode(summaries("login", host: host))
            let full = items.filter { SafariFillProjection.eligible($0, request: request) }.map(\.id)
            let indexed = index.candidates(for: request, in: items).filter { SafariFillProjection.eligible($0, request: request) }.map(\.id)
            XCTAssertEqual(indexed, full, host)
        }
    }

    // MARK: - 10,000 items

    /// 10,000 items: 8,000 logins on 8,000 sites (so every address is parsed), 1,000 cards, 1,000 identities.
    private static let large: [VaultItem] = (0..<10_000).map { i in
        let content: ItemContent
        switch i % 10 {
        case 8: content = .card(CardContent(cardholderName: "Holder", brand: "Visa", number: "4111111111111111", expMonth: "12", expYear: "2030",
                                            code: "123", notes: nil, customFields: []))
        case 9: content = .identity(IdentityContent(title: nil, firstName: "Ann", middleName: nil, lastName: "Lee", address1: nil, address2: nil,
                                                    address3: nil, city: nil, state: nil, postalCode: nil, country: nil, company: nil, email: nil,
                                                    phone: nil, ssn: nil, username: nil, passportNumber: nil, licenseNumber: nil, notes: nil, customFields: []))
        default: content = login("https://www.site\(i).co.kr/login")
        }
        return item(i, content)
    }
    private static func login(_ uri: String) -> ItemContent {
        .login(LoginContent(username: "user", password: "pw", uris: [.init(uri: uri, matchType: nil)], totp: nil, notes: nil, customFields: []))
    }
    private static func item(_ i: Int, _ content: ItemContent, revision: Double = 0) -> VaultItem {
        VaultItem(id: "item-\(i)", name: "Item \(i)", isFavorite: false, isDeleted: false, creationDate: Date(timeIntervalSince1970: 0),
                  revisionDate: Date(timeIntervalSince1970: revision), content: content)
    }

    func testFirstListAfterPrewarmingTenThousandItemsTakesUnder50Milliseconds() async throws {
        let items = Self.large
        let session = SafariFillSession()
        await session.prewarm(items, ticket: await session.forgotten)
        let clock = ContinuousClock()
        for (kind, host) in [("login", "shop.site42.co.kr"), ("otp", "site42.co.kr"), ("login", "site43.co.kr")] {
            let elapsed = try await clock.measure {
                _ = try await session.handle(summaries(kind, host: host), peerTrusted: true, generation: 1, items: items)
            }
            XCTAssertLessThan(elapsed, .milliseconds(50) * Self.slowdown, kind)
        }
    }

    func testAnEditParsesOnlyTheChangedItem() {
        var items = Self.large
        let first = SafariItemIndex(items: items, fingerprint: 1)
        XCTAssertEqual(first.parsedCount, 10_000)
        items[0] = Self.item(0, Self.login("https://moved.example.com"), revision: 1)
        items.insert(Self.item(10_001, Self.login("https://new.example.net"), revision: 1), at: 0)
        items.removeLast()
        let second = SafariItemIndex(items: items, fingerprint: 2, previous: first)
        XCTAssertEqual(second.parsedCount, 2)
        XCTAssertEqual(second.logins(forOrigin: "https://moved.example.com", in: items).map(\.id), ["item-0"])
        XCTAssertEqual(second.logins(forOrigin: "https://new.example.net", in: items).map(\.id), ["item-10001"])
        XCTAssertTrue(second.logins(forOrigin: "https://www.site0.co.kr", in: items).isEmpty)
        XCTAssertNil(second.item("item-9999", in: items))
        // Positions moved with the insertion.
        XCTAssertEqual(second.logins(forOrigin: "https://www.site42.co.kr", in: items).map(\.id), ["item-42"])
    }

    func testAKnownRevisionNeedsNoPassOverTheVault() async {
        let session = SafariFillSession()
        let items = Array(Self.large.prefix(10))
        let first = await session.index(for: items, revision: 7)
        let same = await session.index(for: [], revision: 7)
        XCTAssertEqual(first.fingerprint, same.fingerprint)
        let next = await session.index(for: [], revision: 8)
        XCTAssertTrue(next.positions.isEmpty)
    }

    func testAnIndexPreparedBeforeALockIsDropped() async {
        let session = SafariFillSession()
        let ticket = await session.forgotten
        await session.forget()
        await session.prewarm(Self.large, ticket: ticket)
        let index = await session.index(for: [])
        XCTAssertEqual(index.parsedCount, 0)
        XCTAssertTrue(index.positions.isEmpty)
    }

    // MARK: - Sites

    func testPlainHostAgreesWithTheFullParser() {
        for (address, host) in [("https://example.com", "example.com"), ("http://a-b.example.com:8080/x?y#z", "a-b.example.com"),
                                ("https://192.168.0.1:8443/", "192.168.0.1"), ("http://localhost:3000", "localhost"), ("https://e.com?x=@", "e.com")] {
            XCTAssertEqual(SafariItemIndex.plainHost(address), host, address)
        }
        for address in ["https://user:pw@evil.test", "https://shop.test:pw@evil.test/", "https://user@evil.test", "https://EXAMPLE.com", "https://xn--p1ai.test",
                        "https://[::1]/", "https://example.com.", "example.com", "ftp://example.com", "https://", "https://예시.com"] {
            XCTAssertNil(SafariItemIndex.plainHost(address), address)
        }
    }

    /// Ports, IP addresses, localhost, app links and look-alikes, through the index and the full match.
    func testRelatedAndLookAlikeSites() throws {
        let saved = ["https://example.co.kr", "https://mail.example.co.kr", "https://example.co.kr:8443", "http://localhost:3000", "https://192.168.0.1",
                     "androidapp://kr.co.example", "https://alice.github.io", "https://paypal.com"]
        let items = saved.enumerated().map { Self.item($0.offset, Self.login($0.element)) }
        let index = SafariItemIndex(items: items, fingerprint: 0)
        func listed(_ origin: String) throws -> [String] {
            let object: [String: Any] = ["version": 1, "action": "summaries", "kind": "login", "origin": origin, "topOrigin": origin,
                                         "confirmHTTP": false, "confirmFrame": false, "tabID": 1, "frameID": 0]
            let request = try SafariFillRequest.decode(JSONSerialization.data(withJSONObject: object))
            let found = index.candidates(for: request, in: items).filter { SafariFillProjection.eligible($0, request: request) }
            return SafariFillProjection.order(found, origin: origin, suggested: nil, recent: nil, order: .bestMatch, lastUsed: [:],
                                              priorityFieldNames: []).map { saved[Int($0.id.dropFirst(5)) ?? 0] }
        }
        XCTAssertEqual(try listed("https://example.co.kr"), ["https://example.co.kr", "https://mail.example.co.kr"])
        XCTAssertEqual(try listed("https://mail.example.co.kr"), ["https://mail.example.co.kr", "https://example.co.kr"])
        XCTAssertEqual(try listed("https://example.co.kr:8443"), ["https://example.co.kr:8443"])
        XCTAssertEqual(try listed("http://localhost:3000"), ["http://localhost:3000"])
        XCTAssertEqual(try listed("http://localhost:4000"), [])
        XCTAssertEqual(try listed("https://192.168.0.1"), ["https://192.168.0.1"])
        for origin in ["https://other.co.kr", "https://example.co.kr.evil.test", "https://example-co.kr", "https://bob.github.io", "https://github.io",
                       "https://1192.168.0.1.evil.test", "https://paypa1.com", "https://xn--pypal-4ve.com"] {
            XCTAssertEqual(try listed(origin), [], origin)
        }
    }

    func testPasskeyBelongsToTheSiteOnly() {
        func login(_ party: String) -> LoginContent {
            LoginContent(username: nil, password: nil, uris: [], totp: nil, notes: nil, customFields: [],
                         passkeys: [PasskeySummary(rpId: party, userName: nil, creationDate: nil)])
        }
        XCTAssertTrue(SafariFillProjection.hasPasskey(login("example.com"), origin: "https://login.example.com"))
        XCTAssertTrue(SafariFillProjection.hasPasskey(login("login.example.com"), origin: "https://login.example.com"))
        for (party, origin) in [("login.example.com", "https://example.com"), ("co.kr", "https://shop.co.kr"), ("example.com", "https://example.com.evil.test"),
                                ("example.com", "https://notexample.com")] {
            XCTAssertFalse(SafariFillProjection.hasPasskey(login(party), origin: origin), origin)
        }
    }

    /// The code step may live on another host of the site; the login just used in that tab leads.
    func testTheCodeStepListsTheLoginUsedInThatTabFirst() async throws {
        func item(_ id: String) -> VaultItem {
            VaultItem(id: id, name: id, isFavorite: id == "a", isDeleted: false, creationDate: Date(), revisionDate: Date(),
                      content: .login(LoginContent(username: id, password: "pw", uris: [.init(uri: "https://example.com", matchType: nil)],
                                                   totp: "JBSWY3DPEHPK3PXP", notes: nil, customFields: [])))
        }
        let items = [item("a"), item("b")]
        let session = SafariFillSession()
        func send(_ kind: String, _ host: String, tab: Int = 1, fill: (String, String)? = nil) async throws -> [[String: Any]] {
            var object: [String: Any] = ["version": 1, "action": fill == nil ? "summaries" : "fill", "kind": kind, "origin": "https://\(host)",
                                         "topOrigin": "https://\(host)", "confirmHTTP": false, "confirmFrame": false, "tabID": tab, "frameID": 0]
            if let fill { object["itemID"] = fill.0; object["requestID"] = fill.1 }
            let reply = try await session.handle(JSONSerialization.data(withJSONObject: object), peerTrusted: true, generation: 1, items: items)
            return (try JSONSerialization.jsonObject(with: reply) as? [String: Any])?["items"] as? [[String: Any]] ?? []
        }
        let rows = try await send("login", "login.example.com")
        let grant = try XCTUnwrap(rows.first { $0["id"] as? String == "b" }?["requestID"] as? String)
        _ = try await send("login", "login.example.com", fill: ("b", grant))
        let codes = try await send("otp", "mfa.example.com")
        XCTAssertEqual(codes.map { $0["id"] as? String }, ["b", "a"])
        XCTAssertNil(codes.first?["code"], "The list names the login, never the code")
        let otherTab = try await send("otp", "mfa.example.com", tab: 2)
        XCTAssertEqual(otherTab.first?["id"] as? String, "a")
    }

    // MARK: - Listing reuse, ordering and popover search

    /// The second and later listings of one host reuse eligibility and row projection; only
    /// ordering and new grants are made per request. Expected: the first card listing of the
    /// 10,000-item vault (1,000 cards) about 3-8 ms in Release, each repeat under 2 ms (it was
    /// the same 3-8 ms on every request before).
    func testRepeatedListingsOfTenThousandItemsReuseTheListing() async throws {
        let items = Self.large
        let session = SafariFillSession()
        await session.prewarm(items, ticket: await session.forgotten)
        let clock = ContinuousClock()
        for (kind, host) in [("card", "shop.site42.co.kr"), ("login", "shop.site42.co.kr")] {
            _ = try await session.handle(summaries(kind, host: host), peerTrusted: true, generation: 1, items: items)
            let repeats = try await clock.measure {
                for _ in 0..<20 { _ = try await session.handle(summaries(kind, host: host), peerTrusted: true, generation: 1, items: items) }
            }
            XCTAssertLessThan(repeats / 20, .milliseconds(10) * Self.slowdown, kind)
        }
        let built = await session.listingsBuilt
        XCTAssertEqual(built, 2, "One listing per kind and host")
    }

    /// Ranking every card of the large vault for one page, as each card listing does.
    /// Expected: about 1-3 ms in Release for 1,000 cards.
    func testOrderingAThousandCardsStaysUnderBudget() {
        let cards = Self.large.filter { if case .card = $0.content { true } else { false } }
        XCTAssertEqual(cards.count, 1000)
        let clock = ContinuousClock()
        var ordered: [LoginMatchRanking.Ranked] = []
        let elapsed = clock.measure {
            ordered = SafariFillProjection.order(cards, origin: "https://shop.site42.co.kr", suggested: nil, recent: cards[500].id,
                                                 order: .bestMatch, lastUsed: [:], priorityFieldNames: [])
        }
        XCTAssertEqual(ordered.count, 1000)
        XCTAssertLessThan(elapsed, .milliseconds(30) * Self.slowdown)
    }

    /// 500 rows of title, user, host and tags. Per keystroke the old path folded all of them
    /// (about 2,500 strings: roughly 3-6 ms plus a detached task); with each row folded once
    /// a keystroke only searches bytes. Expected: under 0.5 ms per keystroke in Release.
    func testSearchingFiveHundredRowsPerKeystroke() throws {
        let rows: [(id: String, texts: [String])] = (0..<500).map { i in
            ("row-\(i)", ["Item \(i) 국민 Café", "user\(i)@mail.example", "", "www.site\(i % 50).co.kr", "Work", "Tag \(i % 7)"])
        }
        let clock = ContinuousClock()
        var haystacks: [(id: String, haystack: SafariRowFilter.Haystack)] = []
        let folding = clock.measure { haystacks = rows.map { ($0.id, SafariRowFilter.Haystack($0.texts)) } }
        let queries = ["i", "it", "ite", "item", "item 4", "item 42", "ㄱㅁ", "cafe", "user1", "site4"]
        var counts: [Int] = []
        let searching = clock.measure {
            for query in queries {
                guard let filter = SafariRowFilter(query) else { continue }
                counts.append(filter.matching(haystacks).count)
            }
        }
        // The precomputed path finds exactly what folding per keystroke finds.
        for (query, count) in zip(queries, counts) {
            let filter = try XCTUnwrap(SafariRowFilter(query))
            XCTAssertEqual(rows.filter { filter.matches($0.texts) }.count, count, query)
        }
        XCTAssertEqual(counts.count, queries.count)
        XCTAssertTrue(counts.allSatisfy { $0 > 0 }, "Every query finds rows")
        XCTAssertLessThan(folding, .milliseconds(100) * Self.slowdown, "Folding 500 rows once")
        XCTAssertLessThan(searching / queries.count, .milliseconds(2) * Self.slowdown, "One keystroke over 500 rows")
    }
}
