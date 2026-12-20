import XCTest
@testable import VaultPass

/// Snapshots built by hand: the Swift side of the Safari extension decides everything, so
/// these cover what the removed Scripts/test-safari-fields.cjs covered for fields.js.
enum SafariSnapshotFixture {
    static let viewport = SafariRect(x: 0, y: 0, width: 1000, height: 800)

    static func visible(_ rect: SafariRect) -> SafariVisibility {
        SafariVisibility(rendered: true, hiddenByStyle: false, opacity: 1, visibleRect: rect, clipped: false, sampledPoints: 9, ownPoints: 9)
    }

    static func field(_ element: Int, type: String = "text", autocomplete: String = "", name: String = "",
                      label: String = "", form: Int? = 0, maxLength: Int? = nil) -> SafariFieldSnapshot {
        var field = SafariFieldSnapshot(element: element, tag: "input", type: type)
        field.autocomplete = autocomplete
        field.name = name
        field.label = label
        field.form = form
        field.maxLength = maxLength
        field.rect = SafariRect(x: 20, y: Double(20 + element * 40), width: 200, height: 24)
        field.visibility = visible(field.rect)
        return field
    }

    static func page(_ fields: [SafariFieldSnapshot], formCount: Int = 1, origin: String = "https://shop.test",
                     isTop: Bool = true, ancestors: [String] = [], frames: [SafariFrameSnapshot] = []) -> SafariPageSnapshot {
        SafariPageSnapshot(document: "0123456789abcdef0123456789abcdef", sequence: 1, scriptOrigin: origin, isTop: isTop,
                           ancestorOrigins: ancestors, viewport: viewport, formCount: formCount, fields: fields, frames: frames)
    }

    static func assignments(_ plan: SafariPageAnalysis.FillPlan) -> [Int: String] {
        guard case .fill(let list) = plan else { return [:] }
        return Dictionary(list.map { ($0.element, $0.value) }, uniquingKeysWith: { first, _ in first })
    }
}

final class SafariPageAnalysisTests: XCTestCase {
    private typealias F = SafariSnapshotFixture
    private let login = ["username": "ann", "current-password": "pw"]

    /// The word tables and the remaining date patterns are built from constants on first use:
    /// touching them here turns a typo into a test failure instead of an extension crash.
    func testEveryTableBuilds() {
        XCTAssertFalse(SafariPageAnalysis.vocabulary.isEmpty)
        XCTAssertFalse(SafariPageAnalysis.lexicon.hits(SafariFieldWords("card number")).isEmpty)
        XCTAssertFalse(SafariPageAnalysis.contextLexicon.hits(SafariFieldWords("passport")).isEmpty)
        XCTAssertEqual(SafariPageAnalysis.date(F.field(0, label: "TT.MM.JJJJ"), "1990-01-31", language: "de"), "31.01.1990")
        XCTAssertNil(SafariPageAnalysis.classify(autocomplete: "", hint: "", type: "text"))
    }

    /// Ported from the JavaScriptCore test of fields.js.
    func testClassification() {
        let cases: [(String, String, String)] = [
            ("section-checkout billing cc-number", "email", "cc-number"), ("", "카드 번호", "cc-number"), ("", "우편번호", "postal-code"),
            ("", "상세주소", "address-line2"), ("", "expiration year", "cc-exp-year"), ("given-name", "surname", "given-name"),
            ("", "email", "email"), ("", "회사", "organization"), ("", "country", "country"), ("", "phone", "tel")]
        for (autocomplete, hint, expected) in cases {
            XCTAssertEqual(SafariPageAnalysis.classify(autocomplete: autocomplete, hint: hint, type: "text"), expected, hint)
        }
        XCTAssertNil(SafariPageAnalysis.classify(autocomplete: "new-password", hint: "password", type: "password"))
        XCTAssertEqual(SafariPageAnalysis.classify(autocomplete: "one-time-code", hint: "password", type: "text"), "one-time-code")
        // autocomplete="off" does not block a fill the user chose in the popover.
        XCTAssertEqual(SafariPageAnalysis.classify(autocomplete: "off", hint: "password", type: "password"), "current-password")
        XCTAssertEqual(SafariPageAnalysis.classify(autocomplete: "cc-csc", hint: "cvc", type: "text"), "cc-csc")
        XCTAssertEqual(SafariPageAnalysis.classify(autocomplete: "", hint: "Email address", type: "email"), "email")
        XCTAssertNil(SafariPageAnalysis.classify(autocomplete: "", hint: "confirm password", type: "password"))
    }

