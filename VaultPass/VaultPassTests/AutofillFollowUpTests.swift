import XCTest
@testable import VaultPass

/// Copy the verification code after filling, and Open & Fill (unrun here; parse-checked only).
final class AutofillFollowUpTests: XCTestCase {
    private func login(id: String = "a", totp: String? = "JBSWY3DPEHPK3PXP", password: String? = "pw",
                       uris: [LoginURI] = [.init(uri: "https://shop.test/login", matchType: nil)],
                       reprompt: Int = 0, deleted: Bool = false) -> VaultItem {
        VaultItem(id: id, name: "Shop", isFavorite: false, isDeleted: deleted, creationDate: Date(timeIntervalSince1970: 0),
                  revisionDate: Date(timeIntervalSince1970: 0),
                  content: .login(LoginContent(username: "ann", password: password, uris: uris, totp: totp, notes: nil, customFields: [])),
                  reprompt: reprompt)
    }

    // MARK: - Copy the verification code after filling

    func testTheCodeOfAFilledLoginIsCopiedOnlyWhenEverythingAllows() {
        let item = login()
        XCTAssertEqual(AutofillCodeCopy.seed(after: item, enabled: true, canViewPassword: true), "JBSWY3DPEHPK3PXP")
        XCTAssertNil(AutofillCodeCopy.seed(after: item, enabled: false, canViewPassword: true), "Setting off")
        XCTAssertNil(AutofillCodeCopy.seed(after: item, enabled: true, canViewPassword: false), "Hidden passwords hide codes")
        XCTAssertNil(AutofillCodeCopy.seed(after: login(reprompt: 1), enabled: true, canViewPassword: true), "Reprompt")
        XCTAssertNil(AutofillCodeCopy.seed(after: login(deleted: true), enabled: true, canViewPassword: true), "Trash")
        XCTAssertNil(AutofillCodeCopy.seed(after: login(totp: nil), enabled: true, canViewPassword: true), "No code")
        XCTAssertNil(AutofillCodeCopy.seed(after: login(totp: ""), enabled: true, canViewPassword: true), "Empty seed")
    }

    func testTheSettingIsOnUnlessTurnedOff() {
        let defaults = AppDefaults.ephemeral()
        XCTAssertTrue(AutofillCodeCopy.isEnabled(in: defaults))
        defaults.set(false, forKey: AutofillCodeCopy.settingKey)
        XCTAssertFalse(AutofillCodeCopy.isEnabled(in: defaults))
    }

    func testAnAutoFillRequestIsTakenOnceAndOnlyWhileFresh() {
        let store = AppDefaults.ephemeral()
        let now = Date()
        AutofillCodeRequest.record(itemID: "a", accountID: "ann", sessionID: "s1", at: now, in: store)
        XCTAssertEqual(AutofillCodeRequest.take(now: now.addingTimeInterval(2), from: store),
                       AutofillCodeRequest.Request(itemID: "a", accountID: "ann", sessionID: "s1",
                                                   at: Date(timeIntervalSince1970: now.timeIntervalSince1970)))
        XCTAssertNil(AutofillCodeRequest.take(now: now.addingTimeInterval(2), from: store), "Single use")
        AutofillCodeRequest.record(itemID: "a", accountID: "ann", sessionID: "s1", at: now, in: store)
        XCTAssertNil(AutofillCodeRequest.take(now: now.addingTimeInterval(AutofillCodeRequest.lifetime + 1), from: store), "Too old")
        XCTAssertNil(store.object(forKey: AutofillCodeRequest.key), "An old request is removed too")
        AutofillCodeRequest.record(itemID: "a", accountID: "ann", sessionID: "s1", at: now.addingTimeInterval(1), in: store)
        XCTAssertNil(AutofillCodeRequest.take(now: now, from: store), "Dated in the future: the clock was set back")
        store.set(["item": "a", "account": "ann", "at": now.timeIntervalSince1970], forKey: AutofillCodeRequest.key)
        XCTAssertNil(AutofillCodeRequest.take(now: now, from: store), "No session: malformed")
        AutofillCodeRequest.record(itemID: "a", accountID: "ann", sessionID: "s1", at: now, in: store)
        AutofillCodeRequest.clear(in: store)
        XCTAssertNil(AutofillCodeRequest.take(now: now, from: store), "Cleared on lock and switch")
    }

