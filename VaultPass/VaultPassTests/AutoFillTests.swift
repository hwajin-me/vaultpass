import AuthenticationServices
import XCTest
@testable import VaultPass

@MainActor
final class AutoFillTests: XCTestCase {
    /// The field a view leaves out is the one ranking reads: a later name when the first is not a number.
    func testPriorityFieldIsTheOneRankingReads() {
        let fields = [CustomField(name: "Rank", value: "high", type: .text, linkedId: nil),
                      CustomField(name: "vaultpass:priority", value: "500", type: .text, linkedId: nil)]
        let field = LoginMatchRanking.priorityField(in: fields, fieldNames: ["Rank", "vaultpass:priority"])
        XCTAssertEqual(field?.index, 1)
        XCTAssertEqual(field?.priority, LoginMatchRanking.priorityRange.upperBound)
        XCTAssertNil(LoginMatchRanking.priorityField(in: [fields[0]], fieldNames: ["Rank"]))
    }

    func testPasswordSaveCreatesIndependentHostBoundDrafts() throws {
        let credential = ASPasswordCredential(user: "alice", password: " sample ")
        let page = ASCredentialServiceIdentifier(identifier: "https://Login.example.test:8443/path?q=x#fragment", type: .URL)
        let draft = try AutoFillPasswordDraft.make(service: page, credential: credential)
        guard case .login(let login) = draft.content else { return XCTFail("Expected login") }
        XCTAssertEqual(draft.name, "login.example.test")
        XCTAssertEqual(login.username, credential.user)
        XCTAssertEqual(login.password, credential.password)
        XCTAssertEqual(login.uris.map(\.uri), ["https://login.example.test:8443"])
        XCTAssertEqual(login.uris.first?.matchType, .host)
        let domain = ASCredentialServiceIdentifier(identifier: "login.example.test", type: .domain)
        let second = try AutoFillPasswordDraft.make(service: domain, credential: credential)
        XCTAssertNotEqual(second.id, draft.id)
        guard case .login(let other) = second.content else { return XCTFail("Expected login") }
        XCTAssertEqual(other.uris.first?.uri, "https://login.example.test")
    }

    func testPasswordSaveRejectsUnsafeOriginsAndEmptyPasswords() {
        let credential = ASPasswordCredential(user: "alice", password: "sample")
        for value in ["http://example.test", "https://user@example.test", "https://", "https://example.test:99999"] {
            XCTAssertThrowsError(try AutoFillPasswordDraft.make(
                service: ASCredentialServiceIdentifier(identifier: value, type: .URL), credential: credential))
        }
        XCTAssertThrowsError(try AutoFillPasswordDraft.make(
            service: ASCredentialServiceIdentifier(identifier: "example.test/path", type: .domain), credential: credential))
        XCTAssertThrowsError(try AutoFillPasswordDraft.make(
            service: ASCredentialServiceIdentifier(identifier: "example.test", type: .domain),
            credential: ASPasswordCredential(user: "alice", password: "")))
    }

    func testGitHubCodePickerSearchAndQuickTypeBinding() {
        func login(_ name: String, _ url: String, code: Bool = true) -> VaultItem {
            VaultItem(id: name, name: name, isFavorite: false, isDeleted: false,
                      creationDate: .distantPast, revisionDate: .distantPast,
                      content: .login(LoginContent(username: "alice", password: nil,
                                                   uris: [LoginURI(uri: url, matchType: nil)], totp: nil,
                                                   notes: nil, customFields: [], hasUsableOneTimeCode: code)))
        }
        let items = [login("GitHub", "https://github.com/login"), login("Work", "https://other.test"),
                     login("Work password", "https://github.com", code: false)]
        var query = CredentialPickerQuery(services: ["https://github.com/sessions/two-factor/app"], oneTimeCodes: true)
        XCTAssertEqual(query.ranked(items).map(\.id), ["GitHub"])
        query.search = "work"
        let results = query.ranked(items)
        XCTAssertEqual(results.map(\.id), ["Work"])
        XCTAssertTrue(results.first?.reason.isUnmatched == true)
        query.requestedRecord = "Work"
        XCTAssertTrue(query.ranked(items).isEmpty)
        query = CredentialPickerQuery(oneTimeCodes: true)
        XCTAssertEqual(Set(query.ranked(items).map(\.id)), ["GitHub", "Work"])
    }