    func testPartialKoreanIdentifierRequiresExactPair() {
        let fields = [F.field(0, name: "jumin1", label: "주민등록번호", maxLength: 6),
                      F.field(1, type: "password", name: "jumin2", label: "주민등록번호", maxLength: 1)]
        for synthetic in ["000000-0000000", "000000-0"] {
            let plan = SafariPageAnalysis.plan(values: ["kr-rrn": synthetic], snapshot: F.page(fields))
            XCTAssertEqual(F.assignments(plan), [0: "000000", 1: "0"])
        }
        for label in ["주민번호 뒷자리", "주민등록번호", "인증번호"] {
            let single = F.page([F.field(0, label: label, maxLength: 7)])
            XCTAssertTrue(F.assignments(SafariPageAnalysis.plan(values: ["kr-rrn": "000000-0123456"], snapshot: single)).isEmpty)
        }
        let explicit = F.page([F.field(0, label: "주민번호 앞 6자리 + 뒤 1자리", maxLength: 7)])
        XCTAssertEqual(F.assignments(SafariPageAnalysis.plan(values: ["kr-rrn": "000000-0123456"], snapshot: explicit)), [0: "0000000"])
        var wrong = fields
        wrong[1].maxLength = 2
        XCTAssertTrue(F.assignments(SafariPageAnalysis.plan(values: ["kr-rrn": "000000-0000000"], snapshot: F.page(wrong))).isEmpty)
        wrong = fields
        wrong[1].form = 1
        XCTAssertTrue(F.assignments(SafariPageAnalysis.plan(values: ["kr-rrn": "000000-0000000"], snapshot: F.page(wrong, formCount: 2))).isEmpty)
    }

    func testPhoneWithAndWithoutKoreanCallingCode() {
        let boxes = [3, 4, 4].enumerated().map { F.field($0.offset, type: "tel", autocomplete: "tel", maxLength: $0.element) }
        for (digits, expected) in [("01012345678", ["010", "1234", "5678"]), ("1012345678", ["10", "1234", "5678"]),
                                   ("0212345678", ["02", "1234", "5678"]), ("212345678", ["2", "1234", "5678"])] {
            XCTAssertEqual(SafariPageAnalysis.phoneParts(boxes, digits: digits, values: ["tel-country-code": "+82"]), expected)
        }
    }

    func testSplitCardWithFullExpiryAndMixedCaseTokens() {
        var boxes = (0..<4).map { F.field($0, autocomplete: "cc-number", maxLength: 4) }
        boxes.append(F.field(4, autocomplete: "SECTION-buy CC-EXP-MONTH"))
        boxes.append(F.field(5, autocomplete: "cc-exp-year", maxLength: 4))
        let values = ["cc-number": "4111111111111111", "cc-exp-month": "3", "cc-exp-year": "31"]
        XCTAssertEqual(F.assignments(SafariPageAnalysis.plan(values: values, snapshot: F.page(boxes))),
                       [0: "4111", 1: "1111", 2: "1111", 3: "1111", 4: "03", 5: "2031"])
    }

    func testNaverIDAndNonLoginIdentifiers() {
        var user = F.field(0, name: "id")
        user.ariaLabel = "아이디"
        XCTAssertTrue(SafariSignInRules.isUser(user))
        XCTAssertFalse(SafariSignInRules.isUser(F.field(0, name: "id", label: "주문 번호")))
        XCTAssertFalse(SafariSignInRules.isUser(F.field(0, name: "search", label: "아이디")))
    }