    func testARequestStampedWithAnOldSessionIDIsIgnored() {
        let store = AppDefaults.ephemeral()
        AutofillSessionID.publish(unlocked: true, in: store)
        let filledIn = AutofillSessionID.current(in: store)
        XCTAssertNotNil(filledIn)
        let request = AutofillCodeRequest.Request(itemID: "a", accountID: "ann", sessionID: filledIn ?? "", at: Date())
        XCTAssertTrue(AutofillCodeRequest.accepts(request, activeAccountID: "ann", currentSessionID: AutofillSessionID.current(in: store)))
        // Locked and unlocked again: a new ID, whatever the clock says.
        AutofillSessionID.publish(unlocked: false, in: store)
        XCTAssertFalse(AutofillCodeRequest.accepts(request, activeAccountID: "ann", currentSessionID: AutofillSessionID.current(in: store)),
                       "Locked: no session")
        AutofillSessionID.publish(unlocked: true, in: store)
        XCTAssertNotEqual(AutofillSessionID.current(in: store), filledIn)
        XCTAssertFalse(AutofillCodeRequest.accepts(request, activeAccountID: "ann", currentSessionID: AutofillSessionID.current(in: store)))
    }

    func testARequestForAnotherAccountIsIgnored() {
        let request = AutofillCodeRequest.Request(itemID: "a", accountID: "ann", sessionID: "s1", at: Date())
        XCTAssertFalse(AutofillCodeRequest.accepts(request, activeAccountID: "bob", currentSessionID: "s1"))
        XCTAssertFalse(AutofillCodeRequest.accepts(request, activeAccountID: nil, currentSessionID: "s1"))
    }

    func testOnlyAFillWithValuesGetsTheNote() throws {
        let filled = try JSONSerialization.data(withJSONObject: ["version": 1, "status": "ok", "fields": ["current-password": "pw"]])
        let signIn = try JSONSerialization.data(withJSONObject: ["version": 1, "status": "ok", "fields": [String: String](), "signIn": "Google"])
        let refused = try JSONSerialization.data(withJSONObject: ["version": 1, "status": "rejected"])
        XCTAssertTrue(SafariAppBridge.filledValues(filled))
        XCTAssertFalse(SafariAppBridge.filledValues(signIn))
        XCTAssertFalse(SafariAppBridge.filledValues(refused))
        let noted = try XCTUnwrap(JSONSerialization.jsonObject(with: SafariAppBridge.adding(["codeCopied": true], to: filled)) as? [String: Any])
        XCTAssertEqual(noted["codeCopied"] as? Bool, true)
        XCTAssertEqual((noted["fields"] as? [String: String])?["current-password"], "pw", "The fill itself is unchanged")
    }

    // MARK: - Code copy across a session change

    /// The app's vault session as the copier sees it, changed by the test mid-copy.
    @MainActor
    private final class Vault {
        var session: AutofillSession? = AutofillSession(epoch: 1, generation: 1)
        var copied: [String] = []
        /// Runs while the item is read: a lock and unlock, or an account switch.
        var duringRead: (() -> Void)?
        /// Runs while the code is made.
        var duringCode: (() -> Void)?
    }

    @MainActor
    private func copier(_ vault: Vault, item: VaultItem) -> AutofillCodeCopier {
        AutofillCodeCopier(
            current: { vault.session },
            item: { id in
                vault.duringRead?()
                guard id == item.id else { return nil }
                return (item, true)
            },
            code: { _ in
                vault.duringCode?()
                return "123456"
            },
            copy: { vault.copied.append($0) },
            enabled: { true })
    }

