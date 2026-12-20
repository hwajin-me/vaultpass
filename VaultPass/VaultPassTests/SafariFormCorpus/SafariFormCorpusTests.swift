import WebKit
import XCTest
@testable import VaultPass

/// Runs every corpus form through the real page script (in an offscreen WKWebView, in its own
/// script world) and the real analysis, and measures what VaultPass would fill.
@MainActor
final class SafariFormCorpusTests: XCTestCase {
    private var webView: WKWebView!
    private var loader: Loader!
    private let world = WKContentWorld.world(name: "vaultpass-corpus")

    private final class Loader: NSObject, WKNavigationDelegate {
        var finished: CheckedContinuation<Void, any Error>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished?.resume(); finished = nil }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            finished?.resume(throwing: error); finished = nil
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            finished?.resume(throwing: error); finished = nil
        }
    }

    private static let shim = """
        globalThis.__vaultpass = {replies: [], listener: null};
        globalThis.safari = {self: {addEventListener: function (type, listener) { if (type === 'message') globalThis.__vaultpass.listener = listener; }},
                             extension: {dispatchMessage: function (name, info) { globalThis.__vaultpass.replies.push({name: name, info: info}); }}};
        """

    private static let script: String = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SafariExtension/Resources/vaultpass-page.js")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }()

    /// Secrets and ID numbers: a wrong box for one of these is never acceptable.
    private static let sensitive: Set<String> = ["current-password", "one-time-code", "cc-number", "cc-csc", "ssn", "ssn-last4", "passport-number",
                                                  "license-number", "kr-rrn", "jp-my-number", "jp-residence-card", "kr-license-serial"]

    /// Loads a form without its `x` attributes; returns the expected roles in document order.
    private func load(_ html: String, language: String, width: CGFloat = 1000) async throws -> [String] {
        let tags = try NSRegularExpression(pattern: #"<(?:input|select|textarea)\b[^>]*>"#)
        let role = try NSRegularExpression(pattern: #"\sx="([^"]*)""#)
        let expected: [String] = tags.matches(in: html, range: NSRange(html.startIndex..., in: html)).map { tag in
            let text = String(html[Range(tag.range, in: html)!])
            guard let found = role.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(found.range(at: 1), in: text) else { return "?" }
            return String(text[range])
        }
        let page = html.replacingOccurrences(of: #"\sx="[^"]*""#, with: "", options: .regularExpression)
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 800))
        loader = Loader()
        webView.navigationDelegate = loader
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            loader.finished = continuation
            webView.loadHTMLString("<!doctype html><html lang=\"\(language)\"><body>\(page)</body></html>", baseURL: URL(string: "https://shop.test/"))
        }
        XCTAssertFalse(Self.script.isEmpty, "The page script was not found")
        let loaded = try await webView.evaluateJavaScript(Self.shim + "\n" + Self.script + "\n'ok';", contentWorld: world) as? String
        XCTAssertEqual(loaded, "ok")
        return expected
    }

    private func send(_ name: String, _ payload: [String: SafariJSON]) async throws -> [String: SafariJSON]? {
        var message = payload
        message["id"] = .string("c1")
        let json = String(decoding: try JSONSerialization.data(withJSONObject: message.mapValues(\.foundation)), as: UTF8.self)
        let raw = try await webView.evaluateJavaScript("""
            globalThis.__vaultpass.replies = [];
            globalThis.__vaultpass.listener({name: \(String(reflecting: name)), message: \(json)});
            JSON.stringify(globalThis.__vaultpass.replies);
            """, contentWorld: world)
        let replies = try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw as? String).utf8)) as? [[String: Any]] ?? []
        guard case .object(let info)? = replies.first.flatMap({ SafariJSON(foundation: $0["info"] ?? NSNull()) }) else { return nil }
        return info
    }

    private func snapshot() async throws -> SafariPageSnapshot {
        let reply = try await send(SafariPageMessage.snapshot, SafariSnapshotRequest().payload)
        return try XCTUnwrap(reply?["snapshot"]?.object.flatMap(SafariPageSnapshot.init(json:)))
    }

    // MARK: - Recognition

    private struct Tally {
        var expected = 0, recognized = 0, filled = 0, correct = 0, wrongSensitive = 0
        var recall: Double { expected == 0 ? 1 : Double(recognized) / Double(expected) }
        var precision: Double { filled == 0 ? 1 : Double(correct) / Double(filled) }
        mutating func add(_ other: Tally) {
            expected += other.expected; recognized += other.recognized; filled += other.filled
            correct += other.correct; wrongSensitive += other.wrongSensitive
        }
    }

    func testCorpusMeetsTheFloors() async throws {
        XCTAssertGreaterThanOrEqual(SafariCorpusForm.all.count, 60)
        var tallies: [String: Tally] = [:]
        var problems: [String] = []
        for form in SafariCorpusForm.all {
            let expected = try await load(form.html, language: form.language)
            let page = try await snapshot()
            guard page.fields.count == expected.count else {
                XCTFail("\(form.category) / \(form.name): \(page.fields.count) fields reported, \(expected.count) in the corpus")
                continue
            }
            let matches = Dictionary(SafariPageAnalysis.matches(page).map { ($0.field.element, $0) }, uniquingKeysWith: { first, _ in first })
            var tally = Tally()
            for (field, want) in zip(page.fields, expected) {
                let foreign = want.hasSuffix("!")
                let role = foreign ? String(want.dropLast()) : want
                let match = matches[field.element]
                let label = "\(form.category) / \(form.name) / \(field.name.isEmpty ? field.idAttribute : field.name)"
                if role != "-" {
                    tally.expected += 1
                    if match?.role == role && (match?.foreign ?? false) == foreign { tally.recognized += 1 }
                    else { problems.append("missed \(label): want \(want), got \(match?.role ?? "nothing")\(match?.foreign == true ? " (foreign)" : "")") }
                }
                guard let key = match?.key else { continue }
                tally.filled += 1
                if key == want { tally.correct += 1; continue }
                problems.append("wrong \(label): would fill \(key), is \(want)")
                if Self.sensitive.contains(key) || Self.sensitive.contains(role) { tally.wrongSensitive += 1 }
            }
            tallies[form.category, default: Tally()].add(tally)
        }
        var total = Tally()
        for (category, tally) in tallies.sorted(by: { $0.key < $1.key }) {
            print(String(format: "%@: recall %.1f%% (%d/%d), precision %.1f%% (%d/%d), wrong sensitive fills %d", category,
                         tally.recall * 100, tally.recognized, tally.expected, tally.precision * 100, tally.correct, tally.filled, tally.wrongSensitive))
            XCTAssertGreaterThanOrEqual(tally.recall, 0.90, "Recall of \(category)")
            total.add(tally)
        }
        print(String(format: "all: recall %.1f%%, precision %.1f%%, wrong sensitive fills %d", total.recall * 100, total.precision * 100, total.wrongSensitive))
        problems.forEach { print($0) }
        // Xcode's test log drops standard output: TEST_RUNNER_VAULTPASS_CORPUS_DUMP=1 writes the
        // report to the runner's temporary folder for a person to read.
        if ProcessInfo.processInfo.environment["VAULTPASS_CORPUS_DUMP"] != nil {
            let report = tallies.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value.recognized)/\($0.value.expected), correct \($0.value.correct)/\($0.value.filled)" } + problems
            try? report.joined(separator: "\n").write(to: FileManager.default.temporaryDirectory.appendingPathComponent("vaultpass-corpus.txt"), atomically: true, encoding: .utf8)
        }
        XCTAssertGreaterThanOrEqual(total.recall, 0.95, "Overall recall")
        XCTAssertGreaterThanOrEqual(total.precision, 0.95, "Overall precision")
        XCTAssertEqual(total.wrongSensitive, 0, "Secrets or ID numbers in a wrong box")
    }

    // MARK: - Values written the way each box asks

    /// Names repeat across categories ("Japanese" is a login and an address), so both count.
    private func form(_ name: String, in category: String) throws -> SafariCorpusForm {
        let found = SafariCorpusForm.all.filter { $0.name == name && $0.category == category }
        XCTAssertEqual(found.count, 1, "\(category) / \(name)")
        return try XCTUnwrap(found.first, name)
    }

    /// Fills the form with `values` through the script and returns the boxes' values by name.
    /// `before`: page script run before the snapshot (focusing a box, say).
    private func fill(_ category: String, _ name: String, _ values: [String: String], read names: [String], before: String? = nil) async throws -> [String: String] {
        let corpus = try form(name, in: category)
        _ = try await load(corpus.html, language: corpus.language)
        if let before { _ = try await webView.evaluateJavaScript(before + "; 'ok'", contentWorld: .page) }
        let page = try await snapshot()
        guard case .fill(let assignments) = SafariPageAnalysis.plan(values: values, snapshot: page, preferredLanguages: []) else {
            XCTFail("\(name): nothing planned"); return [:]
        }
        let reply = try await send(SafariPageMessage.fill, SafariFillCommand(document: page.document, sequence: page.sequence, assignments: assignments).payload)
        XCTAssertEqual(reply?["status"]?.string, "ok", name)
        var out: [String: String] = [:]
        for box in names {
            out[box] = try await webView.evaluateJavaScript("document.querySelector('[name=\"\(box)\"]').value", contentWorld: .page) as? String
        }
        return out
    }

    func testKoreanPartialIDAndSplitCardInWebKit() async throws {
        for (html, values, expected) in [
            ("""
            <form><label>주민등록번호<input name="jumin1" maxlength="6"></label>
            <label>주민등록번호<input name="jumin2" type="password" maxlength="1"></label></form>
            """, ["kr-rrn": "000000-0000000"], ["000000", "0"]),
            ("""
            <form><input autocomplete="cc-number" maxlength="4"><input autocomplete="cc-number" maxlength="4">
            <input autocomplete="cc-number" maxlength="4"><input autocomplete="cc-number" maxlength="4">
            <select autocomplete="cc-exp-month"><option value="">Month</option><option value="2">March</option></select>
            <select autocomplete="cc-exp-year"><option value="">Year</option><option value="2031">2031</option></select></form>
            """, ["cc-number": "4111111111111111", "cc-exp-month": "03", "cc-exp-year": "31"],
             ["4111", "1111", "1111", "1111", "2", "2031"])
        ] {
            _ = try await load(html, language: "ko")
            let page = try await snapshot()
            guard case .fill(let assignments) = SafariPageAnalysis.plan(values: values, snapshot: page) else {
                return XCTFail("Expected fill for the synthetic form")
            }
            let command = SafariFillCommand(document: page.document, sequence: page.sequence, assignments: assignments)
            let reply = try await send(SafariPageMessage.fill, command.payload)
            XCTAssertEqual(reply?["status"]?.string, "ok")
            let contents = try await webView.evaluateJavaScript("Array.from(document.querySelectorAll('input,select'), e => e.value)", contentWorld: .page)
            XCTAssertEqual(contents as? [String], expected)
        }
    }

    func testValuesFollowEachBoxsFormat() async throws {
        let us = try await fill("address", "US", ["given-name": "Ann", "name": "Ann Lee", "address-line1": "1 Main St", "address-level1": "California",
                                       "address-level2": "San Francisco", "postal-code": "94105-1234"], read: ["state", "zip", "name"])
        XCTAssertEqual(us, ["state": "CA", "zip": "94105", "name": "Ann Lee"])

        let birthday = try await fill("person", "birth date, three selects", ["bday": "1990-03-07"], read: ["m", "d", "y"])
        XCTAssertEqual(birthday, ["m": "3", "d": "07", "y": "1990"])

        let french = try await fill("person", "French birth date", ["bday": "1990-03-07", "honorific-prefix": "Mme"], read: ["naissance", "civ"])
        XCTAssertEqual(french, ["naissance": "07/03/1990", "civ": "Mme"])

        let card = try await fill("card", "two selects", ["cc-number": "4111 1111 1111 1111", "cc-exp-month": "3", "cc-exp-year": "2031", "cc-csc": "123",
                                                  "cc-name": "Ann Lee", "cc-type": "Visa"], read: ["ccnum", "ccmm", "ccyy", "type"])
        XCTAssertEqual(card, ["ccnum": "4111111111111111", "ccmm": "03", "ccyy": "2031", "type": "V"])

        let short = try await fill("card", "one page, MM/YY", ["cc-number": "4111111111111111", "cc-exp-month": "3", "cc-exp-year": "2031", "cc-csc": "123"],
                                   read: ["expiry"])
        XCTAssertEqual(short, ["expiry": "03/31"])

        let japan = try await fill("address", "Japanese", ["postal-code": "150-0001", "address-level1": "東京", "address-level2": "渋谷区"], read: ["zip1", "zip2", "pref"])
        XCTAssertEqual(japan, ["zip1": "150", "zip2": "0001", "pref": "13"])

        let resident = try await fill("document", "Korean resident number", ["kr-rrn": "900101-1234567"], read: ["jumin1", "jumin2"])
        XCTAssertEqual(resident, ["jumin1": "900101", "jumin2": "1"])

        let ssn = try await fill("document", "SSN in three parts", ["ssn": "123-45-6789"], read: ["ssn1", "ssn2", "ssn3", "accountNumber"])
        XCTAssertEqual(ssn, ["ssn1": "123", "ssn2": "45", "ssn3": "6789", "accountNumber": ""])

        let last4 = try await fill("document", "last four of the SSN", ["ssn": "123-45-6789"], read: ["last4", "lname"])
        XCTAssertEqual(last4, ["last4": "6789", "lname": ""])

        let country = try await fill("address", "US, country by code", ["country": "KR", "given-name": "Ji"], read: ["countryCode"])
        XCTAssertEqual(country, ["countryCode": "KR"])
    }

    func testStreetAddressLinesFollowTheBoxesOfThePage() async throws {
        let lines = ["address-line1": "1 Main St\n\nUnit 4", "address-line2": "Building B", "address-level2": "Springfield", "name": "Ann Lee"]
        let textarea = try await fill("address", "one street box", lines, read: ["street"])
        XCTAssertEqual(textarea, ["street": "1 Main St\nUnit 4\nBuilding B"], "A textarea keeps one line per line")
        let single = try await fill("address", "one street line", lines, read: ["street"])
        XCTAssertEqual(single, ["street": "1 Main St, Unit 4, Building B"], "One line joins them with commas")
        let german = try await fill("address", "German street and town", ["address-line1": "Hauptstr. 5\nHinterhaus\n2. OG", "given-name": "Anna"],
                                    read: ["strasse", "zusatz"])
        XCTAssertEqual(german, ["strasse": "Hauptstr. 5", "zusatz": "Hinterhaus, 2. OG"])
        let korean = try await fill("address", "Korean road and detail address", ["address-line1": "서울특별시 강남구 테헤란로 123", "address-line2": "4층 401호", "name": "홍길동"],
                                    read: ["road", "detail"])
        XCTAssertEqual(korean, ["road": "서울특별시 강남구 테헤란로 123", "detail": "4층 401호"])
    }

    func testShippingAndBillingAreFilledOneAtATime() async throws {
        let values = ["name": "Ann Lee", "given-name": "Ann", "family-name": "Lee", "address-line1": "1 Main St", "address-level2": "Springfield", "postal-code": "12345"]
        let tokens = try await fill("address", "section tokens, shipping then billing", values, read: ["s1", "s2", "b1", "b2"])
        XCTAssertEqual(tokens, ["s1": "Ann Lee", "s2": "1 Main St", "b1": "", "b2": ""], "The first address only")
        let focused = try await fill("address", "section tokens, shipping then billing", values, read: ["s1", "b1"], before: "document.querySelector('[name=b1]').focus()")
        XCTAssertEqual(focused, ["s1": "", "b1": "Ann Lee"], "The address the user is in")
        let headings = try await fill("address", "shipping and billing", values, read: ["shipping[first_name]", "billing[first_name]"])
        XCTAssertEqual(headings, ["shipping[first_name]": "Ann", "billing[first_name]": ""])
    }

    func testHoneypotsAndMailingListsAreNeverFilled() async throws {
        let login = try await fill("login", "honeypots and a footer newsletter", ["username": "ann@example.com", "current-password": "pw"],
                                   read: ["email", "password", "website", "email_confirm", "newsletter"])
        XCTAssertEqual(login, ["email": "ann@example.com", "password": "pw", "website": "", "email_confirm": "", "newsletter": ""])
        let corpus = try form("search and newsletter only", in: "travel")
        _ = try await load(corpus.html, language: corpus.language)
        let page = try await snapshot()
        XCTAssertEqual(SafariPageAnalysis.plan(values: ["username": "ann@example.com", "current-password": "pw"], snapshot: page, preferredLanguages: []), .nothing,
                       "A login is never typed into a newsletter or search box")
    }

    func testSecondPassengerAndEmergencyContactAreNotFilled() async throws {
        let travel = try await fill("travel", "two passengers", ["given-name": "Ann", "family-name": "Lee", "email": "ann@example.com"],
                                    read: ["passengers[0][givenName]", "passengers[1][givenName]", "contactEmail"])
        XCTAssertEqual(travel, ["passengers[0][givenName]": "Ann", "passengers[1][givenName]": "", "contactEmail": "ann@example.com"])
    }

    // MARK: - Speed

    #if DEBUG
    /// Debug builds run unoptimized; the budgets are for release builds.
    private static let slowdown = 3
    #else
    private static let slowdown = 1
    #endif

    /// Snapshot (script, reply conversion and decoding) plus the whole analysis.
    private func measure(_ runs: Int = 5) async throws -> (first: Duration, median: Duration) {
        let clock = ContinuousClock()
        var times: [Duration] = []
        for _ in 0..<runs {
            let elapsed = try await clock.measure {
                let page = try await snapshot()
                _ = SafariPageAnalysis.matches(page)
                _ = SafariPageAnalysis.detectKind(page)
            }
            times.append(elapsed)
        }
        return (times[0], times.sorted()[times.count / 2])
    }

    func testTypicalPageIsReadAndUnderstoodIn30Milliseconds() async throws {
        await SafariPageAnalysis.prepare()
        let header = "<header><nav>" + String(repeating: "<a href=\"/c\">Category</a>", count: 40) + "</nav></header>"
        let corpus = try form("US", in: "address")
        _ = try await load(header + corpus.html + "<footer>" + String(repeating: "<p>Terms</p>", count: 60) + "</footer>", language: "en-US")
        let (first, median) = try await measure()
        print("Typical page: first \(first), median \(median)")
        XCTAssertLessThan(first, .milliseconds(30) * Self.slowdown)
        XCTAssertLessThan(median, .milliseconds(30) * Self.slowdown)
    }

    func testPageOfThreeThousandElementsIsReadAndUnderstoodIn100Milliseconds() async throws {
        await SafariPageAnalysis.prepare()
        let filler = String(repeating: "<div class=row><span>Item</span><a href=\"#\">link</a></div>", count: 950)
        let fields = (0..<30).map { "<label>Field \($0)<input name=f\($0)></label>" }.joined()
        let corpus = try form("shipping and billing", in: "address")
        _ = try await load("<main>\(filler)</main><form>\(fields)</form>" + corpus.html, language: "en-US")
        let (first, median) = try await measure()
        print("3,000 elements: first \(first), median \(median)")
        XCTAssertLessThan(first, .milliseconds(100) * Self.slowdown)
        XCTAssertLessThan(median, .milliseconds(100) * Self.slowdown)
    }
}
