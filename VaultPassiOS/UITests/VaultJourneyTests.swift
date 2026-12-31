import XCTest

/// The main journeys of the iOS app over the seeded in-memory vault (`UITestFixtures`): no
/// server, no account, no keychain. Each step attaches a screenshot.
@MainActor
final class VaultJourneyTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    private func launch(_ arguments: String...) {
        app.launchArguments = arguments
        app.launch()
    }

    private func shoot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func expect(_ element: XCUIElement, _ what: String) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(what) is missing")
    }

    func testHomeScreenQuickActions() throws {
        launch("--ui-test-vault")
        expect(app.staticTexts["All Items"].firstMatch, "Unlocked test vault")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for (action, destination) in [("Search", app.searchFields.firstMatch),
                                      ("Verification Codes", app.staticTexts["Beta Mail"].firstMatch),
                                      ("New Password", app.textFields["Name"].firstMatch)] {
            XCUIDevice.shared.press(.home)
            let icon = springboard.icons["VaultPass"].firstMatch
            for _ in 0..<3 {
                if icon.waitForExistence(timeout: 1), icon.isHittable { break }
                springboard.swipeLeft()
            }
            try XCTSkipUnless(icon.exists && icon.isHittable, "VaultPass is not on a visible Home Screen page")
            icon.press(forDuration: 1)
            let menu = springboard.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@ AND identifier != %@", action, "spotlight-pill"))
            expect(menu.firstMatch, action)
            let bounds = springboard.frame
            let targets = menu.allElementsBoundByIndex.map(\.frame).filter {
                !$0.isEmpty && bounds.contains($0) && $0.width > $0.height
            }
            let row = try XCTUnwrap(targets.max { $0.width < $1.width }, "Menu row for \(action)")
            springboard.coordinate(withNormalizedOffset: CGVector(dx: row.midX / bounds.width, dy: row.midY / bounds.height)).tap()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 8))
            expect(destination, action)
        }
    }

    func testBrowseOpenEditAndCancel() {
        launch("--ui-test-vault")
        let items = app.tabBars.buttons["Items"]
        expect(items, "Items tab")
        items.tap()
        let row = app.staticTexts["Alpha Bank"]
        expect(row, "Alpha Bank row")
        shoot("items")
        row.tap()
        let edit = app.buttons["Edit"].firstMatch
        expect(edit, "Edit button")
        shoot("detail")
        edit.tap()
        let cancel = app.navigationBars.buttons["Cancel"]
        expect(cancel, "Cancel in the editor")
        shoot("editor")
        app.swipeUp()
        shoot("editor-lower")
        cancel.tap()
        expect(edit, "Detail after the editor closed")
        app.swipeUp()
        shoot("detail-lower")
        let history = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Change History")).firstMatch
        expect(history, "Change History row")
        XCTAssertGreaterThan(history.frame.width, app.frame.width * 0.65)
        history.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.7)).tap()
        let done = app.navigationBars.buttons["Done"].firstMatch
        expect(done, "History dismissal")
        XCTAssertLessThanOrEqual(done.frame.maxX, app.frame.maxX)
        shoot("history-sheet")
        done.tap()
        expect(edit, "Returned to detail")
        app.navigationBars.buttons.firstMatch.tap()
        expect(row, "Returned to list")
        XCTAssertFalse(row.firstMatch.isSelected)
        row.firstMatch.tap()
        expect(edit, "Reopening an item shows its detail")
        XCTAssertFalse(cancel.waitForExistence(timeout: 1), "A consumed edit request must not replay")
        app.navigationBars.buttons.firstMatch.tap()
        expect(row, "Back to list after reopening")
        row.firstMatch.swipeLeft()
        shoot("list-swipe")
    }

    func testWebsiteMatchMenuUsesFullRow() {
        launch("--ui-test-vault")
        let items = app.tabBars.buttons["Items"]
        expect(items, "Items tab")
        items.tap()
        let row = app.staticTexts["Alpha Bank"].firstMatch
        expect(row, "Alpha Bank row")
        row.tap()
        let edit = app.buttons["Edit"].firstMatch
        expect(edit, "Editor")
        edit.tap()
        let add = app.buttons["Add Website or App"].firstMatch
        expect(app.navigationBars["Edit Item"], "Editor sheet")
        reveal(add, "Add Website")
        // Native apps are added by their ID.
        let addApp = app.buttons["Add App for AutoFill…"].firstMatch
        expect(addApp, "Add App")
        addApp.tap()
        let appField = app.alerts["Add App"].textFields.firstMatch
        expect(appField, "App ID field")
        appField.typeText("com.example.mail")
        shoot("add-app-id")
        app.alerts["Add App"].buttons["Add"].tap()
        expect(app.textFields.matching(NSPredicate(format: "value == 'iosapp://com.example.mail'")).firstMatch, "App row")
        add.tap()
        let match = app.buttons["website.matchType"].firstMatch
        expect(match, "Match Type menu")
        XCTAssertGreaterThan(match.frame.width, app.frame.width * 0.65)
        // Bring the whole menu above the URL keyboard without flinging past it.
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48))
        for _ in 0..<3 {
            let distance = match.frame.midY - center.screenPoint.y
            if abs(distance) < 105 { break }
            let drag = max(-210, min(210, distance))
            center.press(forDuration: 0.1, thenDragTo: center.withOffset(CGVector(dx: 0, dy: -drag)),
                         withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTAssertTrue(match.isHittable)
        shoot("website-default")
        match.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5)).tap()
        let exact = app.buttons["Exact"].firstMatch
        expect(exact, "Exact option")
        exact.tap()
        XCTAssertEqual(match.value as? String, "Exact")
    }

    func testReviewDemoSearchSecurityAndCreate() {
        launch("--ui-testing")
        let demo = app.buttons["login.demo"].firstMatch
        expect(demo, "Demo entry")
        demo.tap()
        let security = app.tabBars.buttons["Security"]
        expect(security, "Security tab")
        security.tap()
        let reused = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "reused")).firstMatch
        expect(reused, "Reused passwords in the demo")
        shoot("demo-security")
        app.tabBars.buttons["Items"].tap()
        let create = app.buttons["create.button.newItem"].firstMatch
        expect(create, "New demo item")
        create.tap()
        let kind = app.buttons["Secure Note"].firstMatch
        expect(kind, "Secure Note choice")
        kind.tap()
        let name = app.textFields["Name"].firstMatch
        expect(name, "Note name")
        name.tap()
        name.typeText("Trip plan")
        app.buttons["Save"].firstMatch.tap()
        XCTAssertTrue(name.waitForNonExistence(timeout: 10), "The editor closes after saving")
        shoot("demo-created")
        searchDemo("Trip plan")
        expect(app.staticTexts["Trip plan"].firstMatch, "Created note")
        XCTAssertFalse(app.staticTexts["Travel Visa"].exists)
        app.buttons["demo.exit"].tap()
        expect(demo, "Return to sign in")
    }

    func testSSHKeyConfigBuildsAHostEntry() {
        launch("--ui-testing")
        let demo = app.buttons["login.demo"].firstMatch
        expect(demo, "Demo entry")
        demo.tap()
        app.tabBars.buttons["Items"].tap()
        let create = app.buttons["create.button.newItem"].firstMatch
        expect(create, "New demo item")
        create.tap()
        let kind = app.buttons["SSH Key"].firstMatch
        expect(kind, "SSH Key choice")
        kind.tap()
        let name = app.textFields["Name"].firstMatch
        expect(name, "Key name")
        name.tap()
        name.typeText("Prod Server")
        expect(app.buttons["Import Key File…"].firstMatch, "Key file import")
        for (label, value) in [("Host", "prod"), ("HostName", "10.0.0.5"), ("User", "deploy")] {
            let field = app.textFields[label].firstMatch
            for _ in 0..<4 where !field.isHittable { app.swipeUp(velocity: .slow) }
            expect(field, label)
            field.tap()
            field.typeText(value)
        }
        shoot("ssh-editor")
        // A fixed throwaway Ed25519 key (32 bytes of 0x01), on one line because the field is.
        let key = app.secureTextFields.matching(NSPredicate(format: "label BEGINSWITH %@", "Private Key")).firstMatch
        for _ in 0..<4 where !key.isHittable { app.swipeDown(velocity: .slow) }
        expect(key, "Private Key")
        key.tap()
        key.typeText("-----BEGIN PRIVATE KEY-----MC4CAQAwBQYDK2VwBCIEIAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB-----END PRIVATE KEY-----")
        app.buttons["Save"].firstMatch.tap()
        XCTAssertTrue(name.waitForNonExistence(timeout: 10), "The editor closes after saving")
        searchDemo("Prod Server")
        app.staticTexts["Prod Server"].firstMatch.tap()
        let entry = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "~/.ssh/prod-server", "~/.ssh/prod-server")).firstMatch
        expect(entry, "Host entry with the default identity file")
        shoot("ssh-detail")
        app.buttons["Export key or certificate"].firstMatch.tap()
        app.buttons["Private Key (.p8)"].firstMatch.tap()
        let export = app.navigationBars["Export Private Key"].buttons["Export"]
        expect(export, "Export confirmation")
        shoot("ssh-export-confirm")
        export.tap()
        // The system's save browser, whose confirm button is named by iOS.
        expect(app.navigationBars.buttons.matching(NSPredicate(format: "label IN %@", ["Save", "Move", "Export"]))
            .element(boundBy: 0), "Save browser")
        sleep(2)
        shoot("ssh-export-browser")
    }

    private func searchDemo(_ query: String) {
        let search = app.tabBars.buttons["Search"]
        expect(search, "Normal vault search tab")
        shoot("demo-home")
        search.tap()
        let field = app.searchFields.firstMatch
        expect(field, "Vault search")
        field.tap()
        field.typeText(query)
        shoot("demo-search")
    }

    func testReviewDemoBeforeSignIn() throws {
        launch("--ui-testing")
        let demo = app.buttons["login.demo"].firstMatch
        expect(demo, "Try Demo before sign in")
        shoot("demo-entry")
        demo.tap()
        searchDemo("LDAP")
        let atlas = app.staticTexts["Active Directory LDAP"].firstMatch
        expect(atlas, "Sample login")
        shoot("demo-list")
        atlas.tap()
        let edit = app.buttons["Edit"].firstMatch
        expect(edit, "Demo details")
        shoot("demo-detail")
        edit.tap()
        let name = app.textFields["Name"].firstMatch
        expect(name, "Demo name")
        name.tap()
        name.typeText(" Edited")
        let editedName = try XCTUnwrap(name.value as? String)
        XCTAssertTrue(editedName.contains("Edited"))
        app.buttons["Save"].firstMatch.tap()
        expect(edit, "Saved detail")
        app.navigationBars.buttons.firstMatch.tap()
        expect(app.staticTexts[editedName].firstMatch, "In-memory edit")
        app.buttons["demo.exit"].tap()
        expect(demo, "Return to sign in")
        demo.tap()
        searchDemo("LDAP")
        expect(atlas, "Fresh demo after exit")
        XCTAssertFalse(app.staticTexts[editedName].exists)
        app.buttons["demo.exit"].tap()
    }

    func testDirectoryPresetCanBeAddedAndRemoved() {
        launch("--ui-test-vault")
        let create = app.buttons["create.button.newItem"].firstMatch
        expect(create, "New Item")
        create.tap()
        let login = app.buttons["Login"].firstMatch
        expect(login, "Login choice")
        login.tap()
        let add = app.buttons["Add Field"].firstMatch
        expect(app.navigationBars.buttons["Cancel"].firstMatch, "Editor")
        for _ in 0..<12 {
            if add.exists && add.isHittable && add.frame.midY < app.frame.height * 0.85 { break }
            // From above the keyboard: a swipe that starts on it does not scroll the form.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)))
        }
        expect(add, "Add Field")
        add.tap()
        let preset = app.buttons["Active Directory (LDAP)"].firstMatch
        expect(preset, "Directory preset")
        preset.tap()
        let actions = app.buttons["Actions for section Active Directory (LDAP)"].firstMatch
        expect(actions, "Directory section")
        shoot("directory-fields")
        actions.tap()
        let remove = app.buttons["Delete Section…"].firstMatch
        expect(remove, "Delete section menu")
        remove.tap()
        let confirm = app.buttons["Delete Section"].firstMatch
        expect(confirm, "Confirm removal")
        confirm.tap()
        XCTAssertTrue(actions.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.textFields["Value of Domain"].exists)
    }

    func testCardLabelTapFocusesItsInput() {
        launch("--ui-test-vault")
        let newItem = app.buttons["create.button.newItem"].firstMatch
        expect(newItem, "New Item")
        newItem.tap()
        let card = app.buttons["Card"].firstMatch
        expect(card, "Card choice")
        shoot("new-item-types")
        card.tap()
        let field = app.textFields["Cardholder Name"].firstMatch
        expect(field, "Cardholder field")
        let label = app.staticTexts["Cardholder Name"].firstMatch
        expect(label, "Cardholder label")
        label.tap()
        field.typeText("Taylor")
        XCTAssertEqual(field.value as? String, "Taylor")
        shoot("card-label-focus")
    }

    func testCodesTrashAndFolders() {
        launch("--ui-test-vault")
        let codes = app.staticTexts["Codes"]
        expect(codes, "Codes")
        codes.tap()
        expect(app.staticTexts["Beta Mail"], "Beta Mail code")
        sleep(1)
        shoot("codes")
        app.navigationBars.buttons.firstMatch.tap()
        expect(app.staticTexts["All Items"], "Home")
        app.swipeUp()
        app.swipeUp()
        shoot("home-lower")
        app.staticTexts["Trash"].firstMatch.tap()
        expect(app.staticTexts["Zeta Trashed"], "Trashed item")
        shoot("trash")
        app.staticTexts["Zeta Trashed"].firstMatch.tap()
        expect(app.descendants(matching: .any)["trash.statusBanner"].firstMatch, "Trash notice")
        expect(app.buttons["Restore"].firstMatch, "Restore action")
        XCTAssertFalse(app.buttons["Set Up Passkey on the website"].exists)
        shoot("trash-detail")
        app.navigationBars.buttons.firstMatch.tap()
        expect(app.staticTexts["Zeta Trashed"], "Return to Trash")
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["create.button.newItem"].firstMatch.tap()
        app.buttons["Login"].firstMatch.tap()
        expect(app.textFields["Name"].firstMatch, "Create from Home after Trash")
        shoot("create-after-trash")
    }

    func testAccessibilitySizeCanReachSearchDetailAndEdit() {
        launch("--ui-test-vault", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL")
        let tab = app.tabBars.buttons["Search"]
        expect(tab, "Search tab at accessibility size")
        shoot("ax-home")
        tab.tap()
        let field = app.searchFields.firstMatch
        expect(field, "Accessible search field")
        field.tap()
        field.typeText("beta")
        let result = app.staticTexts["Beta Mail"].firstMatch
        expect(result, "Accessible search result")
        shoot("ax-search")
        XCTAssertTrue(result.isHittable)
        result.tap()
        let edit = app.buttons["Edit"].firstMatch
        expect(edit, "Accessible edit button")
        shoot("ax-detail")
        edit.tap()
        let cancel = app.buttons["Cancel"].firstMatch
        expect(cancel, "Accessible cancel button")
        shoot("ax-editor")
        cancel.tap()
        expect(edit, "Return to detail")
    }

    func testSearchFindsAnItem() {
        launch("--ui-test-vault")
        let search = app.tabBars.buttons["Search"]
        expect(search, "Search tab")
        search.tap()
        let field = app.searchFields.firstMatch
        expect(field, "Search field")
        shoot("search-empty")
        field.tap()
        field.typeText("beta")
        expect(app.staticTexts["Beta Mail"], "Search result")
        XCTAssertFalse(app.staticTexts["Alpha Bank"].exists)
        field.typeText(" m")
        expect(app.staticTexts["Beta Mail"], "Same match after refining query")
        field.typeText(XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue)
        expect(app.staticTexts["Beta Mail"], "Same match after shortening query")
        shoot("search")
        app.staticTexts["Beta Mail"].firstMatch.tap()
        expect(app.buttons["Edit"].firstMatch, "Search result detail")
        app.navigationBars.buttons.firstMatch.tap()
        expect(field, "Search field after returning")
        field.tap()
        field.buttons.firstMatch.tap()
        expect(app.buttons["beta"].firstMatch, "Recent search")
        expect(app.staticTexts["Beta Mail"].firstMatch, "Recently viewed item")
        shoot("search-history")
        app.buttons["beta"].firstMatch.tap()
        expect(app.staticTexts["Beta Mail"].firstMatch, "Replayed search")
        XCTAssertEqual(field.value as? String, "beta")
    }

    private func removeRecentRow(_ row: XCUIElement) {
        row.swipeLeft()
        let action = app.buttons.matching(NSPredicate(format: "label IN %@",
            ["Remove", "Remove from Recently Used", "Remove from Recent Activity"])).firstMatch
        expect(action, "Reveal removal action without opening the item")
        action.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5), "Removed shortcut must disappear")
    }

    func testSwipeRecentlyUsedAcrossHomeAndSearch() {
        launch("--ui-test-vault", "--ui-test-recents")
        let alpha = app.staticTexts["Alpha Bank"].firstMatch
        let beta = app.staticTexts["Beta Mail"].firstMatch
        expect(alpha, "Recently used login on Home")
        expect(beta, "Second shortcut")
        removeRecentRow(alpha)
        XCTAssertTrue(beta.exists)
        app.tabBars.buttons["Search"].tap()
        expect(beta, "Remaining shortcut on Search")
        XCTAssertFalse(alpha.exists)
        let clear = app.buttons["search.clearActivity"].firstMatch
        expect(clear, "Usage-only history is manageable")
        removeRecentRow(beta)
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
        app.tabBars.buttons["Home"].tap()
        expect(app.staticTexts["Codes"].firstMatch, "Home after removal")
        XCTAssertFalse(alpha.exists || beta.exists)
        app.tabBars.buttons["Items"].tap()
        expect(alpha, "Original Alpha item retained")
        expect(beta, "Original Beta item retained")
        beta.tap()
        expect(app.buttons["Edit"].firstMatch, "Original item still opens")
    }

    func testSwipeViewedAndUsedOverlap() {
        launch("--ui-test-vault", "--ui-test-recents")
        let alpha = app.staticTexts["Alpha Bank"].firstMatch
        expect(alpha, "Home shortcut")
        alpha.tap()
        expect(app.buttons["Edit"].firstMatch, "Viewed login")
        app.navigationBars.buttons.firstMatch.tap()
        app.tabBars.buttons["Search"].tap()
        expect(app.staticTexts["Recently Viewed"].firstMatch, "Viewed section")
        XCTAssertEqual(app.staticTexts.matching(identifier: "Alpha Bank").count, 1)
        removeRecentRow(alpha)
        expect(app.staticTexts["Beta Mail"].firstMatch, "Neighbor retained")
        app.tabBars.buttons["Items"].tap()
        expect(alpha, "Removed shortcut still exists in Items")
    }

    func testEmptySearchAndHistoryRemoval() {
        launch("--ui-test-vault")
        let search = app.tabBars.buttons["Search"]
        expect(search, "Search tab")
        search.tap()
        let field = app.searchFields.firstMatch
        expect(field, "Search field")
        field.tap()
        field.typeText("nomatchxyz")
        expect(app.staticTexts["No Results"].firstMatch, "Empty result message")
        let filters = app.buttons["search.filters"].firstMatch
        expect(filters, "Search filter menu")
        XCTAssertTrue(filters.isHittable)
        shoot("no-results")
        field.typeText("\n")
        field.tap()
        field.buttons.firstMatch.tap()
        let history = app.buttons["nomatchxyz"].firstMatch
        expect(history, "Submitted query")
        history.swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(history.waitForNonExistence(timeout: 5))
    }

    func testNoResultsRecoveryAndActivityConfirmation() {
        launch("--ui-test-vault")
        let search = app.tabBars.buttons["Search"]
        expect(search, "Search tab")
        search.tap()
        let field = app.searchFields.firstMatch
        expect(field, "Search field")
        field.tap()
        field.typeText("missing987xyz\n")
        let reset = app.buttons["search.clearQuery"].firstMatch
        expect(reset, "Recover from an empty result")
        reset.tap()
        let term = app.buttons["missing987xyz"].firstMatch
        expect(term, "Clearing input keeps search history")
        let clear = app.buttons["search.clearActivity"].firstMatch
        expect(clear, "Activity action")
        clear.tap()
        let cancel = app.alerts.buttons["Cancel"].firstMatch
        expect(cancel, "Cancel history removal")
        cancel.tap()
        XCTAssertTrue(term.exists)
        clear.tap()
        let confirm = app.alerts.buttons["Clear All Activity"].firstMatch
        expect(confirm, "Confirm history removal")
        confirm.tap()
        XCTAssertTrue(term.waitForNonExistence(timeout: 5))
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
        XCTAssertTrue(field.exists)
    }

    func testConcealedSearchHistoryAfterTabSwitch() {
        launch("--ui-test-vault")
        let search = app.tabBars.buttons["Search"]
        expect(search, "Search tab")
        search.tap()
        let field = app.searchFields.firstMatch
        expect(field, "Search input")
        field.tap()
        field.typeText("beta")
        let result = app.staticTexts["Beta Mail"].firstMatch
        expect(result, "Fixture match")
        let filters = app.buttons["search.filters"].firstMatch
        for _ in 0..<2 {
            filters.tap()
            let option = app.buttons.matching(NSPredicate(format: "label IN %@",
                ["Also search passwords and hidden fields", "Passwords & Hidden Fields"])).firstMatch
            expect(option, "Concealed search toggle")
            option.tap()
        }
        field.tap()
        field.typeText("\n")
        app.tabBars.buttons["Items"].tap()
        expect(app.staticTexts["Alpha Bank"].firstMatch, "All items restored")
        search.tap()
        expect(result, "Restored search")
        field.tap()
        field.typeText("\n")
        field.tap()
        field.buttons.firstMatch.tap()
        expect(app.staticTexts["Search Tips"].firstMatch, "Cleared input")
        XCTAssertFalse(app.buttons["beta"].exists)
    }

    func testSearchFilterMenuAndCombinedTerms() {
        launch("--ui-test-vault")
        app.tabBars.buttons["Search"].tap()
        let field = app.searchFields.firstMatch
        expect(field, "Search field")
        field.tap()
        field.typeText("beta")
        expect(app.staticTexts["Beta Mail"].firstMatch, "Initial match")
        let filters = app.buttons["search.filters"].firstMatch
        filters.tap()
        let hidden = app.buttons.matching(NSPredicate(format: "label IN %@", ["Also search passwords and hidden fields", "Passwords & Hidden Fields"])).firstMatch
        expect(hidden, "Concealed search option")
        XCTAssertTrue(hidden.isHittable)
        shoot("search-filter-menu")
        app.buttons["Logins"].firstMatch.tap()
        expect(app.staticTexts["Beta Mail"].firstMatch, "Filtered login")
        XCTAssertTrue((field.value as? String)?.contains("type:login") == true)
        filters.tap()
        app.buttons["Cards"].firstMatch.tap()
        expect(app.staticTexts["No Results"].firstMatch, "Card type replaces login filter")
        filters.tap()
        app.buttons["Cards"].firstMatch.tap()
        expect(app.staticTexts["Beta Mail"].firstMatch, "Removing filter keeps text")
    }

    func testFilteredSearchRecovery() {
        launch("--ui-test-vault")
        let items = app.tabBars.buttons["Items"]
        expect(items, "Items tab")
        items.tap()
        let menu = app.buttons["Sort and Filter"].firstMatch
        expect(menu, "List options")
        menu.tap()
        app.buttons["Show"].firstMatch.tap()
        app.buttons["Shared"].firstMatch.tap()
        app.tabBars.buttons["Search"].tap()
        let field = app.searchFields.firstMatch
        expect(field, "Search field")
        field.tap()
        field.typeText("beta")
        let reset = app.buttons["Show All Items"].firstMatch
        expect(reset, "Remove the active filter")
        reset.tap()
        expect(app.staticTexts["Beta Mail"].firstMatch, "Result after resetting filter")
    }

    func testBackFromSecurityItemKeepsCategory() {
        launch("--ui-test-vault")
        app.tabBars.buttons["Security"].tap()
        let category = app.staticTexts["Weak Passwords"].firstMatch
        expect(category, "Security recommendations")
        category.tap()
        let finding = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Alpha Bank,")).firstMatch
        expect(finding, "Weak password finding")
        finding.tap()
        expect(app.buttons["Edit"].firstMatch, "Item detail")
        app.navigationBars.buttons.firstMatch.tap()
        expect(finding, "Back should return to the same recommendation")
        XCTAssertTrue(app.navigationBars["Weak Passwords"].exists)
    }

    func testImportExplainsHowToSendPasskeys() {
        launch("--ui-test-vault")
        app.tabBars.buttons["Settings"].tap()
        let entry = app.buttons["settings.import"].firstMatch
        expect(entry, "Import row")
        entry.tap()
        expect(app.navigationBars["Import"], "Import sheet")
        expect(app.staticTexts["Choose what to export, then choose VaultPass."], "1Password steps")
        expect(app.buttons["import.1pux"], "Import file with attachments")
        shoot("import")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Import"].waitForNonExistence(timeout: 5))
    }

    func testImportPreviewsAnItemShowsProgressAndReturnsHome() {
        launch("--ui-test-vault", "--ui-test-import")
        let preview = app.buttons["Preview Imported Site 1"].firstMatch
        expect(app.navigationBars["Import"], "Import review")
        for _ in 0..<6 where !preview.isHittable { app.swipeUp() }
        expect(preview, "Preview button")
        shoot("import-review")
        preview.tap()
        expect(app.staticTexts["detail.name"].firstMatch, "The item's own detail view")
        XCTAssertTrue(app.staticTexts["sample@example.com"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["sample-1"].exists, "The password stays hidden until revealed")
        XCTAssertFalse(app.buttons["Add Attachment"].exists, "Nothing can be added to an item that is not saved yet")
        shoot("import-preview")
        let donePreview = app.buttons["import.preview.done"].firstMatch
        donePreview.tap()
        XCTAssertTrue(donePreview.waitForNonExistence(timeout: 10), "The preview must close before reviewing the destination")
        let start = app.buttons["import.confirm"].firstMatch
        expect(start, "Import button")
        // The account-free fixture has no destination switch. Avoid six unnecessary swipes
        // and require a real confirmation whenever the account choice blocks import.
        if !start.isEnabled {
            let destination = app.switches["import.destination"].firstMatch
            for _ in 0..<6 where !destination.isHittable { app.swipeDown() }
            XCTAssertTrue(destination.isHittable)
            destination.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }
        XCTAssertTrue(start.isEnabled)
        start.tap()
        expect(app.progressIndicators["import.progress"].firstMatch, "Overall progress")
        shoot("import-progress")
        let done = app.alerts["Import"]
        XCTAssertTrue(done.waitForExistence(timeout: 30), "The result is told at home")
        XCTAssertFalse(app.navigationBars["Import"].exists)
        shoot("import-finished")
        done.buttons["OK"].tap()
        XCTAssertTrue(app.tabBars.buttons["Home"].isSelected)
    }

    /// Scrolls the editor until `element` can be tapped.
    private func reveal(_ element: XCUIElement, _ what: String) {
        for _ in 0..<12 where !(element.exists && element.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(element.isHittable, "\(what) cannot be reached")
    }

    /// Each choice of the login editor opens in its own titled sheet that can be closed.
    func testLoginEditorPickers() {
        launch("--ui-test-vault", "--ui-test-open-item", "alpha", "--ui-test-edit")
        let generate = app.buttons["generator.button.trigger"].firstMatch
        XCTAssertTrue(app.navigationBars.buttons["Cancel"].waitForExistence(timeout: 20), "Editor")
        reveal(generate, "Password generator button")
        generate.tap()
        expect(app.navigationBars["Password Generator"], "Generator title")
        shoot("edit-generator")
        app.navigationBars["Password Generator"].buttons["Cancel"].tap()

        let signIn = app.buttons["edit.signInWith"].firstMatch
        reveal(signIn, "Sign in with")
        shoot("edit-credentials")
        signIn.tap()
        expect(app.navigationBars["Sign in with"], "Sign in with title")
        shoot("edit-sign-in-picker")
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("beta")
        let beta = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Beta Mail'")).firstMatch
        expect(beta, "Search result")
        beta.tap()
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        XCTAssertTrue((signIn.value as? String ?? "").contains("Beta Mail"), "Chosen login shows in the form")

        let prefer = app.switches["Prefer on this site"].firstMatch
        reveal(prefer, "Prefer on this site")
        prefer.switches.firstMatch.tap()
        XCTAssertEqual(prefer.value as? String, "1")
        app.swipeUp()
        shoot("edit-custom-fields")
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'vaultpass:' OR value CONTAINS 'vaultpass:'"))
            .firstMatch.exists, "Internal field names must not show")

        let change = app.buttons["Change Icon"].firstMatch
        reveal(change, "Change Icon")
        shoot("edit-metadata")
        change.tap()
        expect(app.navigationBars["Icon"], "Icon title")
        shoot("edit-icon-symbols")
        app.buttons["cart"].firstMatch.tap()
        expect(app.buttons["Use Automatic Icon"].firstMatch, "Way back to the automatic icon")
        app.buttons["Image"].firstMatch.tap()
        expect(app.buttons["Choose from Photos"].firstMatch, "Photo library")
        shoot("edit-icon-image")
        app.navigationBars["Icon"].buttons["Done"].tap()

        let related = app.buttons["edit.relatedItems"].firstMatch
        reveal(related, "Related items")
        related.tap()
        expect(app.navigationBars["Related Items"], "Related Items title")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Beta Mail'")).firstMatch.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Gamma No Seed'")).firstMatch.tap()
        shoot("edit-related-picker")
        app.navigationBars["Related Items"].buttons["Done"].tap()
        expect(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Remove Beta Mail'")).firstMatch, "Related item in the form")
        shoot("edit-related")
        // Choosing an icon must not put back what was changed in the form before it.
        for _ in 0..<8 where !(signIn.exists && signIn.isHittable) { app.swipeDown() }
        XCTAssertTrue((signIn.value as? String ?? "").contains("Beta Mail"), "Sign in with survives the icon change")
    }

    /// "+82" typed into the phone field picks the country; both country lists are full sheets.
    func testPhoneCountryAndCountryPickers() {
        launch("--ui-test-vault", "--ui-test-detail-samples", "--ui-test-open-item", "home", "--ui-test-edit")
        XCTAssertTrue(app.navigationBars.buttons["Cancel"].waitForExistence(timeout: 20), "Editor")
        let code = app.buttons["edit.phoneCountry"].firstMatch
        reveal(code, "Phone country")
        shoot("edit-phone")
        let phone = app.textFields.matching(NSPredicate(format: "placeholderValue == 'Phone number'")).firstMatch
        phone.tap()
        if let old = phone.value as? String, old != "Phone number" {
            phone.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
        }
        phone.typeText("+81")
        XCTAssertTrue((code.value as? String ?? "").contains("+81"), "Country chosen while typing: \(code.value ?? "")")
        phone.typeText("9012345678")
        XCTAssertEqual(phone.value as? String, "9012345678")
        shoot("edit-phone-typed")
        code.tap()
        expect(app.navigationBars["Country Code"], "Country Code title")
        shoot("edit-calling-codes")
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("82")
        let korea = app.buttons.matching(NSPredicate(format: "label CONTAINS '+82'")).firstMatch
        expect(korea, "Found by number")
        korea.tap()
        XCTAssertTrue(code.waitForExistence(timeout: 10))
        XCTAssertTrue((code.value as? String ?? "").contains("+82"))
        let country = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Country' AND NOT label CONTAINS 'code'")).firstMatch
        reveal(country, "Country")
        country.tap()
        expect(app.navigationBars["Country"], "Country title")
        shoot("edit-country")
        app.navigationBars["Country"].buttons["Cancel"].tap()
        expect(country, "Back in the form")
    }

    /// The Send editor fits the phone's width and keeps its actions in the navigation bar.
    func testSendEditorFitsTheScreen() {
        launch("--ui-test-vault")
        expect(app.tabBars.buttons["Home"], "Home tab")
        let sends = app.staticTexts["Sends"].firstMatch
        for _ in 0..<6 where !(sends.exists && sends.isHittable) { app.swipeUp() }
        sends.tap()
        let new = app.buttons["New Send"].firstMatch
        expect(new, "New Send")
        new.tap()
        let create = app.navigationBars.buttons["Create Send"]
        expect(create, "Create Send in the navigation bar")
        XCTAssertLessThanOrEqual(create.frame.maxX, app.frame.width)
        shoot("edit-send")
        app.navigationBars.buttons["Cancel"].firstMatch.tap()
        expect(new, "Back in Sends")
    }

    func testOptionalDatesInTemplate() {
        launch("--ui-test-vault", "--ui-test-detail-samples", "--ui-test-open-item", "software", "--ui-test-edit")
        XCTAssertTrue(app.navigationBars.buttons["Cancel"].waitForExistence(timeout: 20), "Editor")
        let clear = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Clear '")).firstMatch
        let add = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Add ' AND label ENDSWITH 'Date'")).firstMatch
        reveal(add, "Add date")
        shoot("edit-dates-empty")
        add.tap()
        expect(clear, "Clear button once a date is set")
        shoot("edit-dates-set")
    }

    func testNewItemSettingsGeneratorAndSecurity() {
        launch("--ui-test-vault")
        let home = app.tabBars.buttons["Home"]
        expect(home, "Home tab")
        app.tabBars.buttons["Security"].tap()
        sleep(2)
        shoot("security")
        app.tabBars.buttons["Settings"].tap()
        expect(app.staticTexts["AutoFill"], "AutoFill settings")
        shoot("settings")
        app.staticTexts["Security"].firstMatch.tap()
        expect(app.staticTexts["Auto-Lock"], "Security settings")
        shoot("settings-security")
        home.tap()
        app.swipeUp()
        app.swipeUp()
        app.staticTexts["Password Generator"].tap()
        sleep(1)
        shoot("generator")
    }

    /// Sync problems live in Settings: the tab carries a badge, Home no banner.
    func testSyncProblemIsBadgedAndExplainedInSettings() {
        launch("--ui-test-vault", "--ui-test-sync-problem")
        let settings = app.tabBars.buttons["Settings"]
        expect(settings, "Settings tab")
        shoot("sync-problem-home")
        settings.tap()
        let attention = app.descendants(matching: .any)["settings.syncAttention"].firstMatch
        expect(attention, "Attention row")
        shoot("sync-problem-settings")
        attention.tap()
        expect(app.staticTexts["Needs Attention"], "Problems section")
        XCTAssertTrue(app.buttons["Reconnect"].exists)
        XCTAssertTrue(app.buttons["Discard…"].exists)
        shoot("sync-problem-details")
        // Unreadable items: named when possible, opened to fix, or deleted when nothing is readable.
        expect(app.staticTexts["Gamma No Seed"].firstMatch, "Partly readable item")
        XCTAssertTrue(app.staticTexts["Unnamed Card"].exists)
        XCTAssertFalse(app.buttons["Delete…"].firstMatch.isEnabled, "Offline: nothing can be deleted")
        shoot("sync-problem-unreadable")
        app.buttons["Open"].firstMatch.tap()
        expect(app.buttons["Edit"].firstMatch, "Opened item")
        shoot("sync-problem-opened")
    }

    /// Set Up Codes In / Camera: an `otpauth:` link opens the code setup sheet over the vault.
    func testSetupLinkOpensVerificationCodeSheet() {
        launch("--ui-test-vault")
        expect(app.tabBars.buttons["Items"], "Vault")
        app.open(URL(string: "otpauth://totp/Example:alice@example.com?secret=JBSWY3DPEHPK3PXP&issuer=Example")!)
        expect(app.navigationBars["Set Up Verification Code"], "Setup sheet")
        expect(app.buttons["Add Code"], "Add Code")
        shoot("setup-link-sheet")
        // Saving needs a writable server; the fixture vault refuses every request.
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Set Up Verification Code"].waitForNonExistence(timeout: 5), "Closed without a crash")
    }

    func testCollectionActionsOfferRenameAndConfirmDeletion() {
        launch("--ui-test-vault", "--ui-test-collection")
        let actions = app.buttons["Actions for Design"].firstMatch
        if !actions.waitForExistence(timeout: 5) || !actions.isHittable { app.swipeUp() }
        expect(actions, "Visible collection actions")
        actions.tap()
        app.buttons["Rename…"].firstMatch.tap()
        let prompt = app.alerts["Rename Collection"]
        expect(prompt, "Rename collection")
        XCTAssertEqual(prompt.textFields.firstMatch.value as? String, "Design")
        let field = prompt.textFields.firstMatch
        field.tap()
        field.typeText(" Updated")
        XCTAssertTrue(prompt.buttons["Save"].isEnabled)
        XCTAssertTrue((field.value as? String)?.contains("Updated") == true)
        prompt.buttons["Cancel"].tap()
        app.staticTexts["Design"].firstMatch.press(forDuration: 1)
        app.buttons["Delete…"].firstMatch.tap()
        let confirmation = app.alerts["Delete Collection?"]
        expect(confirmation, "Confirm collection deletion")
        confirmation.buttons["Cancel"].tap()
        expect(actions, "Cancel retains the collection")
    }

    func testFolderActionsOpenRenameWithCurrentName() {
        launch("--ui-test-vault", "--ui-test-sign-in-link")
        let actions = app.buttons["Actions for Work"].firstMatch
        if !actions.waitForExistence(timeout: 5) || !actions.isHittable { app.swipeUp() }
        expect(actions, "Visible folder actions")
        actions.tap()
        app.buttons["Rename…"].firstMatch.tap()
        let prompt = app.alerts["Rename Folder"]
        expect(prompt, "Rename folder")
        XCTAssertEqual(prompt.textFields.firstMatch.value as? String, "Work")
        let field = prompt.textFields.firstMatch
        field.tap()
        field.typeText(" Updated")
        XCTAssertTrue(prompt.buttons["Save"].isEnabled)
        XCTAssertTrue((field.value as? String)?.contains("Updated") == true)
        prompt.buttons["Cancel"].tap()
        expect(actions, "Cancel retains the folder")
    }

    func testLinkedSignInLayoutFolderIconAndNeverLock() {
        launch("--ui-test-vault", "--ui-test-sign-in-link")
        let work = app.staticTexts["Work"].firstMatch
        if !work.waitForExistence(timeout: 5) || !work.isHittable { app.swipeUp() }
        expect(work, "Folder row")
        work.press(forDuration: 1)
        app.buttons["Change Icon…"].tap()
        expect(app.navigationBars["Icon for Work"], "Icon picker")
        shoot("folder-icon-picker")
        app.buttons["briefcase"].firstMatch.tap()
        expect(work, "Folder row again")
        shoot("folder-icon-chosen")

        app.tabBars.buttons["Items"].tap()
        let item = app.staticTexts["Gamma No Seed"].firstMatch
        expect(item, "Item with a linked sign-in")
        item.tap()
        let linked = app.buttons["item.signInAccount"].firstMatch
        expect(linked, "Linked login")
        XCTAssertTrue(linked.label.contains("Alpha Bank") && linked.label.contains("user-alpha"), linked.label)
        shoot("linked-sign-in")
        let change = app.buttons["item.changeOrder"].firstMatch
        if !change.isHittable { app.swipeUp() }
        change.tap()
        expect(app.staticTexts["Credentials"].firstMatch, "Sections")
        shoot("change-order")
        let first = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Sign in with'")).matching(NSPredicate(format: "label BEGINSWITH 'Reorder'")).firstMatch
        let handle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reorder Credentials'")).firstMatch
        expect(handle, "Reorder control")
        handle.press(forDuration: 0.6, thenDragTo: first)
        app.buttons["Done"].tap()
        app.swipeDown()
        let credentials = app.staticTexts["user-gamma"].firstMatch
        expect(credentials, "Own credentials")
        XCTAssertLessThan(credentials.frame.minY, linked.frame.minY, "The moved section comes first")
        shoot("order-changed")
        if !change.isHittable { app.swipeUp() }
        change.tap()
        let reset = app.buttons["Use Standard Order"]
        for _ in 0..<3 where !reset.isHittable { app.swipeUp() }
        reset.tap()
        XCTAssertFalse(reset.isEnabled)
        app.buttons["Done"].tap()
        app.swipeDown()

        app.tabBars.buttons["Settings"].tap()
        app.staticTexts["Security"].firstMatch.tap()
        let never = app.switches["settings.neverLock"].firstMatch
        if !never.waitForExistence(timeout: 3) || !never.isHittable { app.swipeUp() }
        never.switches.firstMatch.tap()
        expect(app.alerts["Never lock this vault?"], "Confirmation")
        shoot("never-lock-confirmation")
        app.alerts.buttons["Cancel"].tap()
        XCTAssertEqual(never.value as? String, "0")
        shoot("never-lock-settings")
    }

    func testWiFiCardAndAddressMap() {
        launch("--ui-test-vault", "--ui-test-detail-samples")
        app.tabBars.buttons["Items"].tap()
        let wifi = app.staticTexts["Cafe Network"].firstMatch
        expect(wifi, "Wi-Fi note")
        wifi.tap()
        let show = app.buttons["Show QR Code"].firstMatch
        expect(show, "QR button")
        XCTAssertFalse(app.staticTexts["wifi_password"].exists, "Wi-Fi fields are not repeated as custom fields")
        show.tap()
        expect(app.buttons["Hide QR Code"].firstMatch, "QR shown")
        shoot("wifi-qr")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let home = app.staticTexts["Discord (디스코드) Home Address"].firstMatch
        expect(home, "Address item")
        home.tap()
        app.swipeUp()
        expect(app.buttons["Open in Maps"].firstMatch, "Map row")
        sleep(4)
        shoot("address-map")
    }

    func testGeneratorAndSyncSettingsScreens() {
        launch("--ui-test-vault")
        let settings = app.tabBars.buttons["Settings"]
        expect(settings, "Settings tab")
        settings.tap()
        app.staticTexts["Generator"].firstMatch.tap()
        let options = app.buttons["Password and Passphrase Options"].firstMatch
        expect(options, "Password options entry")
        expect(app.switches["Include a special character"].firstMatch, "Username symbol option")
        shoot("generator-settings")
        options.tap()
        expect(app.navigationBars["Password Generator"].firstMatch, "Password generator")
        expect(app.switches.firstMatch, "Character options")
        shoot("password-options")
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        app.staticTexts["Sync and iCloud"].firstMatch.tap()
        expect(app.switches["Sync non-secret settings between devices"].firstMatch, "Sync options")
        shoot("sync-settings")
    }

    func testHistorySyncIsSeparateAndOptIn() {
        launch("--ui-test-vault")
        let settings = app.tabBars.buttons["Settings"]
        expect(settings, "Settings tab")
        settings.tap()
        app.staticTexts["Sync and iCloud"].firstMatch.tap()
        let history = app.switches["Sync encrypted activity history"].firstMatch
        expect(history, "Activity history option")
        XCTAssertEqual(history.value as? String, "0")
        if !history.isHittable { app.swipeUp() }
        let preferences = app.switches["Sync non-secret settings between devices"].firstMatch
        let original = preferences.value as? String
        // SwiftUI exposes the full row as a switch. Tap the trailing control itself.
        let control = CGVector(dx: 0.92, dy: 0.5)
        history.coordinate(withNormalizedOffset: control).tap()
        shoot("history-sync")
        let clear = app.buttons["Clear Synced Activity History…"].firstMatch
        expect(clear, "Clear history action")
        XCTAssertEqual(history.value as? String, "1")
        XCTAssertEqual(preferences.value as? String, original)
        history.coordinate(withNormalizedOffset: control).tap()
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
        XCTAssertEqual(history.value as? String, "0")
    }

    func testLockedScreen() {
        launch("--ui-test-locked")
        expect(app.secureTextFields.firstMatch, "Master password field")
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        shoot("locked")
    }

    func testDemoOpensFromSettingsWhileSignedIn() {
        launch("--ui-test-vault")
        let settings = app.tabBars.buttons["Settings"]
        expect(settings, "Settings tab")
        settings.tap()
        let demo = app.buttons["settings.demo"].firstMatch
        for _ in 0..<6 where !demo.isHittable { app.swipeUp() }
        demo.tap()
        searchDemo("LDAP")
        expect(app.staticTexts["Active Directory LDAP"].firstMatch, "Sample login")
        app.buttons["demo.exit"].tap()
        // Not the tab bar: it collapses while Settings is scrolled down.
        expect(demo, "Back in Settings")
        XCTAssertTrue(demo.isHittable)
    }

    /// App Review must reach the demo from the lock screen too, without a password.
    func testDemoOpensFromTheLockScreen() {
        launch("--ui-test-locked")
        let demo = app.buttons["unlock.demo"].firstMatch
        expect(demo, "Try Demo on the lock screen")
        demo.tap()
        searchDemo("LDAP")
        expect(app.staticTexts["Active Directory LDAP"].firstMatch, "Sample login")
        app.buttons["demo.exit"].tap()
        expect(app.secureTextFields.firstMatch, "Back on the lock screen")
    }
}

extension VaultJourneyTests {
    func testDemoHundredThousandSearch() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VAULTPASS_100K_QA"] == "1")
        launch()
        let demo = app.buttons["login.demo"].firstMatch
        expect(demo, "Demo entry")
        demo.tap()
        let picker = app.buttons["demo.vaults"].firstMatch
        expect(picker, "Demo vault picker")
        picker.tap()
        let enable = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label BEGINSWITH %@",
            "demo.enable100k", "Enable 100,000")).firstMatch
        expect(enable, "Large dataset option")
        enable.tap()
        let search = app.searchFields.firstMatch
        expect(search, "Search during indexing")
        search.tap()
        let start = ContinuousClock.now
        search.typeText("QA 100000")
        let result = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "demo.item.QA 100000 ")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 60))
        print("DEMO_100K_UI search-to-result", start.duration(to: .now))
        XCTAssertTrue(result.isHittable)
        result.tap()
        expect(app.buttons["demo.edit"].firstMatch, "Open last synthetic item")
    }

    func testDemoMultiServerSharedAndLargeVault() {
        launch()
        let demo = app.buttons["login.demo"].firstMatch
        expect(demo, "Demo entry")
        demo.tap()
        let picker = app.buttons["demo.vaults"].firstMatch
        func choose(_ key: String) {
            expect(picker, "Demo vault picker")
            picker.tap()
            let name = String(key.drop(while: { $0 != "." }).dropFirst())
            let option = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label BEGINSWITH %@", "demo." + key, name)).firstMatch
            expect(option, key)
            option.tap()
        }
        let first = app.buttons["demo.item.Team 00001 Bank"].firstMatch
        choose("scope.Atlas Team")
        expect(first, "Editor collection")
        first.tap()
        expect(app.buttons["demo.edit"].firstMatch, "Team editor")
        app.navigationBars.buttons.firstMatch.tap()
        choose("account.Sam · Atlas")
        expect(app.buttons["demo.item.Sam 00001 Bank"].firstMatch, "Sam personal vault")
        choose("scope.Atlas Team")
        expect(first, "Shared item")
        first.tap()
        expect(app.staticTexts["Read only"].firstMatch, "Reader permissions")
        XCTAssertFalse(app.buttons["demo.edit"].exists)
        shoot("demo-read-only")
        app.navigationBars.buttons.firstMatch.tap()
        choose("account.Alex · Home")
        expect(app.buttons["demo.item.Home 00001 Bank"].firstMatch, "Independent server")
        picker.tap()
        XCTAssertFalse(app.buttons["Atlas Team"].exists)
        shoot("demo-accounts")
        app.buttons["Alex · Atlas"].firstMatch.tap()
        choose("scope.Large Vault")
        expect(app.buttons["demo.item.Load 00001 Bank"].firstMatch, "10k vault loaded")
        shoot("demo-large")
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("Load 10000")
        let last = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "demo.item.Load 10000 ")).firstMatch
        expect(last, "Last of 10,000")
        XCTAssertFalse(app.buttons["demo.item.Load 00001 Bank"].exists)
        shoot("demo-last-result")
        last.tap()
        expect(app.staticTexts["Read only"].firstMatch, "Last item detail")
    }
}