    private let captured = AutofillSession(epoch: 1, generation: 1)

    @MainActor
    func testTheCodeIsCopiedWithinOneSession() async throws {
        let vault = Vault()
        let copied = try await copier(vault, item: login()).copyCode(itemID: "a", session: captured)
        XCTAssertTrue(copied)
        XCTAssertEqual(vault.copied, ["123456"])
    }

    @MainActor
    func testALockBetweenCaptureAndCopyCopiesNothing() async throws {
        let vault = Vault()
        // Locked and unlocked again while the item was read: a new epoch and generation.
        vault.duringRead = { vault.session = nil; vault.session = AutofillSession(epoch: 2, generation: 2) }
        let copied = try await copier(vault, item: login()).copyCode(itemID: "a", session: captured)
        XCTAssertFalse(copied)
        XCTAssertTrue(vault.copied.isEmpty)
    }

    @MainActor
    func testALockThatStaysLockedBeforeTheCopyCopiesNothing() async throws {
        let vault = Vault()
        vault.duringCode = { vault.session = nil }
        let copied = try await copier(vault, item: login()).copyCode(itemID: "a", session: captured)
        XCTAssertFalse(copied)
        XCTAssertTrue(vault.copied.isEmpty)
    }

    @MainActor
    func testTheCopierNeverAdoptsTheSessionItFindsOnItsOwn() async throws {
        let vault = Vault()
        // The vault is already in a later session than the one the fill was captured in.
        vault.session = AutofillSession(epoch: 2, generation: 1)
        let copied = try await copier(vault, item: login()).copyCode(itemID: "a", session: captured)
        XCTAssertFalse(copied)
        XCTAssertTrue(vault.copied.isEmpty)
    }

    // MARK: - Open & Fill: what may be opened

    func testOnlyAFillableLoginWithAWebsiteOffersOpenAndFill() {
        XCTAssertEqual(PendingOpenFill.website(of: login())?.absoluteString, "https://shop.test/login")
        XCTAssertNil(PendingOpenFill.website(of: login(reprompt: 1)), "Reprompt needs the master password")
        XCTAssertNil(PendingOpenFill.website(of: login(deleted: true)))
        XCTAssertNil(PendingOpenFill.website(of: login(password: nil)), "Nothing to fill")
        XCTAssertNil(PendingOpenFill.website(of: login(uris: [.init(uri: "https://shop.test", matchType: .never)])))
        XCTAssertNil(PendingOpenFill.website(of: login(uris: [.init(uri: "ftp://shop.test", matchType: nil)])))
        XCTAssertNil(PendingOpenFill.website(of: login(uris: [])))
    }

    // MARK: - Open & Fill: the extension fills only the tab it opened

    /// Safari with several tabs; every message records the tab it went to.
    @MainActor
    private final class Safari: SafariPageChannel {
        /// The tab Open & Fill opens.
        let opened = SafariTabID(rawValue: 3)
        /// Another tab of the same site, already open.
        let other = SafariTabID(rawValue: 4)
        var origins: [SafariTabID: String] = [:]
        /// The active tab of the frontmost window.
        var active: SafariTabID?
        var fills: [SafariTabID] = []
        var touched: Set<SafariTabID> = []
        /// Runs during the given foreground check (1 = before listing, 2 = right before the fill).
        var duringCheck: (number: Int, action: () -> Void)?
        private var checks = 0

