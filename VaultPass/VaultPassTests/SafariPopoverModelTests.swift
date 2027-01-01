import XCTest
@testable import VaultPass

/// A page with a login form, answering like vaultpass-page.js would; nothing touches Safari.
@MainActor
private final class FakePage: SafariFrameChannel {
    var info: SafariPageInfo? = SafariPageInfo(url: URL(string: "https://shop.test/login")!, isPrivate: false, isActive: true)
    var snapshotTimesOut = false
    /// Runs while a snapshot request is outstanding (the popover may close meanwhile).
    var onSnapshot: (@MainActor () -> Void)?
    /// The first snapshots show no form yet, as on a page that renders it later.
    var snapshotsWithoutForm = 0
    /// Answers for the next fills; "ok" once used up.
    var fillStatuses: [String] = []
    /// Replaces the login form; `typed` is what its user name box holds.
    var content: SignInPage?
    var typed = ""
    private(set) var snapshots = 0
    private(set) var fills: [[String: SafariJSON]] = []
    /// The snapshot's `passkey` (vaultpass-page.js `passkeyAffordance`); none when nil.
    var passkey: SafariJSON?
    private(set) var passkeyPresses: [[String: SafariJSON]] = []
    /// `vaultpass.submit` requests, and the answer each gets.
    private(set) var submits: [[String: SafariJSON]] = []
    var submitReply: [String: SafariJSON] = ["status": .string("ok")]
    let tab = SafariTabID(rawValue: 7)

    func activeTab() async -> SafariTabID? { tab }
    func tabs(in window: SafariWindowID) async -> [SafariTabID] { [tab] }
    func windows() async -> [SafariWindowID] { [SafariWindowID(rawValue: 1)] }
    func window(of tab: SafariTabID) async -> SafariWindowID? { SafariWindowID(rawValue: 1) }
    func info(of tab: SafariTabID) async -> SafariPageInfo? { info }
    func events() -> AsyncStream<SafariPageEvent> { AsyncStream { $0.finish() } }
    /// Makes `reload` fail as Safari does when the tab closed meanwhile.
    var reloadFails = false
    private(set) var reloads: [SafariTabID] = []
    func reload(_ tab: SafariTabID) async throws {
        if reloadFails { throw SafariPageChannelError.noPage }
        reloads.append(tab)
    }

    func send(_ name: String, _ payload: [String: SafariJSON], to tab: SafariTabID,
              expectedOrigin: String?, timeout: Duration) async throws -> [String: SafariJSON] {
        switch name {
        case SafariPageMessage.snapshot:
            if snapshotTimesOut { throw SafariPageChannelError.timeout }
            snapshots += 1
            onSnapshot?()
            var json = content?.json() ?? Self.loginSnapshot(origin: info?.origin ?? "", form: snapshots > snapshotsWithoutForm).object ?? [:]
            if let passkey { json["passkey"] = passkey }
            return ["snapshot": .object(json)]
        case SafariPageMessage.passkey:
            passkeyPresses.append(payload)
            return ["status": .string("ok")]
        case SafariPageMessage.submit:
            submits.append(payload)
            return submitReply
        case SafariPageMessage.fill:
            fills.append(payload)
            return ["status": .string(fillStatuses.isEmpty ? "ok" : fillStatuses.removeFirst())]
        case SafariPageMessage.readLogin where content != nil:
            return ["status": .string("ok"), "values": .array([.string(typed)])]
        default:
            throw SafariPageChannelError.malformedReply
        }
    }
    func broadcast(_ name: String, _ payload: [String: SafariJSON], to tab: SafariTabID,
                   expectedOrigin: String, window: Duration, expected: Int) async throws -> [[String: SafariJSON]] { [] }
    func sendToDocument(_ name: String, _ payload: [String: SafariJSON], to tab: SafariTabID,
                        expectedOrigin: String, timeout: Duration) async throws -> [String: SafariJSON] {
        throw SafariPageChannelError.noPage
    }

    static func loginSnapshot(origin: String, form: Bool = true) -> SafariJSON {
        func field(_ element: Int, _ type: String, _ autocomplete: String) -> SafariJSON {
            let rect: SafariJSON = .object(["x": .number(20), "y": .number(Double(20 + element * 40)), "width": .number(200), "height": .number(24)])
            return .object(["element": .number(Double(element)), "tag": .string("input"), "type": .string(type),
                            "autocomplete": .string(autocomplete), "form": .number(0), "disabled": .bool(false), "readOnly": .bool(false),
                            "rect": rect,
                            "visibility": .object(["rendered": .bool(true), "hiddenByStyle": .bool(false), "opacity": .number(1),
                                                   "visibleRect": rect, "clipped": .bool(false), "sampledPoints": .number(9), "ownPoints": .number(9)])])
        }
        return .object(["document": .string("0123456789abcdef"), "sequence": .number(1), "scriptOrigin": .string(origin), "isTop": .bool(true),
                        "viewport": .object(["x": .number(0), "y": .number(0), "width": .number(1000), "height": .number(800)]),
                        "formCount": .number(1), "fields": .array(form ? [field(0, "text", "username"), field(1, "password", "current-password")] : [])])
    }
}

/// Stands in for VaultPass's socket: answers summaries and fills, records every request.
private final class FakeApp: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [[String: Any]] = []
    var failure: SafariFillError?
    /// Fails only this action.
    var failures: [String: SafariFillError] = [:]
    /// Statuses for the next requests of an action; "ok" once used up.
    var statuses: [String: [String]] = [:]
    /// Never answers; ends only when the request is cancelled.
    var hangs = false
    /// Answers after this long, as a busy app would.
    var delay: Duration = .zero
    var renewFlags: [Bool] { lock.withLock { log.compactMap { $0["renew"] as? Bool } } }
    var rows: [[String: Any]] = [["id": "a", "title": "Shop", "requestID": "r1"]]
    /// Added to every fill answer, as the app adds `codeCopied`.
    var fillExtras: [String: Any] = [:]
    /// The "passkeys" answer: how many passkeys the vault holds for the site, and whose.
    var passkeyCount = 0
    var passkeyNames: [String] = []
    /// Rows for one kind instead of `rows`.
    var rowsByKind: [String: [[String: Any]]] = [:]
    /// The "icons" answer's `icons` object (item ID to base64 by "custom" / "favicon").
    var icons: [String: Any] = [:]
    func requests(_ action: String) -> [[String: Any]] { lock.withLock { log.filter { $0["action"] as? String == action } } }
    var kinds: [String] { lock.withLock { log.compactMap { $0["kind"] as? String } } }

    var actions: [String] { lock.withLock { log.compactMap { $0["action"] as? String } } }
    var requestIDs: [String] { lock.withLock { log.compactMap { $0["requestID"] as? String } } }
    /// The vault context each listing named; listings without one are left out.
    var contextIDs: [String] { lock.withLock { log.compactMap { $0["context"] as? String } } }
    var privateFlags: [Bool] { lock.withLock { log.compactMap { $0["privateWindow"] as? Bool } } }
    private var listings = 0

    var client: SafariAppClient {
        var client = SafariAppClient()
        client.transport = { [self] data in
            let request = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            let action = request["action"] as? String ?? ""
            try Task.checkCancellation()
            let fillExtras = lock.withLock { self.fillExtras }
            let passkeys = lock.withLock { (count: self.passkeyCount, names: self.passkeyNames) }
            let icons = lock.withLock { self.icons }
            let (failure, status, rows, listing): (SafariFillError?, String?, [[String: Any]], Int) = lock.withLock {
                log.append(request)
                if action == "summaries" { listings += 1 }
                let status = statuses[action]?.isEmpty == false ? statuses[action]?.removeFirst() : nil
                return (self.failure ?? failures[action], status, rowsByKind[request["kind"] as? String ?? ""] ?? self.rows, listings)
            }
            if hangs { try await Task.sleep(for: .seconds(60)) }
            if delay > .zero { try await Task.sleep(for: delay) }
            if let failure { throw failure }
            if let status { return try JSONSerialization.data(withJSONObject: ["version": 1, "status": status] as [String: Any]) }
            // Every listing hands out new one-use grants, as the app does.
            let granted = rows.map { row in row.merging(["requestID": "grant-\(listing)"]) { _, new in new } }
            let reply: [String: Any] = switch action {
            case "fill": (["version": 1, "status": "ok", "fields": ["username": "ann", "current-password": "pw"]] as [String: Any]).merging(fillExtras) { _, extra in extra }
            case "generate": ["version": 1, "status": "ok", "password": "Generated-Pass-42", "saveToken": "token-1"]
            case "passkeys": ["version": 1, "status": "ok", "count": passkeys.count, "names": passkeys.names]
            case "icons": ["version": 1, "status": "ok", "icons": icons]
            default: ["version": 1, "status": "ok", "items": granted]
            }
            return try JSONSerialization.data(withJSONObject: reply)
        }
        return client
    }
}

