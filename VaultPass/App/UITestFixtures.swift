import Foundation
import LocalAuthentication
import ObjectiveC
import os

#if DEBUG
/// Seeds an in-memory vault for XCUITest, so UI journeys can run without a server or a login.
///
/// Enabled only by the `--ui-test-vault` launch argument and compiled out of Release builds
/// (`#if DEBUG`), so a shipping password manager contains no test-vault backdoor. The fixtures
/// use made-up names and RFC 6238 test secrets, never real credentials.
enum UITestFixtures {

    static let launchArgument = "--ui-test-vault"

    static var isEnabled: Bool { CommandLine.arguments.contains(launchArgument) }

    /// With `--ui-test-open-codes`, start on the Codes list with its first item selected.
    static var opensOnCodes: Bool { CommandLine.arguments.contains("--ui-test-open-codes") }

    /// With `--ui-test-sync-problem`, the vault is offline with a refused change.
    static var hasSyncProblem: Bool { CommandLine.arguments.contains("--ui-test-sync-problem") }

    /// RFC 6238 Appendix B secret "12345678901234567890" in base32.
    static let rfcSeed = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"

    /// With `--ui-test-sign-in-link`, "Gamma No Seed" signs in with "Alpha Bank" and a folder exists.
    static var hasSignInLink: Bool { CommandLine.arguments.contains("--ui-test-sign-in-link") }
    /// With `--ui-test-detail-samples`, a Wi-Fi note and a Korean address, to look at their cards.
    static var hasDetailSamples: Bool { CommandLine.arguments.contains("--ui-test-detail-samples") }
    /// With `--ui-test-select=<item ID>`, open that item on macOS.
    static var selectedItemID: String? {
        CommandLine.arguments.first { $0.hasPrefix("--ui-test-select=") }.map { String($0.dropFirst("--ui-test-select=".count)) }
    }

    private static var detailSamples: [VaultItem] {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        return [
            VaultItem(id: "wifi", name: "Cafe Network", isFavorite: false, isDeleted: false, creationDate: date, revisionDate: date,
                      content: .secureNote(SecureNoteContent(notes: nil, customFields: [
                          CustomField(name: "wifi_password", value: "sample-pass", type: .hidden, linkedId: nil),
                          CustomField(name: "apple_sync_wifi", value: "true", type: .hidden, linkedId: nil)]))),
            VaultItem(id: "home", name: "Discord (디스코드) Home Address", isFavorite: false, isDeleted: false,
                      creationDate: date, revisionDate: date,
                      content: .identity(IdentityContent(
                          title: nil, firstName: "Sample", middleName: nil, lastName: "Lee", address1: "38-6, Sowol-ro 40-gil",
                          address2: nil, address3: nil, city: "Yongsan-gu", state: "Seoul", postalCode: "04342", country: "KR",
                          company: nil, email: #"{"email_address":"sample@example.com","provider":null}"#, phone: nil, ssn: nil,
                          username: nil, passportNumber: nil, licenseNumber: nil, notes: nil, customFields: []))),
            VaultItem(id: "software", name: "Sample App", isFavorite: false, isDeleted: false, creationDate: date, revisionDate: date,
                      content: .secureNote(SecureNoteContent(notes: nil, customFields: [
                          CustomField(name: ItemMetadata.templateName, value: ItemTemplate.softwareLicense.rawValue, type: .text,
                                      linkedId: nil)]))),
            VaultItem(id: "license", name: "Sample License", isFavorite: false, isDeleted: false, creationDate: date, revisionDate: date,
                      content: .secureNote(SecureNoteContent(notes: nil, customFields: [
                          CustomField(name: "license key", value: "SAMPLE-0000", type: .hidden, linkedId: nil),
                          CustomField(name: "Type", value: "Software license", type: .text, linkedId: nil),
                          CustomField(name: "Migration reference", value: "sample-ref", type: .hidden, linkedId: nil)]))),
        ]
    }

    /// With `--ui-test-sync`, stay on the sync progress screen (to look at its layout).
    static var staysOnSync: Bool { CommandLine.arguments.contains("--ui-test-sync") }
    /// With `--ui-test-no-codes`, every sample item has no TOTP seed (to see the empty state).
    static var withoutSeeds: Bool { CommandLine.arguments.contains("--ui-test-no-codes") }

    static var items: [VaultItem] {
        let all = seededItems
        guard withoutSeeds else { return all }
        return all.map { login(id: $0.id, name: $0.name, totp: nil, isDeleted: $0.isDeleted) }
    }

    /// With `--ui-test-large`, a 10,000 item vault of every type in 20 folders, to look at
    /// the real window and measure it under load.
    static var isLarge: Bool { CommandLine.arguments.contains("--ui-test-large") }

