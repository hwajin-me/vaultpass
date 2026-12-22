import XCTest
import AppKit
import os
@testable import VaultPass

/// Row icons for the Safari popover (`icons`): the request's shape, the listing grants it
/// must name, the window's context, its own rate limit, which bytes may leave the app, and
/// that only icons already in memory are answered. No Safari, socket or network involved.
/// Unrun when written (no build allowed in the worker).
final class SafariIconsTests: XCTestCase {
    override func tearDown() async throws {
        StubURLProtocol.reset()
        try await super.tearDown()
    }

    // MARK: - Request shape

    private static func object(_ extra: [String: Any]) -> [String: Any] {
        var value: [String: Any] = ["version": 1, "action": "icons", "kind": "login", "origin": "https://company.com",
                                    "topOrigin": "https://company.com", "confirmHTTP": false, "confirmFrame": false, "tabID": 1, "frameID": 0]
        value.merge(extra) { _, new in new }
        return value
    }

    private static func data(_ extra: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object(extra))
    }

    private static func ids(_ count: Int, _ prefix: String) -> [String] {
        (0..<count).map { "\(prefix)\($0)" }
    }

    func testAnIconsRequestNamesUpToFiftyRowsByItemAndGrant() throws {
        let fifty = try SafariFillRequest.decode(Self.data(["itemIDs": Self.ids(50, "i"), "requestIDs": Self.ids(50, "r")]))
        XCTAssertEqual(fifty.itemIDs?.count, 50)
        XCTAssertEqual(fifty.requestIDs?.count, 50)

        let refused: [[String: Any]] = [
            ["itemIDs": Self.ids(51, "i"), "requestIDs": Self.ids(51, "r")],      // over the cap
            ["itemIDs": ["a", "b"], "requestIDs": ["r1"]],                         // not paired
            ["itemIDs": [String](), "requestIDs": [String]()],                     // nothing asked
            ["itemIDs": ["a"]],                                                    // no grants
            ["itemIDs": [""], "requestIDs": ["r1"]],                               // empty ID
            ["itemIDs": ["a"], "requestIDs": [String(repeating: "r", count: 65)]], // grant ID too long
            ["itemIDs": ["a"], "requestIDs": ["r1"], "itemID": "a"],               // single-row fields
            ["itemIDs": ["a"], "requestIDs": ["r1"], "requestID": "r1"],
            ["itemIDs": ["a"], "requestIDs": ["r1"], "field": "password"],
            ["itemIDs": ["a"], "requestIDs": ["r1"], "tabID": NSNull()],
        ]
        for extra in refused {
            XCTAssertThrowsError(try SafariFillRequest.decode(Self.data(extra)), "\(extra.keys.sorted())")
        }
        // The lists belong to "icons" only.
        XCTAssertThrowsError(try SafariFillRequest.decode(Self.data(["action": "summaries", "itemIDs": ["a"], "requestIDs": ["r1"]])))
        XCTAssertThrowsError(try SafariFillRequest.decode(Self.data(["action": "count", "requestIDs": ["r1"]])))
    }

    // MARK: - Grants, as a row action checks them

    private static func login(_ id: String, organization: String? = nil, site: String = "https://company.com",
                              reprompt: Int = 0) -> VaultItem {
        VaultItem(id: id, name: id, isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: .distantPast,
                  content: .login(LoginContent(username: id, password: "pw", uris: [LoginURI(uri: site, matchType: nil)],
                                               totp: nil, notes: nil, customFields: [])),
                  reprompt: reprompt, organizationId: organization)
    }

    private static let items = [login("personal"), login("work", organization: "org1")]

    /// One listing on tab 1 of company.com: (item ID, grant) per row.
    private func listed(_ session: SafariFillSession, items: [VaultItem] = SafariIconsTests.items, context: String? = nil,
                        contexts: SafariContextState? = nil) async throws -> [(id: String, grant: String)] {
        var extra: [String: Any] = ["action": "summaries"]
        if let context { extra["context"] = context }
        let reply = try await session.handle(Self.data(extra), peerTrusted: true, generation: 1, items: items, contexts: contexts)
        let rows = (try JSONSerialization.jsonObject(with: reply) as? [String: Any])?["items"] as? [[String: Any]] ?? []
        return rows.compactMap { row in (row["id"] as? String).flatMap { id in (row["requestID"] as? String).map { (id, $0) } } }
    }

    private func iconItems(_ session: SafariFillSession, _ pairs: [(id: String, grant: String)], extra: [String: Any] = [:],
                           items: [VaultItem] = SafariIconsTests.items, generation: UInt64 = 1, now: Date = Date(),
                           contexts: SafariContextState? = nil) async throws -> [String] {
        var fields: [String: Any] = ["itemIDs": pairs.map(\.id), "requestIDs": pairs.map(\.grant)]
        fields.merge(extra) { _, new in new }
        let request = try SafariFillRequest.decode(Self.data(fields))
        return try await session.iconItems(request, generation: generation, items: items, now: now, contexts: contexts).map(\.id)
    }

    func testOnlyRowsWithTheirOwnLiveGrantGetAnIcon() async throws {
        let session = SafariFillSession()
        let rows = try await listed(session)
        let personal = try XCTUnwrap(rows.first { $0.id == "personal" })
        let work = try XCTUnwrap(rows.first { $0.id == "work" })

        let both = try await iconItems(session, rows)
        XCTAssertEqual(Set(both), ["personal", "work"])

        // Each pair is checked on its own; a bad one is left out, the others still answer.
        let swapped = try await iconItems(session, [(personal.id, work.grant), (work.id, work.grant)])
        XCTAssertEqual(swapped, ["work"], "A grant names one item; it gives no other item an icon")
        let unknown = try await iconItems(session, [(personal.id, "made-up"), (work.id, work.grant)])
        XCTAssertEqual(unknown, ["work"])

        // The grant's tab, top page, frame origin and kind, as for a row action.
        let otherTab = try await iconItems(session, rows, extra: ["tabID": 2])
        XCTAssertEqual(otherTab, [])
        let otherTop = try await iconItems(session, rows, extra: ["topOrigin": "https://evil.test", "origin": "https://evil.test"])
        XCTAssertEqual(otherTop, [])
        let otherFrame = try await iconItems(session, rows, extra: ["origin": "https://frame.company.com", "confirmFrame": true])
        XCTAssertEqual(otherFrame, [])
        let otherKind = try await iconItems(session, rows, extra: ["kind": "card"])
        XCTAssertEqual(otherKind, [])
        // Another session (lock, unlock, account switch) and a grant past its renewal window.
        let otherSession = try await iconItems(session, rows, generation: 2)
        XCTAssertEqual(otherSession, [])
        let later = try await iconItems(session, rows, now: Date().addingTimeInterval(24 * 60 * 60))
        XCTAssertEqual(later, [])
    }

    func testAskingForIconsDoesNotUseUpTheGrant() async throws {
        let session = SafariFillSession()
        let rows = try await listed(session)
        let personal = try XCTUnwrap(rows.first { $0.id == "personal" })
        _ = try await iconItems(session, [personal])
        _ = try await iconItems(session, [personal])
        let fill = try Self.data(["action": "fill", "itemID": personal.id, "requestID": personal.grant])
        let reply = try await session.handle(fill, peerTrusted: true, generation: 1, items: Self.items)
        let status = (try JSONSerialization.jsonObject(with: reply) as? [String: Any])?["status"] as? String
        XCTAssertEqual(status, "ok", "The row still fills after its icon was asked for")
    }

    func testAnItemNoLongerSavedForThePageGetsNoIcon() async throws {
        let session = SafariFillSession()
        let rows = try await listed(session)
        // The login was edited to another site, or moved to the trash, after the listing.
        let moved = [Self.login("personal", site: "https://other.test"), Self.items[1]]
        let afterMove = try await iconItems(session, rows, items: moved)
        XCTAssertEqual(afterMove, ["work"])
        let gone = try await iconItems(session, rows, items: [Self.items[1]])
        XCTAssertEqual(gone, ["work"])
    }

    func testAnItemTheWindowsContextNowHidesGetsNoIcon() async throws {
        let work = VaultContext(id: "work", name: "Work", symbol: "briefcase",
                                sources: [.organization(accountID: "acc", organizationID: "org1")])
        let personal = VaultContext(id: "personal", name: "Personal", symbol: "house", sources: [.personalVault(accountID: "acc")])
        let open = VaultContextConfiguration(contexts: [work, personal], rules: [], defaultContextID: nil)
        var onlyWork = open
        onlyWork.contexts[0].onlyThisContext = true

        let session = SafariFillSession()
        let rows = try await listed(session, context: "work", contexts: SafariContextState(configuration: open, accountID: "acc"))
        XCTAssertEqual(Set(rows.map(\.id)), ["personal", "work"])
        // Settings now make Work "only": the personal login is hidden in this window.
        let strict = try await iconItems(session, rows, contexts: SafariContextState(configuration: onlyWork, accountID: "acc"))
        XCTAssertEqual(strict, ["work"])
    }

    func testIconsHaveTheirOwnPerMinuteBudget() async throws {
        let session = SafariFillSession()
        let rows = try await listed(session)
        let start = Date()
        for _ in 0..<SafariFillSession.iconsPerMinute {
            _ = try await iconItems(session, rows, now: start)
        }
        do {
            _ = try await iconItems(session, rows, now: start)
            XCTFail("More icon requests than the budget were answered")
        } catch {
            XCTAssertEqual(error as? SafariFillError, .invalid)
        }
        // The popover's own budget is untouched, and a new minute starts over.
        try await session.admit(now: start)
        let nextMinute = try await iconItems(session, rows, now: start.addingTimeInterval(61))
        XCTAssertEqual(Set(nextMinute), ["personal", "work"])
    }

    // MARK: - Which bytes may leave

    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(count: 16)
    private static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(count: 16)
    private static let gif = Data("GIF89a".utf8) + Data(count: 16)
    private static let webp = Data("RIFF".utf8) + Data([0x10, 0, 0, 0]) + Data("WEBPVP8 ".utf8) + Data(count: 8)

    func testOnlySmallPNGJPEGGIFAndWebPPass() {
        for image in [Self.png, Self.jpeg, Self.gif, Data("GIF87a".utf8) + Data(count: 4), Self.webp] {
            XCTAssertEqual(SafariIconAnswer.accepted(image), image)
        }
        let refused: [Data] = [
            Data("<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8),
            Data([0x00, 0x00, 0x01, 0x00, 0x01, 0x00]),                   // ICO
            Data([0, 0, 0, 0x18]) + Data("ftypheic".utf8),                // HEIC
            Data("RIFF".utf8) + Data([0x10, 0, 0, 0]) + Data("WAVE".utf8), // RIFF, not WebP
            Data("<html>".utf8),
            Data([0x89, 0x50, 0x4E]),                                     // cut-off signature
            Data(),
        ]
        for data in refused {
            XCTAssertNil(SafariIconAnswer.accepted(data))
        }
        XCTAssertNil(SafariIconAnswer.accepted(nil))
        let atCap = Self.png + Data(count: SafariIconAnswer.maximumBytes - Self.png.count)
        XCTAssertEqual(SafariIconAnswer.accepted(atCap)?.count, 65_536)
        XCTAssertNil(SafariIconAnswer.accepted(atCap + Data([0])), "Over 64 KB")
    }

    func testTheAnswerCarriesOnlyAcceptedIconsWithinOneSocketReply() throws {
        let big = Self.png + Data(count: SafariIconAnswer.maximumBytes - Self.png.count)
        var found: [(id: String, icons: SafariIconAnswer.Icons)] = [
            ("a", .init(custom: Self.png, favicon: Data("<svg/>".utf8))),
            ("b", .init(custom: nil, favicon: nil)),
        ]
        found += (0..<10).map { ("big\($0)", .init(custom: big, favicon: big)) }
        let reply = try SafariIconAnswer.reply(found)
        XCTAssertLessThanOrEqual(reply.count, SafariSocket.limit, "The answer must fit one socket packet")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        XCTAssertEqual(object["status"] as? String, "ok")
        let icons = try XCTUnwrap(object["icons"] as? [String: [String: String]])
        XCTAssertEqual(icons["a"]?["custom"], Self.png.base64EncodedString())
        XCTAssertNil(icons["a"]?["favicon"], "An SVG is never sent")
        XCTAssertNil(icons["b"], "Rows without an icon are left out")
        XCTAssertGreaterThan(icons.count, 1)
        XCTAssertLessThan(icons.count, 11, "Rows past the reply budget are left for the next request")
        XCTAssertEqual(Set(icons.values.flatMap(\.keys)).subtracting(["custom", "favicon"]), [])
    }

    // MARK: - Memory caches only

    private let requested = OSAllocatedUnfairLock<[URL]>(initialState: [])

    private func pngBytes() -> Data {
        // 1×1 transparent PNG.
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!
    }

    private func makeLoader() -> FaviconLoader {
        let payload = pngBytes()
        let requested = self.requested
        StubURLProtocol.requestHandler = { request, _ in
            if let url = request.url { requested.withLock { $0.append(url) } }
            return (200, payload)
        }
        return FaviconLoader(session: StubURLProtocol.makeSession())
    }

    func testTheCachedFaviconLookupNeverStartsARequest() async throws {
        let loader = makeLoader()
        await loader.setServer(ServerEnvironment(base: URL(string: "https://vault.example.org")!))
        let before = await loader.cachedFaviconPNG(for: "github.com")
        XCTAssertNil(before, "Nothing cached yet: no icon, and no request either")
        XCTAssertEqual(requested.withLock { $0.count }, 0)

        // The app's list draws the row: one request, and the icon is now in memory.
        _ = await loader.favicon(for: "github.com")
        XCTAssertEqual(requested.withLock { $0.count }, 1)
        let lookedUp = await loader.cachedFaviconPNG(for: "GitHub.com")
        let cached = try XCTUnwrap(lookedUp)
        XCTAssertNotNil(SafariIconAnswer.accepted(cached), "Re-encoded as a small PNG")
        let other = await loader.cachedFaviconPNG(for: "gitlab.com")
        XCTAssertNil(other)
        XCTAssertEqual(requested.withLock { $0.count }, 1, "Cache lookups add no request")

        // Lock or sign-out empties the cache: the lookup then has nothing to give.
        await loader.clearCache()
        let cleared = await loader.cachedFaviconPNG(for: "github.com")
        XCTAssertNil(cleared)
        XCTAssertEqual(requested.withLock { $0.count }, 1)
    }

    @MainActor
    func testTheCachedCustomIconLookupNeverDownloads() throws {
        let service = AttachmentIconService()
        let attachment = Attachment(id: "att", fileName: "icon.png", encryptedKey: "", size: 100, sizeName: "", url: nil,
                                    isUploadIncomplete: false)
        let item = VaultItem(id: "item", name: "Item", isFavorite: false, isDeleted: false, creationDate: .distantPast,
                             revisionDate: .distantPast, content: .secureNote(SecureNoteContent(notes: nil, customFields: [])),
                             attachments: [attachment])
        let download = RecordingDownload()
        service.download = download
        XCTAssertNil(service.cachedImage(item: item, icon: .attachment("att")), "Not decrypted yet: nothing to give")
        XCTAssertNil(service.cachedImage(item: item, icon: .url(URL(string: "https://icons.example.org/a.png")!)))
        XCTAssertNil(service.cachedImage(item: item, icon: .symbol("star")), "A symbol has no image bytes")
        XCTAssertEqual(download.calls, 0, "A cache lookup never downloads or decrypts")

        service.prime(item: item, id: "att", data: pngBytes())
        let image = try XCTUnwrap(service.cachedImage(item: item, icon: .attachment("att")))
        XCTAssertNotNil(FaviconLoader.png(image, maximumPixels: FaviconLoader.popoverPixels).flatMap(SafariIconAnswer.accepted))
        XCTAssertEqual(download.calls, 0)
    }
}

/// Counts downloads (the protocol's other entry points go through this one); the cache-only
/// lookup must leave it at zero.
private final class RecordingDownload: DownloadAttachmentUseCase {
    private(set) var calls = 0

    func execute(cipherId: String, attachment: Attachment) async throws -> Data {
        calls += 1
        throw AttachmentError.downloadFailed
    }
}