        init() {
            origins = [opened: "https://shop.test", other: "https://shop.test"]
            active = opened
        }
        func activeTab() async -> SafariTabID? {
            checks += 1
            if let duringCheck, duringCheck.number == checks { duringCheck.action() }
            return active
        }
        func tabs(in window: SafariWindowID) async -> [SafariTabID] { [opened, other] }
        func windows() async -> [SafariWindowID] { [] }
        func window(of tab: SafariTabID) async -> SafariWindowID? { nil }
        func info(of tab: SafariTabID) async -> SafariPageInfo? {
            touched.insert(tab)
            return origins[tab].map { SafariPageInfo(url: URL(string: $0 + "/login")!, isPrivate: false, isActive: true) }
        }
        func send(_ name: String, _ payload: [String: SafariJSON], to tab: SafariTabID,
                  expectedOrigin: String?, timeout: Duration) async throws -> [String: SafariJSON] {
            touched.insert(tab)
            guard let origin = origins[tab], expectedOrigin == origin else { throw SafariPageChannelError.navigated }
            if name == SafariPageMessage.fill {
                fills.append(tab)
                return ["status": .string("ok"), "applied": .array([])]
            }
            var page = SignInPage(origin)
            _ = page.field("text", autocomplete: "username")
            _ = page.field("password", autocomplete: "current-password")
            return ["snapshot": .object(page.json())]
        }
        func reload(_ tab: SafariTabID) async throws {}
        func events() -> AsyncStream<SafariPageEvent> { AsyncStream { $0.finish() } }
    }

    /// What the fake app saw; a class, so the main-actor closures share it.
    @MainActor
    private final class AppLog {
        var actions: [String] = []
        /// Runs when the app is asked for the values (the user may switch away meanwhile).
        var onFill: (() -> Void)?
        /// Seconds added to the clock after the request was made.
        var later: TimeInterval = 0
        let start = Date()
        private var clockReads = 0
        /// The request's own time first, then `later` seconds on.
        func now() -> Date {
            clockReads += 1
            return clockReads == 1 ? start : start.addingTimeInterval(later)
        }
    }

    @MainActor
    private func openAndFill(listing ids: [String] = ["a"], siblings: Set<String> = [], safari: Safari, log: AppLog = AppLog(),
                             opens: Bool = true, prepare: (SafariOpenAndFill) -> Void = { _ in }) async -> SafariOpenAndFill {
        let filler = SafariOpenAndFill(.init(
            channel: safari,
            request: { message in
                let action = message["action"]?.string ?? ""
                log.actions.append(action)
                if action == "summaries" {
                    return ["status": .string("ok"), "items": .array(ids.map { id -> SafariJSON in
                        var row: [String: SafariJSON] = ["id": .string(id), "title": .string(id), "requestID": .string("grant-\(id)")]
                        if siblings.contains(id) { row["sibling"] = .bool(true) }
                        return .object(row)
                    })]
                }
                log.onFill?()
                return ["status": .string("ok"), "fields": .object(["username": .string("ann"), "current-password": .string("pw")])]
            },
            openTab: { _ in
                guard opens else { return nil }
                return safari.opened
            },
            now: { log.now() },
            readyInterval: .milliseconds(1), readyAttempts: 3))
        prepare(filler)
        filler.open(itemID: "a", url: URL(string: "https://shop.test/login")!)
        await filler.settled()
        return filler
    }

    /// Red-team P1: a login that matches this host only as a sibling, an equivalent domain or a
    /// regular expression is never filled without the user's choice.
    @MainActor
    func testOpenAndFillNeverFillsASiblingMatch() async {
        let safari = Safari()
        let log = AppLog()
        let filler = await openAndFill(siblings: ["a"], safari: safari, log: log)
        XCTAssertEqual(filler.lastOutcome, .notListed)
        XCTAssertTrue(safari.fills.isEmpty)
        XCTAssertFalse(log.actions.contains("fill"), "No grant is even asked for")
    }

    @MainActor
    func testTheOpenedTabFillsOnce() async {
        let safari = Safari()
        let log = AppLog()
        let filler = await openAndFill(safari: safari, log: log)
        XCTAssertEqual(filler.lastOutcome, .filled)
        XCTAssertEqual(safari.fills, [safari.opened], "One fill, into the tab it opened")
        XCTAssertEqual(log.actions, ["summaries", "fill"])
    }