    static var folders: [Folder] {
        if hasSignInLink { return [Folder(id: "folder-work", name: "Work")] }
        return isLarge ? (0..<20).map { Folder(id: "folder-\($0)", name: "Folder \($0)") } : []
    }

    private static var seededItems: [VaultItem] {
        isLarge ? (0..<10_000).map(largeItem) : smallItems
    }

    private static func largeItem(_ n: Int) -> VaultItem {
        let note = "Sample note \(n)\nsecond line"
        let content: ItemContent
        let name: String
        switch n % 10 {
        case 6:
            name = "Card \(n)"
            content = .card(CardContent(cardholderName: "Sample Holder", brand: "Visa", number: "4111111111111111",
                                        expMonth: "12", expYear: "2030", code: "123", notes: note, customFields: []))
        case 7:
            name = "Identity \(n)"
            content = .identity(IdentityContent(
                title: "Mx", firstName: "Sample", middleName: nil, lastName: "Person \(n)", address1: "1 Example Street",
                address2: nil, address3: nil, city: "Seoul", state: nil, postalCode: "04524", country: "KR",
                company: "Example", email: "person\(n)@example.com", phone: "+82 2 1234 5678", ssn: nil, username: "person\(n)",
                passportNumber: "M12345678", licenseNumber: nil, notes: note, customFields: []))
        case 8:
            name = "Note \(n)"
            content = .secureNote(SecureNoteContent(notes: note, customFields: []))
        case 9:
            name = "SSH Key \(n)"
            content = .sshKey(SSHKeyContent(privateKey: "sample", publicKey: "ssh-ed25519 AAAA sample",
                                            keyFingerprint: "SHA256:sample", notes: nil, customFields: []))
        default:
            name = "\(["Mail", "Bank", "Shop", "Forum", "Cloud", "은행"][n % 6]) \(n)"
            content = .login(LoginContent(
                username: "user\(n)@example.com", password: "pw-\(n % 4_000)",
                uris: [LoginURI(uri: "https://site\(n).example.com/login", matchType: nil)],
                totp: n % 5 == 0 ? rfcSeed : nil, notes: note, customFields: []))
        }
        return VaultItem(id: "item-\(n)", name: name, isFavorite: n % 50 == 0, isDeleted: n % 200 == 199,
                         creationDate: Date(timeIntervalSince1970: 1_700_000_000),
                         revisionDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)),
                         content: content, folderId: n % 3 == 0 ? "folder-\(n % 20)" : nil)
    }

    private static var smallItems: [VaultItem] {
        [
            login(id: "alpha", name: "Alpha Bank", totp: rfcSeed),
            login(id: "beta", name: "Beta Mail",
                  totp: "otpauth://totp/Beta:me?secret=\(rfcSeed)&digits=8&period=60&algorithm=SHA256"),
            login(id: "gamma", name: "Gamma No Seed", totp: nil),
            login(id: "delta", name: "Delta Bad Seed", totp: "not-a-seed!"),
            login(id: "zeta", name: "Zeta Trashed", totp: rfcSeed, isDeleted: true),
        ] + (hasDetailSamples ? detailSamples : [])
    }

    private static func login(id: String, name: String, totp: String?, isDeleted: Bool = false) -> VaultItem {
        VaultItem(
            id: id, name: name, isFavorite: false, isDeleted: isDeleted,
            creationDate: Date(timeIntervalSince1970: 1_700_000_000),
            revisionDate: Date(timeIntervalSince1970: 1_700_000_000),
            content: .login(LoginContent(
                username: "user-\(id)", password: "pw-\(id)",
                uris: id == "zeta" ? [LoginURI(uri: "https://example.org", matchType: nil)] : [],
                totp: totp, notes: nil,
                customFields: [CustomField(name: "Tags", value: id == "alpha" ? "Finance, Work/Clients" : "Work", type: .text, linkedId: nil)]
                    + (hasSignInLink && id == "gamma" ? [CustomField(name: "vaultpass:sign-in-with", value: "item:alpha", type: .text, linkedId: nil)] : [])
            ))
        )
    }
}
// MARK: - Locked screen fixture

/// `--ui-test-locked`: start on the unlock screen of a sample account, to look at the lock
/// screen in a Debug build. Debug builds are ad-hoc signed, so macOS denies them the real
/// keychain item and a stored session cannot be restored there.
///
/// Nothing here reads or writes the keychain, defaults or the network. The sample accounts
/// switch, add (shows the sign-in form) and sign out in memory only, and every password is
/// rejected after a short wait, so the spinner, the shake and the red line can be seen.
/// Compiled out of Release builds with the rest of this file.
enum LockedFixture {
    static let launchArgument = "--ui-test-locked"
    static var isEnabled: Bool { CommandLine.arguments.contains(launchArgument) }

