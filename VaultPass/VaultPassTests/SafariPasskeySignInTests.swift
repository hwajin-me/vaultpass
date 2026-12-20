import XCTest
@testable import VaultPass

/// Passkey sign-in from Safari: which relying party a page may use, what the app tells the
/// extension (a count and names, nothing else), the automatic start and its back-off, and the
/// CredentialProvider's preference for the passkey. Nothing here touches Safari, the socket or
/// the user's settings.
final class SafariPasskeySignInTests: XCTestCase {

    // MARK: - Relying party (HTML "is a registrable domain suffix of or is equal to")

    private nonisolated static let list = """
    // ===BEGIN ICANN DOMAINS===
    com
    io
    kr
    co.kr
    // ===END ICANN DOMAINS===
    // ===BEGIN PRIVATE DOMAINS===
    github.io
    s3.example.com
    // ===END PRIVATE DOMAINS===
    """
    private let suffixes = PublicSuffixList(loader: { SafariPasskeySignInTests.list })
    private let unavailable = PublicSuffixList(loader: { throw CocoaError(.fileNoSuchFile) })

    func testRelyingPartyIsTheHostOrARegistrableParent() {
        XCTAssertTrue(PasskeyRelyingParty.matches(rpId: "example.com", host: "example.com", suffixes: suffixes))
        XCTAssertTrue(PasskeyRelyingParty.matches(rpId: "example.com", host: "login.example.com", suffixes: suffixes))
        XCTAssertTrue(PasskeyRelyingParty.matches(rpId: "example.com", host: "a.b.example.com", suffixes: suffixes))
        XCTAssertTrue(PasskeyRelyingParty.matches(rpId: "Example.COM.", host: "LOGIN.example.com", suffixes: suffixes), "Case and a trailing dot do not matter")
        XCTAssertTrue(PasskeyRelyingParty.matches(rpId: "shop.co.kr", host: "www.shop.co.kr", suffixes: suffixes))
        XCTAssertTrue(PasskeyRelyingParty.matches(rpId: "alice.github.io", host: "alice.github.io", suffixes: suffixes))
    }

    func testRelyingPartyNeverWidensPastTheSite() {
        let refused: [(String, String)] = [
            ("login.example.com", "example.com"),          // a child never serves its parent
            ("login.example.com", "other.example.com"),    // nor a sibling
            ("example.com", "example.com.evil.test"),      // look-alike: suffix of the text, not of the labels
            ("example.com", "notexample.com"),
            ("", "example.com"),
        ]
        for (rpId, host) in refused {
            XCTAssertFalse(PasskeyRelyingParty.matches(rpId: rpId, host: host, suffixes: suffixes), "\(rpId) on \(host)")
        }
    }

    func testRelyingPartyRefusesPublicSuffixes() {
        // A public suffix is never a relying party for the sites under it.
        XCTAssertFalse(PasskeyRelyingParty.matches(rpId: "co.kr", host: "shop.co.kr", suffixes: suffixes))
        XCTAssertFalse(PasskeyRelyingParty.matches(rpId: "com", host: "example.com", suffixes: suffixes))
        XCTAssertFalse(PasskeyRelyingParty.matches(rpId: "github.io", host: "alice.github.io", suffixes: suffixes))
        // Nor a name above the host's public suffix: "example.com" is registrable, but under
        // "s3.example.com" every bucket has its own owner.
        XCTAssertFalse(PasskeyRelyingParty.matches(rpId: "example.com", host: "bucket.s3.example.com", suffixes: suffixes))
        XCTAssertTrue(PasskeyRelyingParty.matches(rpId: "bucket.s3.example.com", host: "bucket.s3.example.com", suffixes: suffixes))
    }

    func testRelyingPartyIsExactForAddressesAndWithoutTheList() {
        XCTAssertTrue(PasskeyRelyingParty.matches(rpId: "192.168.1.10", host: "192.168.1.10", suffixes: suffixes))
        XCTAssertFalse(PasskeyRelyingParty.matches(rpId: "1.10", host: "192.168.1.10", suffixes: suffixes))
        // Fails closed: without the list only the exact host is a relying party.
        XCTAssertTrue(PasskeyRelyingParty.matches(rpId: "login.example.com", host: "login.example.com", suffixes: unavailable))
        XCTAssertFalse(PasskeyRelyingParty.matches(rpId: "example.com", host: "login.example.com", suffixes: unavailable))
    }