    @MainActor
    func testAnotherTabOfTheSameHostNeverFills() async {
        let safari = Safari()
        // The user is looking at the other shop.test tab, not the one Open & Fill opened.
        safari.active = safari.other
        let log = AppLog()
        let filler = await openAndFill(safari: safari, log: log)
        XCTAssertEqual(filler.lastOutcome, .notForeground)
        XCTAssertTrue(safari.fills.isEmpty)
        XCTAssertFalse(safari.touched.contains(safari.other), "The other tab is never read or written")
        XCTAssertTrue(log.actions.isEmpty, "No values are asked for")
    }

    @MainActor
    func testATabThatLosesFocusBeforeTheFillIsNotFilled() async {
        let safari = Safari()
        let log = AppLog()
        log.onFill = { safari.active = safari.other }
        let filler = await openAndFill(safari: safari, log: log)
        XCTAssertEqual(filler.lastOutcome, .notForeground)
        XCTAssertEqual(log.actions, ["summaries", "fill"])
        XCTAssertTrue(safari.fills.isEmpty, "Nothing is sent to a page the user left")
    }

    @MainActor
    func testALockDuringTheLastForegroundCheckDispatchesNothing() async {
        let safari = Safari()
        let log = AppLog()
        let filler = await openAndFill(safari: safari, log: log) { filler in
            // The vault locks (`forget`) while Safari is asked which tab is in front.
            safari.duringCheck = (2, { filler.forget() })
        }
        XCTAssertEqual(filler.lastOutcome, .cancelled)
        XCTAssertEqual(log.actions, ["summaries", "fill"])
        XCTAssertTrue(safari.fills.isEmpty, "Nothing reaches the page after the lock")
    }

    // Red team: the channel's own Safari lookups await after Open & Fill's checks, so the
    // foreground is checked once more inside the channel, as the last await before sending.
    @MainActor
    func testSwitchingTabsDuringTheChannelsLookupsSendsNothing() async {
        let safari = Safari()
        let log = AppLog()
        let filler = await openAndFill(safari: safari, log: log) { _ in
            safari.duringCheck = (3, { safari.active = safari.other })
        }
        XCTAssertEqual(filler.lastOutcome, .notForeground)
        XCTAssertTrue(safari.fills.isEmpty, "Nothing is sent once the tab is no longer in front")
    }

    @MainActor
    func testALockDuringTheChannelsLookupsSendsNothing() async {
        let safari = Safari()
        let log = AppLog()
        let filler = await openAndFill(safari: safari, log: log) { filler in
            safari.duringCheck = (3, { filler.forget() })
        }
        XCTAssertEqual(filler.lastOutcome, .cancelled)
        XCTAssertTrue(safari.fills.isEmpty)
    }

    @MainActor
    func testAnItemTheAppDoesNotListForThePageIsNeverFilled() async {
        let safari = Safari()
        let log = AppLog()
        let filler = await openAndFill(listing: ["b"], safari: safari, log: log)
        XCTAssertEqual(filler.lastOutcome, .notListed)
        XCTAssertEqual(log.actions, ["summaries"], "No values are asked for")
        XCTAssertTrue(safari.fills.isEmpty)
    }

    @MainActor
    func testTheOpenedTabAtAnotherHostIsNotFilled() async {
        let safari = Safari()
        safari.origins[safari.opened] = "https://elsewhere.test"
        let filler = await openAndFill(safari: safari)
        XCTAssertEqual(filler.lastOutcome, .noForm)
        XCTAssertTrue(safari.fills.isEmpty)
    }

    @MainActor
    func testAFillAfterTheLifetimeIsNotSent() async {
        let safari = Safari()
        let log = AppLog()
        log.later = PendingOpenFill.lifetime + 1
        let filler = await openAndFill(safari: safari, log: log)
        XCTAssertEqual(filler.lastOutcome, .expired)
        XCTAssertTrue(safari.fills.isEmpty)
    }

