import XCTest
import Darwin
@testable import VaultPass

final class SafariBridgeTests: XCTestCase {
    func testSettingsCommandAcceptsOnlyTheFixedClientMessage() async throws {
        var client = SafariAppClient()
        client.transport = { data in
            XCTAssertTrue(SafariSettingsCommand.matches(data))
            XCTAssertFalse(SafariUnlockCommand.matches(data))
            return SafariSaveReply.status("ok")
        }
        _ = try await client.request(["action": .string("openExtensionSettings")])
        XCTAssertFalse(SafariSettingsCommand.matches(try request(["action": "openExtensionSettings"])))
    }

    func testSafariUnlockCommandMatchesOnlyDataFreeClientRequest() async throws {
        var client = SafariAppClient()
        client.transport = { data in
            XCTAssertTrue(SafariUnlockCommand.matches(data))
            return SafariSaveReply.status("pending")
        }
        let answer = try await client.request(["action": .string("requestUnlock")])
        XCTAssertEqual(answer["status"]?.string, "pending")
        XCTAssertFalse(SafariUnlockCommand.matches(try request(["action": "requestUnlock"])))
        XCTAssertFalse(SafariUnlockCommand.matches(Data(#"{"action":"requestUnlock","version":2}"#.utf8)))
    }

    private func request(_ changes: [String: Any] = [:]) throws -> Data {
        var r: [String: Any] = ["version":1,"action":"summaries","kind":"card","origin":"https://shop.test","topOrigin":"https://shop.test","confirmHTTP":false,"confirmFrame":false,"tabID":7,"frameID":0]
        r.merge(changes) { _, b in b }
        return try JSONSerialization.data(withJSONObject: r)
    }
    private var card: VaultItem {
        VaultItem(id: "one", name: "Card", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(), content: .card(CardContent(cardholderName: "Holder", brand: "Visa", number: "4111111111111111", expMonth: "12", expYear: "2030", code: "789", notes: nil, customFields: [])), reprompt: 0)
    }
    private func grant(_ session: SafariFillSession, now: Date = Date()) async throws -> String {
        let data = try await session.handle(request(), peerTrusted: true, generation: 1, items: [card], now: now)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(object["items"] as? [[String: Any]])
        let requestID = try XCTUnwrap(rows.first?["requestID"] as? String)
        // Random request UUIDs can contain the fixture CVV. Verify its format,
        // then check all other response data for leaked card details.
        XCTAssertNotNil(UUID(uuidString: requestID))
        var summary = object
        summary["items"] = rows.map { $0.filter { $0.key != "requestID" } }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: summary), as: UTF8.self)
        XCTAssertFalse(text.contains("4111111111111111"))
        XCTAssertFalse(text.contains("789"))
        return requestID
    }
    func testFakePeerProtocolRoundTripAndReplay() async throws {
        let s = SafariFillSession(); let id = try await grant(s)
        let fill = try request(["action":"fill","itemID":"one","requestID":id])
        let data = try await s.handle(fill, peerTrusted: true, generation: 1, items: [card])
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("4111111111111111"))
        do { _ = try await s.handle(fill, peerTrusted: true, generation: 1, items: [card]); XCTFail("Replay") } catch {}
    }
    func testExpiryAndLockGeneration() async throws {
        let s = SafariFillSession(); let now = Date(); let id = try await grant(s, now: now)
        let fill = try request(["action":"fill","itemID":"one","requestID":id])
        do { _ = try await s.handle(fill, peerTrusted: true, generation: 1, items: [card], now: now.addingTimeInterval(21)); XCTFail("Expired") } catch {}
        let second = try await grant(s)
        do { _ = try await s.handle(request(["action":"fill","itemID":"one","requestID":second]), peerTrusted: true, generation: 2, items: [card]); XCTFail("Locked during request") } catch {}
        await s.invalidate()
    }
    func testPeerAndOriginRejection() async throws {
        let s = SafariFillSession()
        do { _ = try await s.handle(request(), peerTrusted: false, generation: 1, items: [card]); XCTFail("Peer") } catch {}
        let id = try await grant(s)
        do { _ = try await s.handle(request(["action":"fill","itemID":"one","requestID":id,"origin":"https://evil.test","topOrigin":"https://evil.test"]), peerTrusted: true, generation: 1, items: [card]); XCTFail("Origin") } catch {}
    }
    func testCoordinateBinding() async throws {
        for change: [String: Any] in [["tabID":8], ["frameID":1], ["itemID":"two"]] {
            let s = SafariFillSession(); let id = try await grant(s)
            var fill: [String: Any] = ["action":"fill","itemID":"one","requestID":id]
            fill.merge(change) { _, b in b }
            do { _ = try await s.handle(request(fill), peerTrusted: true, generation: 1, items: [card]); XCTFail("Binding") } catch {}
        }
    }
    // MARK: - Grant renewal inside the fill request