    func testCodeSearchWithRedactedSeedAndMissingSite() {
        let login = LoginContent(username: "alice", password: nil,
                                 uris: [LoginURI(uri: "https://github.com/login", matchType: .exact)],
                                 totp: nil, notes: nil, customFields: [], hasUsableOneTimeCode: true)
        let item = VaultItem(id: "gh", name: "GitHub", isFavorite: false, isDeleted: false,
                             creationDate: .distantPast, revisionDate: .distantPast, content: .login(login))
        var query = CredentialPickerQuery(oneTimeCodes: true)
        XCTAssertTrue(query.ranked([item]).first?.reason.isUnmatched == true)
        query.search = "has:otp"
        XCTAssertEqual(query.ranked([item]).map(\.id), ["gh"])
        query = CredentialPickerQuery(services: ["https://github.com"], requestedRecord: "gh", oneTimeCodes: true)
        XCTAssertTrue(query.ranked([item]).isEmpty)
        query.requestedRecord = nil
        query.search = "GitHub has:otp"
        XCTAssertTrue(query.ranked([item]).first?.reason.isUnmatched == true)
    }

    func testPickerQueryFiltersOrdersAndStopsWhenCancelled() async {
        func login(_ id: String, _ uri: String, user: String, passkeys: [PasskeySummary] = []) -> VaultItem {
            VaultItem(id: id, name: id, isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: .distantPast,
                      content: .login(LoginContent(username: user, password: nil, uris: [LoginURI(uri: uri, matchType: nil)],
                                                   totp: nil, notes: nil, customFields: [], passkeys: passkeys)))
        }
        let passkey = PasskeySummary(rpId: "example.com", userName: "alice", creationDate: nil, credentialId: Data([1]))
        let items = [login("a", "https://example.com", user: "alice"), login("b", "https://other.test", user: "bob"),
                     login("c", "https://example.com", user: "carol", passkeys: [passkey])]
        var query = CredentialPickerQuery(services: ["https://example.com"])
        XCTAssertEqual(query.ranked(items).map(\.id), ["a", "c"])
        query.search = "CAR"
        XCTAssertEqual(query.ranked(items).map(\.id), ["c"])
        query.search = ""
        query.passkeyRP = "example.com"
        XCTAssertEqual(query.ranked(items).map(\.id), ["c"])
        query.passwordsAllowed = true
        XCTAssertEqual(query.ranked(items).map(\.id), ["c", "a"])

        let cancelled = Task.detached { [query] in
            withUnsafeCurrentTask { $0?.cancel() }
            return query.ranked(items)
        }
        let ids = await cancelled.value.map(\.id)
        XCTAssertTrue(ids.isEmpty)
    }

    /// A search finds every login, after the ones saved for the request; they never auto-fill.
    func testSearchListsOtherLoginsAfterSavedOnes() {
        func login(_ id: String, _ uri: String) -> VaultItem {
            VaultItem(id: id, name: id, isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: .distantPast,
                      content: .login(LoginContent(username: "u", password: "p", uris: [LoginURI(uri: uri, matchType: nil)],
                                                   totp: nil, notes: nil, customFields: [])))
        }
        let items = [login("Mi Home", "https://account.xiaomi.com"), login("Mi Fit", "iosapp://com.xiaomi.fit")]
        var query = CredentialPickerQuery(services: [AutoFillApp.service(appID: "ABCDE12345.com.xiaomi.mihome")])
        XCTAssertTrue(query.ranked(items).isEmpty, "Nothing is saved for this app")
        query.search = "mi"
        let found = query.ranked(items)
        XCTAssertEqual(found.map(\.id), ["Mi Fit", "Mi Home"])
        XCTAssertTrue(found.allSatisfy { !$0.reason.isAutoSelectable })
        XCTAssertFalse(query.isSaved(items[0]))
        query.requestedRecord = "Mi Home"
        XCTAssertTrue(query.ranked(items).isEmpty, "A QuickType record stays bound to its login")
    }