extension VaultJourneyTests {
    func testMassiveVaultScrollAndReturn() {
        launch("--ui-test-vault", "--ui-test-large")
        XCTAssertTrue(app.buttons["home.allFavorites"].firstMatch.waitForExistence(timeout: 45))
        app.tabBars.buttons["Items"].tap()
        let first = app.staticTexts["Bank 1"].firstMatch
        expect(first, "First login in All Items")
        let initial = first.frame.minY
        shoot("large-0-all")
        first.tap()
        expect(app.buttons["Edit"].firstMatch, "First login detail")
        shoot("large-1-detail")
        app.navigationBars.buttons.firstMatch.tap()
        expect(first, "Return to All Items")
        XCTAssertEqual(first.frame.minY, initial, accuracy: 1)
        for _ in 0..<3 { app.swipeUp() }
        shoot("large-2-scrolled")
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.48))
        middle.tap()
        expect(app.buttons["Edit"].firstMatch, "Scrolled login detail")
        shoot("large-3-open")
        app.navigationBars.buttons.firstMatch.tap()
        expect(app.navigationBars["All Items"].firstMatch, "Returned to the scrolled list")
        shoot("large-4-return")
        XCTAssertFalse(first.isHittable, "Returning should not reset the list to the first item")
    }

    func testLargeHomeOpensAllFavorites() {
        launch("--ui-test-vault", "--ui-test-large")
        let header = app.buttons["home.allFavorites"].firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 45))
        shoot("home-favorites")
        header.tap()
        expect(app.navigationBars["Favorites"].firstMatch, "Full Favorites list")
        expect(app.staticTexts["Cloud 100"].firstMatch, "Favorite login")
        shoot("favorites-list")
        let row = app.staticTexts["Cloud 100"].firstMatch
        let before = row.frame
        row.tap()
        expect(app.buttons["Edit"].firstMatch, "Favorite detail")
        shoot("large-detail")
        app.navigationBars.buttons.firstMatch.tap()
        expect(row, "Return to Favorites")
        XCTAssertEqual(row.frame.minY, before.minY, accuracy: 1)
        shoot("large-return")
        app.swipeUp()
        shoot("large-scroll")
    }

    func testBulkSelectionSurvivesTrashCancellation() {
        launch("--ui-test-vault")
        app.tabBars.buttons["Items"].tap()
        expect(app.staticTexts["Alpha Bank"].firstMatch, "Items loaded")
        app.buttons["Sort and Filter"].firstMatch.tap()
        app.buttons["Select Items"].firstMatch.tap()
        let selectAll = app.buttons["Select All"].firstMatch
        expect(selectAll, "Select all")
        selectAll.tap()
        let deselect = app.buttons["Deselect All"].firstMatch
        expect(deselect, "All items selected")
        shoot("bulk-selection")
        let trash = app.buttons["bulk.trash"].firstMatch
        expect(trash, "Bulk trash action")
        XCTAssertTrue(trash.isHittable)
        trash.tap()
        let cancel = app.buttons["Cancel"].firstMatch
        expect(cancel, "Trash confirmation")
        cancel.tap()
        expect(deselect, "Selection after cancel")
        deselect.tap()
        expect(selectAll, "Clear selection")
    }
}

