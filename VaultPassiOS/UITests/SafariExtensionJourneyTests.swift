import XCTest

/// The Safari web extension's in-field menu, end to end in the Simulator: the real Safari, the
/// real extension and its native side over the DEBUG test vault (`SafariFixture`), against the
/// local test pages of Scripts/safari-test-site served over HTTPS by Scripts/safari-sim-test.sh.
/// Skipped unless that script runs it (it sets VAULTPASS_SAFARI_TEST_SITE).
@MainActor
final class SafariExtensionJourneyTests: XCTestCase {
    private let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
    private let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    private var site = ""

    override func setUp() async throws {
        continueAfterFailure = false
        guard let site = ProcessInfo.processInfo.environment["VAULTPASS_SAFARI_TEST_SITE"], !site.isEmpty else {
            throw XCTSkip("Run by Scripts/safari-sim-test.sh")
        }
        self.site = site
        // The app marks the extension's test vault on and turns the in-field menu on.
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-vault", "--ui-test-safari-fixture"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    }

    private func shoot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func note(_ text: String, _ name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Settings › Apps › Safari › Extensions › VaultPass: on, and allowed on every website.
    private func enableExtension() {
        settings.launch()
        func tap(_ labels: [String], _ what: String) {
            // Settings lists load lazily: an entry below the fold is absent from the tree
            // until the list scrolls to it, so search while scrolling down.
            for attempt in 0..<8 {
                for label in labels {
                    for element in [settings.cells[label], settings.buttons[label], settings.staticTexts[label]] {
                        if element.waitForExistence(timeout: attempt == 0 ? 2 : 0.5), element.isHittable {
                            element.tap()
                            return
                        }
                    }
                }
                settings.swipeUp()
            }
            shoot(settings, "missing \(what)")
            note(settings.debugDescription, "tree at \(what)")
            XCTFail("\(what) not found in Settings")
        }
        // Settings › Apps › Safari (iOS 18 and later keep apps' settings under "Apps").
        tap(["Apps"], "Apps")
        tap(["Safari"], "Safari")
        tap(["Extensions"], "Extensions")
        tap(["VaultPass"], "VaultPass")
        let toggle = settings.switches.firstMatch
        if toggle.waitForExistence(timeout: 3), toggle.value as? String == "0" {
            // The switch element spans its whole row on iOS 26; a centre tap lands on the label.
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            if toggle.value as? String == "0" { toggle.switches.firstMatch.exists ? toggle.switches.firstMatch.tap() : toggle.tap() }
        }
        XCTAssertEqual(toggle.value as? String, "1", "Allow Extension switch")
        shoot(settings, "extension on")
        // Website access: "All Websites" › Allow.
        for label in ["All Websites", "Other Websites"] where settings.cells[label].waitForExistence(timeout: 2) || settings.buttons[label].exists {
            (settings.cells[label].exists ? settings.cells[label] : settings.buttons[label]).tap()
            for allow in ["Allow"] where settings.cells[allow].waitForExistence(timeout: 2) || settings.buttons[allow].exists {
                (settings.cells[allow].exists ? settings.cells[allow] : settings.buttons[allow]).tap()
            }
            break
        }
        shoot(settings, "website access")
    }

    private func open(_ page: String) {
        // Opening the URL through the system skips Safari's address bar, whose controls change
        // between iOS releases (a text field before iOS 26, a text view since).
        safari.open(URL(string: "\(site)/\(page)")!)
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(safari.webViews.firstMatch.waitForExistence(timeout: 10))
    }

    private func status(_ contains: String, timeout: TimeInterval = 8) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@", contains)
        return safari.webViews.staticTexts.containing(predicate).firstMatch.waitForExistence(timeout: timeout)
            || safari.webViews.staticTexts.matching(predicate).firstMatch.waitForExistence(timeout: 1)
    }

    /// Focuses `field` (by its label), taps VaultPass's icon, waits for the list to settle and
    /// taps the row whose text contains `row`. Returns the time from the icon tap to the list.
    @discardableResult
    private func choose(field: String, row: String, file: StaticString = #filePath, line: UInt = #line) -> TimeInterval {
        let web = safari.webViews.firstMatch
        let box = web.textFields[field].exists ? web.textFields[field] : web.secureTextFields[field]
        XCTAssertTrue(box.waitForExistence(timeout: 8), "\(field) box", file: file, line: line)
        box.tap()
        let icon = web.buttons["Fill with VaultPass"]
        XCTAssertTrue(icon.waitForExistence(timeout: 8), "VaultPass icon in \(field)", file: file, line: line)
        let start = Date()
        icon.tap()
        let option = web.buttons.containing(NSPredicate(format: "label CONTAINS %@", row)).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 10), "row \(row)", file: file, line: line)
        let listed = Date().timeIntervalSince(start)
        shoot(safari, "list in \(field)")
        // The list counts a tap only once it stood still (clickjacking guard).
        Thread.sleep(forTimeInterval: 0.8)
        press(option)
        return listed
    }

    /// A tap at the element's place: `tap()` may scroll the page first to bring it fully into view,
    /// and a list that moved does not count a tap until it stood still again (clickjacking guard).
    private func press(_ element: XCUIElement) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    func testInFieldMenuOnSignInSignUpStepsCardAndPassport() throws {
        enableExtension()
        var timings: [String: TimeInterval] = [:]

        // Sign-in: the site's login fills both boxes.
        open("login.html")
        shoot(safari, "login page")
        timings["login"] = choose(field: "Email", row: "Test Site")
        XCTAssertTrue(status("email=alice@example.test"), "user name filled")
        XCTAssertTrue(status("password=len14"), "password filled")
        shoot(safari, "login filled")

        // Two pages: the user name, then the password page fills itself.
        open("step1.html")
        timings["step1"] = choose(field: "Email", row: "Test Site")
        XCTAssertTrue(status("email=alice@example.test"))
        safari.webViews.buttons["Next"].tap()
        XCTAssertTrue(status("password=len14", timeout: 12), "the next step's password")
        shoot(safari, "step 2 filled")

        // Sign-up: the e-mail box offers identities, never the saved login.
        open("signup.html")
        timings["signup"] = choose(field: "Email", row: "Home")
        XCTAssertTrue(status("email=alice@home.test"))
        XCTAssertFalse(status("Fixture", timeout: 1))
        shoot(safari, "sign-up filled")

        // A card: a second tap confirms.
        open("checkout.html")
        timings["card"] = choose(field: "Card number", row: "Test Visa")
        let fill = safari.webViews.buttons["Fill"]
        XCTAssertTrue(fill.waitForExistence(timeout: 8), "confirmation row")
        Thread.sleep(forTimeInterval: 0.8)
        press(fill)
        XCTAssertTrue(status("cardnumber=4111111111111111"))
        shoot(safari, "card filled")

        // A passport number: confirmed too.
        open("passport.html")
        timings["passport"] = choose(field: "Passport number", row: "Home")
        XCTAssertTrue(fill.waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 0.8)
        press(fill)
        XCTAssertTrue(status("passport=X1234567"))
        shoot(safari, "passport filled")

        note(timings.sorted { $0.key < $1.key }.map { "\($0.key): \(String(format: "%.2f", $0.value)) s" }.joined(separator: "\n"), "icon tap → list")
        // The list should open well within the Face ID-free session's budget.
        for (name, seconds) in timings { XCTAssertLessThan(seconds, 5, "\(name) list took \(seconds) s") }
    }

    /// A sign-in that offers a passkey first ("패스키로 로그인", "또는"), then a user name box with
    /// autocomplete=username and inputmode=email, the password and, outside the form, a "로그인 유지"
    /// box bound with form=: the login chosen in the user name box fills both boxes.
    func testInFieldMenuFillsAPasskeyFirstSignIn() throws {
        enableExtension()
        open("passkey-first.html")
        shoot(safari, "passkey-first page")
        choose(field: "아이디 또는 이메일", row: "Test Site")
        let filled = status("userid=alice@example.test") && status("password=len14")
        shoot(safari, "passkey-first after the tap")
        if !filled { note(safari.webViews.firstMatch.debugDescription, "page tree") }
        XCTAssertTrue(filled, "user name and password filled")
    }
}