    func testRepeatedHeadingProfile() {
        let fields = (0..<40).map { i in
            var field = F.field(i, autocomplete: ["given-name", "family-name", "email", "address-line1"][i % 4])
            field.heading = "Shipping address and contact information"
            field.legend = "Delivery information"
            return field
        }
        let page = F.page(fields)
        _ = SafariPageAnalysis.matches(page)
        let start = ContinuousClock.now
        for _ in 0..<20 { XCTAssertEqual(SafariPageAnalysis.matches(page).count, fields.count) }
        print("SAFARI_40X20", start.duration(to: .now))
    }

    func testLoginFillsUsernameAndPassword() {
        let page = F.page([F.field(0, autocomplete: "username", name: "user"),
                           F.field(1, type: "password", autocomplete: "current-password", name: "password")])
        XCTAssertEqual(F.assignments(SafariPageAnalysis.plan(values: login, snapshot: page)), [0: "ann", 1: "pw"])
    }

    func testUnusableFieldsAreNeverFilled() {
        func password(_ change: (inout SafariFieldSnapshot) -> Void) -> SafariPageSnapshot {
            var field = F.field(0, type: "password", autocomplete: "current-password", name: "password")
            change(&field)
            return F.page([field])
        }
        let unusable: [(String, SafariPageSnapshot)] = [
            ("transparent", password { $0.visibility.opacity = 0.05 }),
            ("covered", password { $0.visibility.ownPoints = 0 }),
            ("clipped", password { $0.visibility.clipped = true }),
            ("not rendered", password { $0.visibility.rendered = false }),
            ("hidden by style", password { $0.visibility.hiddenByStyle = true }),
            ("zero size", password { $0.visibility.visibleRect = SafariRect(x: 20, y: 20, width: 0, height: 0) }),
            ("disabled", password { $0.disabled = true }),
            ("read-only", password { $0.readOnly = true }),
            ("new password", password { $0.autocomplete = "new-password" }),
            ("confirmation", password { $0.autocomplete = ""; $0.name = "confirm_password" }),
            ("not a password box", password { $0.type = "text"; $0.autocomplete = "" })]
        for (name, page) in unusable {
            XCTAssertEqual(SafariPageAnalysis.plan(values: ["current-password": "pw"], snapshot: page), .nothing, name)
        }
    }

    /// Missing visibility facts (an old or hostile reply) mean unusable, never usable.
    func testMissingVisibilityFactsMeanUnusable() {
        let decoded = SafariVisibility(json: nil)
        XCTAssertFalse(SafariPageAnalysis.visible(SafariRect(x: 0, y: 0, width: 100, height: 20), decoded, viewport: F.viewport))
    }

    func testOnlyOneFormIsFilled() {
        let page = F.page([F.field(0, type: "password", autocomplete: "current-password", form: 0),
                           F.field(1, type: "password", autocomplete: "current-password", form: 1)], formCount: 2)
        XCTAssertEqual(F.assignments(SafariPageAnalysis.plan(values: login, snapshot: page)).keys.sorted(), [0])
    }

    func testCardFormFillsNumberAndName() {
        let page = F.page([F.field(0, autocomplete: "cc-name"), F.field(1, autocomplete: "cc-number")])
        let filled = F.assignments(SafariPageAnalysis.plan(values: ["cc-name": "Ann Lee", "cc-number": "4111111111111111"], snapshot: page))
        XCTAssertEqual(filled[0], "Ann Lee")
        XCTAssertEqual(filled[1], "4111111111111111")
    }

    func testNationalNumberBoxThatCouldMeanAnotherNumberIsRefused() {
        let page = F.page([F.field(0, label: "주민등록번호 또는 외국인등록번호")])
        XCTAssertEqual(SafariPageAnalysis.plan(values: ["kr-rrn": "900101-1234567"], snapshot: page), .ambiguous)
    }