    // MARK: - App bridge: "passkeys"

    private static func login(_ id: String, name: String? = nil, rp: [String], password: String? = "pw",
                              deleted: Bool = false, archived: Bool = false, reprompt: Int = 0) -> VaultItem {
        VaultItem(id: id, name: name ?? id, isFavorite: false, isDeleted: deleted, creationDate: .distantPast,
                  revisionDate: .distantPast,
                  content: .login(LoginContent(username: "ann", password: password, uris: [], totp: nil, notes: nil, customFields: [],
                                               passkeys: rp.map { PasskeySummary(rpId: $0, userName: "ann", creationDate: nil,
                                                                                 credentialId: Data([7, 7]), userHandle: Data([9])) })),
                  reprompt: reprompt, archivedDate: archived ? Date() : nil)
    }

    private static func passkeysRequest(_ origin: String, _ extra: [String: Any] = [:]) -> Data {
        let base: [String: Any] = ["version": 1, "action": "passkeys", "origin": origin, "topOrigin": origin, "kind": "login",
                                   "confirmHTTP": false, "confirmFrame": false, "tabID": 1, "frameID": 0]
        // swiftlint:disable:next force_try
        return try! JSONSerialization.data(withJSONObject: base.merging(extra) { _, new in new })
    }

    private static func reply(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testBridgeAnswersACountAndNamesOnly() async throws {
        let items = [
            Self.login("a", name: "Shop", rp: ["shop.test"]),
            Self.login("b", name: "Shop (work)", rp: ["login.shop.test"]),
            Self.login("c", name: "Elsewhere", rp: ["other.test"]),
            Self.login("d", name: "Old", rp: ["shop.test"], deleted: true),
            Self.login("e", name: "Archived", rp: ["shop.test"], archived: true),
        ]
        let session = SafariFillSession()
        let data = try await session.handle(Self.passkeysRequest("https://login.shop.test"), peerTrusted: true, generation: 1, items: items)
        let reply = try Self.reply(data)
        XCTAssertEqual(reply["status"] as? String, "ok")
        XCTAssertEqual(reply["count"] as? Int, 2)
        XCTAssertEqual(reply["names"] as? [String], ["Shop", "Shop (work)"])
        // No credential, user handle, item ID or relying party leaves the app.
        XCTAssertEqual(Set(reply.keys), ["version", "status", "count", "names"])
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("Bwc=") || text.contains("CQ==") || text.contains("\"a\""), text)
    }

    func testBridgeCountsARepromptLoginWithoutNamingIt() async throws {
        let items = [Self.login("a", name: "Bank", rp: ["bank.test"], reprompt: 1)]
        let data = try await SafariFillSession().handle(Self.passkeysRequest("https://bank.test"), peerTrusted: true, generation: 1, items: items)
        let reply = try Self.reply(data)
        XCTAssertEqual(reply["count"] as? Int, 1)
        XCTAssertEqual(reply["names"] as? [String], [])
    }

    func testBridgeRefusesPasskeyQueriesOutsideTheTopPage() async throws {
        let session = SafariFillSession()
        let items = [Self.login("a", rp: ["shop.test"])]
        for extra: [String: Any] in [["frameID": 2], ["kind": "card"], ["itemID": "a"], ["renew": true]] {
            do {
                _ = try await session.handle(Self.passkeysRequest("https://shop.test", extra), peerTrusted: true, generation: 1, items: items)
                XCTFail("Accepted \(extra)")
            } catch {}
        }
        // Plain HTTP has no passkeys (WebAuthn needs a secure context).
        let data = try await session.handle(Self.passkeysRequest("http://localhost"), peerTrusted: true, generation: 1,
                                            items: [Self.login("l", rp: ["localhost"])])
        XCTAssertEqual(try Self.reply(data)["count"] as? Int, 0)
    }

    // MARK: - CredentialProvider prefers the passkey