    /// The picker searches like the app's search field (`VaultSearchIndex`): web addresses,
    /// notes and Korean initial consonants find a login, not only its name and username.
    func testSearchMatchesTheAppSearch() {
        func login(_ name: String, _ uri: String, notes: String? = nil) -> VaultItem {
            VaultItem(id: name, name: name, isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: .distantPast,
                      content: .login(LoginContent(username: "u", password: "p", uris: [LoginURI(uri: uri, matchType: nil)],
                                                   totp: nil, notes: notes, customFields: [])))
        }
        let items = [login("Mi Home", "https://account.xiaomi.com"), login("네이버", "https://naver.com"),
                     login("Router", "https://192.168.0.1", notes: "living room")]
        var query = CredentialPickerQuery(services: ["example.org"])
        query.search = "Xiao"
        XCTAssertEqual(query.ranked(items).map(\.id), ["Mi Home"], "found by its web address")
        query.search = "ㄴㅇㅂ"
        XCTAssertEqual(query.ranked(items).map(\.id), ["네이버"], "found by initial consonants")
        query.search = "living"
        XCTAssertEqual(query.ranked(items).map(\.id), ["Router"], "found by its notes")
    }

    /// Logins imported as http:// still fill the site's https:// page; never the reverse.
    func testHTTPLoginMatchesHTTPSPageWithDefaultPorts() {
        XCTAssertNotNil(LoginURI(uri: "http://example.com/login", matchType: nil).match(service: "https://example.com"))
        XCTAssertNotNil(LoginURI(uri: "http://example.com", matchType: .host).match(service: "https://example.com/a"))
        XCTAssertNil(LoginURI(uri: "https://example.com", matchType: nil).match(service: "http://example.com"))
        XCTAssertNil(LoginURI(uri: "http://example.com:8080", matchType: nil).match(service: "https://example.com"))
        XCTAssertNil(LoginURI(uri: "http://example.com", matchType: .host).match(service: "https://example.com:8443"))
    }

    /// Searches that look like a pasted password or token are not kept as recent searches.
    func testRecentSearchesSkipSecretLookingTerms() {
        XCTAssertTrue(RecentSearchPolicy.isRememberable("bank"))
        XCTAssertTrue(RecentSearchPolicy.isRememberable("authentication"))
        XCTAssertTrue(RecentSearchPolicy.isRememberable("account.example-2024.com"))
        XCTAssertTrue(RecentSearchPolicy.isRememberable("my bank login 2024"))
        XCTAssertFalse(RecentSearchPolicy.isRememberable("Xk9#mP2$vL8@qR4!"))
        XCTAssertFalse(RecentSearchPolicy.isRememberable("ghp_1a2b3c4d5e6f7g8h9i0j"))
        XCTAssertFalse(RecentSearchPolicy.isRememberable(""))
        XCTAssertFalse(RecentSearchPolicy.isRememberable("4111 1111 1111 1111"), "a card number")
        XCTAssertFalse(RecentSearchPolicy.isRememberable("4111-1111-1111-1111"))
        XCTAssertTrue(RecentSearchPolicy.isRememberable("2024"), "a short number is a search")
        XCTAssertFalse(RecentSearchPolicy.isRememberable(String(repeating: "a ", count: 200)))
    }

    /// A site that sends no algorithm list gets WebAuthn's default, which includes ES256.
    func testPasskeyRegistrationAcceptsTheDefaultAlgorithms() {
        XCTAssertTrue(PasskeyAlgorithms.supportsES256([]))
        XCTAssertTrue(PasskeyAlgorithms.supportsES256([-257, -7]))
        XCTAssertFalse(PasskeyAlgorithms.supportsES256([-257, -8]))
    }

    /// A code about to expire is not filled: the site would get it after it changed.
    func testOneTimeCodeNearExpiryWaitsForTheNextOne() {
        XCTAssertNil(OneTimeCodeFillPolicy.wait(before: TOTPCode(digits: "123456", period: 30, secondsRemaining: 20)))
        XCTAssertNil(OneTimeCodeFillPolicy.wait(before: TOTPCode(digits: "123456", period: 30, secondsRemaining: 4)))
        XCTAssertEqual(OneTimeCodeFillPolicy.wait(before: TOTPCode(digits: "123456", period: 30, secondsRemaining: 2)), 2)
        XCTAssertEqual(OneTimeCodeFillPolicy.wait(before: TOTPCode(digits: "123456", period: 30, secondsRemaining: 1)), 1)
        // A very short period never waits a whole period.
        XCTAssertNil(OneTimeCodeFillPolicy.wait(before: TOTPCode(digits: "123456", period: 5, secondsRemaining: 1)))
    }