    func testLoginReadNeedsTypedValues() {
        var user = F.field(0, autocomplete: "username")
        var password = F.field(1, type: "password", autocomplete: "current-password")
        XCTAssertNil(SafariPageAnalysis.loginRead(F.page([user, password])), "Nothing typed: nothing to read")
        user.hasValue = true
        password.hasValue = true
        let read = SafariPageAnalysis.loginRead(F.page([user, password]))
        XCTAssertEqual(read?.elements.first, 0, "The username is read first")
    }

    // MARK: - Card frames

    func testCardFrameIsOfferedOnlyWhenEmbeddedVisiblyOverHTTPS() {
        let frameRect = SafariRect(x: 20, y: 100, width: 400, height: 60)
        // The iframe's content box matches the frame's own viewport (F.viewport, 1000 x 800).
        let element = SafariFrameSnapshot(srcOrigin: "https://js.pay.test", rect: frameRect, visibility: F.visible(frameRect),
                                          contentWidth: 1000, contentHeight: 800)
        let top = F.page([], frames: [element])
        let frame = F.page([F.field(0, autocomplete: "cc-number")], origin: "https://js.pay.test", isTop: false, ancestors: ["https://shop.test"])
        let found = SafariCardFrames.candidates(top: top, topOrigin: "https://shop.test", frames: [frame])
        XCTAssertEqual(found.map(\.origin), ["https://js.pay.test"])

        var http = frame; http.scriptOrigin = "http://js.pay.test"
        var foreign = frame; foreign.ancestorOrigins = ["https://evil.test"]
        var claimsTop = frame; claimsTop.isTop = true
        var noCard = frame; noCard.fields = [F.field(0, type: "password", autocomplete: "current-password")]
        for rejected in [http, foreign, claimsTop, noCard] {
            XCTAssertTrue(SafariCardFrames.candidates(top: top, topOrigin: "https://shop.test", frames: [rejected]).isEmpty)
        }
        var hiddenElement = element
        hiddenElement.visibility = SafariVisibility(json: nil)
        let hidden = F.page([], frames: [hiddenElement])
        XCTAssertTrue(SafariCardFrames.candidates(top: hidden, topOrigin: "https://shop.test", frames: [frame]).isEmpty)
        XCTAssertFalse(SafariCardFrames.isHTTPSOrigin("https://pay.test/path"))
    }

    // MARK: - Untrusted decoding

    func testSnapshotDecodingRejectsDuplicateElementsAndUnsafeNumbers() throws {
        func decode(_ object: [String: Any]) -> SafariPageSnapshot? {
            guard case .object(let json)? = SafariJSON(foundation: object) else { return nil }
            return SafariPageSnapshot(json: json)
        }
        let rect: [String: Any] = ["x": 0, "y": 0, "width": 100, "height": 20]
        let field: [String: Any] = ["element": 0, "tag": "input", "type": "text", "rect": rect]
        var page: [String: Any] = ["document": "0123456789abcdef", "sequence": 1, "scriptOrigin": "https://shop.test",
                                   "viewport": rect, "formCount": 0, "fields": [field], "focusedField": 7]
        let decoded = try XCTUnwrap(decode(page))
        XCTAssertNil(decoded.focusedField, "Focus on an unknown element is dropped")
        XCTAssertFalse(decoded.isTop, "Missing isTop means a sub-frame")
        XCTAssertTrue(decoded.fields[0].disabled, "Missing facts make a field unusable")
        page["fields"] = [field, field]
        XCTAssertNil(decode(page), "Two fields with one index could address two elements at once")
        page["fields"] = [field]
        page["sequence"] = 1.5
        XCTAssertNil(decode(page))
        page["sequence"] = 1
        page["document"] = "short"
        XCTAssertNil(decode(page))
    }

    // MARK: - Ranking for the popover