    private static let shopLogin = VaultItem(
        id: "login", name: "Shop", isFavorite: false, isDeleted: false, creationDate: Date(timeIntervalSince1970: 0),
        revisionDate: Date(timeIntervalSince1970: 0),
        content: .login(LoginContent(username: "ann", password: "pw", uris: [.init(uri: "https://shop.test", matchType: nil)],
                                     totp: nil, notes: nil, customFields: [])))

    private func listed(_ s: SafariFillSession, _ items: [VaultItem], kind: String = "card", now: Date) async throws -> String {
        let data = try await s.handle(request(["kind": kind]), peerTrusted: true, generation: 1, items: items, now: now)
        let rows = try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String: Any])?["items"] as? [[String: Any]])
        return try XCTUnwrap(rows.first?["requestID"] as? String)
    }

    func testAnExpiredGrantIsRenewedInTheFillRequestOnce() async throws {
        let s = SafariFillSession(); let now = Date(); let items = [card]
        let id = try await listed(s, items, now: now)
        let fill = try request(["action": "fill", "itemID": "one", "requestID": id, "renew": true])
        let data = try await s.handle(fill, peerTrusted: true, generation: 1, items: items, now: now.addingTimeInterval(60))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("4111111111111111"))
        do { _ = try await s.handle(fill, peerTrusted: true, generation: 1, items: items, now: now.addingTimeInterval(61)); XCTFail("Replay") } catch {}
    }

    func testRenewalKeepsTabTopGenerationAndItsWindow() async throws {
        let cases: [(String, [String: Any], TimeInterval, UInt64)] = [
            ("window", [:], SafariFillSession.grantRenewalWindow + 1, 1),
            ("tab", ["tabID": 8], 60, 1),
            ("top", ["origin": "https://other.test", "topOrigin": "https://other.test"], 60, 1),
            ("item", ["itemID": "two"], 60, 1),
            ("generation", [:], 60, 2),
        ]
        for (name, change, offset, generation) in cases {
            let s = SafariFillSession(); let now = Date(); let items = [card]
            let id = try await listed(s, items, now: now)
            var fill: [String: Any] = ["action": "fill", "itemID": "one", "requestID": id, "renew": true]
            fill.merge(change) { _, b in b }
            do {
                _ = try await s.handle(request(fill), peerTrusted: true, generation: generation, items: items, now: now.addingTimeInterval(offset))
                XCTFail(name)
            } catch {}
        }
    }

    func testRenewalMovesACardIntoAConfirmedPaymentFrame() async throws {
        let s = SafariFillSession(); let now = Date(); let items = [card]
        let id = try await listed(s, items, now: now)
        let fill = try request(["action": "fill", "itemID": "one", "requestID": id, "renew": true, "frameID": 1,
                                "origin": "https://pay.test", "confirmFrame": true])
        let data = try await s.handle(fill, peerTrusted: true, generation: 1, items: items, now: now)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("4111111111111111"))
    }

    func testRenewalMatchesTheItemToThePageAgain() async throws {
        let s = SafariFillSession(); let now = Date()
        let id = try await listed(s, [Self.shopLogin], kind: "login", now: now)
        // Edited meanwhile: the login now belongs to another site.
        let moved = VaultItem(id: "login", name: "Shop", isFavorite: false, isDeleted: false, creationDate: Date(timeIntervalSince1970: 0),
                              revisionDate: Date(timeIntervalSince1970: 1),
                              content: .login(LoginContent(username: "ann", password: "pw", uris: [.init(uri: "https://elsewhere.test", matchType: nil)],
                                                           totp: nil, notes: nil, customFields: [])))
        let fill = try request(["action": "fill", "kind": "login", "itemID": "login", "requestID": id, "renew": true])
        do {
            _ = try await s.handle(fill, peerTrusted: true, generation: 1, items: [moved], now: now.addingTimeInterval(60))
            XCTFail("Renewed for a page the item no longer matches")
        } catch SafariFillError.noLongerListed {
        } catch {
            XCTFail("Expected noLongerListed, got \(type(of: error))")
        }
    }

    func testRenewIsAcceptedOnFillsOnly() throws {
        XCTAssertThrowsError(try SafariFillRequest.decode(request(["renew": true])))
        XCTAssertNoThrow(try SafariFillRequest.decode(request(["action": "fill", "itemID": "one", "requestID": "x", "renew": true])))
    }

    // MARK: - Listing reuse

    func testAnUnchangedVaultReusesTheListingButMintsNewGrants() async throws {
        let s = SafariFillSession(); let now = Date(); let items = [card, Self.shopLogin]
        let first = try await listed(s, items, now: now)
        let second = try await listed(s, items, now: now)
        XCTAssertNotEqual(first, second, "Every listing hands out its own grants")
        var built = await s.listingsBuilt
        XCTAssertEqual(built, 1)
        // Both grants work: reuse changed nothing about them.
        for id in [first, second] {
            _ = try await s.handle(request(["action": "fill", "itemID": "one", "requestID": id]), peerTrusted: true, generation: 1, items: items, now: now)
        }
        let edited = VaultItem(id: "one", name: "Card 2", isFavorite: false, isDeleted: false, creationDate: Date(timeIntervalSince1970: 0),
                               revisionDate: Date(timeIntervalSince1970: 5), content: card.content, reprompt: 0)
        _ = try await listed(s, [edited, Self.shopLogin], now: now)
        built = await s.listingsBuilt
        XCTAssertEqual(built, 2, "An edited item lists again")
        await s.forget()
        _ = try await listed(s, [edited, Self.shopLogin], now: now)
        built = await s.listingsBuilt
        XCTAssertEqual(built, 3, "Locking forgets every listing")
    }

    func testFramedTransportAndUnverifiablePeer() throws {
        var fds: [Int32] = [-1,-1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }
        let data = try request()
        try SafariSocket.write(data, to: fds[0])
        XCTAssertEqual(try SafariSocket.read(fds[1]), data)
        XCTAssertFalse(SafariSocket.trusted(fds[1], identifier: "invalid.peer"))
    }
    private actor FakePeer {
        var generation: UInt64 = 1
        func lock() { generation = 2 }
    }
    func testLockWhileAwaitingItems() async throws {
        let session = SafariFillSession(), peer = FakePeer()
        let data = try request()
        do {
            _ = try await session.handlePending(data, peerTrusted: true, generation: 1,
                items: { [item = card] in await peer.lock(); return [item] },
                currentGeneration: { await peer.generation })
            XCTFail("Lock while awaiting snapshot must reject")
        } catch {}
    }
    func testOneTimeCodeFillReturnsOnlyTheCurrentCode() async throws {
        let seed = "JBSWY3DPEHPK3PXP"
        let login = VaultItem(id: "login", name: "Shop", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(),
                              content: .login(LoginContent(username: "alice", password: "secret",
                                                           uris: [.init(uri: "https://shop.test", matchType: .host)],
                                                           totp: seed, notes: nil, customFields: [])))
        let session = SafariFillSession()
        let listed = try await session.handlePending(request(["kind":"otp"]), peerTrusted: true, generation: 1,
                                                     items: { [login] }, currentGeneration: { 1 })
        let summaries = try XCTUnwrap((JSONSerialization.jsonObject(with: listed) as? [String: Any])?["items"] as? [[String: Any]])
        let handle = try XCTUnwrap(summaries.first?["requestID"] as? String)
        let data = try await session.handlePending(request(["kind":"otp","action":"fill","itemID":"login","requestID":handle]),
                                                   peerTrusted: true, generation: 1, items: { [login] }, currentGeneration: { 1 },
                                                   oneTimeCode: { $0 == seed ? "123456" : "" })
        let fields = try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String: Any])?["fields"] as? [String: String])
        XCTAssertEqual(fields, ["one-time-code": "123456"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(seed))
    }
    func testRateLimit() async throws {
        let s = SafariFillSession(); let now = Date()
        for _ in 0..<SafariFillSession.requestsPerMinute { _ = try await s.handle(request(), peerTrusted: true, generation: 1, items: [], now: now) }
        do { _ = try await s.handle(request(), peerTrusted: true, generation: 1, items: [], now: now); XCTFail("Rate") } catch {}
    }

    // MARK: - Sign in with, last used and sensitive confirmation

    private func login(_ id: String, name: String, uri: String, username: String?, password: String?,
                       signIn: String? = nil, reprompt: Int = 0, favorite: Bool = false) -> VaultItem {
        let fields = signIn.map { [CustomField(name: ItemMetadata.signInName, value: $0, type: .text, linkedId: nil)] } ?? []
        return VaultItem(id: id, name: name, isFavorite: favorite, isDeleted: false, creationDate: Date(), revisionDate: Date(),
                         content: .login(LoginContent(username: username, password: password,
                                                      uris: [.init(uri: uri, matchType: .host)], totp: nil, notes: nil, customFields: fields)),
                         reprompt: reprompt)
    }
    private func rows(_ data: Data) throws -> [[String: Any]] {
        try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String: Any])?["items"] as? [[String: Any]])
    }
    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    private let shop = ["kind": "login", "origin": "https://shop.test", "topOrigin": "https://shop.test"]
    private let provider = ["kind": "login", "origin": "https://accounts.provider.test", "topOrigin": "https://accounts.provider.test"]

    func testSignInWithNamesProviderAndSuggestsItOnTheProviderPageOnly() async throws {
        let site = login("site", name: "Shop", uri: "https://shop.test", username: nil, password: nil, signIn: "item:google")
        let google = login("google", name: "Google", uri: "https://accounts.provider.test", username: "alice@provider.test", password: "provider-secret")
        let another = login("another", name: "Another account", uri: "https://accounts.provider.test", username: "bob@provider.test", password: "other-secret")
        let items = [site, google, another]
        let s = SafariFillSession()
        let listed = try rows(await s.handle(request(shop), peerTrusted: true, generation: 1, items: items))
        XCTAssertEqual(listed.map { $0["id"] as? String }, ["site"], "The provider must not be offered on a page its own URIs do not match")
        XCTAssertEqual(listed.first?["signIn"] as? String, "Sign in with Google — alice@provider.test")
        let handle = try XCTUnwrap(listed.first?["requestID"] as? String)
        let filled = try await s.handle(request(shop.merging(["action": "fill", "itemID": "site", "requestID": handle]) { _, b in b }),
                                        peerTrusted: true, generation: 1, items: items)
        let response = try object(filled)
        XCTAssertEqual(response["fields"] as? [String: String], [:])
        XCTAssertEqual(response["signIn"] as? String, "Sign in with Google — alice@provider.test")
        XCTAssertFalse(String(decoding: filled, as: UTF8.self).contains("secret"))
        let onProvider = try rows(await s.handle(request(provider), peerTrusted: true, generation: 1, items: items))
        XCTAssertEqual(onProvider.map { $0["id"] as? String }, ["google", "another"])
        XCTAssertEqual(onProvider.first?["suggested"] as? Bool, true)
        // The provider fills by its own URI match, and the hint is spent.
        let grant = try XCTUnwrap(onProvider.first?["requestID"] as? String)
        let values = try object(await s.handle(request(provider.merging(["action": "fill", "itemID": "google", "requestID": grant]) { _, b in b }),
                                               peerTrusted: true, generation: 1, items: items))
        XCTAssertEqual(values["fields"] as? [String: String], ["username": "alice@provider.test", "current-password": "provider-secret", "email": "alice@provider.test"])
        let again = try rows(await s.handle(request(provider), peerTrusted: true, generation: 1, items: items))
        XCTAssertNil(again.first?["suggested"])
        XCTAssertEqual(again.first?["recent"] as? Bool, true)
    }

    func testSignInHintExpiresAndIsForgottenOnLock() async throws {
        let items = [login("site", name: "Shop", uri: "https://shop.test", username: nil, password: nil, signIn: "item:b"),
                     login("a", name: "A", uri: "https://accounts.provider.test", username: "a", password: "pa"),
                     login("b", name: "B", uri: "https://accounts.provider.test", username: "b", password: "pb")]
        let s = SafariFillSession(); let now = Date()
        let reply1 = try await s.handle(request(shop), peerTrusted: true, generation: 1, items: items, now: now)
        let grant = try XCTUnwrap(rows(reply1).first?["requestID"] as? String)
        _ = try await s.handle(request(shop.merging(["action": "fill", "itemID": "site", "requestID": grant]) { _, b in b }), peerTrusted: true, generation: 1, items: items, now: now)
        let soon = try rows(await s.handle(request(provider), peerTrusted: true, generation: 1, items: items, now: now.addingTimeInterval(60)))
        XCTAssertEqual(soon.first?["id"] as? String, "b")
        let late = try rows(await s.handle(request(provider), peerTrusted: true, generation: 1, items: items,
                                           now: now.addingTimeInterval(SafariFillSession.signInHintLifetime + 61)))
        XCTAssertEqual(late.first?["id"] as? String, "a")
        await s.forget()
        let afterLock = try rows(await s.handle(request(provider), peerTrusted: true, generation: 1, items: items))
        XCTAssertEqual(afterLock.first?["id"] as? String, "a")
    }

    func testSignInRefusesRepromptProvidersCyclesAndKeepsFreeText() async throws {
        let s = SafariFillSession()
        let protected = [login("site", name: "Shop", uri: "https://shop.test", username: nil, password: nil, signIn: "item:google"),
                         login("google", name: "Google", uri: "https://accounts.provider.test", username: "alice", password: "secret", reprompt: 1)]
        let reply2 = try await s.handle(request(shop), peerTrusted: true, generation: 1, items: protected)
        XCTAssertEqual(try rows(reply2).first?["signIn"] as? String, "Sign in with Google")
        let cycle = [login("site", name: "Shop", uri: "https://shop.test", username: "u", password: nil, signIn: "item:loop"),
                     login("loop", name: "Loop", uri: "https://loop.test", username: nil, password: nil, signIn: "item:site")]
        let reply3 = try await s.handle(request(shop), peerTrusted: true, generation: 1, items: cycle)
        XCTAssertNil(try rows(reply3).first?["signIn"])
        let free = [login("site", name: "Shop", uri: "https://shop.test", username: "shopper", password: nil, signIn: "Apple")]
        let reply4 = try await s.handle(request(shop), peerTrusted: true, generation: 1, items: free)
        XCTAssertEqual(try rows(reply4).first?["signIn"] as? String, "Sign in with Apple — shopper")
    }

    func testLastUsedLoginIsListedFirstAndCodeFollowsIt() async throws {
        var items = [login("a", name: "Alpha", uri: "https://shop.test", username: "alpha", password: "1"),
                     login("b", name: "Beta", uri: "https://shop.test", username: "beta", password: "2")]
        let s = SafariFillSession()
        let first = try rows(await s.handle(request(shop), peerTrusted: true, generation: 1, items: items))
        XCTAssertEqual(first.map { $0["subtitle"] as? String }, ["alpha", "beta"])
        let beta = try XCTUnwrap(first.last?["requestID"] as? String)
        _ = try await s.handle(request(shop.merging(["action": "fill", "itemID": "b", "requestID": beta]) { _, b in b }), peerTrusted: true, generation: 1, items: items)
        let reply5 = try await s.handle(request(shop), peerTrusted: true, generation: 1, items: items)
        XCTAssertEqual(try rows(reply5).first?["id"] as? String, "b")
        items = items.map { item in
            guard case .login(let l) = item.content else { return item }
            return VaultItem(id: item.id, name: item.name, isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(),
                             content: .login(LoginContent(username: l.username, password: l.password, uris: l.uris, totp: "JBSWY3DPEHPK3PXP", notes: nil, customFields: [])))
        }
        let codes = try rows(await s.handle(request(["kind": "otp", "origin": "https://shop.test", "topOrigin": "https://shop.test"]), peerTrusted: true, generation: 1, items: items))
        XCTAssertEqual(codes.first?["id"] as? String, "b")
        // A new vault generation (lock, account switch) forgets the order.
        let reply6 = try await s.handle(request(shop), peerTrusted: true, generation: 2, items: items)
        XCTAssertEqual(try rows(reply6).first?["id"] as? String, "a")
    }

    func testSensitiveDocumentFillNeedsNamedConfirmation() async throws {
        let identity = VaultItem(id: "passport", name: "Passport", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(),
            content: .identity(IdentityContent(title: nil, firstName: "Alice", middleName: nil, lastName: "Example", address1: nil, address2: nil, address3: nil,
                city: nil, state: nil, postalCode: nil, country: nil, company: nil, email: nil, phone: nil, ssn: nil, username: nil,
                passportNumber: "P1234567", licenseNumber: nil, notes: nil, customFields: [])))
        let s = SafariFillSession()
        let kind = ["kind": "passport-number"]
        let reply7 = try await s.handle(request(kind), peerTrusted: true, generation: 1, items: [identity])
        let grant = try XCTUnwrap(rows(reply7).first?["requestID"] as? String)
        do {
            _ = try await s.handle(request(kind.merging(["action": "fill", "itemID": "passport", "requestID": grant]) { _, b in b }), peerTrusted: true, generation: 1, items: [identity])
            XCTFail("A document fill without the named confirmation must be refused")
        } catch {}
        let reply8 = try await s.handle(request(kind), peerTrusted: true, generation: 1, items: [identity])
        let fresh = try XCTUnwrap(rows(reply8).first?["requestID"] as? String)
        let data = try await s.handle(request(["kind": "passport-number", "action": "fill", "itemID": "passport", "requestID": fresh, "confirmSensitive": true]),
                                      peerTrusted: true, generation: 1, items: [identity])
        XCTAssertEqual(try object(data)["fields"] as? [String: String], ["passport-number": "P1234567"])
        // No licence or SSN on this item: it is not offered for those kinds.
        let reply9 = try await s.handle(request(["kind": "ssn"]), peerTrusted: true, generation: 1, items: [identity])
        XCTAssertTrue(try rows(reply9).isEmpty)
    }
}
