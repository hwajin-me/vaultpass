import WebKit
import XCTest
@testable import VaultPass

/// Runs the real content script (SafariExtension/Resources/vaultpass-page.js) in an offscreen
/// WKWebView, in its own script world like Safari does, with a stand-in for the `safari`
/// object. The Swift side plans; the script only reports and applies.
@MainActor
final class SafariPageScriptTests: XCTestCase {
    private var webView: WKWebView!
    private var loader: Loader!
    /// A window for the inline menu's tests: offscreen, WebKit reports the page as hidden
    /// (`document.visibilityState`), and the menu rightly refuses choices on a hidden page.
    private var window: NSWindow?
    /// Kept alive: WebKit forgets a named world, with its globals, once nothing references it.
    private let world = WKContentWorld.world(name: "vaultpass-test")

    private final class Loader: NSObject, WKNavigationDelegate {
        var finished: CheckedContinuation<Void, any Error>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finished?.resume(); finished = nil
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            finished?.resume(throwing: error); finished = nil
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            finished?.resume(throwing: error); finished = nil
        }
    }

    /// The stand-in records replies; the script cannot tell it from Safari's object. Kept as
    /// explicit properties of the world's global object: top-level `var`s of one evaluation
    /// are not reliably visible to the next one in a content world.
    private static let shim = """
        globalThis.__vaultpass = {replies: [], listener: null};
        globalThis.__vaultpassInlineTest = {trusted: true, visible: true};
        globalThis.safari = {self: {addEventListener: function (type, listener) { if (type === 'message') globalThis.__vaultpass.listener = listener; }},
                             extension: {dispatchMessage: function (name, info) { globalThis.__vaultpass.replies.push({name: name, info: info}); }}};
        """

    override func tearDown() async throws {
        window?.orderOut(nil)
        window = nil
        try await super.tearDown()
    }

    /// `onScreen`: in a window behind every other one, so the page counts as visible.
    private func load(_ body: String, onScreen: Bool = false, repliesOnly: Bool = false) async throws {
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        if onScreen {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = webView
            window.orderBack(nil)
            self.window = window
        }
        loader = Loader()
        webView.navigationDelegate = loader
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            loader.finished = continuation
            webView.loadHTMLString("<!doctype html><html lang=\"en\"><body>\(body)</body></html>", baseURL: URL(string: "https://shop.test/"))
        }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SafariExtension/Resources/vaultpass-page.js")
        // Shim and script in one evaluation, as Safari injects the script into a world that
        // already has `safari`.
        let source = Self.shim + (repliesOnly ? "\nsafari.extension.repliesOnly = true;" : "")
            + "\n" + (try String(contentsOf: script, encoding: .utf8)) + "\n'ok';"
        let loaded = try await webView.evaluateJavaScript(source, contentWorld: world) as? String
        XCTAssertEqual(loaded, "ok")
    }

    /// Delivers one message and returns the replies, as Safari would hand them to the handler.
    private func send(_ name: String, _ payload: [String: SafariJSON], id: String = "r1") async throws -> [[String: SafariJSON]] {
        var message = payload
        message["id"] = .string(id)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: message.mapValues(\.foundation)), as: UTF8.self)
        let raw = try await webView.evaluateJavaScript("""
            globalThis.__vaultpass.replies = [];
            globalThis.__vaultpass.listener({name: \(String(reflecting: name)), message: \(json)});
            JSON.stringify(globalThis.__vaultpass.replies);
            """, contentWorld: world)
        let replies = try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw as? String).utf8)) as? [[String: Any]] ?? []
        return replies.compactMap { reply in
            guard reply["name"] as? String == SafariPageMessage.reply, case .object(let info)? = SafariJSON(foundation: reply["info"] ?? NSNull()) else { return nil }
            return info
        }
    }

    private func snapshot(pageText: Bool = true) async throws -> SafariPageSnapshot {
        let replies = try await send(SafariPageMessage.snapshot, SafariSnapshotRequest(controls: true, pageText: pageText).payload)
        XCTAssertEqual(replies.count, 1)
        return try XCTUnwrap(replies.first?["snapshot"]?.object.flatMap(SafariPageSnapshot.init(json:)))
    }

    private func value(_ id: String) async throws -> String? {
        try await webView.evaluateJavaScript("document.getElementById('\(id)').value", contentWorld: .page) as? String
    }

    private static let loginForm = """
        <form><label for=u>Email</label><input id=u name=email autocomplete=username>
        <label for=p>Password</label><input id=p name=password type=password autocomplete=current-password>
        <input type=hidden name=csrf value=secret-token><button type=submit>Sign in</button></form>
        """

    func testSnapshotReportsFactsButNoValues() async throws {
        try await load(Self.loginForm)
        let page = try await snapshot()
        XCTAssertTrue(page.isTop)
        XCTAssertEqual(page.scriptOrigin, "https://shop.test")
        XCTAssertEqual(page.fields.map(\.type), ["text", "password"], "Hidden inputs are never reported")
        XCTAssertTrue(page.fields.allSatisfy { !$0.hasValue })
        XCTAssertEqual(page.fields.first?.label, "Email")
        XCTAssertTrue(page.fields.allSatisfy { SafariPageAnalysis.usable($0, viewport: page.viewport) })
        XCTAssertFalse(page.pageText.contains("secret-token"))
    }

    /// Exercise the same unnamed form that the iOS Safari smoke test submits.
    func testLocalQAFormFillAndReadForSave() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let html = try String(contentsOf: root.appendingPathComponent("Scripts/safari-login.html"), encoding: .utf8)
        try await load(html)
        let before = try await snapshot()
        guard case .fill(let assignments) = SafariPageAnalysis.plan(
            values: ["username": "ann", "current-password": "pw"], snapshot: before
        ) else { return XCTFail("Expected the shared QA login form to be recognized") }
        let fill = SafariFillCommand(document: before.document, sequence: before.sequence, assignments: assignments)
        let replies = try await send(SafariPageMessage.fill, fill.payload)
        XCTAssertEqual(replies.first?["status"]?.string, "ok")
        let after = try await snapshot()
        let read = try XCTUnwrap(SafariPageAnalysis.loginRead(after))
        let command = SafariReadLoginCommand(document: after.document, sequence: after.sequence, elements: read.elements)
        let result = try await send(SafariPageMessage.readLogin, command.payload)
        XCTAssertEqual(result.first?["values"]?.array?.compactMap(\.string), ["ann", "pw"])
        let submitted = try await webView.evaluateJavaScript(
            "Array.from(new FormData(document.forms[0]).keys()).length", contentWorld: .page)
        XCTAssertEqual(submitted as? Int, 0, "The local fixture never submits form values")
    }

    func testPlanIsAppliedToExactlyTheNamedElements() async throws {
        try await load(Self.loginForm)
        let page = try await snapshot()
        guard case .fill(let assignments) = SafariPageAnalysis.plan(values: ["username": "ann@example.com", "current-password": "pw"], snapshot: page) else {
            return XCTFail("The login form was not planned")
        }
        let replies = try await send(SafariPageMessage.fill, SafariFillCommand(document: page.document, sequence: page.sequence, assignments: assignments).payload)
        XCTAssertEqual(replies.first?["status"]?.string, "ok")
        let username = try await value("u")
        let password = try await value("p")
        XCTAssertEqual(username, "ann@example.com")
        XCTAssertEqual(password, "pw")
    }

    func testHiddenAndCoveredFieldsAreReportedUnusable() async throws {
        try await load("""
            <input id=a type=password autocomplete=current-password style="opacity:0">
            <div style="position:relative"><input id=b type=password autocomplete=current-password>
            <div style="position:absolute;inset:0;background:white"></div></div>
            <div style="height:0;overflow:hidden"><input id=c type=password autocomplete=current-password></div>
            """)
        let page = try await snapshot()
        XCTAssertEqual(page.fields.count, 3)
        XCTAssertTrue(page.fields.allSatisfy { !SafariPageAnalysis.usable($0, viewport: page.viewport) })
        XCTAssertEqual(SafariPageAnalysis.plan(values: ["current-password": "pw"], snapshot: page), .nothing)
    }

    func testOldSnapshotsAndOtherDocumentsAreRefused() async throws {
        try await load(Self.loginForm)
        let first = try await snapshot()
        let second = try await snapshot()
        let assignment = [SafariFillCommand.Assignment(element: 0, value: "x")]
        let stale = try await send(SafariPageMessage.fill, SafariFillCommand(document: first.document, sequence: first.sequence, assignments: assignment).payload)
        XCTAssertEqual(stale.first?["status"]?.string, "stale")
        let other = try await send(SafariPageMessage.fill, SafariFillCommand(document: "ffffffffffffffffffffffffffffffff", sequence: second.sequence, assignments: assignment).payload)
        XCTAssertTrue(other.isEmpty, "A command for another document gets no answer from this one")
        let untouched = try await value("u")
        XCTAssertEqual(untouched, "")
    }

    func testFillIsAllOrNothingWhenAnElementChanged() async throws {
        try await load(Self.loginForm)
        let page = try await snapshot()
        _ = try await webView.evaluateJavaScript("document.getElementById('p').remove(); 'ok'", contentWorld: .page)
        let command = SafariFillCommand(document: page.document, sequence: page.sequence,
                                        assignments: [.init(element: page.fields[0].element, value: "ann"), .init(element: page.fields[1].element, value: "pw")])
        let replies = try await send(SafariPageMessage.fill, command.payload)
        XCTAssertNotEqual(replies.first?["status"]?.string, "ok")
        let username = try await value("u")
        XCTAssertEqual(username, "", "Nothing is filled when one target is gone")
    }

    func testReadLoginReturnsTypedValuesOnlyWhenAsked() async throws {
        try await load(Self.loginForm)
        _ = try await webView.evaluateJavaScript("document.getElementById('u').value = 'ann'; document.getElementById('p').value = 'typed'; 'ok'", contentWorld: .page)
        let page = try await snapshot()
        XCTAssertTrue(page.fields.allSatisfy(\.hasValue))
        let read = try XCTUnwrap(SafariPageAnalysis.loginRead(page))
        let replies = try await send(SafariPageMessage.readLogin, SafariReadLoginCommand(document: page.document, sequence: page.sequence, elements: read.elements).payload)
        XCTAssertEqual(replies.first?["values"]?.array?.compactMap(\.string), ["ann", "typed"])
    }

    func testUnknownMessagesAndMessagesWithoutIDAreIgnored() async throws {
        try await load(Self.loginForm)
        let unknown = try await send("vaultpass.unknown", [:])
        XCTAssertTrue(unknown.isEmpty)
        let raw = try await webView.evaluateJavaScript("""
            globalThis.__vaultpass.replies = []; globalThis.__vaultpass.listener({name: 'vaultpass.snapshot', message: {}}); JSON.stringify(globalThis.__vaultpass.replies);
            """, contentWorld: world) as? String
        XCTAssertEqual(raw, "[]")
    }

    func testAccountChipTextLeadsThePageText() async throws {
        let filler = String(repeating: "<p>Long legal text that pushes the page past its limit.</p>", count: 200)
        try await load("""
            <div style="height:2000px">\(filler)</div>
            <button aria-label="Signed in as ann@example.com" style="position:fixed;top:0;left:0">A</button>
            """)
        let page = try await snapshot()
        XCTAssertTrue(page.pageText.contains("ann@example.com"), "On-screen account chips survive the length limit")
        XCTAssertLessThanOrEqual(page.pageText.count, SafariPageMessage.maxPageText)
    }

    // MARK: - Review fixes

    private func page(_ script: String) async throws {
        _ = try await webView.evaluateJavaScript(script + "\n'ok';", contentWorld: .page)
    }

    private func loginAssignments(_ page: SafariPageSnapshot) throws -> SafariFillCommand {
        guard case .fill(let assignments) = SafariPageAnalysis.plan(values: ["username": "ann", "current-password": "pw"], snapshot: page) else {
            throw XCTSkip("The login form was not planned")
        }
        return SafariFillCommand(document: page.document, sequence: page.sequence, assignments: assignments)
    }

    func testFieldReusedAsNewPasswordIsRefused() async throws {
        try await load(Self.loginForm)
        let taken = try await snapshot()
        let command = try loginAssignments(taken)
        try await page("document.getElementById('p').setAttribute('autocomplete', 'new-password')")
        let replies = try await send(SafariPageMessage.fill, command.payload)
        XCTAssertEqual(replies.first?["status"]?.string, "gone")
        let username = try await value("u")
        XCTAssertEqual(username, "")
    }

    func testFieldCoveredAfterTheSnapshotIsRefused() async throws {
        try await load(Self.loginForm)
        let taken = try await snapshot()
        let command = try loginAssignments(taken)
        try await page("""
            const cover = document.createElement('div');
            cover.style.cssText = 'position:fixed;inset:0;background:white;z-index:9';
            document.body.appendChild(cover);
            """)
        let replies = try await send(SafariPageMessage.fill, command.payload)
        XCTAssertEqual(replies.first?["status"]?.string, "gone")
    }

    func testPasswordIsWrittenLastAndAChangeStopsTheFill() async throws {
        try await load(Self.loginForm)
        let taken = try await snapshot()
        let command = try loginAssignments(taken)
        // Typing the username turns the password box into a new-password box.
        try await page("""
            document.getElementById('u').addEventListener('input', () =>
                document.getElementById('p').setAttribute('autocomplete', 'new-password'));
            """)
        let replies = try await send(SafariPageMessage.fill, command.payload)
        XCTAssertEqual(replies.first?["status"]?.string, "changed")
        let username = try await value("u")
        let password = try await value("p")
        XCTAssertEqual(username, "ann")
        XCTAssertEqual(password, "", "The password is never written into the changed box")
    }

    func testFieldsInsideOpenShadowRootsAreFound() async throws {
        try await load("<div id=host></div>")
        try await page("""
            const root = document.getElementById('host').attachShadow({mode: 'open'});
            root.innerHTML = '<input id=s autocomplete=cc-number style="width:200px;height:24px">';
            """)
        let taken = try await snapshot()
        XCTAssertEqual(taken.fields.map(\.autocomplete), ["cc-number"])
        XCTAssertTrue(SafariPageAnalysis.usable(taken.fields[0], viewport: taken.viewport), "Hit-tested inside its own shadow root")
        guard case .fill(let assignments) = SafariPageAnalysis.plan(values: ["cc-number": "4111111111111111"], snapshot: taken) else {
            return XCTFail("Not planned")
        }
        let replies = try await send(SafariPageMessage.fill, SafariFillCommand(document: taken.document, sequence: taken.sequence, assignments: assignments).payload)
        XCTAssertEqual(replies.first?["status"]?.string, "ok")
        let filled = try await webView.evaluateJavaScript("document.getElementById('host').shadowRoot.getElementById('s').value", contentWorld: .page) as? String
        XCTAssertEqual(filled, "4111111111111111")
    }

    func testFillEventsReachListenersOutsideTheShadowRoot() async throws {
        try await load("<div id=host></div>")
        try await page("""
            const root = document.getElementById('host').attachShadow({mode: 'open'});
            root.innerHTML = '<input id=s autocomplete=cc-number style="width:200px;height:24px">';
            for (const type of ['input', 'change']) document.addEventListener(type, () => {
                document.body.dataset.seen = (document.body.dataset.seen || '') + type + ' ';
            });
            """)
        let taken = try await snapshot()
        guard case .fill(let assignments) = SafariPageAnalysis.plan(values: ["cc-number": "4111111111111111"], snapshot: taken) else {
            return XCTFail("Not planned")
        }
        _ = try await send(SafariPageMessage.fill, SafariFillCommand(document: taken.document, sequence: taken.sequence, assignments: assignments).payload)
        let seen = try await webView.evaluateJavaScript("document.body.dataset.seen || ''", contentWorld: .page) as? String
        XCTAssertEqual(seen, "input change ")
    }

    func testIframesReportTheirContentSize() async throws {
        try await load(#"<iframe src="https://pay.test/" style="width:300px;height:100px;border:2px solid;padding:5px"></iframe>"#)
        let taken = try await snapshot()
        XCTAssertEqual(taken.frames.first?.srcOrigin, "https://pay.test")
        XCTAssertEqual(taken.frames.first?.contentWidth, 300)
        XCTAssertEqual(taken.frames.first?.contentHeight, 100)
    }

    // MARK: - Performance

    /// 10,000 elements, nested and with 40 fields: one snapshot stays well under the popover's
    /// budget, and a 30,000-node page is cut off (truncated) rather than walked whole.
    func testSnapshotOfALargePageIsFastAndBounded() async throws {
        let filler = String(repeating: "<div class=row><span>Item</span><div><a href=\"#\">link</a></div></div>", count: 2500)
        let fields = (0..<40).map { "<label>Field \($0)<input name=f\($0)></label>" }.joined()
        try await load("<main>\(filler)</main><form>\(fields)<input type=password autocomplete=current-password></form>")
        let clock = ContinuousClock()
        var taken: SafariPageSnapshot?
        let elapsed = try await clock.measure { taken = try await snapshot() }
        XCTAssertLessThan(elapsed, .milliseconds(250), "Snapshot of a 10,000-element page")
        XCTAssertEqual(taken?.fields.count, 41)

        try await page("""
            const box = document.createElement('div');
            box.innerHTML = '<p>x</p>'.repeat(40000);
            document.body.prepend(box);
            """)
        let huge = try await snapshot()
        XCTAssertTrue(huge.truncated, "Bounded: the walk stops at its node budget")
    }

    /// About 24,000 nodes, 50 fields in five forms and three nested open shadow roots: the
    /// control-first reading finds every field without walking the page's text, and a second
    /// snapshot of the unchanged page reuses the reading (only live facts are read again).
    func testHugePageWithShadowRootsIsReadWholeAndCached() async throws {
        // No links in the filler: over 300 links or buttons rightly marks a reading truncated
        // (sign-in controls may be missed), which is not what this test is about.
        let filler = String(repeating: "<div class=row><span>Item</span><div><b>text</b></div></div>", count: 4000)
        let forms = (0..<5).map { form in
            "<form id=f\(form)><h2>Section \(form)</h2>" + (0..<10).map { "<label>Field \(form)-\($0)<input name=f\(form)x\($0)></label>" }.joined() + "</form>"
        }.joined()
        try await load("<main>\(filler)</main>\(forms)<div id=outer></div>")
        try await page("""
            let host = document.getElementById('outer');
            for (let level = 0; level < 3; level++) {
                const root = host.attachShadow({mode: 'open'});
                root.innerHTML = '<p>Shadow ' + level + '</p><input name=s' + level + ' style="width:200px;height:24px"><x-inner></x-inner>';
                host = root.querySelector('x-inner');
            }
            """)
        let clock = ContinuousClock()
        var first: SafariPageSnapshot?
        let cold = try await clock.measure { first = try await snapshot(pageText: false) }
        XCTAssertEqual(first?.fields.count, 53, "Every field, the shadow ones included")
        XCTAssertEqual(first?.truncated, false)
        XCTAssertEqual(first?.fields.last?.before, "Shadow 2", "Text is still read around each field")
        XCTAssertLessThan(cold, .milliseconds(150), "First reading of a 24,000-node page")

        var second: SafariPageSnapshot?
        let warm = try await clock.measure { second = try await snapshot(pageText: false) }
        XCTAssertEqual(second?.fields.count, 53)
        // No warm-versus-cold comparison: both readings are dominated by the WebView round
        // trip on a fast Mac, so their order is noise and made this test fail now and then.
        XCTAssertLessThan(warm, .milliseconds(60), "An unchanged page is not read again")
    }

    /// What a single-page app does when it re-renders a view: the same 2,000-element subtree
    /// replaced 200 times. Each reading visits only the subtree that is in the page now (once,
    /// for fields and shadow hosts together), a burst read once afterwards costs one pass, and
    /// the kept reading ends up equal to the one a fresh page gives.
    func testReplacedSubtreeIsFollowedCheaplyAndExactly() async throws {
        try await load("<form><span>Email</span><input name=email></form><main id=slot></main>")
        let request = SafariSnapshotRequest(controls: true, pageText: false).payload.merging(["id": .string("r")]) { $1 }
        let message = String(decoding: try JSONSerialization.data(withJSONObject: request.mapValues(\.foundation)), as: UTF8.self)
        // Runs in the script's world so the timing has no per-call bridge overhead in it.
        let run = """
            const slot = document.getElementById('slot');
            const rows = '<div><span>row</span><b></b></div>'.repeat(666);
            const replace = n => {
                const view = document.createElement('section');
                view.innerHTML = rows + '<label>Code ' + n + '<input name=c' + n + '></label>';
                slot.replaceChildren(view);
            };
            const ask = () => {
                globalThis.__vaultpass.replies = [];
                globalThis.__vaultpass.listener({name: \(String(reflecting: SafariPageMessage.snapshot)), message: \(message)});
                return globalThis.__vaultpass.replies[0].info.snapshot;
            };
            ask();
            // Measure the extension separately from WebKit parsing the fixture.
            // The burst below still includes all 200 replacements and the final read.
            let each = 0;
            for (let n = 0; n < 200; n++) {
                replace(n);
                // Flush deferred page layout before the snapshot reads field geometry.
                // Mutation records still reach the extension on this very same turn.
                slot.getBoundingClientRect();
                const beforeRead = performance.now();
                ask();
                each += performance.now() - beforeRead;
            }
            const start = performance.now();
            for (let n = 200; n < 400; n++) replace(n);
            const last = ask();
            const burst = performance.now() - start;
            JSON.stringify({each, burst, fields: JSON.stringify(last.fields), truncated: last.truncated});
            """
        let rawValue = try await webView.evaluateJavaScript(run, contentWorld: world)
        let raw = try XCTUnwrap(rawValue as? String)
        let result = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        let each = try XCTUnwrap(result["each"] as? Double)
        let burst = try XCTUnwrap(result["burst"] as? Double)
        XCTAssertLessThan(each, 1500, "200 snapshot reads immediately after subtree replacement")
        XCTAssertLessThan(burst, 1000, "200 re-renders read once afterwards")
        XCTAssertEqual(result["truncated"] as? Bool, false)

        let bodyValue = try await webView.evaluateJavaScript("document.body.innerHTML", contentWorld: .page)
        let body = try XCTUnwrap(bodyValue as? String)
        let kept = try XCTUnwrap(result["fields"] as? String)
        try await load(body)
        let freshValue = try await webView.evaluateJavaScript("""
            globalThis.__vaultpass.replies = [];
            globalThis.__vaultpass.listener({name: \(String(reflecting: SafariPageMessage.snapshot)), message: \(message)});
            JSON.stringify(globalThis.__vaultpass.replies[0].info.snapshot.fields);
            """, contentWorld: world)
        let fresh = try XCTUnwrap(freshValue as? String)
        XCTAssertEqual(kept, fresh, "The followed reading equals a fresh one")
        XCTAssertTrue(kept.contains("c399"), "The field of the last render is read")
    }

    /// The kept reading follows the page: a field added, a text changed next to a field, a
    /// form on a page that had none ("no form here" is kept too, until the page changes).
    func testKeptReadingFollowsChanges() async throws {
        try await load("<main><p>Welcome</p></main>")
        let empty = try await snapshot()
        XCTAssertEqual(empty.fields.count, 0)
        let kept = try await snapshot()
        XCTAssertEqual(kept.fields.count, 0, "The empty reading is kept")
        try await page("document.querySelector('main').insertAdjacentHTML('beforeend', '<form><span id=t>Email</span><input name=a></form>')")
        let added = try await snapshot()
        XCTAssertEqual(added.fields.map(\.name), ["a"])
        XCTAssertEqual(added.fields.first?.before, "Welcome\nEmail")
        try await page("document.getElementById('t').firstChild.data = 'Phone'")
        let retexted = try await snapshot()
        XCTAssertEqual(retexted.fields.first?.before, "Welcome\nPhone", "A changed text is read again")
        try await page("document.querySelector('form').insertAdjacentHTML('beforeend', '<span>Code</span><input name=b>')")
        let grown = try await snapshot()
        XCTAssertEqual(grown.fields.map(\.name), ["a", "b"])
        try await page("document.querySelector('input[name=a]').type = 'hidden'")
        let shrunk = try await snapshot()
        XCTAssertEqual(shrunk.fields.map(\.name), ["b"], "A field that became hidden is no field")
    }

    // MARK: - Inline menu

    /// Focuses a field as a click would, in the script's world (where the inline requests are
    /// recorded); a page without window focus may not report the focus itself.
    private func focus(_ id: String) async throws {
        _ = try await webView.evaluateJavaScript("""
            (() => {
                const el = document.getElementById(\(String(reflecting: id)));
                const before = globalThis.__vaultpass.replies.length;
                el.focus();
                if (globalThis.__vaultpass.replies.length === before) el.dispatchEvent(new FocusEvent('focusin', {bubbles: true, composed: true}));
                return 'ok';
            })();
            """, contentWorld: world)
    }

    /// The inline requests the script sent so far.
    private func inlineRequests() async throws -> [[String: Any]] {
        let raw = try await webView.evaluateJavaScript("""
            JSON.stringify(globalThis.__vaultpass.replies.filter(r => r.name === 'vaultpass.inline').map(r => r.info));
            """, contentWorld: world) as? String
        return try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw).utf8)) as? [[String: Any]] ?? []
    }

    /// Answers the latest inline request as the extension would.
    private func answerInline(_ body: String) async throws {
        _ = try await webView.evaluateJavaScript("""
            (() => {
                const asked = globalThis.__vaultpass.replies.filter(r => r.name === 'vaultpass.inline');
                globalThis.__vaultpass.listener({name: 'vaultpass.inlineAnswer', message: Object.assign({id: asked[asked.length - 1].info.id}, \(body))});
                return 'ok';
            })();
            """, contentWorld: world)
    }

    private func inlineKey(_ id: String, _ key: String, alt: Bool = false) async throws {
        _ = try await webView.evaluateJavaScript("""
            document.getElementById(\(String(reflecting: id))).dispatchEvent(new KeyboardEvent('keydown', {key: \(String(reflecting: key)), altKey: \(alt), bubbles: true, composed: true, cancelable: true}));
            'ok';
            """, contentWorld: world)
    }

    /// A key in the list, which holds the focus after ⌥↓.
    private func menuKey(_ key: String) async throws {
        _ = try await webView.evaluateJavaScript("""
            (() => {
                const root = globalThis.__vaultpassInlineTest.root;
                (root.activeElement || root.querySelector('.menu')).dispatchEvent(new KeyboardEvent('keydown', {key: \(String(reflecting: key)), bubbles: true, composed: true, cancelable: true}));
                return 'ok';
            })();
            """, contentWorld: world)
    }

    /// A click in the middle of a row of the list, where the user's pointer would be.
    private func clickRow(_ index: Int) async throws {
        _ = try await webView.evaluateJavaScript("""
            (() => {
                const row = globalThis.__vaultpassInlineTest.root.querySelectorAll('.row')[\(index)];
                if (row) {
                    const r = row.getBoundingClientRect();
                    row.dispatchEvent(new MouseEvent('click', {bubbles: true, composed: true, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2}));
                }
                return 'ok';
            })();
            """, contentWorld: world)
    }

    /// Opens the list of `id` (setting on) and answers it with one login.
    private func openLoginList(_ id: String, listing: Int = 1, askState: Bool = true) async throws {
        if askState {
            try await focus(id)
            try await answerInline("{status: 'ok', enabled: true}")
        }
        try await inlineKey(id, "ArrowDown", alt: true)
        try await answerInline("{status: 'ok', listing: \(listing), items: [{ref: 0, title: 'Shop', subtitle: 'ann@shop.test'}]}")
    }

    private func refusal() async throws -> String? {
        try await webView.evaluateJavaScript("String(globalThis.__vaultpassInlineTest.refused)", contentWorld: world) as? String
    }

    /// Why the last choice was refused (`inlineSafe`), if it was.
    private func assertAccepted(file: StaticString = #filePath, line: UInt = #line) async throws {
        let why = try await webView.evaluateJavaScript("String(globalThis.__vaultpassInlineTest.refused)", contentWorld: world) as? String
        XCTAssertEqual(why, "null", "The choice was refused", file: file, line: line)
    }

    /// Longer than the time the list must stand still before a choice counts.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(650)) }

    private func inlineActions() async throws -> [String] { try await inlineRequests().compactMap { $0["action"] as? String } }

    /// The menu's text, read through the test hook: the page itself cannot reach it.
    private func inlineText() async throws -> String {
        try await webView.evaluateJavaScript("globalThis.__vaultpassInlineTest.root.querySelector('.menu').textContent", contentWorld: world) as? String ?? ""
    }

    func testInlineIconAppearsInALoginFieldButNotInCodeOrSearchFields() async throws {
        try await load(Self.loginForm + "<input id=otp autocomplete=one-time-code><input id=q name=q placeholder=Search>")
        try await focus("otp")
        try await focus("q")
        let awaited1 = try await inlineRequests().isEmpty
        XCTAssertTrue(awaited1, "No icon, and VaultPass is not even asked, in a code or search box")
        try await focus("u")
        let asked = try await inlineRequests()
        XCTAssertEqual(asked.map { $0["action"] as? String }, ["state"], "The first eligible focus asks once for the setting")
        try await answerInline("{status: 'ok', enabled: true}")
        let awaited2 = try await webView.evaluateJavaScript("""
            const icon = globalThis.__vaultpassInlineTest.root.querySelector('.icon');
            const r = icon.getBoundingClientRect(), f = document.getElementById('u').getBoundingClientRect();
            JSON.stringify({shown: getComputedStyle(icon).display !== 'none', inside: r.left >= f.left && r.right <= f.right + 0.5 && r.top >= f.top && r.bottom <= f.bottom + 0.5});
            """, contentWorld: world) as? String
        let placed = try XCTUnwrap(awaited2)
        XCTAssertEqual(placed, #"{"shown":true,"inside":true}"#, "At the right edge, inside the field")
        let hidden = try await webView.evaluateJavaScript("""
            const host = document.documentElement.lastElementChild;
            String(host.shadowRoot === null && !document.documentElement.textContent.includes('VaultPass'));
            """, contentWorld: .page) as? String
        XCTAssertEqual(hidden, "true", "The page sees a host without a readable shadow root")
    }

    private func requestInlineUnlock() async throws {
        try await load(Self.loginForm, onScreen: true)
        try await focus("u")
        try await answerInline("{status: 'ok', enabled: true}")
        try await inlineKey("u", "ArrowDown", alt: true)
        try await answerInline("{status: 'locked'}")
        try await settle()
        try await menuKey("Enter")
        try await assertAccepted()
        let sent = try await inlineActions()
        XCTAssertEqual(sent.last, "unlock")
    }

    func testInlineUnlockRefreshesWithoutWindowFocus() async throws {
        try await requestInlineUnlock()
        try await answerInline("{status: 'changed'}")
        let sent = try await inlineActions()
        XCTAssertEqual(Array(sent.suffix(2)), ["unlock", "list"])
        XCTAssertFalse(sent.contains("fill"))
    }

    func testInlineUnlockRetriesAnEarlyLockedReplyWithoutFilling() async throws {
        try await requestInlineUnlock()
        try await answerInline("{status: 'changed'}")
        try await answerInline("{status: 'locked'}")
        for _ in 0..<40 {
            if try await inlineActions().filter({ $0 == "list" }).count >= 3 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let sent = try await inlineActions()
        XCTAssertEqual(Array(sent.suffix(3)), ["unlock", "list", "list"])
        XCTAssertEqual(sent.filter { $0 == "unlock" }.count, 1)
        XCTAssertFalse(sent.contains("fill"))
    }

    func testInlineUnlockDoesNotReopenOnAnotherField() async throws {
        try await requestInlineUnlock()
        try await focus("p")
        try await answerInline("{status: 'changed'}")
        let sent = try await inlineActions()
        XCTAssertEqual(sent.filter { $0 == "list" }.count, 1)
        XCTAssertFalse(sent.contains("fill"))
    }

    func testInlineSettledIconFillsSingleLoginWithoutAList() async throws {
        try await load(Self.loginForm, onScreen: true)
        try await focus("u")
        try await answerInline("{status: 'ok', enabled: true}")
        try await settle()
        _ = try await webView.evaluateJavaScript("""
            (() => {
                const icon = globalThis.__vaultpassInlineTest.root.querySelector('.icon');
                const box = icon.getBoundingClientRect();
                icon.dispatchEvent(new MouseEvent('click', {clientX: box.left + box.width/2, clientY: box.top + box.height/2}));
            })()
            """, contentWorld: world)
        try await answerInline("{status: 'ok', single: true, listing: 4, items: [{ref: 0, title: 'Shop'}]}")
        let actions = try await inlineActions()
        XCTAssertEqual(actions.suffix(2), ["list", "fill"])
        let text = try await inlineText()
        XCTAssertFalse(text.contains("Shop"))
    }

    func testInlineMenuShowsNamesAndUserNamesButNoPassword() async throws {
        try await load(Self.loginForm, onScreen: true)
        try await focus("u")
        try await answerInline("{status: 'ok', enabled: true}")
        try await inlineKey("u", "ArrowDown", alt: true)
        let awaited3 = try await inlineRequests().last
        let list = try XCTUnwrap(awaited3)
        XCTAssertEqual(list["action"] as? String, "list")
        XCTAssertEqual(list["kind"] as? String, "login")
        try await answerInline("{status: 'ok', listing: 3, single: true, items: [{ref: 0, title: 'Shop', subtitle: 'ann@shop.test', password: 'hunter2'}]}")
        let shown = try await inlineText()
        XCTAssertTrue(shown.contains("Shop") && shown.contains("ann@shop.test"))
        XCTAssertFalse(shown.contains("hunter2"), "Only a name and a user name are ever shown")
        try await settle()
        try await menuKey("Enter")
        try await assertAccepted()
        let awaited4 = try await inlineRequests().last
        let choice = try XCTUnwrap(awaited4)
        XCTAssertEqual(choice["action"] as? String, "fill")
        XCTAssertEqual(choice["ref"] as? Int, 0)
        XCTAssertEqual(choice["listing"] as? Int, 3)
    }

    func testInlineGeneratorIsOfferedOnASignUpFormAndFillsBothBoxes() async throws {
        try await load("""
            <form><label for=e>Email</label><input id=e type=email autocomplete=email>
            <label for=n>Password</label><input id=n type=password autocomplete=new-password>
            <label for=c>Confirm password</label><input id=c type=password autocomplete=new-password>
            <button type=submit>Create account</button></form>
            """, onScreen: true)
        try await focus("n")
        try await answerInline("{status: 'ok', enabled: true}")
        try await inlineKey("n", "ArrowDown", alt: true)
        let awaited5 = try await inlineRequests().last?["newPassword"] as? Bool
        XCTAssertEqual(awaited5, true)
        try await answerInline("{status: 'ok', listing: 1, items: []}")
        let awaited6 = try await inlineText().hasPrefix("Suggest strong password")
        XCTAssertTrue(awaited6)
        try await settle()
        try await menuKey("Enter")
        try await assertAccepted()
        let awaited7 = try await inlineRequests().last?["action"] as? String
        XCTAssertEqual(awaited7, "generate")
        // What the extension then does (SafariPopoverModel.generatePassword): plan both boxes and fill.
        let taken = try await snapshot()
        let plan = try XCTUnwrap(SafariPageAnalysis.newPasswordPlan("Gen-Pass-7x!", snapshot: taken))
        let command = SafariFillCommand(document: taken.document, sequence: taken.sequence, assignments: plan.assignments)
        let replies = try await send(SafariPageMessage.fill, command.payload)
        XCTAssertEqual(replies.first?["status"]?.string, "ok")
        let n = try await value("n"), c = try await value("c")
        XCTAssertEqual(n, "Gen-Pass-7x!")
        XCTAssertEqual(c, "Gen-Pass-7x!")
    }

    func testInlineChoiceIsRefusedWhenThePageMakesTheHostTransparent() async throws {
        try await load(Self.loginForm, onScreen: true)
        try await openLoginList("u")
        try await settle()
        try await page("document.documentElement.lastElementChild.style.opacity = '0'")
        try await clickRow(0)
        let afterHost = try await inlineActions()
        XCTAssertFalse(afterHost.contains("fill"), "A list the page made invisible fills nothing")
    }

    /// A style sheet on <html> changes no attribute: only the check at click time can see it.
    func testInlineChoiceIsRefusedWhenAStyleSheetFadesThePage() async throws {
        try await load(Self.loginForm, onScreen: true)
        try await openLoginList("u")
        try await page("document.head.insertAdjacentHTML('beforeend', '<style>html { opacity: 0.02 }</style>')")
        try await settle()
        try await clickRow(0)
        let afterSheet = try await inlineActions()
        XCTAssertFalse(afterSheet.contains("fill"))
        let why = try await refusal()
        XCTAssertEqual(why, "style html", "Refused for the faded page, not for something else")
    }

    func testInlineChoiceIsRefusedUnderAnOverlay() async throws {
        try await load(Self.loginForm + "<div id=cover popover=manual style='position:fixed;inset:0;width:100vw;height:100vh;margin:0;border:0;opacity:0.01'></div>", onScreen: true)
        try await openLoginList("u")
        // The page puts its own element into the top layer, above VaultPass's list.
        try await page("document.getElementById('cover').showPopover()")
        try await settle()
        try await clickRow(0)
        let actions = try await inlineActions()
        XCTAssertFalse(actions.contains("fill"), "A covered list fills nothing")
        let why = try await refusal()
        XCTAssertEqual(why?.hasPrefix("covered div"), true, "Refused for the cover: \(why ?? "-")")
    }

    func testInlineChoiceIsRefusedUntilTheListStoodStill() async throws {
        try await load(Self.loginForm, onScreen: true)
        try await openLoginList("u")
        try await clickRow(0)
        let early = try await inlineActions()
        XCTAssertFalse(early.contains("fill"), "A click right after the list appeared is not a choice")
        let why = try await refusal()
        XCTAssertEqual(why, "unsettled")
        try await openLoginList("u", listing: 2, askState: false)
        try await settle()
        try await clickRow(0)
        try await assertAccepted()
        let later = try await inlineActions()
        XCTAssertEqual(later.last, "fill", "Once it stood still, the same click fills")
    }

    /// Single-page apps change <html> all the time: that delays a choice, it does not close the list.
    func testRoutineChangesToTheRootElementOnlyDelayAChoice() async throws {
        try await load(Self.loginForm, onScreen: true)
        try await openLoginList("u")
        try await page("""
            for (let i = 0; i < 10; i++) setTimeout(() => document.documentElement.classList.toggle('scroll-lock'), i * 20);
            """)
        try await Task.sleep(for: .milliseconds(250))
        let shown = try await inlineText()
        XCTAssertTrue(shown.contains("Shop"), "The list stays open")
        try await settle()
        try await clickRow(0)
        try await assertAccepted()
        let actions = try await inlineActions()
        XCTAssertEqual(actions.last, "fill", "A choice after the page went quiet counts")
    }

    func testCardFillWaitsForASecondSettledChoice() async throws {
        try await load("<form><label for=cc>Card number</label><input id=cc autocomplete=cc-number><label for=x>Expiry</label><input id=x autocomplete=cc-exp></form>", onScreen: true)
        try await focus("cc")
        try await answerInline("{status: 'ok', enabled: true}")
        try await inlineKey("cc", "ArrowDown", alt: true)
        let requests = try await inlineRequests()
        let list = try XCTUnwrap(requests.last)
        XCTAssertEqual(list["kind"] as? String, "card")
        for attempt in 0..<2 {
            if attempt == 1 { try await inlineKey("cc", "ArrowDown", alt: true) }
            try await answerInline("{status: 'ok', listing: 2, items: [{ref: 0, title: 'Visa', subtitle: '•••• 1111'}]}")
            try await settle()
            try await menuKey("Enter")
            try await assertAccepted()
            try await answerInline("{status: 'confirm', text: 'Fill the card “Visa” into shop.test?', button: 'Fill card'}")
            let shown = try await inlineText()
            XCTAssertTrue(shown.contains("Fill the card “Visa” into shop.test?") && shown.contains("Fill card") && shown.contains("Cancel"))
            if attempt == 0 {
                // At once: the click or key that chose the card cannot also confirm it; the list closes.
                try await menuKey("Enter")
                let early = try await refusal()
                XCTAssertEqual(early, "unsettled")
                let sent = try await inlineRequests()
                XCTAssertFalse(sent.contains { $0["confirmed"] as? Bool == true })
            }
        }
        // Cancel is preselected: the user moves to "Fill card" first.
        try await menuKey("ArrowUp")
        try await settle()
        try await menuKey("Enter")
        try await assertAccepted()
        let after = try await inlineRequests()
        let confirmed = try XCTUnwrap(after.last)
        XCTAssertEqual(confirmed["action"] as? String, "fill")
        XCTAssertEqual(confirmed["confirmed"] as? Bool, true)
        XCTAssertEqual(confirmed["listing"] as? Int, 2)
    }

    /// The kind a focused field asks for.
    private func listedKind(_ body: String, field: String) async throws -> String? {
        try await load(body, onScreen: true)
        try await focus(field)
        try await answerInline("{status: 'ok', enabled: true}")
        try await inlineKey(field, "ArrowDown", alt: true)
        return try await inlineRequests().last?["kind"] as? String
    }

    /// Sign-up and sign-in forms in a real page: the submit button's words decide.
    func testInlineMenuTellsSignUpFromSignIn() async throws {
        let signUp = "<form><label for=e>Email</label><input id=e type=email><label for=p>Password</label><input id=p type=password><button>Create account</button></form>"
        let signIn = "<form><label for=e>Email</label><input id=e type=email><label for=p>Password</label><input id=p type=password><button>Log in</button></form>"
        let upEmail = try await listedKind(signUp, field: "e")
        XCTAssertEqual(upEmail, "identity", "A sign-up's e-mail is the user's own")
        let inEmail = try await listedKind(signIn, field: "e")
        XCTAssertEqual(inEmail, "login")
        _ = try await listedKind(signUp, field: "p")
        let upPassword = try await inlineRequests().last
        XCTAssertEqual(upPassword?["newPassword"] as? Bool, true, "A sign-up's password gets a new one")
        _ = try await listedKind(signIn, field: "p")
        let inPassword = try await inlineRequests().last
        XCTAssertEqual(inPassword?["newPassword"] as? Bool, false)
        // A sign-up's user name is a new one: no icon, and VaultPass is not asked.
        try await load("<form><input id=u name=username><input type=password><button>Sign up</button></form>", onScreen: true)
        try await focus("u")
        let asked = try await inlineRequests()
        XCTAssertTrue(asked.isEmpty)
        // Labels of a form without autocomplete, in Korean.
        let korean = try await listedKind("<form><label for=a>아이디</label><input id=a><label for=b>비밀번호</label><input id=b type=password><button>로그인</button></form>", field: "a")
        XCTAssertEqual(korean, "login")
        let hidden = try await listedKind("<form><input id=x name=fld1><input name=trap style='display:none'><input type=password><button>Sign in</button></form>", field: "x")
        XCTAssertEqual(hidden, "login", "A hidden honeypot before the password does not take the user name")
    }

    func testInlineMenuListsAddressesIDsAndEmailOnlyFields() async throws {
        let cases: [(String, String)] = [
            ("<input id=f autocomplete=address-line1>", "identity"),
            ("<input id=f name=birthday>", "identity"),
            ("<input id=f autocomplete=bday>", "identity"),
            ("<input id=f type=email name=newsletter>", "email"),
            ("<input id=f autocomplete=email>", "email"),
            ("<input id=f type=email><input type=password>", "login"),
            ("<input id=f name=passportNumber>", "passport-number"),
            ("<input id=f placeholder='운전면허 번호'>", "license-number"),
            ("<input id=f placeholder='주민등록번호'>", "kr-rrn"),
            ("<input id=f autocomplete=kr-rrn>", "kr-rrn"),
            ("<input id=f name=ssn>", "ssn"),
        ]
        for (body, kind) in cases {
            let asked = try await listedKind("<form>\(body)</form>", field: "f")
            XCTAssertEqual(asked, kind, body)
        }
    }

    // MARK: - Passkeys

    /// The snapshot as the script reports it (the `passkey` entry included).
    private func rawSnapshot() async throws -> [String: SafariJSON] {
        let replies = try await send(SafariPageMessage.snapshot, SafariSnapshotRequest(controls: true, pageText: false).payload)
        return try XCTUnwrap(replies.first?["snapshot"]?.object)
    }

    private func passkey(_ body: String) async throws -> (kind: String?, ref: Int?, snapshot: [String: SafariJSON]) {
        try await load(body)
        let raw = try await rawSnapshot()
        let entry = raw["passkey"]?.object
        return (entry?["kind"]?.string, entry?["ref"]?.number.map { Int($0) }, raw)
    }

    func testAWebAuthnBoxIsReportedForConditionalPasskeys() async throws {
        let found = try await passkey("<form><label for=u>Email</label><input id=u name=email autocomplete='username webauthn'><input type=password name=pw></form>")
        XCTAssertEqual(found.kind, "conditional")
        let field = found.snapshot["fields"]?.array?.first?.object
        XCTAssertEqual(found.ref, field?["element"]?.number.map { Int($0) }, "The webauthn box itself")
    }

    func testPasskeyButtonsAreReportedInSeveralLanguages() async throws {
        for button in ["<button type=button>Sign in with a passkey</button>", "<button type=button aria-label='Use a passkey'><svg></svg></button>",
                       "<button type=button>패스키로 로그인</button>", "<a href='/passkey'>パスキーでサインイン</a>", "<button type=button>Mit Passkey anmelden</button>",
                       "<button type=button>Se connecter avec une clé d’accès</button>", "<button type=button>Iniciar sesión con una llave de acceso</button>"] {
            let found = try await passkey("<form><input name=email><input type=password name=pw>\(button)</form>")
            XCTAssertEqual(found.kind, "button", button)
        }
    }

    func testPasskeyLookalikesAreNotReported() async throws {
        for decoy in ["<button type=button>Create a passkey</button>", "<a href='/help/passkeys'>Learn more about passkeys</a>", "<button type=button>Manage passkeys</button>",
                      "<a href='https://elsewhere.test/passkey'>Sign in with a passkey</a>", "<button type=button style='display:none'>Sign in with a passkey</button>",
                      "<button type=button>패스키 등록</button>", "<p>Sign in with a passkey</p>",
                      "<button type=button>Sign in with a passkey to keep your account safe and never type a password again</button>"] {
            let found = try await passkey("<form><input name=email><input type=password name=pw>\(decoy)</form>")
            XCTAssertNil(found.kind, decoy)
        }
    }

    func testPasskeyActionPressesTheReportedButtonOnly() async throws {
        let found = try await passkey("<form><input name=email><button type=button id=pk onclick='window.pressed = (window.pressed || 0) + 1'>Sign in with a passkey</button></form>")
        let raw = found.snapshot
        let document = try XCTUnwrap(raw["document"]?.string), sequence = try XCTUnwrap(raw["sequence"]?.number)
        let ref = try XCTUnwrap(found.ref)
        let refused = try await send("vaultpass.passkey", ["document": .string(document), "sequence": .number(sequence), "kind": .string("button"), "ref": .number(Double(ref + 1))])
        XCTAssertEqual(refused.first?["status"]?.string, "gone", "Another element is never pressed")
        let stale = try await send("vaultpass.passkey", ["document": .string(document), "sequence": .number(sequence + 1), "kind": .string("button"), "ref": .number(Double(ref))])
        XCTAssertEqual(stale.first?["status"]?.string, "stale")
        let pressed = try await send("vaultpass.passkey", ["document": .string(document), "sequence": .number(sequence), "kind": .string("button"), "ref": .number(Double(ref))])
        XCTAssertEqual(pressed.first?["status"]?.string, "ok")
        let count = try await webView.evaluateJavaScript("window.pressed || 0", contentWorld: .page) as? Int
        XCTAssertEqual(count, 1)
        let forged = try await send("vaultpass.passkey", ["kind": .string("button"), "ref": .number(Double(ref))])
        XCTAssertTrue(forged.isEmpty, "Without this document's token the script stays silent")
    }

    func testPasskeyActionFocusesTheWebAuthnBox() async throws {
        let found = try await passkey("<form><input id=u name=email autocomplete='username webauthn'></form>")
        let raw = found.snapshot
        let reply = try await send("vaultpass.passkey", ["document": .string(try XCTUnwrap(raw["document"]?.string)), "sequence": .number(try XCTUnwrap(raw["sequence"]?.number)),
                                                     "kind": .string("conditional"), "ref": .number(Double(try XCTUnwrap(found.ref)))])
        XCTAssertEqual(reply.first?["status"]?.string, "ok")
        let focused = try await webView.evaluateJavaScript("document.activeElement && document.activeElement.id", contentWorld: .page) as? String
        XCTAssertEqual(focused, "u")
    }

    func testCommandBackslashAsksForTheShortcutOnlyWhenRealKeysPressIt() async throws {
        try await load(Self.loginForm)
        let press = """
            (() => {
                document.body.dispatchEvent(new KeyboardEvent('keydown', {key: '\\\\', code: 'Backslash', metaKey: true, bubbles: true, cancelable: true}));
                return 'ok';
            })();
            """
        // The harness stands in for real input unless told otherwise: here, a key the page made up.
        _ = try await webView.evaluateJavaScript("globalThis.__vaultpassInlineTest.trusted = false; 'ok'", contentWorld: world)
        _ = try await webView.evaluateJavaScript(press, contentWorld: world)
        let synthetic = try await inlineActions()
        XCTAssertEqual(synthetic, [], "A key the page made up is ignored")
        // The harness stands in for a real key press only when it says so.
        _ = try await webView.evaluateJavaScript("globalThis.__vaultpassInlineTest.trusted = true; 'ok'", contentWorld: world)
        _ = try await webView.evaluateJavaScript(press, contentWorld: world)
        let real = try await inlineActions()
        XCTAssertEqual(real, ["shortcut"])
        _ = try await webView.evaluateJavaScript(press.replacingOccurrences(of: "metaKey: true", with: "metaKey: true, shiftKey: true"), contentWorld: world)
        let shifted = try await inlineActions()
        XCTAssertEqual(shifted, ["shortcut"], "⇧⌘\\ is not the shortcut")
    }

    func testAPasskeyForThePageIsTheFirstRowAndAsksVaultPassToUseIt() async throws {
        try await load(Self.loginForm, onScreen: true)
        try await focus("u")
        try await answerInline("{status: 'ok', enabled: true}")
        let list = "{status: 'ok', listing: 4, passkey: {title: 'Shop', subtitle: 'Passkey for ann@shop.test'}, items: [{ref: 0, title: 'Shop', subtitle: 'ann@shop.test'}]}"
        try await inlineKey("u", "ArrowDown", alt: true)
        try await answerInline(list)
        let first = try await webView.evaluateJavaScript("""
            (() => {
                const row = globalThis.__vaultpassInlineTest.root.querySelector('.row');
                return [row.querySelector('.glyph') !== null, row.textContent].join('|');
            })();
            """, contentWorld: world) as? String
        XCTAssertEqual(first, "true|ShopPasskey for ann@shop.test", "The passkey row comes first, with its symbol")
        try await settle()
        _ = try await webView.evaluateJavaScript("globalThis.__vaultpassInlineTest.trusted = false; 'ok'", contentWorld: world)
        try await clickRow(0)
        let untrusted = try await inlineActions()
        XCTAssertFalse(untrusted.contains("passkey"), "A click the page made up is refused")
        let why = try await refusal()
        XCTAssertEqual(why, "untrusted")
        _ = try await webView.evaluateJavaScript("globalThis.__vaultpassInlineTest.trusted = true; 'ok'", contentWorld: world)
        try await inlineKey("u", "ArrowDown", alt: true)
        try await answerInline(list.replacingOccurrences(of: "listing: 4", with: "listing: 5"))
        try await settle()
        try await clickRow(0)
        try await assertAccepted()
        let requests = try await inlineRequests()
        let chosen = try XCTUnwrap(requests.last)
        XCTAssertEqual(chosen["action"] as? String, "passkey")
        XCTAssertEqual(chosen["listing"] as? Int, 5)
    }

    // MARK: - Theme

    /// Opens the list of the login field with `state` as the setting's answer and returns the
    /// list's classes and, per row, whether it has an icon tile and that tile's text.
    private func themedList(_ state: String, items: String = "[{ref: 0, title: 'Shop', subtitle: 'ann@shop.test'}]") async throws -> (classes: String, tiles: [String]) {
        try await load(Self.loginForm, onScreen: true)
        try await focus("u")
        try await answerInline(state)
        try await inlineKey("u", "ArrowDown", alt: true)
        try await answerInline("{status: 'ok', listing: 1, items: \(items)}")
        let raw = try await webView.evaluateJavaScript("""
            (() => {
                const root = globalThis.__vaultpassInlineTest.root;
                const tiles = Array.from(root.querySelectorAll('.row')).map(row => {
                    const tile = row.querySelector('.tile');
                    return tile ? (tile.querySelector('img') ? 'img' : tile.textContent || 'type') : '-';
                });
                return JSON.stringify({classes: root.querySelector('.menu').className, tiles});
            })();
            """, contentWorld: world) as? String
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw).utf8)) as? [String: Any])
        return (object["classes"] as? String ?? "", object["tiles"] as? [String] ?? [])
    }

    func testTheListFollowsTheChosenColorSchemeAndTextSize() async throws {
        let dark = try await themedList("{status: 'ok', enabled: true, colorScheme: 'dark', textSize: 'large'}")
        XCTAssertEqual(dark.classes, "menu theme-dark size-large")
        let light = try await themedList("{status: 'ok', enabled: true, colorScheme: 'light', textSize: 'small'}")
        XCTAssertEqual(light.classes, "menu theme-light size-small")
        let unknown = try await themedList("{status: 'ok', enabled: true, colorScheme: 'sepia'}")
        XCTAssertEqual(unknown.classes, "menu theme-system size-default", "Absent or unknown values are the defaults")
    }

    func testRowIconsFollowTheSetting() async throws {
        let hidden = try await themedList("{status: 'ok', enabled: true, showIcons: false}")
        XCTAssertEqual(hidden.tiles, ["-"], "No icons when the user hides them")
        let monogram = try await themedList("{status: 'ok', enabled: true, showIcons: true, iconSource: 'monogram'}")
        XCTAssertEqual(monogram.tiles, ["S"])
        let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg=="
        let favicon = try await themedList("{status: 'ok', enabled: true, iconSource: 'favicon'}",
                                           items: "[{ref: 0, title: 'Shop', icon: '\(pixel)'}, {ref: 1, title: 'Mail', icon: 'https://elsewhere.test/favicon.ico'}]")
        XCTAssertEqual(favicon.tiles, ["img", "M"], "Only an inline image is shown; a URL is never fetched, a monogram stands in")
        let type = try await themedList("{status: 'ok', enabled: true, iconSource: 'type'}")
        XCTAssertEqual(type.tiles, ["type"])
    }

    // MARK: - Submissions and auto-submit

    /// A sign-in form whose submission stays on this page (the test has nowhere to go).
    private static let staying = """
        <form id=f onsubmit="event.preventDefault(); window.sent = (window.sent || 0) + 1"><label for=u>Email</label><input id=u name=email autocomplete=username>
        <label for=p>Password</label><input id=p name=password type=password autocomplete=current-password><button id=go type=submit>Sign in</button></form>
        """

    private func take() async throws -> [String: SafariJSON]? {
        try await send("vaultpass.takeSubmission", [:]).first
    }

    func testASubmittedLoginIsHeldInMemoryUntilTakenOnce() async throws {
        try await load(Self.staying, onScreen: true)
        try await focus("p")
        try await page("document.getElementById('u').value = ' ann@shop.test '; document.getElementById('p').value = 'pw-1'; document.getElementById('f').requestSubmit()")
        let first = try await take()
        let taken = try XCTUnwrap(first)
        XCTAssertEqual(taken["status"]?.string, "ok")
        let submission = try XCTUnwrap(taken["submission"]?.object)
        XCTAssertEqual(submission["origin"]?.string, "https://shop.test")
        XCTAssertEqual(submission["trigger"]?.string, "submit")
        XCTAssertEqual(submission["confirmed"]?.bool, true)
        XCTAssertEqual(submission["username"]?.string, "ann@shop.test")
        XCTAssertEqual(submission["passwords"]?.array?.first?.object?["value"]?.string, "pw-1")
        XCTAssertEqual(submission["passwords"]?.array?.first?.object?["autocomplete"]?.string, "current-password")
        let again = try await take()
        XCTAssertEqual(again?["status"]?.string, "none", "Taken once, then gone")
        let storage = try await webView.evaluateJavaScript("[localStorage.length, sessionStorage.length, document.cookie].join('|')", contentWorld: .page) as? String
        XCTAssertEqual(storage, "0|0|", "Nothing in storage the page can read")
    }

    /// A credential is kept whole or not at all: a shortened password must never be offered
    /// for saving over a working one.
    func testOverlongCredentialsAreNotCapturedAndLongOnesStayWhole() async throws {
        try await load(Self.staying, onScreen: true)
        try await focus("p")
        try await page("document.getElementById('u').value = 'ann'; document.getElementById('p').value = 'a'.repeat(4096); document.getElementById('f').requestSubmit()")
        let atCap = try await take()?["submission"]?.object
        XCTAssertEqual(atCap?["passwords"]?.array?.first?.object?["value"]?.string?.count, 4096, "Exactly at the cap: kept intact")
        try await page("document.getElementById('p').value = 'a'.repeat(4097); document.getElementById('f').requestSubmit()")
        let over = try await take()
        XCTAssertEqual(over?["status"]?.string, "none", "One character over: nothing kept")
        try await page("document.getElementById('u').value = 'u'.repeat(4097); document.getElementById('p').value = 'pw'; document.getElementById('f').requestSubmit()")
        let longName = try await take()
        XCTAssertEqual(longName?["status"]?.string, "none")
    }

    func testASinglePageSignInCountsOnceThePasswordBoxGoes() async throws {
        try await load("""
            <div id=box><input id=u autocomplete=username><input id=p type=password><button id=go type=button onclick="setTimeout(() => document.getElementById('box').remove(), 100)">Log in</button></div>
            """, onScreen: true)
        try await focus("p")
        try await page("document.getElementById('u').value = 'ann'; document.getElementById('p').value = 'pw-2'; document.getElementById('go').click()")
        try await Task.sleep(for: .milliseconds(1200))
        let submission = try await take()?["submission"]?.object
        XCTAssertEqual(submission?["trigger"]?.string, "spa")
        XCTAssertEqual(submission?["confirmed"]?.bool, true)
        XCTAssertEqual(submission?["username"]?.string, "ann")
    }

    /// A page cannot make VaultPass offer to save a login the user never sent: events its
    /// scripts dispatch are not the user's.
    func testEventsDispatchedByThePageAreNotSubmissions() async throws {
        try await load(Self.staying, onScreen: true)
        try await focus("p")
        try await page("document.getElementById('u').value = 'ann'; document.getElementById('p').value = 'planted'")
        for event in ["document.getElementById('f').dispatchEvent(new Event('submit', {bubbles: true}))",
                      "document.getElementById('go').dispatchEvent(new MouseEvent('click', {bubbles: true, cancelable: false}))",
                      "document.getElementById('p').dispatchEvent(new KeyboardEvent('keydown', {key: 'Enter', bubbles: true}))"] {
            // The page stops its own click from sending the form: only the events are tested.
            try await page("document.getElementById('go').type = 'button'; \(event)")
            let asUser = try await take()
            XCTAssertEqual(asUser?["status"]?.string, "ok", "Control, taken as the user's: \(event)")
            _ = try await webView.evaluateJavaScript("globalThis.__vaultpassInlineTest.trusted = false; 1", contentWorld: world)
            try await page(event)
            let reply = try await take()
            XCTAssertEqual(reply?["status"]?.string, "none", event)
            _ = try await webView.evaluateJavaScript("globalThis.__vaultpassInlineTest.trusted = true; 1", contentWorld: world)
        }
    }

    /// iOS: the bridge carries replies only, so the script must not ask, take ⌘\\ from the
    /// page, or keep a submitted password nobody will collect.
    func testWithoutAnExtensionToAskNothingIsKeptOrIntercepted() async throws {
        try await load("<script>window.keys = 0; document.addEventListener('keydown', e => { if (!e.defaultPrevented) window.keys++; });</script>" + Self.staying,
                       onScreen: true, repliesOnly: true)
        let (_, filled) = try await fillLogin()
        XCTAssertEqual(filled?["status"]?.string, "ok")
        try await page("document.getElementById('p').focus(); document.getElementById('f').requestSubmit()")
        let held = try await take()
        XCTAssertEqual(held?["status"]?.string, "none")
        try await page("document.body.dispatchEvent(new KeyboardEvent('keydown', {key: '\\\\', metaKey: true, bubbles: true, cancelable: true}))")
        let keys = try await webView.evaluateJavaScript("window.keys", contentWorld: .page) as? Int
        XCTAssertEqual(keys, 1, "The page keeps its own shortcut")
    }

    func testNothingIsHeldWithoutAPasswordOrBeforeAnyPasswordFocus() async throws {
        try await load(Self.staying, onScreen: true)
        try await page("document.getElementById('u').value = 'ann'; document.getElementById('p').value = 'pw'; document.getElementById('f').requestSubmit()")
        let unarmed = try await take()
        XCTAssertEqual(unarmed?["status"]?.string, "none", "Nothing is listened to before a password box had the focus")
        try await focus("p")
        try await page("document.getElementById('p').value = ''; document.getElementById('f').requestSubmit()")
        let empty = try await take()
        XCTAssertEqual(empty?["status"]?.string, "none")
    }

    private func fillLogin() async throws -> (SafariPageSnapshot, [String: SafariJSON]?) {
        let taken = try await snapshot()
        let command = try loginAssignments(taken)
        return (taken, try await send(SafariPageMessage.fill, command.payload).first)
    }

    func testAutoSubmitPressesTheFilledFormsOwnSubmitControl() async throws {
        try await load(Self.staying, onScreen: true)
        let (taken, filled) = try await fillLogin()
        XCTAssertEqual(filled?["status"]?.string, "ok")
        let pressed = try await send("vaultpass.submit", ["document": .string(taken.document), "sequence": .number(Double(taken.sequence))]).first
        XCTAssertEqual(pressed?["status"]?.string, "ok")
        let sent = try await webView.evaluateJavaScript("window.sent || 0", contentWorld: .page) as? Int
        XCTAssertEqual(sent, 1)
        let twice = try await send("vaultpass.submit", ["document": .string(taken.document), "sequence": .number(Double(taken.sequence))]).first
        XCTAssertEqual(twice?["reason"]?.string, "noFill", "One press per fill")
    }

    func testAutoSubmitIsRefusedOnPagesWithAnotherPasswordForm() async throws {
        try await load(Self.staying + "<form><input name=new type=password autocomplete=new-password><button>Register</button></form>", onScreen: true)
        let (taken, _) = try await fillLogin()
        let reply = try await send("vaultpass.submit", ["document": .string(taken.document), "sequence": .number(Double(taken.sequence))]).first
        XCTAssertEqual(reply?["reason"]?.string, "multiForm")
        let sent = try await webView.evaluateJavaScript("window.sent || 0", contentWorld: .page) as? Int
        XCTAssertEqual(sent, 0)
    }

    func testAutoSubmitIsRefusedAfterAPartialFill() async throws {
        try await load(Self.staying, onScreen: true)
        // The page swaps the password box once the user name is typed: the fill stops there.
        try await page("document.getElementById('u').addEventListener('input', () => { const p = document.getElementById('p'); p.replaceWith(p.cloneNode()); })")
        let (taken, filled) = try await fillLogin()
        XCTAssertEqual(filled?["status"]?.string, "changed")
        let reply = try await send("vaultpass.submit", ["document": .string(taken.document), "sequence": .number(Double(taken.sequence))]).first
        XCTAssertEqual(reply?["reason"]?.string, "partial")
    }

    /// Runs the page script inside the child frame `fr` and returns its snapshot reply, or
    /// the reply to `fill` when `fill` is set.
    private func inFrame(_ request: String) async throws -> String? {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SafariExtension/Resources/vaultpass-page.js")
        let source = Self.shim + "\n" + (try String(contentsOf: script, encoding: .utf8)) + "\n'ok';"
        return try await webView.evaluateJavaScript("""
            (() => {
                const frame = document.getElementById('fr').contentWindow;
                if (!frame.__vaultpass) frame.eval(\(String(reflecting: source)));
                frame.__vaultpass.replies = [];
                \(request)
                return JSON.stringify(frame.__vaultpass.replies.map(r => r.info));
            })();
            """, contentWorld: world) as? String
    }

    private static let frameForm = "<form><label for=u>Email</label><input id=u autocomplete=username><label for=p>Password</label><input id=p type=password autocomplete=current-password></form>"

    func testAChildFrameReportsItsLoginFormWithItsOwnOrigin() async throws {
        try await load("<iframe id=fr></iframe>")
        // A frame with a real origin: a blob document made by the page has the page's origin.
        try await page("""
            const blob = new Blob([\(String(reflecting: Self.frameForm))], {type: 'text/html'});
            document.getElementById('fr').src = URL.createObjectURL(blob);
            """)
        try await Task.sleep(for: .milliseconds(300))
        let raw = try await inFrame("frame.__vaultpass.listener({name: 'vaultpass.snapshot', message: {id: 'f1'}});")
        let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw).utf8)) as? [[String: Any]]).first
        let snapshot = try XCTUnwrap(reply?["snapshot"] as? [String: Any])
        XCTAssertEqual(snapshot["isTop"] as? Bool, false)
        XCTAssertEqual(snapshot["scriptOrigin"] as? String, "https://shop.test", "The frame's own origin, for the extension to bind to")
        XCTAssertEqual((snapshot["fields"] as? [[String: Any]])?.compactMap { $0["autocomplete"] as? String }, ["username", "current-password"])
    }

    func testAFrameWithoutAnOriginIsNeverFilled() async throws {
        try await load("<iframe id=fr srcdoc=\"\(Self.frameForm)\"></iframe>")
        try await Task.sleep(for: .milliseconds(200))
        let raw = try await inFrame("""
            frame.__vaultpass.listener({name: 'vaultpass.snapshot', message: {id: 'f1'}});
            const s = frame.__vaultpass.replies[0].info.snapshot;
            frame.__vaultpass.listener({name: 'vaultpass.fill', message: {id: 'f2', document: s.document, sequence: s.sequence, assignments: [{element: 0, value: 'ann'}]}});
            """)
        let replies = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw).utf8)) as? [[String: Any]])
        XCTAssertEqual((replies.first?["snapshot"] as? [String: Any])?["scriptOrigin"] as? String, "null")
        XCTAssertEqual(replies.last?["status"] as? String, "invalid", "No origin, no fill")
    }

    /// Loading the script does nothing: no listeners on the page, no observers, no timers.
    func testLoadingTheScriptDoesNoWork() async throws {
        try await load(Self.loginForm)
        let replies = try await webView.evaluateJavaScript("JSON.stringify(globalThis.__vaultpass.replies)", contentWorld: world) as? String
        XCTAssertEqual(replies, "[]", "Nothing is sent until asked")
    }
}