    func testPopoverOrderPutsSuggestedFirstAndFlagsSiblingSubdomains() {
        func login(_ id: String, _ uri: String, favorite: Bool = false) -> VaultItem {
            let content = LoginContent(username: id, password: "pw", uris: [.init(uri: uri, matchType: nil)], totp: nil, notes: nil, customFields: [])
            return VaultItem(id: id, name: id, isFavorite: favorite, isDeleted: false, creationDate: Date(), revisionDate: Date(), content: .login(content))
        }
        let items = [login("sibling", "https://mail.example.com", favorite: true), login("exact", "https://shop.example.com"),
                     login("suggested", "https://shop.example.com")]
        let ordered = SafariFillProjection.order(items, origin: "https://shop.example.com", suggested: "suggested", recent: nil,
                                                  order: .bestMatch, lastUsed: [:])
        XCTAssertEqual(ordered.first?.id, "suggested")
        let sibling = ordered.first { $0.id == "sibling" }
        XCTAssertEqual(sibling?.reason.isAutoSelectable, false, "Another subdomain is listed but never preselected")
        XCTAssertEqual(sibling?.reason.displayedSavedHost, "mail.example.com")
        XCTAssertNil(ordered.first { $0.id == "exact" }?.reason.displayedSavedHost)
    }
}

/// Street address lines: one street box takes all lines, line boxes take a line each and the
/// last one takes the rest.
final class SafariStreetAddressTests: XCTestCase {
    private func street(_ values: [String: String], boxes: [String]) -> [String: String] {
        SafariPageAnalysis.streetValues(values, keys: Set(boxes)).filter { $0.key.hasPrefix("address-line") || $0.key == "street-address" }
    }

    func testOneStreetBoxTakesEveryLineWithoutBlankOnes() {
        let out = street(["address-line1": " 1 Main St \n\n", "address-line2": "", "address-line3": "Apt 2"], boxes: ["street-address"])
        XCTAssertEqual(out["street-address"], "1 Main St\nApt 2")
    }

    func testLinesPastedIntoLineOneAreSpreadOverTheLineBoxes() {
        let out = street(["address-line1": "Flat 3\r\nRiver House\n12 High St\nShoreditch"], boxes: ["address-line1", "address-line2", "address-line3"])
        XCTAssertEqual(out["address-line1"], "Flat 3")
        XCTAssertEqual(out["address-line2"], "River House")
        XCTAssertEqual(out["address-line3"], "12 High St, Shoreditch", "The overflow goes into the last box")
    }

    func testTheLastBoxPresentTakesTheRest() {
        let two = street(["address-line1": "A\nB", "address-line2": "C"], boxes: ["address-line1", "address-line2"])
        XCTAssertEqual(two["address-line1"], "A")
        XCTAssertEqual(two["address-line2"], "B, C")
        let one = street(["address-line1": "A", "address-line2": "B", "address-line3": "C"], boxes: ["address-line1"])
        XCTAssertEqual(one["address-line1"], "A, B, C")
    }

    func testFewerLinesThanBoxesLeaveTheRestEmpty() {
        let out = street(["address-line1": "1 Main St"], boxes: ["address-line1", "address-line2", "address-line3"])
        XCTAssertEqual(out["address-line1"], "1 Main St")
        XCTAssertNil(out["address-line2"])
        XCTAssertNil(out["address-line3"])
    }

    func testDetailOnlyAddressNeverReceivesStreet() {
        let address = ["address-line1": "서울시 예시로 1", "address-line2": "101호"]
        XCTAssertEqual(street(address, boxes: ["address-line2"])["address-line2"], "101호")
        XCTAssertNil(street(["address-line1": "Street"], boxes: ["address-line2"])["address-line2"])
        XCTAssertEqual(street(["address-line2": "Unit"], boxes: ["address-line2"])["address-line2"], "Unit")
    }

    func testKoreanRoadAddressThenDetail() {
        let out = street(["address-line1": "서울특별시 강남구 테헤란로 123", "address-line2": "4층 401호"], boxes: ["address-line1", "address-line2"])
        XCTAssertEqual(out["address-line1"], "서울특별시 강남구 테헤란로 123")
        XCTAssertEqual(out["address-line2"], "4층 401호")
    }

    func testNoAddressChangesNothing() {
        XCTAssertEqual(SafariPageAnalysis.streetValues(["given-name": "Ann"], keys: ["address-line1"]), ["given-name": "Ann"])
    }
}