@MainActor
final class SafariPopoverModelTests: XCTestCase {
    private var page: FakePage!
    private var app: FakeApp!
    private var used: [String] = []
    private var dismissals = 0
    private var clock = ContinuousClock.now

    /// No vault contexts unless a test sets some; never the App Group's.
    private var contexts = VaultContextConfiguration()
    /// "Submit forms after filling"; off, as by default.
    private var autoSubmit = false
    private var filledLogins: [SafariFilledLogin] = []
    /// Made on first use: the test case's own init is not on the main actor.
    private var windowContexts: SafariWindowContexts?

    private func makeModel(clearRowState: @escaping @MainActor () -> Void = {}) -> SafariPopoverModel {
        page = page ?? FakePage()
        app = app ?? FakeApp()
        let contexts = self.contexts
        let windowContexts = self.windowContexts ?? SafariWindowContexts(choices: VaultContextWindowChoices())
        self.windowContexts = windowContexts
        return SafariPopoverModel(.init(channel: page, app: app.client, dismiss: { [weak self] in self?.dismissals += 1 },
                                        clearRowState: clearRowState, recordUse: { [weak self] in self?.used.append($0) },
                                        defaults: AppDefaults.ephemeral(), retryInterval: .seconds(3600), retryLimit: .zero,
                                        now: { [unowned self] in self.clock }, contexts: { contexts }, windowContexts: windowContexts,
                                        autoSubmit: { [unowned self] in self.autoSubmit },
                                        loginFilled: { [weak self] in self?.filledLogins.append($0) }))
    }

    func testSettingsUseHostEvenWhenSafariHidesThePage() async {
        page = FakePage()
        page.info = nil
        app = FakeApp()
        app.statuses["openExtensionSettings"] = ["failed", "ok"]
        let model = makeModel()
        await model.refresh()
        await model.openExtensionSettings()
        XCTAssertEqual(model.phase, .noAccess)
        XCTAssertTrue(model.notice?.text.contains("Safari → Settings → Extensions") == true)
        XCTAssertEqual(dismissals, 0)
        await model.openExtensionSettings()
        XCTAssertEqual(dismissals, 1)
        XCTAssertEqual(app.requests("openExtensionSettings").first?.keys.sorted(), ["action", "version"])
        model.close()
    }

    func testSettingsLaunchHostOnlyForMissingConnection() async {
        for missing in [true, false] {
            page = FakePage()
            page.info = nil
            app = FakeApp()
            let client = app!
            client.failure = missing ? .unavailable : .noAnswer
            var launches = 0
            var closed = false
            let model = SafariPopoverModel(.init(channel: page, app: client.client, launchSettingsHost: {
                launches += 1
                client.failure = nil
                return true
            }, dismiss: { closed = true }, defaults: AppDefaults.ephemeral()))
            await model.refresh()
            await model.openExtensionSettings()
            XCTAssertEqual(launches, missing ? 1 : 0)
            XCTAssertEqual(closed, missing)
            XCTAssertEqual(client.actions.count, missing ? 2 : 1)
            model.close()
        }
    }