    @MainActor
    func testNoTabOpenedFillsNothing() async {
        let safari = Safari()
        let filler = await openAndFill(safari: safari, opens: false)
        XCTAssertEqual(filler.lastOutcome, .failed)
        XCTAssertTrue(safari.fills.isEmpty)
    }
}


// MARK: - AutoFill without verification

final class SilentAutoFillSettingTests: XCTestCase {
    func testNothingFillsWithoutVerificationUntilChosen() {
        let defaults = AppDefaults.ephemeral()
        XCTAssertEqual(SilentAutoFill.kinds(in: defaults), [])
        SilentAutoFill.set([.oneTimeCodes, .passkeys], in: defaults)
        XCTAssertEqual(SilentAutoFill.kinds(in: defaults), [.oneTimeCodes, .passkeys])
        SilentAutoFill.set([], in: defaults)
        XCTAssertEqual(SilentAutoFill.kinds(in: defaults), [])
    }

    func testUnknownStoredKindsAreIgnored() {
        let defaults = AppDefaults.ephemeral()
        defaults.set(["passwords", "somethingNew"], forKey: SilentAutoFill.settingKey)
        XCTAssertEqual(SilentAutoFill.kinds(in: defaults), [.passwords])
    }
}

final class SilentAutoFillGrantTests: XCTestCase {
    private let key = Data(repeating: 7, count: 64)

    private func clock(_ now: Double, boot: String? = "boot-1") -> SilentAutoFillClock {
        SilentAutoFillClock(now: { now }, boot: { boot })
    }

    func testAGrantRoundTrips() throws {
        let grant = SilentAutoFillGrant(kinds: [.passwords], generation: Data("g1".utf8), key: key, lifetime: 600)
        let decoded = try XCTUnwrap(SilentAutoFillGrant.decode(try grant.encoded()))
        XCTAssertEqual(decoded.kinds, [.passwords])
        XCTAssertEqual(decoded.generation, Data("g1".utf8))
        XCTAssertEqual(decoded.key, key)
        XCTAssertTrue(decoded.isCurrent())
    }

    func testMalformedGrantsAreRejected() throws {
        XCTAssertNil(SilentAutoFillGrant.decode(Data("not json".utf8)))
        let short = SilentAutoFillGrant(kinds: [.passwords], generation: Data(), key: Data(repeating: 1, count: 32), lifetime: 600)
        XCTAssertNil(SilentAutoFillGrant.decode(try short.encoded()), "a vault key is 64 bytes")
        let empty = SilentAutoFillGrant(kinds: [], generation: Data(), key: key, lifetime: 600)
        XCTAssertNil(SilentAutoFillGrant.decode(try empty.encoded()), "no kinds is no grant")
    }

    /// The window is monotonic and per boot: neither a later time, a clock set back before the
    /// grant, nor another boot keeps it alive.
    func testAGrantHoldsOnlyWithinItsWindowOnThisBoot() {
        let grant = SilentAutoFillGrant(kinds: [.oneTimeCodes], generation: Data(), key: key, lifetime: 600, clock: clock(1_000))
        XCTAssertTrue(grant.isCurrent(clock: clock(1_000)))
        XCTAssertTrue(grant.isCurrent(clock: clock(1_599)))
        XCTAssertFalse(grant.isCurrent(clock: clock(1_600)), "lifetime over")
        XCTAssertFalse(grant.isCurrent(clock: clock(999)), "before it was written: another boot")
        XCTAssertFalse(grant.isCurrent(clock: clock(1_100, boot: "boot-2")), "after a restart")
        XCTAssertEqual(grant.remaining(clock: clock(1_500)), 100)
        let unknownBoot = SilentAutoFillGrant(kinds: [.oneTimeCodes], generation: Data(), key: key, lifetime: 600,
                                              clock: clock(1_000, boot: nil))
        XCTAssertFalse(unknownBoot.isCurrent(clock: clock(1_100, boot: nil)), "fails closed without a boot ID")
    }
}