    static let accounts: [AccountSummary] = [
        AccountSummary(id: "fixture-user", email: "user@example.com", name: "Sample User",
                       serverHost: "vault.example.com"),
        AccountSummary(id: "fixture-work", email: "work@example.com", name: nil,
                       serverHost: "vault.example.com", avatarColor: "#5e5ce6"),
    ]

    static func account(for summary: AccountSummary) -> Account {
        // A fixed literal, so the URL always parses.
        let base = URL(string: "https://\(summary.serverHost)") ?? URL(fileURLWithPath: "/")
        return Account(userId: summary.id, email: summary.email, name: summary.name,
                       serverEnvironment: ServerEnvironment(base: base))
    }
}

nonisolated enum LockedFixtureError: Error, LocalizedError {
    case wrongPassword
    case unavailable

    var errorDescription: String? {
        switch self {
        case .wrongPassword: "Wrong password"
        case .unavailable: "Not available in the locked-screen fixture."
        }
    }
}

/// An auth repository whose unlock always fails. It holds no keys and stores nothing.
final class LockedFixtureAuth: AuthRepository {
    private let account: Account
    init(account: Account) { self.account = account }

    var serverEnvironment: ServerEnvironment? { account.serverEnvironment }
    func validateServerURL(_ urlString: String) throws {}
    func setServerEnvironment(_ environment: ServerEnvironment) async throws { throw LockedFixtureError.unavailable }
    func loginWithPassword(email: String, masterPassword: Data) async throws -> LoginResult {
        throw LockedFixtureError.unavailable
    }
    func loginWithTOTP(code: String, rememberDevice: Bool) async throws -> Account { throw LockedFixtureError.unavailable }
    func cancelTwoFactor() {}
    func unlockWithPassword(_ masterPassword: Data) async throws -> Account {
        // Long enough to see the spinner replace the arrow.
        try await Task.sleep(for: .milliseconds(600))
        throw LockedFixtureError.wrongPassword
    }
    func verifyMasterPassword(_ password: Data) async throws { throw LockedFixtureError.wrongPassword }
    func storedAccount() -> Account? { account }
    func signOut() async throws {}
    func lockVault() async {}
    var deviceBiometricCapable: Bool { false }
    var biometricUnlockAvailable: Bool { false }
    func enableBiometricUnlock() async throws { throw LockedFixtureError.unavailable }
    func disableBiometricUnlock() async throws {}
    func unlockWithBiometrics() async throws -> Account { throw LockedFixtureError.unavailable }
}

/// The sign-in form of the locked fixture (Add Account, or after the last sample account is
/// signed out). Every attempt is rejected after a short wait and nothing leaves the process.
/// Fix: the form used the real sign-in, so macOS AutoFill could fill a real saved master
/// password and send it to a real server from a Debug build.
final class LockedFixtureLogin: LoginUseCase {
    var latestSyncResult: SyncResult? { nil }
    func execute(serverURL: String, email: String, masterPassword: Data) async throws -> LoginResult {
        try await Task.sleep(for: .milliseconds(600))
        throw LockedFixtureError.wrongPassword
    }
    func completeTOTP(code: String, rememberDevice: Bool) async throws -> Account { throw LockedFixtureError.unavailable }
    func cancelTOTP() {}
}

/// Never reached (unlock always fails); throws rather than pretending to sync.
final class LockedFixtureSync: SyncUseCase {
    func execute(progress: @Sendable @escaping (String) -> Void) async throws -> SyncResult {
        throw LockedFixtureError.unavailable
    }
}

#endif

// MARK: - Isolated stores for fixtures and the built-in demo

/// What `AppContainer` wires in place of the user's stores while `FixtureIsolation.isActive`.
/// Nothing here reads or writes the real keychain, `UserDefaults.standard`, the App Group,
/// Application Support, the system AutoFill index, Apple Passwords or the network.
nonisolated enum FixtureRunError: Error, LocalizedError {
    case unavailable

    var errorDescription: String? { "Not available in a fixture run: it would reach this Mac's real data." }
}

/// One folder per run under the temporary directory, for the offline vault, item history,
/// transfer history, Apple Passwords links and attachment copies. A fresh name each launch,
/// so a fixture never reads what an earlier one, or the user's app, left behind.
nonisolated enum FixtureSandbox {
    static func makeRoot() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultPassFixture-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            // The stores create their own subfolders and report their own failures.
            Logger(subsystem: "com.vaultpass", category: "Fixture")
                .error("Fixture folder not created: \(error.localizedDescription, privacy: .public)")
        }
        return root
    }
}

/// A store location inside the fixture folder (offline vault, item history).
nonisolated struct FixtureStoreLocation: EncryptedVaultCacheLocation {
    let directory: URL
}