#if targetEnvironment(simulator)
/// Opt-in system UI integration. Run Scripts/safari-qa.py with a localhost certificate
/// trusted on a disposable QA simulator. Enable the Safari extension and AutoFill there.
extension VaultJourneyTests {
    func testSafariLocalIntegration() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("VaultPass-Integration-QA") == true else {
            throw XCTSkip("Requires an isolated VaultPass-Integration-QA simulator")
        }
        let url = try XCTUnwrap(URL(string: "https://127.0.0.1:47886/"))
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              String(decoding: data, as: UTF8.self).contains("<title>VaultPass QA</title>") else {
            throw XCTSkip("Start the local Safari QA fixture before running this integration test")
        }
        // A simulator reinstall can turn the provider off. Only restore this on the
        // explicitly opted-in disposable test device, never on a developer's device.
        if ProcessInfo.processInfo.environment["VAULTPASS_QA_PROVIDER"] == "1",
           ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "VaultPass-Integration-QA" {
            let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
            settings.launch()
            func openSetting(_ label: String) {
                let row = settings.staticTexts[label].firstMatch
                for _ in 0..<4 {
                    if row.waitForExistence(timeout: 1), row.isHittable { break }
                    settings.swipeUp()
                }
                expect(row, label)
                row.tap()
            }
            if !settings.navigationBars["AutoFill & Passwords"].waitForExistence(timeout: 2) {
                if !settings.navigationBars["General"].exists { openSetting("General") }
                openSetting("AutoFill & Passwords")
            }
            let named = settings.switches.matching(NSPredicate(format: "label CONTAINS %@", "VaultPass")).firstMatch
            let provider = named.waitForExistence(timeout: 2) ? named :
                settings.cells.containing(.staticText, identifier: "VaultPass").switches.firstMatch
            expect(provider, "QA AutoFill provider")
            if provider.value as? String == "0" {
                provider.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
                let consent = settings.alerts.buttons["Enable"].firstMatch
                if consent.waitForExistence(timeout: 2) { consent.tap() }
            }
            XCTAssertEqual(provider.value as? String, "1")
        }
        let browser = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        browser.launch()
        if browser.buttons["Not Now"].firstMatch.exists { browser.buttons["Not Now"].firstMatch.tap() }
        func tap(_ label: String) {
            let control = browser.descendants(matching: .any)[label].firstMatch
            expect(control, label)
            control.tap()
        }
        // Safari may display personal browser data, so do not attach its screen to test results.
        XCUIDevice.shared.system.open(url)
        let user = browser.webViews.textFields.firstMatch
        expect(user, "Local HTTPS form")
        tap("MoreMenuButton")
        tap("VaultPass")
        let unlock = browser.buttons["Unlock with biometrics"].firstMatch
        expect(unlock, "Native extension ready")
        unlock.tap()
        let message = browser.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "No saved vault")).firstMatch
        expect(message, "Signed-out native response")
        browser.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.13)).tap()
        user.tap()
        user.typeText("sample")
        let password = browser.webViews.secureTextFields.firstMatch
        password.tap()
        password.typeText("ExampleOnly123!")
        browser.webViews.buttons["Sign in"].firstMatch.tap()
        let provider = browser.alerts.buttons["VaultPass"].firstMatch
        expect(provider, "System save chooser")
        provider.tap()
        expect(browser.secureTextFields["Master password"].firstMatch, "VaultPass unlock")
        if browser.buttons["Cancel"].firstMatch.exists { browser.buttons["Cancel"].firstMatch.tap() }
    }
}
#endif