    func testPickerPrefersThePasskeyWhenBothExistAndTheRequestAllowsPasskeys() {
        func item(_ id: String, passkeys: [PasskeySummary]) -> VaultItem {
            VaultItem(id: id, name: id, isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: .distantPast,
                      content: .login(LoginContent(username: id, password: "pw", uris: [LoginURI(uri: "https://example.com", matchType: nil)],
                                                   totp: nil, notes: nil, customFields: [], passkeys: passkeys)))
        }
        let key = PasskeySummary(rpId: "example.com", userName: "ann", creationDate: nil, credentialId: Data([1]))
        let both = item("both", passkeys: [key])
        let password = item("password", passkeys: [])
        var query = CredentialPickerQuery(services: ["https://example.com"])
        query.passkeyRP = "example.com"
        query.passwordsAllowed = true
        // Even when the password-only login was used last, the passkey comes first.
        query.order = .recentlyUsed
        query.lastUsed = ["password": Date()]
        XCTAssertEqual(query.ranked([password, both]).map(\.id), ["both", "password"])
        // Choosing the login that has both completes with its passkey, not its password.
        XCTAssertTrue(query.matchesPasskey(both))
        // A passkey the site does not allow is not claimed; the password path stays.
        query.allowedPasskeys = [Data([9])]
        XCTAssertFalse(query.matchesPasskey(both))
    }
}

// MARK: - Automatic passkey sign-in (extension)

/// Safari with a few tabs whose pages offer a passkey sign-in; every message is recorded.
@MainActor
private final class PasskeySafari: SafariPageChannel {
    let first = SafariTabID(rawValue: 1)
    let second = SafariTabID(rawValue: 2)
    var origins: [SafariTabID: String] = [:]
    var active: SafariTabID?
    var pageIsActive = true
    /// The snapshot's `passkey` per tab; none when absent.
    var affordances: [SafariTabID: SafariJSON] = [:]
    var pressStatus = "ok"
    private(set) var presses: [SafariTabID] = []
    private(set) var messages = 0

    init(origin: String = "https://shop.test") {
        origins = [first: origin, second: origin]
        active = first
        let offer: SafariJSON = .object(["kind": .string("button"), "ref": .number(1)])
        affordances = [first: offer, second: offer]
    }

    func activeTab() async -> SafariTabID? { active }
    func tabs(in window: SafariWindowID) async -> [SafariTabID] { [first, second] }
    func windows() async -> [SafariWindowID] { [] }
    func window(of tab: SafariTabID) async -> SafariWindowID? { nil }
    func info(of tab: SafariTabID) async -> SafariPageInfo? {
        origins[tab].map { SafariPageInfo(url: URL(string: $0 + "/signin")!, isPrivate: false, isActive: pageIsActive) }
    }
    func send(_ name: String, _ payload: [String: SafariJSON], to tab: SafariTabID,
              expectedOrigin: String?, timeout: Duration) async throws -> [String: SafariJSON] {
        messages += 1
        guard let origin = origins[tab], expectedOrigin == origin else { throw SafariPageChannelError.navigated }
        if name == SafariPageMessage.passkey {
            presses.append(tab)
            return ["status": .string(pressStatus)]
        }
        var page = SignInPage(origin)
        page.field("text", autocomplete: "username webauthn")
        var json = page.json()
        if let affordance = affordances[tab] { json["passkey"] = affordance }
        return ["snapshot": .object(json)]
    }
    func reload(_ tab: SafariTabID) async throws {}
    func events() -> AsyncStream<SafariPageEvent> { AsyncStream { $0.finish() } }
}

/// What the fake app was asked, the passkeys it holds and the clock; a class, so the
/// main-actor closures share it.
@MainActor
private final class PasskeyApp {
    var count = 1
    var names = ["Shop"]
    var status = "ok"
    var enabled = true
    var now = Date(timeIntervalSince1970: 1_000_000)
    private(set) var actions: [String] = []

    func request(_ message: [String: SafariJSON]) -> [String: SafariJSON] {
        actions.append(message["action"]?.string ?? "")
        return ["version": .number(1), "status": .string(status), "count": .number(Double(count)), "names": .array(names.map { .string($0) })]
    }
}