    /// Apps are named by App ID (Team ID + bundle ID); links saved with the bundle ID match.
    func testAppLinksMatchAppIDs() {
        let request = AutoFillApp.service(appID: "ABCDE12345.com.xiaomi.mihome")
        XCTAssertTrue(LoginURI(uri: "iosapp://com.xiaomi.mihome", matchType: nil).matches(service: request))
        XCTAssertTrue(LoginURI(uri: "iosapp://ABCDE12345.com.xiaomi.mihome", matchType: nil).matches(service: request))
        XCTAssertTrue(LoginURI(uri: "iosapp://COM.Xiaomi.MiHome", matchType: nil).matches(service: request))
        XCTAssertFalse(LoginURI(uri: "iosapp://com.xiaomi.fit", matchType: nil).matches(service: request))
        XCTAssertFalse(LoginURI(uri: "iosapp://com.xiaomi.mihome", matchType: .never).matches(service: request))
        XCTAssertFalse(LoginURI(uri: "https://mihome.com", matchType: nil).matches(service: request))
        XCTAssertTrue(AutoFillApp.isValid("com.xiaomi.mihome"))
        XCTAssertFalse(AutoFillApp.isValid("mihome"))
        XCTAssertFalse(AutoFillApp.isValid("com..x"))
        XCTAssertFalse(AutoFillApp.isValid("com.x/y"))
    }

    func testIdentitySyncSkipsMissingAndCustomServices() async {
        let store = FakeCredentialIdentityStore()
        let sync = CredentialIdentitySync(store: store)
        let items = [[], [""], ["slack://workspace"], ["https://example.com"]].enumerated().map { index, uris in
            VaultItem(id: String(index), name: "Login", isFavorite: false, isDeleted: false,
                creationDate: Date(), revisionDate: Date(), content: .login(LoginContent(
                    username: nil, password: nil, uris: uris.map { LoginURI(uri: $0, matchType: nil) },
                    totp: nil, notes: nil, customFields: [])))
        }
        await sync.replace(items: items, expectedGeneration: sync.currentGeneration())
        let records = await store.records
        XCTAssertEqual(records, [.init(service: "https://example.com", username: "", recordIdentifier: "3")])
    }

    func testQuickTypeRequiresRecordAndMatchingRequestURI() {
        let uri = LoginURI(uri: "https://example.com/login", matchType: .exact)
        XCTAssertFalse(CredentialSelectionPolicy.matches(record: "cipher", requestedRecord: "cipher", uris: [uri], services: ["https://example.com"]))
        XCTAssertFalse(CredentialSelectionPolicy.matches(record: "cipher", requestedRecord: nil, uris: [uri], services: ["https://example.com"]))
        XCTAssertTrue(CredentialSelectionPolicy.matches(record: "cipher", requestedRecord: nil, uris: [uri], services: ["https://example.com/login"]))
        XCTAssertFalse(CredentialSelectionPolicy.matches(record: "other", requestedRecord: "cipher", uris: [uri], services: []))
    }

    func testQuickTypeRequiresMatchingServiceAndHonorsNever() {
        let allowed = LoginURI(uri: "https://example.com/login", matchType: .exact)
        XCTAssertFalse(CredentialSelectionPolicy.matches(record: "cipher", requestedRecord: "cipher", uris: [allowed], services: ["https://evil.test"]))
        XCTAssertFalse(CredentialSelectionPolicy.matches(record: "cipher", requestedRecord: "cipher", uris: [allowed], services: []))
        XCTAssertFalse(CredentialSelectionPolicy.matches(record: "cipher", requestedRecord: "cipher", uris: [.init(uri: "https://example.com", matchType: .never)], services: ["https://example.com"]))
    }

    func testDelayedLocksFinishBeforeNextUnlock() async {
        let barrier = CredentialLockBarrier()
        var events: [String] = []
        barrier.schedule {
            await Task.yield()
            events.append("first lock")
        }
        barrier.schedule { events.append("second lock") }
        await barrier.wait()
        events.append("unlock")
        XCTAssertEqual(events, ["first lock", "second lock", "unlock"])
    }