#if targetEnvironment(simulator)
extension VaultJourneyTests {
    /// Opt-in sampling windows for a separate process CPU observer, using only the seeded vault.
    private func launchProfileVault() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "VaultPass-Integration-QA")
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VAULTPASS_CPU_QA"] == "1")
        launch("--ui-test-vault", "--ui-test-large")
        XCTAssertTrue(app.buttons["home.allFavorites"].firstMatch.waitForExistence(timeout: 45))
    }

    private func mark(_ name: String) { print("VP_CPU_MARK", name, Date().timeIntervalSince1970) }
    private func idle(_ name: String, seconds: UInt32 = 12) {
        sleep(2)
        mark(name)
        sleep(seconds)
        mark("end")
    }

    func testLargeVaultCPUWindows() throws {
        try launchProfileVault()
        idle("home")
        app.tabBars.buttons["Settings"].tap()
        expect(app.staticTexts["AutoFill"].firstMatch, "Settings")
        idle("settings")
        app.tabBars.buttons["Home"].tap()
        expect(app.staticTexts["Codes"].firstMatch, "Home categories")
        app.staticTexts["Codes"].firstMatch.tap()
        expect(app.navigationBars["Codes"].firstMatch, "Codes")
        idle("codes", seconds: 32)
        mark("scroll")
        app.swipeUp()
        app.swipeUp()
        mark("end")
    }

    func testSearchCPUWindows() throws {
        try launchProfileVault()
        let search = app.tabBars.buttons["Search"]
        expect(search, "Expanded tab bar")
        search.tap()
        let field = app.searchFields.firstMatch
        expect(field, "Search")
        field.tap()
        mark("typing")
        field.typeText("Cloud 100")
        expect(app.staticTexts["Cloud 100"].firstMatch, "Indexed match")
        mark("end")
        idle("results")
        XCUIDevice.shared.press(.home)
        idle("background", seconds: 15)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    }
}
#endif