@MainActor
final class SafariPasskeyAutoSignInTests: XCTestCase {
    private func make(_ safari: PasskeySafari, _ app: PasskeyApp) -> SafariPasskeyAutoSignIn {
        SafariPasskeyAutoSignIn(SafariPasskeyAutoSignIn.Dependencies(
            channel: safari, request: { app.request($0) }, enabled: { app.enabled }, now: { app.now },
            replyTimeout: .milliseconds(50), readyInterval: .zero, readyAttempts: 3))
    }

    private func load(_ auto: SafariPasskeyAutoSignIn, _ tab: SafariTabID, _ address: String = "https://shop.test/signin") async {
        auto.pageWillLoad(tab: tab, url: URL(string: address))
        await auto.settled()
    }

    func testNothingHappensWhenTheSettingIsOff() async {
        let safari = PasskeySafari(), app = PasskeyApp()
        app.enabled = false
        let auto = make(safari, app)
        await load(auto, safari.first)
        XCTAssertEqual(safari.messages, 0)
        XCTAssertTrue(app.actions.isEmpty)
        XCTAssertEqual(auto.lastOutcome, .off)
    }

    func testStartsOnceOnTheFirstLoadOfASignInPageWithOnePasskey() async {
        let safari = PasskeySafari(), app = PasskeyApp()
        let auto = make(safari, app)
        await load(auto, safari.first)
        XCTAssertEqual(safari.presses, [safari.first], "Pressed once, though the page still offers it")
        XCTAssertEqual(app.actions, ["passkeys"])
        XCTAssertEqual(auto.lastOutcome, .pressed)
    }

    func testOnlyTheActiveTab() async {
        let safari = PasskeySafari(), app = PasskeyApp()
        safari.active = safari.second
        let auto = make(safari, app)
        await load(auto, safari.first)
        XCTAssertTrue(safari.presses.isEmpty)
        XCTAssertEqual(auto.lastOutcome, .notActive)
        // In front of a window that is not the frontmost one: also not.
        safari.active = safari.first
        safari.pageIsActive = false
        await load(auto, safari.first)
        XCTAssertTrue(safari.presses.isEmpty)
        XCTAssertTrue(app.actions.isEmpty, "Nothing was asked for a page in the background")
    }

    func testNeverOnPlainHTTP() async {
        let safari = PasskeySafari(origin: "http://shop.test"), app = PasskeyApp()
        let auto = make(safari, app)
        await load(auto, safari.first, "http://shop.test/signin")
        XCTAssertEqual(safari.messages, 0)
        XCTAssertTrue(app.actions.isEmpty)
        XCTAssertEqual(auto.lastOutcome, .notSecure)
    }

    func testOnlyWithExactlyOnePasskeyAndAnAffordance() async {
        let safari = PasskeySafari(), app = PasskeyApp()
        let auto = make(safari, app)
        app.count = 2
        await load(auto, safari.first)
        XCTAssertEqual(auto.lastOutcome, .noPasskey)
        app.count = 0
        await load(auto, safari.first)
        XCTAssertEqual(auto.lastOutcome, .noPasskey)
        app.count = 1
        safari.affordances = [:]
        await load(auto, safari.first)
        XCTAssertEqual(auto.lastOutcome, .noAffordance)
        app.status = "locked"
        safari.affordances[safari.first] = .object(["kind": .string("conditional"), "ref": .number(0)])
        await load(auto, safari.first)
        XCTAssertEqual(auto.lastOutcome, .noPasskey)
        XCTAssertTrue(safari.presses.isEmpty)
    }