    func testRevocationIsSharedAcrossCacheInstancesAndWipe() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = AutoFillTestLocation(directory: directory)
        let app = EncryptedVaultCache(location: location)
        let provider = EncryptedVaultCache(location: location)
        let initial = try await provider.revocationGeneration()
        try await app.revokeCredentials()
        let revoked = try await provider.revocationGeneration()
        XCTAssertNotEqual(initial, revoked)
        try await app.wipe()
        let wiped = try await provider.revocationGeneration()
        XCTAssertNotEqual(revoked, wiped)
    }

    func testStartsWithPickerUsesActualRequestPath() {
        let uri = LoginURI(uri: "https://example.com/login/", matchType: .startsWith)
        XCTAssertTrue(CredentialSelectionPolicy.matches(record: "cipher", requestedRecord: nil, uris: [uri], services: ["https://example.com/login/account"]))
        XCTAssertFalse(CredentialSelectionPolicy.matches(record: "cipher", requestedRecord: nil, uris: [uri], services: ["https://example.com/other"]))
        XCTAssertFalse(CredentialSelectionPolicy.matches(record: "cipher", requestedRecord: "cipher", uris: [uri], services: ["https://example.com"]))
    }

    func testHostMatchingRejectsSpoofedSuffixAndNeverURI() {
        XCTAssertTrue(LoginURI(uri: "https://example.com/login", matchType: .host).matches(service: "https://example.com/path"))
        XCTAssertFalse(LoginURI(uri: "https://example.com", matchType: .domain).matches(service: "https://example.com.evil.test"))
        XCTAssertFalse(LoginURI(uri: "https://example.com", matchType: .never).matches(service: "https://example.com"))
    }

    /// The location only names folders; moving earlier snapshots happens in the cache under its
    /// write lock (LegacySnapshotMigrationTests).
    func testGroupLocationListsTheAppContainerAsLegacyWithoutMovingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("legacy")
        let group = root.appendingPathComponent("group")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("ciphertext".utf8).write(to: legacy.appendingPathComponent("vault.json"))
        let location = AppGroupVaultCacheLocation(groupContainer: { group }, legacyDirectory: { legacy })
        XCTAssertEqual(try location.directory, group.appendingPathComponent("EncryptedVault", isDirectory: true))
        XCTAssertEqual(try location.legacyDirectories, [legacy])
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("vault.json").path))
        let ungrouped = AppGroupVaultCacheLocation(groupContainer: { nil }, legacyDirectory: { legacy })
        XCTAssertEqual(try ungrouped.directory, legacy)
        XCTAssertEqual(try ungrouped.legacyDirectories, [])
    }

    func testGitHubCodeIdentityUsesSavedOrigin() async {
        let store = FakeCredentialIdentityStore()
        let sync = CredentialIdentitySync(store: store)
        let login = LoginContent(username: "alice", password: nil,
                                 uris: [.init(uri: "https://github.com/login", matchType: nil)],
                                 totp: "JBSWY3DPEHPK3PXP", notes: nil, customFields: [])
        let item = VaultItem(id: "github", name: "GitHub", isFavorite: false, isDeleted: false,
                             creationDate: .distantPast, revisionDate: .distantPast, content: .login(login))
        await sync.replace(items: [item], expectedGeneration: await sync.currentGeneration())
        let records = await store.records
        XCTAssertEqual(records.filter(\.oneTimeCode), [
            CredentialIdentityRecord(service: "https://github.com", username: "alice",
                                     recordIdentifier: "github", oneTimeCode: true)
        ])
    }

    func testIdentityStoreReceivesOnlyIdentifiersAndClears() async throws {
        let store = FakeCredentialIdentityStore()
        let sync = CredentialIdentitySync(store: store)
        let generation = await sync.currentGeneration()
        let content = LoginContent(username: "alice", password: "SECRET-PASSWORD", uris: [.init(uri: "https://example.com/path?token=SECRET-URI#SECRET-FRAGMENT", matchType: .host), .init(uri: "other.example.com", matchType: .domain)], totp: "SECRET-SEED", notes: "SECRET-NOTE", customFields: [])
        let item = VaultItem(id: "cipher-id", name: "SECRET-TITLE", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(), content: .login(content))
        await sync.replace(items: [item], expectedGeneration: generation)
        let records = await store.records
        XCTAssertEqual(Set(records), Set([.init(service: "https://example.com", username: "alice", recordIdentifier: "cipher-id"), .init(service: "https://other.example.com", username: "alice", recordIdentifier: "cipher-id")]),
                       "Every rule is indexed as its origin: QuickType requests carry no page address to re-check")
        XCTAssertFalse(String(describing: records).contains("SECRET"))
        await sync.clear()
        await sync.replace(items: [item], expectedGeneration: generation)
        let cleared = await store.records
        XCTAssertTrue(cleared.isEmpty)
    }
    func testPasskeyIndexContainsIdentifiersOnly() async throws {
        let store = FakeCredentialIdentityStore()
        let sync = CredentialIdentitySync(store: store)
        let generation = await sync.currentGeneration()
        let passkey = PasskeySummary(rpId: "example.com", userName: "alice", creationDate: nil,
            credentialId: Data([1, 2]), userHandle: Data([3]))
        let login = LoginContent(username: "alice", password: "SECRET", uris: [], totp: "SECRET", notes: "SECRET",
            customFields: [], passkeys: [passkey])
        let item = VaultItem(id: "cipher", name: "SECRET", isFavorite: false, isDeleted: false,
            creationDate: Date(), revisionDate: Date(), content: .login(login))
        await sync.replace(items: [item], expectedGeneration: generation)
        let records = await store.records
        XCTAssertEqual(records, [.init(service: "example.com", username: "alice", recordIdentifier: "cipher",
            credentialId: Data([1, 2]), userHandle: Data([3]))])
        XCTAssertFalse(String(describing: records).contains("SECRET"))
    }

    func testSuccessfulSyncIndexesIdentifiersAndAuthLockAndLogoutClearThem() async throws {
        let store = FakeCredentialIdentityStore()
        let identities = CredentialIdentitySync(store: store)
        let api = MockVaultPassAPIClient()
        api.syncResponse = try JSONDecoder().decode(SyncResponse.self, from: Data(#"{"profile":{"id":"account","email":"user@example.com","key":"ciphertext"},"ciphers":[]}"#.utf8))
        let crypto = MockVaultPassCryptoService()
        let login = LoginContent(username: "alice", password: "SECRET", uris: [.init(uri: "https://example.com", matchType: .host)], totp: nil, notes: nil, customFields: [])
        crypto.stubbedDecryptList = [.init(id: "id", name: "SECRET-TITLE", isFavorite: false, isDeleted: false, creationDate: Date(), revisionDate: Date(), content: .login(login))]
        let sync = SyncRepositoryImpl(apiClient: api, crypto: crypto, vaultRepository: MockVaultRepository(), vaultKeyCache: VaultKeyCache(), credentialIdentities: identities)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EncryptedVaultCache(location: AutoFillTestLocation(directory: directory))
        let auth = AuthRepositoryImpl(apiClient: api, crypto: crypto, keychain: MockKeychainService(), biometricKeychain: MockBiometricKeychainService(), offlineCache: cache, credentialIdentities: identities)
        let initialRevocation = try await cache.revocationGeneration()
        _ = try await sync.sync(progress: { _ in })
        let indexed = await store.records
        XCTAssertEqual(indexed, [.init(service: "https://example.com", username: "alice", recordIdentifier: "id")])
        await auth.lockVault()
        let lockRevocation = try await cache.revocationGeneration()
        XCTAssertNotEqual(initialRevocation, lockRevocation)
        let locked = await store.records
        XCTAssertTrue(locked.isEmpty)
        await identities.replace(items: crypto.stubbedDecryptList, expectedGeneration: identities.currentGeneration())
        try await auth.signOut()
        let logoutRevocation = try await cache.revocationGeneration()
        XCTAssertNotEqual(lockRevocation, logoutRevocation)
        let loggedOut = await store.records
        XCTAssertTrue(loggedOut.isEmpty)
    }

}

private actor FakeCredentialIdentityStore: CredentialIdentityStore {
    var records: [CredentialIdentityRecord] = []
    func replace(_ identities: [CredentialIdentityRecord]) async throws { records = identities }
}

@MainActor
final class OfflineCredentialVaultTests: XCTestCase {
    func testEachRequestReloadsAccountStateWrittenByTheApp() async throws {
        let keychain = ReloadCountingKeychain()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = OfflineCredentialVault(keychain: keychain, biometric: MockBiometricKeychainService(),
                                           cache: EncryptedVaultCache(location: AutoFillTestLocation(directory: directory)))
        for expected in 1...2 {
            do { _ = try await vault.unlock(password: Data("x".utf8)); XCTFail("No account is stored") } catch {}
            XCTAssertEqual(keychain.reloads, expected)
        }
    }

    /// The app's grant opens the cached vault without a prompt, but only for a kind it names
    /// and only in the app session it was written in (a lock writes a new generation).
    func testUnlockWithoutVerificationNeedsAMatchingGrant() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EncryptedVaultCache(location: AutoFillTestLocation(directory: directory))
        let keychain = MockKeychainService()
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        func encrypted(_ string: String) throws -> String { try EncString.encrypt(data: Data(string.utf8), keys: keys).toString() }
        let cipher: [String: Any] = ["id": "cipher", "type": 1, "favorite": false, "name": try encrypted("Example"),
                                     "login": ["username": try encrypted("alice"), "password": try encrypted("vault-password"),
                                               "uris": [["uri": try encrypted("https://example.com"), "match": 1]]]]
        let payload = try JSONSerialization.data(withJSONObject: [
            "profile": ["id": "account", "email": "user@example.com", "key": try encrypted("unused")], "ciphers": [cipher]])
        try await cache.write(.init(accountID: "account", revisionDate: Date(), payload: payload))
        keychain.seed(key: KeychainKey.activeUserId, value: "account")
        let vault = OfflineCredentialVault(keychain: keychain, biometric: MockBiometricKeychainService(), cache: cache)
        let entry = KeychainKey.user("account", SilentAutoFillGrant.entry)

        do { _ = try await vault.unlockWithoutVerification(kinds: [.passwords]); XCTFail("No grant") } catch {}

        let generation = try await cache.revocationGeneration()
        let grant = SilentAutoFillGrant(kinds: [.passwords], generation: generation, key: keys.toData(), lifetime: 600)
        keychain.seed(key: entry, data: try grant.encoded())
        let items = try await vault.unlockWithoutVerification(kinds: [.passwords])
        XCTAssertEqual(items.map(\.id), ["cipher"])
        let login = try await vault.credential(record: "cipher")
        XCTAssertEqual(login.password, "vault-password")

        do { _ = try await vault.unlockWithoutVerification(kinds: [.passkeys]); XCTFail("Kind not granted") } catch {}

        let lapsed = SilentAutoFillGrant(kinds: [.passwords], generation: generation, key: keys.toData(), lifetime: -1)
        keychain.seed(key: entry, data: try lapsed.encoded())
        do { _ = try await vault.unlockWithoutVerification(kinds: [.passwords]); XCTFail("Lock timeout passed") } catch {}
        keychain.seed(key: entry, data: try grant.encoded())

        // A session opened with the grant ends when the grant does (turned off in the app).
        _ = try await vault.unlockWithoutVerification(kinds: [.passwords])
        try keychain.delete(key: entry)
        do { _ = try await vault.credential(record: "cipher"); XCTFail("Grant removed") } catch {}
        keychain.seed(key: entry, data: try grant.encoded())

        try await cache.revokeCredentials()
        do { _ = try await vault.unlockWithoutVerification(kinds: [.passwords]); XCTFail("Grant from before a lock") } catch {}
    }

    func testOfflinePasswordAndBiometricUnlockAuthenticateEncryptedSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EncryptedVaultCache(location: AutoFillTestLocation(directory: directory))
        let keychain = MockKeychainService()
        let biometric = MockBiometricKeychainService()
        let crypto = VaultPassCryptoServiceImpl()
        let kdf = KdfParams(type: .pbkdf2, iterations: 600_000, memory: nil, parallelism: nil)
        let password = Data("test-master-password".utf8)
        let keys = CryptoKeys(encryptionKey: Data(repeating: 1, count: 32), macKey: Data(repeating: 2, count: 32))
        var master = try await crypto.makeMasterKey(password: password, email: "user@example.com", kdf: kdf)
        defer { master.wipe() }
        var stretched = try await crypto.stretchKey(masterKey: master)
        defer {
            stretched.encryptionKey.wipe()
            stretched.macKey.wipe()
        }
        let encKey = try EncString.encrypt(data: keys.toData(), keys: stretched).toString()
        func encrypted(_ string: String) throws -> String { try EncString.encrypt(data: Data(string.utf8), keys: keys).toString() }
        let cipher: [String: Any] = ["id": "cipher", "type": 1, "favorite": false, "name": try encrypted("Example"), "login": ["username": try encrypted("alice"), "password": try encrypted("vault-password"), "totp": try encrypted("JBSWY3DPEHPK3PXP"), "uris": [["uri": try encrypted("https://example.com"), "match": 1]]],
            "fields": [["type": 1, "name": try encrypted("PIN"), "value": try encrypted("SECRET-PIN")],
                       ["type": 0, "name": try encrypted("vaultpass:priority"), "value": try encrypted("4")]]]
        let payload = try JSONSerialization.data(withJSONObject: ["profile": ["id": "account", "email": "user@example.com", "key": encKey], "ciphers": [cipher, ["id": "bad", "type": 1, "favorite": false, "name": "malformed"], ["id": "deleted", "type": 1, "favorite": false, "name": "malformed", "deletedDate": "2026-12-01T00:00:00Z"], ["id": "reprompt", "type": 1, "favorite": false, "name": "malformed", "reprompt": 1]]])
        try await cache.write(.init(accountID: "account", revisionDate: Date(), payload: payload))
        keychain.seed(key: KeychainKey.activeUserId, value: "account")
        keychain.seed(key: KeychainKey.user("account", "kdfParams"), data: try JSONEncoder().encode(kdf))
        try biometric.writeBiometric(data: keys.toData(), key: KeychainKey.biometricVaultKey("account"))
        let vault = OfflineCredentialVault(keychain: keychain, biometric: biometric, cache: cache, crypto: crypto)
        let items = try await vault.unlock(password: password)
        XCTAssertEqual(items.count, 1)
        XCTAssertTrue(vault.hasPartialVault)
        guard case .login(let login) = try XCTUnwrap(items.first).content else { return XCTFail("Missing login") }
        XCTAssertNil(login.password, "Listing must not decrypt passwords")
        XCTAssertEqual(login.customFields.map(\.name), ["vaultpass:priority"], "Only the Login Priority field is read")
        XCTAssertEqual(LoginMatchRanking.priority(of: try XCTUnwrap(items.first)), 4)
        let selected = try await vault.credential(record: "cipher")
        XCTAssertEqual(selected.password, "vault-password")
        try await cache.revokeCredentials()
        do {
            _ = try await vault.credential(record: "cipher")
            XCTFail("Revocation must invalidate an extension session immediately")
        } catch {}
        let locked = await crypto.isUnlocked
        XCTAssertFalse(locked)
        let biometricItems = try await vault.unlockWithBiometrics()
        XCTAssertEqual(biometricItems.map(\.id), ["cipher"])
        // A request-scoped unlock decrypts only candidates for the requested site.
        let unrelated = try await vault.unlockWithBiometrics(scope: CredentialListScope(services: ["https://unrelated.test"]))
        XCTAssertTrue(unrelated.isEmpty)
        let scoped = try await vault.unlockWithBiometrics(scope: CredentialListScope(services: ["https://example.com/login"]))
        XCTAssertEqual(scoped.map(\.id), ["cipher"])
        // For the picker's search the other logins are listed too, with names and usernames only,
        // and a picked one is decrypted on request (after the user confirms it).
        let searchable = try await vault.unlockWithBiometrics(scope: CredentialListScope(services: ["https://unrelated.test"],
                                                                                         listsOthers: true))
        XCTAssertEqual(searchable.map(\.name), ["Example"])
        guard case .login(let other) = try XCTUnwrap(searchable.first).content else { return XCTFail("Missing login") }
        XCTAssertEqual(other.username, "alice")
        XCTAssertNil(other.password)
        let codes = try await vault.unlockWithBiometrics(scope: CredentialListScope(
            services: ["https://unrelated.test"], oneTimeCodes: true, listsOthers: true))
        guard case .login(let code) = try XCTUnwrap(codes.first).content else { return XCTFail("Missing code") }
        XCTAssertTrue(code.hasUsableOneTimeCode)
        XCTAssertNil(code.totp)
        XCTAssertNil(code.password)
        let picked = try await vault.credential(record: "cipher")
        XCTAssertEqual(picked.password, "vault-password")
        keychain.seed(key: KeychainKey.activeUserId, value: "another-account")
        do {
            _ = try await vault.credential(record: "cipher")
            XCTFail("Account switching must end the extension session")
        } catch {}
        keychain.seed(key: KeychainKey.activeUserId, value: "account")
        do {
            _ = try await vault.credential(record: "cipher")
            XCTFail("Restoring the account must still require unlock")
        } catch {}
        do {
            _ = try await vault.unlock(password: Data("wrong-password".utf8))
            XCTFail("Unauthenticated user-key unwrap must fail")
        } catch {
            let unlocked = await crypto.isUnlocked
            XCTAssertFalse(unlocked)
        }
        XCTAssertFalse(keychain.readKeys.contains { $0.contains("Token") })
    }

}

private struct AutoFillTestLocation: EncryptedVaultCacheLocation { let directory: URL }

private nonisolated final class ReloadCountingKeychain: KeychainService {
    private(set) var reloads = 0
    func write(data: Data, key: String) throws {}
    func read(key: String) throws -> Data { throw KeychainError.itemNotFound }
    func delete(key: String) throws {}
    func reloadSession() { reloads += 1 }

}
