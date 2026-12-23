import AppKit
import XCTest

/// XCUITest: TOTP verification codes (specs/001-totp-verification-codes).
///
/// Launches the app with `--ui-test-vault`, a DEBUG-only seam (`UITestFixtures`) that shows a
/// seeded in-memory vault without a server:
/// - alpha  "Alpha Bank"     plain base32 seed
/// - beta   "Beta Mail"      otpauth link, SHA-256, 8 digits, 60 s
/// - gamma  "Gamma No Seed"  no seed
/// - delta  "Delta Bad Seed" unusable seed
/// - zeta   "Zeta Trashed"   seed, but in the trash
///
/// Run with: `xcodebuild test -scheme VaultPass -destination 'platform=macOS' -only-testing:VaultPassUITests`.
/// The target is skipped in the scheme by default so a plain "run all tests" stays fast.
final class VerificationCodeJourneyTests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--ui-test-vault"]
        app.launch()
        app.activate()
        if !app.windows.firstMatch.waitForExistence(timeout: 3) {
            app.typeKey("o", modifierFlags: [.command, .shift])
        }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 8), "Main window must open")
        XCTAssertTrue(element("itemList.row.alpha").waitForExistence(timeout: 20), "Seeded vault must appear")
    }

    override func tearDownWithError() throws {
        app = nil
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    func testClickKeepsListAndSidebarPositions() throws {
        let sidebar = app.outlines["Sidebar"].staticTexts["Codes"].firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5))
        let baseline = sidebar.frame
        capture("mac-0-list")
        for (index, id) in ["alpha", "beta", "gamma", "alpha"].enumerated() {
            let row = element("itemList.row.\(id)")
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            let before = row.frame
            let start = ContinuousClock.now
            row.click()
            let title = element("detail.name")
            XCTAssertTrue(title.waitForExistence(timeout: 5))
            let elapsed = start.duration(to: .now)
            let after = row.frame
            let current = sidebar.frame
            XCTContext.runActivity(named: "Click \(id) including automation \(elapsed), shift \(after.minY - before.minY), sidebar \(current.minY - baseline.minY)") { _ in }
            capture("mac-\(index + 1)-\(id)")
            XCTAssertEqual(after.minY, before.minY, accuracy: 1)
            XCTAssertEqual(current.minY, baseline.minY, accuracy: 1)
            XCTAssertEqual(current.height, baseline.height, accuracy: 1)
        }
    }

    private func openItem(_ id: String) {
        let row = element("itemList.row.\(id)")
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Row \(id) should exist")
        row.click()
    }

    private func openVerificationCodes() {
        // Sidebar rows carry no accessibility identifiers, so match the row by its label.
        let row = app.outlines["Sidebar"].staticTexts["Codes"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Codes sidebar row should exist")
        row.click()
    }

    func testTrashDetailKeepsBottomSidebarPosition() {
        let sidebar = app.outlines["Sidebar"]
        let trash = sidebar.staticTexts["Trash"].firstMatch
        XCTAssertTrue(trash.waitForExistence(timeout: 5))
        sidebar.scroll(byDeltaX: 0, deltaY: -600)
        XCTAssertTrue(trash.isHittable)
        trash.click()
        let row = element("itemList.row.zeta")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let baseline = trash.frame
        row.click()
        let banner = element("trash.statusBanner")
        XCTAssertTrue(banner.waitForExistence(timeout: 5))
        let title = element("detail.name")
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(banner.frame.maxY, title.frame.minY)
        XCTAssertEqual(trash.frame.minY, baseline.minY, accuracy: 1)
        capture("trash-detail")
    }

    func testSidebarSwitchesBetweenSecurityCodesTrashAndAllItems() {
        func select(_ title: String, expecting id: String, screenshot: String) {
            let row = app.outlines["Sidebar"].staticTexts[title].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), title)
            row.click()
            XCTAssertTrue(element(id).waitForExistence(timeout: 10), id)
            capture(screenshot)
        }
        select("Security Check", expecting: "securityCheck.summary", screenshot: "mac-security")
        select("Codes", expecting: "verificationCodes.row.alpha", screenshot: "mac-codes")
        select("Trash", expecting: "itemList.row.zeta", screenshot: "mac-trash")
        XCTAssertFalse(element("itemList.row.alpha").exists)
        // Trash can scroll the first sidebar row out of the visible outline.
        let sidebar = app.outlines["Sidebar"]
        if !sidebar.staticTexts["All Items"].firstMatch.isHittable {
            sidebar.scroll(byDeltaX: 0, deltaY: 600)
        }
        select("All Items", expecting: "itemList.row.alpha", screenshot: "mac-all")
        XCTAssertFalse(element("itemList.row.zeta").exists)
    }

    func testCancelNewFolderPreservesItemAndList() {
        openItem("alpha")
        let detail = element("verificationCodes.code.alpha")
        XCTAssertTrue(detail.waitForExistence(timeout: 8))
        app.typeKey("n", modifierFlags: [.command, .shift])
        let field = element("sidebar.newFolderName")
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        capture("mac-folder")
        field.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertTrue(detail.exists)
        XCTAssertTrue(element("itemList.row.beta").exists)
    }

    func testContextEditWithoutSelectionAndCancel() {
        element("itemList.row.beta").rightClick()
        let edit = app.menuItems["Edit"].firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 6))
        edit.click()
        let cancel = element("edit.button.discard")
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        capture("mac-edit")
        cancel.click()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 6))
        openItem("alpha")
        XCTAssertFalse(cancel.exists)
        XCTAssertTrue(element("verificationCodes.code.alpha").waitForExistence(timeout: 6))
    }

    func testCreateSheetEnablesFileSave() {
        app.typeKey("n", modifierFlags: .command)
        let cancel = element("edit.button.discard")
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        let name = app.textFields["Name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 6))
        name.click()
        name.typeText("QA sample")
        capture("mac-create")
        let save = element("edit.button.save")
        let enabled = expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: save)
        wait(for: [enabled], timeout: 5)
        let file = app.menuBars.menuBarItems["File"].firstMatch
        file.click()
        let command = file.menuItems["Save"].firstMatch
        XCTAssertTrue(command.waitForExistence(timeout: 5))
        XCTAssertTrue(command.isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        cancel.click()
    }

    func testSearchVaultAndClear() {
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.click()
        field.typeText("Beta")
        XCTAssertTrue(element("itemList.row.alpha").waitForNonExistence(timeout: 6))
        XCTAssertTrue(element("itemList.row.beta").waitForExistence(timeout: 6))
        capture("mac-search")
        field.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("itemList.row.alpha").waitForExistence(timeout: 6))
    }

    // MARK: - US1: one item

    func testDetailPane_showsVerificationCode_forItemWithSeed() {
        openItem("alpha")
        let code = element("verificationCodes.code.alpha")
        XCTAssertTrue(code.waitForExistence(timeout: 10))
        // XCUITest does not surface the accessibility *value* (digits + seconds) for this element,
        // so assert the label here; the digits are verified through the clipboard tests below
        // and the spoken format by unit tests.
        XCTAssertEqual(code.label, "Verification code for Alpha Bank")
        XCTAssertTrue(element("verificationCodes.copy.alpha").exists)
        capture("mac-detail")
    }

    func testDetailPane_showsNoCode_forItemWithoutSeed() {
        openItem("gamma")
        XCTAssertFalse(element("verificationCodes.code.gamma").waitForExistence(timeout: 2))
    }

    func testCopyButton_putsSixDigitCodeOnClipboard() {
        openItem("alpha")
        let copy = element("verificationCodes.copy.alpha")
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        copy.click()
        let pasted = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertNotNil(pasted.range(of: #"^\d{6}$"#, options: .regularExpression), "Clipboard: \(pasted)")
    }

    // MARK: - US2: the list

    func testList_showsOnlyNonTrashedItemsWithSeeds_alphabetically() {
        openVerificationCodes()
        let alpha = element("verificationCodes.row.alpha")
        let beta = element("verificationCodes.row.beta")
        let delta = element("verificationCodes.row.delta")
        XCTAssertTrue(alpha.waitForExistence(timeout: 10))
        XCTAssertTrue(beta.exists)
        XCTAssertTrue(delta.exists)
        XCTAssertFalse(element("verificationCodes.row.gamma").exists, "No seed: not listed")
        XCTAssertFalse(element("verificationCodes.row.zeta").exists, "Trashed: not listed")
        XCTAssertLessThan(alpha.frame.minY, beta.frame.minY)
        XCTAssertLessThan(beta.frame.minY, delta.frame.minY)
    }

    func testList_unusableSeed_showsUnavailable_andNoCopyButton() {
        openVerificationCodes()
        _ = element("verificationCodes.row.delta").waitForExistence(timeout: 10)
        let code = element("verificationCodes.code.delta")
        XCTAssertTrue(code.waitForExistence(timeout: 10))
        let text = [code.label, code.value as? String ?? ""].joined(separator: " ")
        XCTAssertTrue(text.contains("unavailable"), "Element: \(code.debugDescription)")
        XCTAssertFalse(element("verificationCodes.copy.delta").exists)
    }

    func testList_search_filtersRows() {
        openVerificationCodes()
        XCTAssertTrue(element("verificationCodes.row.alpha").waitForExistence(timeout: 10))
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.click()
        // Right after launch the window can still be taking key status, so the first click may
        // not focus the field; click again until it has focus.
        let focused = expectation(for: NSPredicate(format: "hasKeyboardFocus == true"), evaluatedWith: search)
        if XCTWaiter().wait(for: [focused], timeout: 3) != .completed { search.click() }
        search.typeText("Beta")
        XCTAssertTrue(element("verificationCodes.row.beta").waitForExistence(timeout: 5))
        XCTAssertFalse(element("verificationCodes.row.alpha").waitForExistence(timeout: 2))
    }

    func testList_clickingRow_opensItemInDetailPane() {
        openVerificationCodes()
        let row = element("verificationCodes.row.alpha")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        XCTAssertTrue(element("detail.name").waitForExistence(timeout: 5), "Item should open in the detail pane")
        XCTAssertTrue(element("verificationCodes.copy.alpha").waitForExistence(timeout: 5))
    }

    func testList_copyButton_putsCodeOnClipboard() {
        openVerificationCodes()
        let copy = element("verificationCodes.copy.beta")
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        copy.click()
        let pasted = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertNotNil(pasted.range(of: #"^\d{8}$"#, options: .regularExpression), "Clipboard: \(pasted)")
    }

    // MARK: - US3: lock

    func testLock_removesCodes() {
        openVerificationCodes()
        XCTAssertTrue(element("verificationCodes.code.alpha").waitForExistence(timeout: 10))
        app.menuBars.menuBarItems["VaultPass"].click()
        app.menuBars.menuItems["Lock Vault"].click()
        XCTAssertFalse(element("verificationCodes.code.alpha").waitForExistence(timeout: 3),
                       "No code may be visible after lock")
    }
}

@MainActor
final class LargeVaultSelectionJourneyTests: XCTestCase {
    func testScrollAndSwitchDetails() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-vault", "--ui-test-large"]
        app.launch()
        app.activate()
        let window = app.windows.firstMatch
        if !window.waitForExistence(timeout: 3) {
            app.typeKey("o", modifierFlags: [.command, .shift])
        }
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        // Compare only the detail title area, excluding the running TOTP and scroll bars.
        func capture(_ name: String) throws -> Data {
            let screenshot = window.screenshot()
            let shot = XCTAttachment(screenshot: screenshot)
            shot.name = "large-" + name
            shot.lifetime = .keepAlways
            add(shot)
            let image = try XCTUnwrap(screenshot.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let scale = CGFloat(image.width) / window.frame.width
            let rect = CGRect(x: CGFloat(image.width) * 0.5, y: 70 * scale,
                              width: CGFloat(image.width) * 0.32, height: 70 * scale)
            let header = try XCTUnwrap(image.cropping(to: rect.integral))
            return try XCTUnwrap(NSBitmapImageRep(cgImage: header).representation(using: .png, properties: [:]))
        }
        let sidebar = app.outlines["Sidebar"].staticTexts["Codes"].firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 45))
        let baseline = sidebar.frame
        // Querying every descendant makes XCTest instantiate thousands of offscreen cells.
        // Exercise the visible middle column with window-relative mouse input instead.
        let list = window.coordinate(withNormalizedOffset: CGVector(dx: 0.31, dy: 0.45))
        let empty = try capture("0-all")
        list.click()
        var previous = try capture("1-detail")
        XCTAssertNotEqual(empty, previous)
        list.scroll(byDeltaX: 0, deltaY: -1400)
        _ = try capture("2-scrolled")
        for step in 0..<3 {
            list.withOffset(CGVector(dx: 0, dy: CGFloat(step) * 52)).click()
            let header = try capture("switch-\(step)")
            XCTAssertNotEqual(header, previous, "Click should replace the detail header")
            previous = header
            XCTAssertEqual(sidebar.frame.minY, baseline.minY, accuracy: 1)
            XCTAssertEqual(sidebar.frame.height, baseline.height, accuracy: 1)
        }
    }
}