    func testBacksOffForTenMinutesAfterTheSheetWasDismissed() async {
        let safari = PasskeySafari(), app = PasskeyApp()
        let auto = make(safari, app)
        await load(auto, safari.first)
        XCTAssertEqual(safari.presses.count, 1)
        // The page loads again and still offers the passkey: the user dismissed the sheet.
        app.now += 30
        await load(auto, safari.first)
        XCTAssertEqual(auto.lastOutcome, .backedOff)
        // The same host in another tab is backed off too, without asking VaultPass.
        safari.active = safari.second
        let asked = app.actions.count
        await load(auto, safari.second)
        XCTAssertEqual(auto.lastOutcome, .backedOff)
        XCTAssertEqual(app.actions.count, asked)
        XCTAssertEqual(safari.presses.count, 1)
        // Ten minutes after the dismissal it may start again.
        app.now += SafariPasskeyAutoPolicy.backOff + 1
        await load(auto, safari.second)
        XCTAssertEqual(safari.presses, [safari.first, safari.second])
    }

    func testASignInThatLeftTheSignInPageEndsTheBackOff() async {
        let safari = PasskeySafari(), app = PasskeyApp()
        let auto = make(safari, app)
        await load(auto, safari.first)
        // The next page of that tab offers no passkey: the sign-in went through.
        safari.affordances[safari.first] = nil
        await load(auto, safari.first, "https://shop.test/account")
        XCTAssertEqual(auto.lastOutcome, .signedIn)
        // Signed out and back on the sign-in page later: it starts again.
        safari.affordances[safari.first] = .object(["kind": .string("button"), "ref": .number(1)])
        await load(auto, safari.first)
        XCTAssertEqual(safari.presses.count, 2)
    }

    func testAPageThatNoLongerTakesThePressIsNotCountedAsAStart() async {
        let safari = PasskeySafari(), app = PasskeyApp()
        safari.pressStatus = "gone"
        let auto = make(safari, app)
        await load(auto, safari.first)
        XCTAssertEqual(auto.lastOutcome, .failed)
        XCTAssertEqual(safari.presses.count, 3, "Retried with a fresh reading, within the attempts")
        // Nothing reached the user, so nothing is backed off.
        safari.pressStatus = "ok"
        await load(auto, safari.first)
        XCTAssertEqual(auto.lastOutcome, .pressed)
    }

    func testPolicy() {
        let yes = SafariPasskeyAutoPolicy.Facts(enabled: true, activeTab: true, topFrame: true, secure: true, passkeys: 1,
                                                affordance: true, startedThisLoad: false, backedOff: false)
        XCTAssertTrue(SafariPasskeyAutoPolicy.shouldStart(yes))
        let noes: [WritableKeyPath<SafariPasskeyAutoPolicy.Facts, Bool>] = [\.enabled, \.activeTab, \.topFrame, \.secure, \.affordance]
        for path in noes {
            var facts = yes
            facts[keyPath: path] = false
            XCTAssertFalse(SafariPasskeyAutoPolicy.shouldStart(facts))
        }
        for path in [\SafariPasskeyAutoPolicy.Facts.startedThisLoad, \.backedOff] {
            var facts = yes
            facts[keyPath: path] = true
            XCTAssertFalse(SafariPasskeyAutoPolicy.shouldStart(facts))
        }
        for count in [0, 2, 5] {
            var facts = yes
            facts.passkeys = count
            XCTAssertFalse(SafariPasskeyAutoPolicy.shouldStart(facts))
        }
    }

    func testTheSettingIsOffUntilTheUserTurnsItOn() {
        let store = AppDefaults.ephemeral()
        XCTAssertFalse(SafariPasskeyAutoSignInPreference.isEnabled(in: store))
        SafariPasskeyAutoSignInPreference.setEnabled(true, in: store)
        XCTAssertTrue(SafariPasskeyAutoSignInPreference.isEnabled(in: store))
        XCTAssertFalse(SafariPasskeyAutoSignInPreference.isEnabled(in: nil), "Unreadable means off")
    }

    /// The in-field icon and menu let a page's own fields trigger VaultPass, so they are opt-in.
    func testFormFieldMenuIsOffUntilTheUserTurnsItOn() {
        let store = AppDefaults.ephemeral()
        XCTAssertFalse(SafariInlineMenuPreference.isEnabled(in: store))
        SafariInlineMenuPreference.setEnabled(true, in: store)
        XCTAssertTrue(SafariInlineMenuPreference.isEnabled(in: store))
        XCTAssertFalse(SafariInlineMenuPreference.isEnabled(in: nil), "Unreadable means off")
    }
}