/// Fails every request as if the Mac were offline, before anything is sent.
nonisolated final class RefusingURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        // No URL or host: fixture items carry sample sites, but the rule holds for every log.
        Logger(subsystem: "com.vaultpass", category: "Fixture").info("Fixture run refused a network request")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

/// No network in a fixture run. `install()` puts `RefusingURLProtocol` in front of
/// `URLSession.shared` and of every default and ephemeral configuration made afterwards
/// (icons, breach check, forwarders and update checks build their own sessions), and keeps
/// `URLCache.shared` off disk. The container also hands `refusingSession` to the API client,
/// so a fixture can never sign in, sync or send.
nonisolated enum FixtureNetwork {
    static func refusingConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RefusingURLProtocol.self]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return configuration
    }

    static let refusingSession = URLSession(configuration: refusingConfiguration())

    #if DEBUG
    /// Idempotent; call before any session is created.
    static func install() { _ = installation }

    private static let installation: Void = {
        URLProtocol.registerClass(RefusingURLProtocol.self)
        URLCache.shared = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 0)
        // `URLProtocol.registerClass` reaches only the shared session; other sessions consult
        // their configuration's `protocolClasses`, so the two factory getters are wrapped.
        for name in ["defaultSessionConfiguration", "ephemeralSessionConfiguration"] {
            prependRefusingProtocol(to: NSSelectorFromString(name))
        }
    }()

    private static func prependRefusingProtocol(to selector: Selector) {
        guard let method = class_getClassMethod(URLSessionConfiguration.self, selector) else {
            assertionFailure("URLSessionConfiguration has no \(selector); fixture network block incomplete")
            Logger(subsystem: "com.vaultpass", category: "Fixture").fault("Fixture network block incomplete")
            return
        }
        typealias Getter = @convention(c) (AnyObject, Selector) -> URLSessionConfiguration
        let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        let replacement: @convention(block) (AnyObject) -> URLSessionConfiguration = { receiver in
            let configuration = original(receiver, selector)
            configuration.protocolClasses = [RefusingURLProtocol.self] + (configuration.protocolClasses ?? [])
            return configuration
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
    #endif
}

/// Touch ID storage for a fixture run: in memory, no prompt, gone at quit.
final class FixtureBiometricKeychain: BiometricKeychainService {
    private var items: [String: Data] = [:]

    func writeBiometric(data: Data, key: String) throws { items[key] = data }
    func readBiometric(key: String) async throws -> Data { try stored(key) }
    func readBiometric(key: String, context: LAContext) async throws -> Data { try stored(key) }
    func deleteBiometric(key: String) throws { items[key] = nil }

    private func stored(_ key: String) throws -> Data {
        guard let data = items[key] else { throw KeychainError.itemNotFound }
        return data
    }
}

/// The system AutoFill index belongs to the installed VaultPass's extension; fixture items must
/// not replace the user's real identities there.
nonisolated struct FixtureCredentialIdentities: CredentialIdentityStore {
    func replace(_ identities: [CredentialIdentityRecord]) async throws {}
}

/// Apple Passwords import, export and two-way sync would write fixture items into the user's
/// real Passwords app, so they fail with a message instead.
final class FixtureCredentialExchange: CredentialExchangeService {
    func receive(token: UUID) async throws -> CredentialImportBatch {
        #if DEBUG
        if UITestFixtures.receivesImport { return UITestFixtures.importBatch }
        #endif
        throw FixtureRunError.unavailable
    }
    func send(items: [VaultItem], expectedGeneration: UInt64) async throws -> CredentialExportSummary {
        throw FixtureRunError.unavailable
    }
}

#if DEBUG
extension UITestFixtures {
    /// With `--ui-test-import`, another app hands over a few made-up items at launch.
    static var receivesImport: Bool { isEnabled && CommandLine.arguments.contains("--ui-test-import") }

    static var importBatch: CredentialImportBatch {
        let items = (1...12).map { index in
            VaultItem(id: "import-\(index)", name: "Imported Site \(index)", isFavorite: false, isDeleted: false,
                      creationDate: Date(), revisionDate: Date(),
                      content: .login(LoginContent(username: "sample@example.com", password: "sample-\(index)",
                                                   uris: [LoginURI(uri: "https://import\(index).example", matchType: nil)],
                                                   totp: nil, notes: "From another app", customFields: [])))
        }
        return CredentialImportBatch(drafts: items.map { DraftVaultItem($0) }, pending: [])
    }
}

/// Accepts new items without a server, slowly enough to see the progress.
@MainActor
final class FixtureImportCreate: CreateVaultItemUseCase {
    func execute(draft: DraftVaultItem) async throws -> VaultItem {
        try await Task.sleep(for: .milliseconds(250))
        return VaultItem(draft)
    }
}
#endif