    func testEmptyLoginStateDoesNotRepeatTopOrigin() async {
        app = FakeApp()
        app.rows = []
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.notice?.text, "Save a login from this page or add this site to an existing login in VaultPass.")
        XCTAssertFalse(model.notice?.text.contains("https://") ?? true)
        model.close()
    }

    func testNoAccessWhenSafariHidesThePage() async {
        page = FakePage()
        page.info = nil
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.phase, .noAccess)
        model.close()
    }

    func testPageOpenedBeforeAccessNeedsReload() async {
        page = FakePage()
        page.snapshotTimesOut = true
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.phase, .needsReload)
    }

    func testReloadPageReloadsTheTabAndCloses() async {
        page = FakePage()
        page.snapshotTimesOut = true
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.phase, .needsReload)
        await model.reloadPage()
        XCTAssertEqual(page.reloads, [page.tab])
        XCTAssertEqual(dismissals, 1)
        XCTAssertNil(model.notice)
    }

    func testFailedReloadStaysOpenAndSaysSo() async {
        page = FakePage()
        page.snapshotTimesOut = true
        page.reloadFails = true
        let model = makeModel()
        await model.refresh()
        await model.reloadPage()
        XCTAssertEqual(dismissals, 0)
        XCTAssertEqual(model.phase, .needsReload)
        XCTAssertEqual(model.notice?.isError, true)
    }

    func testReloadBeforeAnyPageWasReadReportsIt() async {
        page = FakePage()
        let model = makeModel()
        await model.reloadPage()
        XCTAssertTrue(page.reloads.isEmpty)
        XCTAssertEqual(dismissals, 0)
        XCTAssertEqual(model.notice?.isError, true)
    }

    func testAppNotRunning() async {
        app = FakeApp()
        app.failure = .unavailable
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.phase, .notRunning)
        model.close()
    }

    func testSiblingSubdomainLoginIsListedButNotPreselected() async {
        app = FakeApp()
        app.rows = [["id": "s", "title": "Mail", "requestID": "r1", "host": "mail.shop.test", "sibling": true, "favorite": true],
                    ["id": "e", "title": "Shop", "requestID": "r2"]]
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.rows.map(\.id), ["s", "e"])
        XCTAssertEqual(model.rows.first?.savedHost, "mail.shop.test")
        XCTAssertEqual(model.rows.first?.favorite, true)
        XCTAssertNil(model.preselected)
    }

    func testChoosingALoginFillsThePlanAndRecordsUse() async throws {
        let model = makeModel()
        await model.refresh()
        let row = try XCTUnwrap(model.rows.first)
        await model.choose(row)
        XCTAssertEqual(app.actions, ["summaries", "fill"])
        let assignments = page.fills.first?["assignments"]?.array?.compactMap(\.object) ?? []
        XCTAssertEqual(assignments.compactMap { $0["value"]?.string }, ["ann", "pw"])
        XCTAssertEqual(used, ["a"])
        // A listed row is a one-use grant.
        await model.choose(row)
        XCTAssertEqual(app.actions.count, 2)
    }

    func testPrivateWindowLeavesNoUsageTrace() async throws {
        page = FakePage()
        page.info = SafariPageInfo(url: URL(string: "https://shop.test/")!, isPrivate: true, isActive: true)
        let model = makeModel()
        await model.refresh()
        XCTAssertTrue(model.isPrivate)
        await model.choose(try XCTUnwrap(model.rows.first))
        XCTAssertEqual(page.fills.count, 1)
        XCTAssertTrue(used.isEmpty)
    }

    func testLoginsAreNotFilledOverHTTP() async {
        page = FakePage()
        page.info = SafariPageInfo(url: URL(string: "http://shop.test/")!, isPrivate: false, isActive: true)
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertEqual(model.notice?.isError, true)
    }

    // MARK: - Review fixes

    func testClosingWhileFillingDropsTheValuesUnwritten() async throws {
        let model = makeModel()
        await model.refresh()
        let row = try XCTUnwrap(model.rows.first)
        // Past the snapshot reuse window (but inside the grant's): the fill reads the page
        // again, and the popover closes while it does.
        clock = clock + .seconds(12)
        page.onSnapshot = { model.close() }
        await model.choose(row)
        XCTAssertEqual(app.actions, ["summaries", "fill"])
        XCTAssertTrue(page.fills.isEmpty, "Nothing is written after the popover closed")
        XCTAssertTrue(used.isEmpty)
        XCTAssertFalse(model.busy)
    }

    func testLateListingDoesNotRepopulateAClosedPopover() async {
        page = FakePage()
        let model = makeModel()
        page.onSnapshot = { model.close() }
        await model.refresh()
        XCTAssertTrue(model.rows.isEmpty, "The list that answered after closing is dropped")
        XCTAssertEqual(model.phase, .loading)
    }

    func testOldRowsFillInOneRequestThatRenewsTheGrant() async throws {
        let model = makeModel()
        await model.refresh()
        let row = try XCTUnwrap(model.rows.first)
        XCTAssertEqual(row.requestID, "grant-1")
        clock = clock + .seconds(30)
        await model.choose(row)
        XCTAssertEqual(app.actions, ["summaries", "fill"], "No second listing before the fill")
        XCTAssertEqual(app.requestIDs, ["grant-1"])
        XCTAssertEqual(app.renewFlags, [true], "The app may renew the old grant itself")
        XCTAssertEqual(page.fills.count, 1)
    }

    func testAFillTheAppNoLongerMatchesSaysSo() async throws {
        let model = makeModel()
        await model.refresh()
        app.statuses["fill"] = ["noMatch"]
        await model.choose(try XCTUnwrap(model.rows.first))
        XCTAssertEqual(page.fills.count, 0)
        XCTAssertEqual(model.notice?.isError, true)
        XCTAssertTrue(model.notice?.text.contains("no longer matches") == true)
    }

    // MARK: - Remembered rows

    /// Starts a listing that the app answers late (or never) and returns once its first
    /// state shows, or after a bounded number of turns.
    private func startListing(_ model: SafariPopoverModel, until shown: () -> Bool) async -> Task<Void, Never> {
        let listing = Task { await model.refresh() }
        for _ in 0..<200 where !shown() { await Task.yield() }
        return listing
    }

    func testRefreshingSameItemClearsRevealsAndReloadsIcons() async {
        var clears = 0
        let model = makeModel { clears += 1 }
        await model.refresh()
        let first = model.listing
        let rows = model.rows.map(\.itemID)
        XCTAssertFalse(rows.isEmpty)
        await model.refresh()
        XCTAssertEqual(rows, model.rows.map(\.itemID))
        XCTAssertNotEqual(first, model.listing)
        XCTAssertEqual(clears, 2)
        model.close()
    }

    func testReopeningShowsTheLastRowsBeforeTheAppAnswers() async throws {
        let model = makeModel()
        await model.refresh()
        model.close()
        app.hangs = true
        let listing = await startListing(model) { !model.rows.isEmpty }
        XCTAssertTrue(model.rowsAreProvisional)
        XCTAssertEqual(model.rows.map(\.itemID), ["a"])
        XCTAssertEqual(model.phase, .ready)
        model.close()
        await listing.value
    }

    func testAFailedListingDropsRememberedRows() async throws {
        let model = makeModel()
        await model.refresh()
        model.close()
        app.statuses["summaries"] = ["locked"]
        await model.refresh()
        XCTAssertEqual(model.phase, .locked)
        XCTAssertTrue(model.rows.isEmpty, "Remembered rows never stand in for a locked vault")
        model.close()
        app.hangs = true
        let listing = await startListing(model) { false }
        XCTAssertTrue(model.rows.isEmpty, "Nothing is remembered after the failure")
        model.close()
        await listing.value
    }

    func testTheLockSignalDropsRememberedRows() async throws {
        let model = makeModel()
        await model.refresh()
        model.close()
        model.vaultChanged()
        app.hangs = true
        let listing = await startListing(model) { false }
        XCTAssertTrue(model.rows.isEmpty)
        model.close()
        await listing.value
    }

    func testPrivateWindowsRememberNothing() async throws {
        page = FakePage()
        page.info = SafariPageInfo(url: URL(string: "https://shop.test/")!, isPrivate: true, isActive: true)
        let model = makeModel()
        await model.refresh()
        XCTAssertFalse(model.rows.isEmpty)
        model.close()
        app.hangs = true
        let listing = await startListing(model) { false }
        XCTAssertTrue(model.rows.isEmpty)
        model.close()
        await listing.value
    }

    func testTheLockSignalClearsAnOpenListAndShowsTheLock() async throws {
        let model = makeModel()
        await model.refresh()
        XCTAssertFalse(model.rowsAreProvisional)
        XCTAssertEqual(model.rows.map(\.itemID), ["a"])
        app.statuses["summaries"] = ["locked"]
        model.vaultChanged()
        XCTAssertTrue(model.rows.isEmpty, "Account A's rows leave the screen at once")
        XCTAssertTrue(model.visibleRows.isEmpty)
        XCTAssertEqual(model.phase, .loading)
        for _ in 0..<200 where model.phase != .locked { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.phase, .locked)
        XCTAssertTrue(model.rows.isEmpty)
        model.close()
    }

    func testASwitchIgnoresTheOldSessionsLateListAndShowsTheNewOne() async throws {
        let model = makeModel()
        app.delay = .milliseconds(100)
        let listing = Task { await model.refresh() }
        for _ in 0..<200 where app.actions.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        // Account B's vault from here on; account A's answer is still on its way.
        app.rows = [["id": "b", "title": "Other account"]]
        model.vaultChanged()
        await listing.value
        for _ in 0..<200 where model.rows.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(model.rows.map(\.itemID), ["b"], "Only the current session's list is shown")
        model.close()
    }

    func testTheSignalLeavesAClosedPopoverClosed() async {
        let model = makeModel()
        await model.refresh()
        model.close()
        model.vaultChanged()
        XCTAssertEqual(app.actions, ["summaries"], "Nothing is listed for a closed popover")
        XCTAssertTrue(model.rows.isEmpty)
    }

    func testChoosingARememberedRowFillsFromTheFreshList() async throws {
        let model = makeModel()
        await model.refresh()
        model.close()
        app.delay = .milliseconds(100)
        let listing = await startListing(model) { model.rowsAreProvisional }
        XCTAssertTrue(model.rowsAreProvisional)
        XCTAssertEqual(model.provisionalStatus, "Checking matches…")
        await model.choose(try XCTUnwrap(model.rows.first))
        XCTAssertFalse(app.actions.contains("fill"), "Nothing is filled with a remembered grant")
        XCTAssertTrue(model.provisionalStatus?.contains("fills your choice") == true, "The waiting choice is shown")
        await listing.value
        XCTAssertNil(model.provisionalStatus)
        for _ in 0..<200 where page.fills.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(app.requestIDs, ["grant-2"], "The fill uses the fresh list's grant")
        XCTAssertEqual(page.fills.count, 1)
    }

    func testRequestsSayWhenTheWindowIsPrivate() async {
        page = FakePage()
        page.info = SafariPageInfo(url: URL(string: "https://shop.test/")!, isPrivate: true, isActive: true)
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(app.privateFlags, [true])
    }

    // MARK: - Row icons

    func testRowIconsAreAskedForWithEachRowsOwnGrantAndTarget() async throws {
        app = FakeApp()
        app.rows = [["id": "a", "title": "Shop"], ["id": "b", "title": "Shop 2"]]
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        app.icons = ["a": ["favicon": png.base64EncodedString()], "other": ["custom": png.base64EncodedString()]]
        let model = makeModel()
        await model.open()
        let icons = await model.icons(for: ["a", "b", "unlisted"])
        XCTAssertEqual(icons["a"]?.favicon, png)
        XCTAssertNil(icons["a"]?.custom)
        XCTAssertNil(icons["b"], "The app had no icon for it")
        XCTAssertNil(icons["other"], "Only rows asked for are kept")
        let sent = app.requests("icons")
        XCTAssertEqual(sent.count, 1)
        let request = try XCTUnwrap(sent.first)
        XCTAssertEqual(Set(request["itemIDs"] as? [String] ?? []), ["a", "b"], "Unlisted items are never asked for")
        XCTAssertEqual(request["requestIDs"] as? [String], ["grant-1", "grant-1"], "Each row's own listing grant")
        XCTAssertEqual(request["kind"] as? String, "login")
        XCTAssertNil(request["itemID"])
        XCTAssertNil(request["requestID"])
    }

    func testLongListsAskForIconsInParts() async throws {
        app = FakeApp()
        app.rows = (0..<60).map { index -> [String: Any] in ["id": "item\(index)", "title": "Shop \(index)"] }
        let model = makeModel()
        await model.open()
        _ = await model.icons(for: model.rows.map(\.itemID))
        let sizes = app.requests("icons").map { ($0["itemIDs"] as? [String] ?? []).count }
        XCTAssertEqual(sizes, [SafariFillSession.maxIconItems, 60 - SafariFillSession.maxIconItems])
    }

    func testListingDoesNotWaitForThePageSnapshot() async throws {
        // The app's list and the snapshot run together: one summaries request, one snapshot.
        let model = makeModel()
        await model.open()
        XCTAssertEqual(app.actions, ["summaries"])
        XCTAssertEqual(page.snapshots, 1, "The snapshot taken while listing is reused for the fill")
        await model.choose(try XCTUnwrap(model.rows.first))
        XCTAssertEqual(page.snapshots, 1)
        XCTAssertEqual(page.fills.count, 1)
    }

    // MARK: - Forms that render late

    func testAFormRenderedAfterOpeningIsFilledOnceFromAFreshSnapshot() async throws {
        page = FakePage()
        page.snapshotsWithoutForm = 1
        let model = makeModel()
        await model.refresh()
        await model.choose(try XCTUnwrap(model.rows.first))
        XCTAssertEqual(page.snapshots, 2)
        XCTAssertEqual(page.fills.count, 1)
        XCTAssertEqual(app.actions, ["summaries", "fill"], "The values are asked for once")
        XCTAssertEqual(used, ["a"])
    }

    func testAPageWithoutAFormIsReadAgainOnlyOnce() async throws {
        page = FakePage()
        page.snapshotsWithoutForm = .max
        let model = makeModel()
        await model.refresh()
        await model.choose(try XCTUnwrap(model.rows.first))
        XCTAssertEqual(page.snapshots, 2)
        XCTAssertTrue(page.fills.isEmpty)
        XCTAssertEqual(model.notice?.isError, true)
        XCTAssertEqual(model.phase, .ready)
    }

    func testAPageReplacedTwiceIsNotShownAsLocked() async throws {
        page = FakePage()
        page.fillStatuses = ["gone", "gone"]
        let model = makeModel()
        await model.refresh()
        await model.choose(try XCTUnwrap(model.rows.first))
        XCTAssertEqual(page.fills.count, 2, "Both were refused before anything was written")
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.notice?.isError, true)
        XCTAssertTrue(used.isEmpty)
    }

    // MARK: - A busy app

    func testABusyAppIsNotShownAsLocked() async {
        app = FakeApp()
        app.statuses = ["summaries": ["appBusy"]]
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.phase, .busy)
        await model.refresh()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.rows.map(\.id), ["a"])
    }

    func testAListingWithoutAnAnswerIsShownAsBusy() async {
        app = FakeApp()
        app.failure = .noAnswer
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.phase, .busy)
    }

    func testUnlockRefreshesLockedPopoverWithoutVaultSignal() async {
        for status in ["pending", "ok", "unavailable"] {
            page = FakePage()
            app = FakeApp()
            app.statuses = ["summaries": ["locked"], "requestUnlock": [status]]
            var opened = 0
            let model = SafariPopoverModel(.init(channel: page, app: app.client, openApp: { opened += 1 },
                                                 defaults: AppDefaults.ephemeral(), retryLimit: .zero))
            await model.refresh()
            XCTAssertEqual(model.phase, .locked)
            await model.requestUnlock()
            XCTAssertEqual(opened, status == "unavailable" ? 1 : 0)
            XCTAssertEqual(model.phase, .ready, status)
            XCTAssertEqual(app.actions, ["summaries", "requestUnlock", "summaries"])
            model.close()
        }
    }

    func testLateUnlockReplyDoesNotRestartClosedPopover() async throws {
        page = FakePage()
        app = FakeApp()
        app.statuses = ["summaries": ["locked"], "requestUnlock": ["unavailable"]]
        var opened = 0
        let model = SafariPopoverModel(.init(channel: page, app: app.client, openApp: { opened += 1 },
                                             defaults: AppDefaults.ephemeral(), retryLimit: .zero))
        await model.refresh()
        app.delay = .milliseconds(50)
        let unlocking = Task { await model.requestUnlock() }
        for _ in 0..<100 where app.requests("requestUnlock").isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(model.waitingForUnlock)
        await model.requestUnlock()
        model.close()
        XCTAssertFalse(model.waitingForUnlock)
        await unlocking.value
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(app.actions, ["summaries", "requestUnlock"])
        XCTAssertEqual(model.phase, .loading)
    }

    func testABusyAppIsAskedAgainByItself() async throws {
        page = FakePage()
        app = FakeApp()
        app.statuses = ["summaries": ["appBusy", "appBusy"]]
        let model = SafariPopoverModel(.init(channel: page, app: app.client, defaults: AppDefaults.ephemeral(),
                                             retryInterval: .milliseconds(10), retryLimit: .seconds(60)))
        await model.refresh()
        for _ in 0..<500 where model.phase != .ready { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(app.actions, ["summaries", "summaries", "summaries"])
        model.close()
    }

    func testAFillTheBusyAppDidNotRunIsAskedOnceMore() async throws {
        app = FakeApp()
        app.statuses = ["fill": ["appBusy"]]
        let model = makeModel()
        await model.refresh()
        await model.choose(try XCTUnwrap(model.rows.first))
        XCTAssertEqual(app.actions, ["summaries", "fill", "fill"])
        XCTAssertEqual(page.fills.count, 1)
        XCTAssertEqual(used, ["a"])
    }

    func testAStillBusyAppLeavesTheRowUsable() async throws {
        app = FakeApp()
        app.statuses = ["fill": ["appBusy", "appBusy"]]
        let model = makeModel()
        await model.refresh()
        await model.choose(try XCTUnwrap(model.rows.first))
        XCTAssertEqual(app.actions, ["summaries", "fill", "fill"])
        XCTAssertTrue(page.fills.isEmpty)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.rows.first?.used, false)
    }

    func testAFillWithoutAnAnswerIsNeverRepeated() async throws {
        app = FakeApp()
        app.failures = ["fill": .noAnswer]
        let model = makeModel()
        await model.refresh()
        let row = try XCTUnwrap(model.rows.first)
        await model.choose(row)
        await model.choose(row)
        XCTAssertEqual(app.actions, ["summaries", "fill"])
        XCTAssertTrue(page.fills.isEmpty)
        XCTAssertEqual(model.phase, .ready, "Not shown as locked")
        XCTAssertEqual(model.notice?.isError, true)
    }

    func testClosingCancelsTheListingRequest() async throws {
        app = FakeApp()
        app.hangs = true
        let model = makeModel()
        let listing = Task { await model.refresh() }
        for _ in 0..<500 where app.actions.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let closed = ContinuousClock.now
        model.close()
        await listing.value
        XCTAssertLessThan(ContinuousClock.now - closed, .seconds(10), "The request ended with the popover")
        XCTAssertEqual(model.phase, .loading)
    }

    func testBridgeFailureIsNamed() async {
        app = FakeApp()
        app.failure = .unavailable
        page = FakePage()
        let model = SafariPopoverModel(.init(channel: page, app: app.client, defaults: AppDefaults.ephemeral(),
                                             retryInterval: .seconds(3600), retryLimit: .zero, bridgeProblem: { true }))
        await model.refresh()
        XCTAssertEqual(model.phase, .bridgeFailed)
        model.close()
    }

    // MARK: - What the page asks for

    private let shop = "https://shop.test"

    func testACheckoutListsCardsThenAddressesAndFillsEachUnderItsOwnKind() async throws {
        page = FakePage()
        var checkout = SignInPage(shop)
        checkout.field("text", autocomplete: "cc-number")
        checkout.field("text", autocomplete: "cc-csc")
        checkout.field("text", autocomplete: "address-line1")
        page.content = checkout
        app = FakeApp()
        app.rowsByKind = ["card": [["id": "visa", "title": "Visa", "last4": "1111"]], "identity": [["id": "home", "title": "Home"]]]
        let model = makeModel()
        await model.open()
        XCTAssertEqual(model.kind, .card)
        XCTAssertEqual(model.rows.map(\.itemID), ["visa", "home"])
        XCTAssertEqual(model.rows.map(\.kind), [.card, .identity])
        await model.choose(try XCTUnwrap(model.rows.last))
        XCTAssertEqual(app.kinds.last, "identity", "The address goes through its own grant")
        XCTAssertEqual(app.actions.last, "fill")
        // The next opening asks for the right kind at once.
        model.close()
        let before = app.kinds.count
        await model.open()
        XCTAssertEqual(Array(app.kinds.dropFirst(before)), ["card", "identity"])
    }

    func testASignUpFormSuggestsANewPassword() async {
        page = FakePage()
        var form = SignInPage(shop)
        form.field("email", autocomplete: "email")
        form.field("password", autocomplete: "new-password")
        page.content = form
        let model = makeModel()
        await model.open()
        XCTAssertTrue(model.suggestsNewPassword)
    }

    func testTheUserNameTypedOnThePageNarrowsTheListVisibly() async {
        page = FakePage()
        var form = SignInPage(shop)
        form.field("text", autocomplete: "username", hasValue: true)
        form.field("password", autocomplete: "current-password")
        page.content = form
        page.typed = " bob "
        app = FakeApp()
        app.rows = [["id": "a", "title": "Shop", "subtitle": "ann@shop.test"], ["id": "b", "title": "Shop 2", "subtitle": "bob@shop.test"]]
        let model = makeModel()
        await model.open()
        await model.searchSettled()
        XCTAssertEqual(model.search, "bob")
        XCTAssertEqual(model.visibleRows.map(\.id), ["b"])
        XCTAssertNotNil(model.notice)
        model.search = ""
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.visibleRows.map(\.id), ["a", "b"])
        // Nothing typed there reaches VaultPass, and an unknown name hides nothing.
        XCTAssertEqual(Set(app.actions), ["summaries"])
        page.typed = "carol"
        model.close()
        await model.open()
        XCTAssertEqual(model.search, "")
    }

    func testPasskeysAreExplainedAboveTheListWhenThePageTakesOne() async {
        page = FakePage()
        var form = SignInPage(shop)
        form.field("text", autocomplete: "username webauthn")
        form.field("password", autocomplete: "current-password")
        page.content = form
        app = FakeApp()
        app.rows = [["id": "a", "title": "Plain"], ["id": "b", "title": "Keyed", "passkey": true]]
        let model = makeModel()
        await model.open()
        XCTAssertEqual(model.passkeyRows.map(\.id), ["b"])
        XCTAssertEqual(model.rows.map(\.id), ["a", "b"], "Both stay in the list for their passwords")
        XCTAssertTrue(page.fills.isEmpty)
    }

    func testVaultChangeWhileClosedInvalidatesPreviousUnlockPrompt() async {
        app = FakeApp()
        app.statuses = ["summaries": ["locked"], "requestUnlock": ["unavailable"]]
        let model = makeModel()
        await model.open()
        XCTAssertEqual(model.phase, .locked)
        model.close()
        model.vaultChanged()
        app.hangs = true
        let opening = Task { await model.open() }
        for _ in 0..<100 where app.requests("summaries").count < 2 { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThanOrEqual(app.requests("summaries").count, 2)
        XCTAssertEqual(model.phase, .loading)
        XCTAssertTrue(model.rows.isEmpty)
        model.close()
        await opening.value
    }

    func testALockedStateShowsAtOnceWhenReopened() async {
        app = FakeApp()
        app.statuses = ["summaries": ["locked"], "requestUnlock": ["unavailable"]]
        let model = makeModel()
        await model.open()
        XCTAssertEqual(model.phase, .locked)
        XCTAssertEqual(app.requests("requestUnlock").count, 1)
        model.close()
        XCTAssertEqual(model.phase, .loading)
        app.hangs = true
        let opening = Task { await model.open() }
        for _ in 0..<500 where app.requests("summaries").count < 2 { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.phase, .locked)
        XCTAssertTrue(model.rows.isEmpty, "No item is shown from memory")
        model.close()
        await opening.value
    }

    // MARK: - Search

    func testASmallListIsSearchedAtOnce() async {
        app = FakeApp()
        app.rows = [["id": "bank", "title": "국민은행", "subtitle": "ann"], ["id": "mail", "title": "Mail", "subtitle": "bob"]]
        let model = makeModel()
        await model.refresh()
        model.search = "mail"
        XCTAssertEqual(model.visibleRows.map(\.itemID), ["mail"], "No task hop for a short list")
        model.search = "ㄱㅁ"
        XCTAssertEqual(model.visibleRows.map(\.itemID), ["bank"])
        model.search = ""
        XCTAssertEqual(model.visibleRows.count, 2)
    }

    func testSearchCoversTitleUserHostAndTagsWithInitialConsonants() async {
        app = FakeApp()
        app.rows = [["id": "bank", "title": "국민은행", "subtitle": "ann"], ["id": "mail", "title": "Mail", "subtitle": "bob", "keywords": ["mail.shop.test", "Work"]],
                    ["id": "cafe", "title": "Café", "subtitle": "carol"]]
        let model = makeModel()
        await model.refresh()
        for (query, expected) in [("ㄱㅁ", ["bank"]), ("국ㅁ", ["bank"]), ("각ㅁ", []), ("BOB", ["mail"]), ("mail.shop", ["mail"]), ("work", ["mail"]),
                                  ("cafe", ["cafe"]), ("mail work", ["mail"]), ("mail ann", []), ("  ", ["bank", "mail", "cafe"])] as [(String, [String])] {
            model.search = query
            await model.searchSettled()
            XCTAssertEqual(model.visibleRows.map(\.id), expected, query)
        }
    }

    func testOnlyTheNewestSearchIsShown() async {
        app = FakeApp()
        app.rows = (0..<100).map { ["id": "\($0)", "title": "Item \($0)"] }
        let model = makeModel()
        await model.refresh()
        for text in ["1", "2", "Item 42"] { model.search = text }
        await model.searchSettled()
        XCTAssertEqual(model.visibleRows.map(\.id), ["42"])
    }

    // MARK: - Inline menu

    private func inline(_ model: SafariPopoverModel, _ request: [String: SafariJSON], enabled: Bool = true) async -> [String: SafariJSON] {
        await model.inline(request, tab: page.tab, enabled: enabled)
    }

    func testInlineListGivesTheLoginsNamesAndUserNamesOnly() async {
        app = FakeApp()
        app.rows = [["id": "a", "title": "Shop", "subtitle": "ann@shop.test", "requestID": "r1", "host": "shop.test", "keywords": ["work"]]]
        let model = makeModel()
        let answer = await inline(model, ["action": .string("list"), "kind": .string("login")])
        XCTAssertEqual(answer["status"]?.string, "ok")
        XCTAssertEqual(answer["single"]?.bool, true)
        let items = answer["items"]?.array ?? []
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(Set(items.first?.object.map { Array($0.keys) } ?? []), ["ref", "title", "subtitle"], "Nothing else of the item reaches the page")
        XCTAssertEqual(items.first?.object?["title"]?.string, "Shop")
        XCTAssertEqual(items.first?.object?["subtitle"]?.string, "ann@shop.test")
        XCTAssertEqual(app.actions, ["summaries"])
        XCTAssertEqual(app.kinds, ["login"])
    }

    func testInlineChoiceFillsThroughTheFillPathOncePerGrant() async throws {
        let model = makeModel()
        let listed = await inline(model, ["action": .string("list"), "kind": .string("login")])
        let listing = try XCTUnwrap(listed["listing"])
        let choice: [String: SafariJSON] = ["action": .string("fill"), "ref": .number(0), "listing": listing]
        let filled = await inline(model, choice)
        XCTAssertEqual(filled["status"]?.string, "ok")
        XCTAssertEqual(app.actions, ["summaries", "fill"])
        XCTAssertEqual(app.requestIDs.last, "grant-1", "The listed grant is used")
        XCTAssertEqual(page.fills.count, 1)
        XCTAssertEqual(used, ["a"])
        let again = await inline(model, choice)
        XCTAssertEqual(again["status"]?.string, "failed", "A grant fills once")
        XCTAssertEqual(page.fills.count, 1)
    }

    func testInlineMenuRespectsTheSetting() async {
        let model = makeModel()
        let state = await inline(model, ["action": .string("state")], enabled: false)
        XCTAssertEqual(state["enabled"]?.bool, false)
        let list = await inline(model, ["action": .string("list"), "kind": .string("login")], enabled: false)
        XCTAssertEqual(list["status"]?.string, "off")
        let unlock = await inline(model, ["action": .string("unlock")], enabled: false)
        XCTAssertEqual(unlock["status"]?.string, "off")
        XCTAssertEqual(app.actions, [], "Turned off: VaultPass is not asked")
    }

    func testInlineMenuOffersUnlockWhenLocked() async {
        page = FakePage()
        app = FakeApp()
        app.statuses["summaries"] = ["locked"]
        var opened = 0
        let model = SafariPopoverModel(.init(channel: page, app: app.client, openApp: { opened += 1 }, defaults: AppDefaults.ephemeral()))
        let list = await inline(model, ["action": .string("list"), "kind": .string("login")])
        XCTAssertEqual(list["status"]?.string, "locked")
        app.statuses["requestUnlock"] = ["pending", "unavailable"]
        _ = await inline(model, ["action": .string("unlock")])
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(app.requests("requestUnlock").first?.keys.sorted(), ["action", "version"])
        XCTAssertTrue(app.requests("fill").isEmpty)
        _ = await inline(model, ["action": .string("unlock")])
        XCTAssertEqual(opened, 1)
    }

    func testInlineMenuListsNothingOnPlainHTTPOrForCodes() async {
        page = FakePage()
        page.info = SafariPageInfo(url: URL(string: "http://shop.test/login")!, isPrivate: false, isActive: true)
        let model = makeModel()
        let http = await inline(model, ["action": .string("list"), "kind": .string("login")])
        XCTAssertEqual(http["status"]?.string, "failed")
        let address = await inline(model, ["action": .string("list"), "kind": .string("identity")])
        XCTAssertEqual(address["status"]?.string, "failed", "No kind is listed on plain HTTP")
        let code = await inline(model, ["action": .string("list"), "kind": .string("otp")])
        XCTAssertEqual(code["status"]?.string, "invalid", "Codes are filled from the popover")
        XCTAssertEqual(app.actions, [])
    }

    /// A page with `autocomplete` fields of its own; the inline tests fill these.
    private func formPage(_ tokens: [String]) {
        page = FakePage()
        var form = SignInPage(shop)
        for token in tokens { form.field("text", autocomplete: token) }
        page.content = form
    }

    private func inlineChoice(_ listed: [String: SafariJSON], ref: Int = 0, confirmed: Bool = false) throws -> [String: SafariJSON] {
        var choice: [String: SafariJSON] = ["action": .string("fill"), "ref": .number(Double(ref)), "listing": try XCTUnwrap(listed["listing"])]
        if confirmed { choice["confirmed"] = .bool(true) }
        return choice
    }

    func testInlineMenuFillsAnAddressAtOnce() async throws {
        formPage(["name", "address-line1", "email", "bday"])
        app = FakeApp()
        app.rowsByKind = ["identity": [["id": "home", "title": "Home", "requestID": "r1"]]]
        app.fillExtras = ["fields": ["name": "Ann Lee", "address-line1": "1 Main St", "email": "ann@shop.test", "bday": "1990-01-02"]]
        let model = makeModel()
        let listed = await inline(model, ["action": .string("list"), "kind": .string("identity")])
        XCTAssertEqual(listed["items"]?.array?.count, 1)
        let filled = await inline(model, try inlineChoice(listed))
        XCTAssertEqual(filled["status"]?.string, "ok")
        XCTAssertEqual(app.kinds, ["identity", "identity"])
        let values = page.fills.first?["assignments"]?.array?.compactMap { $0.object?["value"]?.string } ?? []
        XCTAssertEqual(Set(values), ["Ann Lee", "1 Main St", "ann@shop.test", "1990-01-02"])
        XCTAssertEqual(used, [], "Only logins record use")
    }

    func testInlineMenuAsksBeforeFillingADocumentNumber() async throws {
        formPage(["passport-number"])
        app = FakeApp()
        app.rowsByKind = ["passport-number": [["id": "me", "title": "My Passport", "requestID": "r1"]]]
        app.fillExtras = ["fields": ["passport-number": "M12345678"]]
        let model = makeModel()
        let listed = await inline(model, ["action": .string("list"), "kind": .string("passport-number")])
        XCTAssertEqual(listed["status"]?.string, "ok")
        let unasked = await inline(model, try inlineChoice(listed, confirmed: true))
        XCTAssertEqual(unasked["status"]?.string, "confirm", "A confirmation the menu never showed does not count")
        let asked = await inline(model, try inlineChoice(listed))
        XCTAssertEqual(asked["status"]?.string, "confirm")
        XCTAssertTrue(asked["text"]?.string?.contains("passport number") == true)
        XCTAssertTrue(asked["text"]?.string?.contains("My Passport") == true)
        XCTAssertEqual(asked["button"]?.string, "Fill passport number")
        XCTAssertEqual(app.actions, ["summaries"], "Nothing is asked of VaultPass before the confirmation")
        XCTAssertTrue(page.fills.isEmpty)
        let filled = await inline(model, try inlineChoice(listed, confirmed: true))
        XCTAssertEqual(filled["status"]?.string, "ok")
        XCTAssertEqual(app.requests("fill").last?["confirmSensitive"] as? Bool, true)
        XCTAssertEqual(page.fills.first?["assignments"]?.array?.first?.object?["value"]?.string, "M12345678")
        let again = await inline(model, try inlineChoice(listed, confirmed: true))
        XCTAssertEqual(again["status"]?.string, "failed", "A grant fills once")
    }

    func testInlineMenuAsksBeforeFillingACardAndOnlyInTheTopPage() async throws {
        formPage(["cc-number", "cc-exp"])
        app = FakeApp()
        app.rowsByKind = ["card": [["id": "visa", "title": "Visa", "last4": "1111", "requestID": "r1"]]]
        app.fillExtras = ["fields": ["cc-number": "4111111111111111", "cc-exp": "12/30"]]
        let model = makeModel()
        let listed = await inline(model, ["action": .string("list"), "kind": .string("card")])
        let asked = await inline(model, try inlineChoice(listed))
        XCTAssertEqual(asked["status"]?.string, "confirm")
        XCTAssertEqual(asked["button"]?.string, "Fill card")
        let filled = await inline(model, try inlineChoice(listed, confirmed: true))
        XCTAssertEqual(filled["status"]?.string, "ok")
        XCTAssertEqual(page.fills.count, 1)

        // A card form in a frame: the popover asks which frame.
        formPage(["email"])
        let framed = makeModel()
        let again = await inline(framed, ["action": .string("list"), "kind": .string("card")])
        _ = await inline(framed, try inlineChoice(again))
        let refused = await inline(framed, try inlineChoice(again, confirmed: true))
        XCTAssertEqual(refused["status"]?.string, "failed")
        XCTAssertTrue(page.fills.isEmpty)
    }

    func testInlineEmailFieldListsLoginsThenIdentities() async throws {
        formPage(["email", "name"])
        app = FakeApp()
        app.rowsByKind = ["login": [["id": "a", "title": "Shop", "subtitle": "ann@shop.test", "requestID": "r1"]],
                          "identity": [["id": "home", "title": "Home", "requestID": "r2"]]]
        app.fillExtras = ["fields": ["email": "ann@home.test", "name": "Ann Lee"]]
        let model = makeModel()
        let listed = await inline(model, ["action": .string("list"), "kind": .string("email")])
        XCTAssertEqual(listed["items"]?.array?.compactMap { $0.object?["title"]?.string }, ["Shop", "Home"])
        XCTAssertEqual(app.kinds, ["login", "identity"])
        let filled = await inline(model, try inlineChoice(listed, ref: 1))
        XCTAssertEqual(filled["status"]?.string, "ok")
        XCTAssertEqual(app.kinds.last, "identity", "The identity fills through its own grant")
        let values = page.fills.first?["assignments"]?.array?.compactMap { $0.object?["value"]?.string }
        XCTAssertEqual(values, ["ann@home.test"], "From an e-mail box an identity fills its address only")
    }

    func testInlineListKeepsRowsForEveryKind() {
        let logins = Array(1...10), identities = [100, 101, 102, 103]
        XCTAssertEqual(SafariPopoverModel.inlineShare([logins, identities]), [1, 2, 3, 4, 5, 100, 101, 102])
        XCTAssertEqual(SafariPopoverModel.inlineShare([[1, 2], identities]), [1, 2, 100, 101, 102, 103])
        XCTAssertEqual(SafariPopoverModel.inlineShare([logins]), Array(1...8))
    }

    func testInlineGeneratorFillsBothNewPasswordBoxesThenOffersSaving() async throws {
        page = FakePage()
        var form = SignInPage(shop)
        form.field("email", autocomplete: "email")
        form.field("password", autocomplete: "new-password")
        form.field("password", autocomplete: "new-password")
        page.content = form
        let model = makeModel()
        let answer = await inline(model, ["action": .string("generate")])
        XCTAssertEqual(answer["status"]?.string, "ok")
        XCTAssertEqual(app.actions.filter { $0 != "summaries" }, ["generate", "save"], "Generated by VaultPass, then its Save Login window")
        let assignments = try XCTUnwrap(page.fills.last?["assignments"]?.array)
        XCTAssertEqual(assignments.count, 2, "The new password and its confirmation")
        XCTAssertEqual(Set(assignments.compactMap { $0.object?["value"]?.string }), ["Generated-Pass-42"])
    }

    func testACopiedVerificationCodeIsAnnouncedBeforeThePopoverCloses() async throws {
        page = FakePage()
        app = FakeApp()
        app.fillExtras = ["codeCopied": true]
        let model = SafariPopoverModel(.init(channel: page, app: app.client, dismiss: { [weak self] in self?.dismissals += 1 },
                                             defaults: AppDefaults.ephemeral(), copiedNoteDuration: .zero))
        await model.open()
        await model.choose(try XCTUnwrap(model.rows.first))
        XCTAssertEqual(model.notice?.text, "Filled Shop. Verification code copied.")
        XCTAssertEqual(model.announcement, "Verification code copied")
        XCTAssertEqual(dismissals, 1, "Closed after the note")
        let inline = await model.inline(["action": .string("list"), "kind": .string("login")], tab: page.tab, enabled: true)
        let filled = await model.inline(["action": .string("fill"), "ref": .number(0), "listing": try XCTUnwrap(inline["listing"])], tab: page.tab, enabled: true)
        XCTAssertEqual(filled["codeCopied"]?.bool, true, "The inline menu says it too, without the code")
    }

    // MARK: - Sign in with passkey

    private static let passkeyButton: SafariJSON = .object(["kind": .string("button"), "ref": .number(1)])

    func testSignInWithPasskeyIsOfferedAndStartsThePagesOwnSignIn() async {
        page = FakePage()
        page.passkey = Self.passkeyButton
        app = FakeApp()
        app.passkeyCount = 1
        app.passkeyNames = ["Shop"]
        let model = makeModel()
        await model.open()
        XCTAssertEqual(model.passkeySignIn?.names, ["Shop"])
        XCTAssertEqual(model.passkeySignIn?.count, 1)
        await model.signInWithPasskey()
        XCTAssertEqual(page.passkeyPresses.count, 1)
        XCTAssertEqual(page.passkeyPresses.first?["kind"]?.string, "button")
        XCTAssertEqual(page.passkeyPresses.first?["ref"]?.number, 1)
        XCTAssertEqual(page.passkeyPresses.first?["document"]?.string, "0123456789abcdef")
        XCTAssertEqual(dismissals, 1, "The popover closes so the system sheet has the page")
        // Nothing is filled and no values are asked for.
        XCTAssertTrue(page.fills.isEmpty)
        XCTAssertFalse(app.actions.contains("fill"))
    }

    func testNoPasskeyRowWithoutTheVaultsPasskeyOrThePagesOffer() async {
        page = FakePage()
        app = FakeApp()
        app.passkeyCount = 1
        var model = makeModel()
        await model.open()
        XCTAssertNil(model.passkeySignIn)
        XCTAssertFalse(app.actions.contains("passkeys"), "A page without a passkey sign-in is not asked about")
        model.close()
        page.passkey = Self.passkeyButton
        app.passkeyCount = 0
        model = makeModel()
        await model.open()
        XCTAssertNil(model.passkeySignIn)
        await model.signInWithPasskey()
        XCTAssertTrue(page.passkeyPresses.isEmpty)
    }

    func testInlineMenuOffersSignInWithPasskeyOncePerListing() async throws {
        page = FakePage()
        page.passkey = .object(["kind": .string("conditional"), "ref": .number(0)])
        app = FakeApp()
        app.passkeyCount = 1
        app.passkeyNames = ["Shop"]
        let model = makeModel()
        let listed = await inline(model, ["action": .string("list"), "kind": .string("login")])
        let row = try XCTUnwrap(listed["passkey"]?.object)
        XCTAssertEqual(row["title"]?.string, "Sign in with passkey")
        XCTAssertEqual(Set(row.keys), ["title", "subtitle"], "Names only reach the page")
        let choice: [String: SafariJSON] = ["action": .string("passkey"), "listing": try XCTUnwrap(listed["listing"])]
        let started = await inline(model, choice)
        XCTAssertEqual(started["status"]?.string, "ok")
        XCTAssertEqual(page.passkeyPresses.first?["kind"]?.string, "conditional")
        let again = await inline(model, choice)
        XCTAssertEqual(again["status"]?.string, "failed")
        XCTAssertEqual(page.passkeyPresses.count, 1)
        XCTAssertTrue(page.fills.isEmpty)
    }

    func testInlineMenuHasNoPasskeyRowWithoutAPasskey() async throws {
        page = FakePage()
        page.passkey = Self.passkeyButton
        app = FakeApp()
        let model = makeModel()
        let listed = await inline(model, ["action": .string("list"), "kind": .string("login")])
        XCTAssertNil(listed["passkey"])
        let started = await inline(model, ["action": .string("passkey"), "listing": try XCTUnwrap(listed["listing"])])
        XCTAssertEqual(started["status"]?.string, "failed")
        XCTAssertTrue(page.passkeyPresses.isEmpty)
    }

    // MARK: - Vault contexts

    private static let workContexts = VaultContextConfiguration(
        contexts: [VaultContext(id: "work", name: "Work"), VaultContext(id: "personal", name: "Personal", symbol: "house")],
        rules: [VaultContextRule(pattern: "shop.test", contextID: "work")], defaultContextID: nil)

    func testListingNamesTheContextAndTheHeaderSaysWhy() async {
        contexts = Self.workContexts
        let model = makeModel()
        await model.open()
        XCTAssertEqual(model.contexts.map(\.id), ["work", "personal"])
        XCTAssertEqual(model.vaultContext.hint, "Work · shop.test rule")
        XCTAssertEqual(app.contextIDs, ["work"])
        // The window's choice overrides the rule and is kept for the next opening.
        await model.chooseContext(.context(id: "personal"))
        XCTAssertEqual(model.vaultContext.hint, "Personal · chosen for this window")
        model.close()
        await model.open()
        XCTAssertEqual(model.contextChoice, .context(id: "personal"))
        XCTAssertEqual(app.contextIDs.last, "personal")
        // "No Context": the listing names none.
        let listings = app.contextIDs.count
        await model.chooseContext(.noContext)
        XCTAssertEqual(app.contextIDs.count, listings)
    }

    func testNoContextsChangeNothing() async {
        let model = makeModel()
        await model.open()
        XCTAssertTrue(model.contexts.isEmpty)
        XCTAssertNil(model.vaultContext.hint)
        XCTAssertTrue(app.contextIDs.isEmpty, "No listing names a context")
        XCTAssertEqual(model.rows.map(\.id), ["a"])
    }

    // MARK: - After a login fill

    func testAutoSubmitPressesTheFilledFormOnceWhenOn() async throws {
        autoSubmit = true
        let model = makeModel()
        await model.open()
        let row = try XCTUnwrap(model.rows.first)
        await model.choose(row)
        XCTAssertEqual(page.fills.count, 1)
        XCTAssertEqual(page.submits.count, 1)
        // The same document and reading as the fill, so the script presses that form only.
        XCTAssertEqual(page.submits.first?["document"], page.fills.first?["document"])
        XCTAssertEqual(page.submits.first?["sequence"], page.fills.first?["sequence"])
        XCTAssertEqual(filledLogins.map(\.itemID), ["a"])
        XCTAssertEqual(filledLogins.first?.filledPassword, true)
        XCTAssertEqual(dismissals, 1)
    }

    func testNoSubmitWhenOffAndARefusalIsAccepted() async throws {
        let model = makeModel()
        await model.open()
        await model.choose(try XCTUnwrap(model.rows.first))
        XCTAssertTrue(page.submits.isEmpty, "Off by default")
        XCTAssertEqual(filledLogins.count, 1, "The fill is still reported (submission watch, next step)")

        autoSubmit = true
        page.submitReply = ["status": .string("refused"), "reason": .string("multiForm")]
        let again = makeModel()
        await again.open()
        await again.choose(try XCTUnwrap(again.rows.first))
        XCTAssertEqual(page.submits.count, 1, "Asked once; the refusal stands")
        XCTAssertEqual(dismissals, 2, "The fill itself succeeded")
    }

    func testInlineFillAlsoSubmitsWhenOn() async throws {
        autoSubmit = true
        let model = makeModel()
        let listed = await inline(model, ["action": .string("list"), "kind": .string("login")])
        let filled = await inline(model, ["action": .string("fill"), "ref": .number(0), "listing": try XCTUnwrap(listed["listing"])])
        XCTAssertEqual(filled["status"]?.string, "ok")
        XCTAssertEqual(page.submits.count, 1)
    }
}
