#if DEBUG
import Foundation

/// XCUITest seam for the iOS Safari web extension (`VaultPassiOS/UITests/SafariExtensionJourneyTests`):
/// an in-memory vault the extension uses instead of the device's encrypted offline copy, so the
/// in-field menu can be driven end to end in the Simulator's Safari against local test pages.
///
/// Compiled out of Release builds (`#if DEBUG`), like `UITestFixtures`, so a shipping password
/// manager has no test vault. Turned on only by the app launched with `--ui-test-safari-fixture`,
/// which writes an expiry `window` ahead into the App Group preferences; an expired or absent
/// mark means the real vault. Made-up names and values only.
enum SafariFixture {
    static let launchArgument = "--ui-test-safari-fixture"
    static let key = "uiTest.safariFixture.until"
    static let window: TimeInterval = 30 * 60

    static func isActive(in store: UserDefaults? = SharedPreferences.store, now: Date = Date()) -> Bool {
        guard let until = store?.object(forKey: key) as? Double else { return false }
        return until > now.timeIntervalSince1970
    }

    /// Called by the app at launch (DEBUG): marks the fixture on, with the in-field menu, or clears it.
    /// The mark goes to the App Group itself: `SharedPreferences.store` is nil in the app's fixture
    /// runs (`FixtureIsolation`), and the extension, a separate process, must read it there.
    static func apply(arguments: [String] = CommandLine.arguments,
                      store: UserDefaults? = UserDefaults(suiteName: SharedPreferences.appGroup), now: Date = Date()) {
        guard arguments.contains(launchArgument) else {
            store?.removeObject(forKey: key)
            return
        }
        store?.set(now.addingTimeInterval(window).timeIntervalSince1970, forKey: key)
        SafariInlineMenuPreference.setEnabled(true, in: store)
    }

    static let site = "https://localhost:8443"
    private static let date = Date(timeIntervalSince1970: 1_700_000_000)

    static var items: [VaultItem] {
        [
            VaultItem(id: "fixture-login", name: "Test Site", isFavorite: false, isDeleted: false, creationDate: date, revisionDate: date,
                      content: .login(LoginContent(username: "alice@example.test", password: "Fixture-Pass-1",
                                                   uris: [LoginURI(uri: site, matchType: nil)], totp: nil, notes: nil, customFields: []))),
            VaultItem(id: "fixture-login-2", name: "Test Site (work)", isFavorite: false, isDeleted: false, creationDate: date, revisionDate: date,
                      content: .login(LoginContent(username: "bob@example.test", password: "Fixture-Pass-2",
                                                   uris: [LoginURI(uri: site, matchType: nil)], totp: nil, notes: nil, customFields: []))),
        ]
    }

    static var forms: [VaultItem] {
        [
            VaultItem(id: "fixture-card", name: "Test Visa", isFavorite: false, isDeleted: false, creationDate: date, revisionDate: date,
                      content: .card(CardContent(cardholderName: "Alice Example", brand: "Visa", number: "4111111111111111",
                                                 expMonth: "12", expYear: "2030", code: "123", notes: nil, customFields: []))),
            VaultItem(id: "fixture-identity", name: "Home", isFavorite: false, isDeleted: false, creationDate: date, revisionDate: date,
                      content: .identity(IdentityContent(title: nil, firstName: "Alice", middleName: nil, lastName: "Example",
                                                         address1: "1 Test Street", address2: nil, address3: nil, city: "Testville",
                                                         state: nil, postalCode: "12345", country: "US", company: nil,
                                                         email: "alice@home.test", phone: "+1 555 0100", ssn: nil, username: nil,
                                                         passportNumber: "X1234567", licenseNumber: nil, notes: nil, customFields: []))),
        ]
    }
}

/// The fixture's vault: always unlocks (no Face ID in the test), never reaches the keychain.
@MainActor final class SafariFixtureVault: CredentialVault {
    var hasPartialVault: Bool { false }
    var unlockedAccountID: String? { "fixture" }
    func unlock(password: Data, scope: CredentialListScope) async throws -> [VaultItem] { SafariFixture.items }
    func unlockWithBiometrics(scope: CredentialListScope) async throws -> [VaultItem] { SafariFixture.items }
    func credential(record: String) async throws -> LoginContent {
        guard let item = SafariFixture.items.first(where: { $0.id == record }), case .login(let login) = item.content else {
            throw OfflineCredentialError.unavailable
        }
        return login
    }
    func formItems() async throws -> [VaultItem] { SafariFixture.forms }
    func validate() async throws {}
    func lock() async {}
}
#endif
