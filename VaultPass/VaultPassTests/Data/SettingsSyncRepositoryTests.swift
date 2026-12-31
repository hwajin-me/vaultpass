import XCTest
@testable import VaultPass

@MainActor
final class SettingsSyncRepositoryTests: XCTestCase {
    final class Store: SettingsKeyValueStore {
        var values: [String: Data] = [:]
        var writtenKeys: [String] = []
        var available = true
        var onExternalChange: (@MainActor () -> Void)?
        func data(forKey key: String) -> Data? { values[key] }
        func set(_ data: Data, forKey key: String) { values[key] = data; writtenKeys.append(key) }
        func remove(forKey key: String) { values[key] = nil }
        func synchronize() -> Bool { available }
        func keys(withPrefix prefix: String) -> [String] { values.keys.filter { $0.hasPrefix(prefix) } }
    }

    func testStricterLocalTimeoutDoesNotRepublishEqualMetadata() throws {
        let aStore = Store(), bStore = Store()
        let a = SettingsSyncRepositoryImpl(store: aStore, defaults: InMemoryDefaults())
        let b = SettingsSyncRepositoryImpl(store: bStore, defaults: InMemoryDefaults())
        var strict = a.settings
        strict.lockTimeout = 60
        strict.revealTimeout = 10
        try a.update(strict)
        // Values that differ from the defaults (300 / 30): equal values are no edit, so B
        // would carry no newer metadata and A's stricter values would rightly win.
        var relaxed = b.settings
        relaxed.lockTimeout = 600
        relaxed.revealTimeout = 60
        try b.update(relaxed)
        a.setEnabled(true)
        b.setEnabled(true)
        defer { a.setEnabled(false); b.setEnabled(false) }
        // B has newer metadata; A preserves its stricter values without inventing a new write.
        b.publish()
        aStore.values = bStore.values
        aStore.onExternalChange?()
        a.publish()
        bStore.values = aStore.values
        bStore.onExternalChange?()
        let writes = aStore.writtenKeys.count + bStore.writtenKeys.count
        for _ in 0..<8 {
            a.publish()
            bStore.values = aStore.values
            bStore.onExternalChange?()
            b.publish()
            aStore.values = bStore.values
            aStore.onExternalChange?()
        }
        XCTAssertEqual(aStore.writtenKeys.count + bStore.writtenKeys.count, writes)
        XCTAssertEqual(a.settings.lockTimeout, 60)
        XCTAssertEqual(a.settings.revealTimeout, 10)
        XCTAssertEqual(b.settings.lockTimeout, 600)
        XCTAssertEqual(b.settings.revealTimeout, 60)
    }

    func testUnrelatedEditDoesNotPublishALocalProtectionUnderAnotherWritersStamp() throws {
        let store = Store()
        let repository = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        var local = repository.settings
        local.lockTimeout = 60
        try repository.update(local)
        var remote = AppSettings()
        remote.lockTimeout = 600
        let key = SettingsSyncRepositoryImpl.cloudKey
        store.values[key] = try JSONEncoder().encode(SettingsSyncEnvelope(settings: remote, modifiedAt: .distantFuture, writer: "other"))
        repository.setEnabled(true)
        defer { repository.setEnabled(false) }
        XCTAssertEqual(repository.settings.lockTimeout, 60)
        var edit = repository.settings
        edit.appearance = .dark
        try repository.update(edit)
        repository.publish()
        let published = try JSONDecoder().decode(SettingsSyncEnvelope.self, from: XCTUnwrap(store.values[key]))
        XCTAssertEqual(published.settings.appearance, .dark)
        XCTAssertEqual(published.settings.lockTimeout, 600)
        XCTAssertEqual(repository.settings.lockTimeout, 60)
    }

    func testTwoDeviceTimeoutConvergenceTerminates() throws {
        let aStore = Store(), bStore = Store()
        let a = SettingsSyncRepositoryImpl(store: aStore, defaults: InMemoryDefaults())
        let b = SettingsSyncRepositoryImpl(store: bStore, defaults: InMemoryDefaults())
        var relaxed = b.settings
        relaxed.lockTimeout = 600
        relaxed.revealTimeout = 60
        try b.update(relaxed)
        b.setEnabled(true)
        b.publish()
        aStore.values = bStore.values
        a.setEnabled(true)
        var strict = a.settings
        strict.lockTimeout = 60
        strict.revealTimeout = 10
        try a.update(strict)
        defer { a.setEnabled(false); b.setEnabled(false) }
        a.publish()
        bStore.values = aStore.values
        bStore.onExternalChange?()
        let writes = aStore.writtenKeys.count + bStore.writtenKeys.count
        for _ in 0..<8 {
            b.publish()
            aStore.values = bStore.values
            aStore.onExternalChange?()
            a.publish()
            bStore.values = aStore.values
            bStore.onExternalChange?()
        }
        XCTAssertEqual(a.settings, b.settings)
        XCTAssertEqual(b.settings.lockTimeout, 60)
        XCTAssertEqual(b.settings.revealTimeout, 10)
        XCTAssertEqual(aStore.writtenKeys.count + bStore.writtenKeys.count, writes)
    }

    func testDefaultOffAndAllAppSettingsPayloadContainsNoSecrets() async throws {
        let store = Store()
        let defaults = InMemoryDefaults()
        defaults.set("DO-NOT-SYNC", forKey: "accessToken")
        defaults.set("DO-NOT-SYNC", forKey: "password")
        for key in ["refreshToken", "masterKey", "passwordHash", "secret", "keychain", "vaultData"] {
            defaults.set("DO-NOT-SYNC", forKey: key)
        }
        let repository = SettingsSyncRepositoryImpl(store: store, defaults: defaults)
        XCTAssertFalse(repository.isEnabled)
        try repository.update(NonSecretSettings(serverURL: "https://vault.example", accountEmail: "a@example.com"))
        XCTAssertTrue(store.writtenKeys.isEmpty)
        repository.setEnabled(true)
        try await Task.sleep(for: .seconds(2.2))
        XCTAssertEqual(Set(store.writtenKeys), [SettingsSyncRepositoryImpl.cloudKey])
        let payload = String(decoding: try XCTUnwrap(store.values.values.first), as: UTF8.self)
        let decoded = try JSONDecoder().decode(SettingsSyncEnvelope.self, from: XCTUnwrap(store.values.values.first))
        XCTAssertEqual(decoded.settings, repository.settings)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded.settings)) as? [String: Any])
        // Reviewed names that only look sensitive: a reveal preference, a hot-key code and
        // the list's sort/filter choices (closed option lists, see AppSettings). passkeyAliases
        // holds user-chosen labels keyed by a SHA-256 digest, never a credential ID or key.
        let reviewed: Set<String> = ["revealSecretsByDefault", "quickAccessKeyCode",
                                     "vaultSortField", "vaultSortDescending", "vaultListFilter", "passkeyAliases"]
        for key in fields.keys where !reviewed.contains(key) {
            for forbidden in ["token", "key", "password", "secret", "vault"] {
                XCTAssertFalse(key.lowercased().contains(forbidden), "Forbidden settings field: \(key)")
            }
        }
        XCTAssertEqual(fields["pwgenMode"] as? String, "password")
        for secret in ["accessToken", "refreshToken", "masterKey", "passwordHash", "secret", "keychain", "vaultData", "DO-NOT-SYNC"] {
            // As a whole JSON string (key or value): "revealSecretsByDefault" is a harmless name.
            XCTAssertFalse(payload.lowercased().contains("\"\(secret.lowercased())\""), secret)
        }
    }

    func testLocalEditAdvancesPastNewestPerKeyClock() throws {
        let store = Store()
        let repository = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        repository.setEnabled(true)
        let stamp = Date().addingTimeInterval(3600)
        let remote = SettingsSyncEnvelope(settings: NonSecretSettings(serverURL: "https://remote.example"),
            modifiedAt: Date(), writer: "remote", keyDates: ["serverURL": stamp])
        let key = SettingsSyncRepositoryImpl.cloudKey
        store.values[key] = try JSONEncoder().encode(remote)
        store.onExternalChange?()
        try repository.update(NonSecretSettings(serverURL: "https://local.example"))
        repository.publish()
        let saved = try JSONDecoder().decode(SettingsSyncEnvelope.self, from: XCTUnwrap(store.values[key]))
        XCTAssertEqual(saved.settings.serverURL, "https://local.example")
        XCTAssertGreaterThan(try XCTUnwrap(saved.keyDates?["serverURL"]), stamp)
    }

    func testExternalChangesUseLastWriterWinsAndDisabledIgnoresChanges() throws {
        let store = Store()
        let repository = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        repository.setEnabled(true)
        try repository.update(NonSecretSettings(serverURL: "https://local.example"))
        let newer = SettingsSyncEnvelope(settings: NonSecretSettings(serverURL: "https://remote.example"), modifiedAt: Date.distantFuture, writer: "remote")
        store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONEncoder().encode(newer)
        store.onExternalChange?()
        XCTAssertEqual(repository.settings.serverURL, "https://remote.example")
        let older = SettingsSyncEnvelope(settings: NonSecretSettings(serverURL: "https://stale.example"), modifiedAt: Date.distantPast, writer: "remote")
        store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONEncoder().encode(older)
        store.onExternalChange?()
        XCTAssertEqual(repository.settings.serverURL, "https://remote.example")
        repository.setEnabled(false)
        let disabled = SettingsSyncEnvelope(
            settings: NonSecretSettings(serverURL: "https://disabled.example"),
            modifiedAt: Date.distantFuture.addingTimeInterval(1), writer: "remote"
        )
        store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONEncoder().encode(disabled)
        store.onExternalChange?()
        XCTAssertEqual(repository.settings.serverURL, "https://remote.example")
    }

    func testUnavailableAndCorruptRemoteSettingsSurfaceErrors() {
        let store = Store()
        store.available = false
        let repository = SettingsSyncRepositoryImpl(
            store: store, defaults: InMemoryDefaults()
        )
        repository.setEnabled(true)
        XCTAssertNotNil(repository.error)
        store.available = true
        store.values[SettingsSyncRepositoryImpl.cloudKey] = Data("not settings".utf8)
        store.onExternalChange?()
        XCTAssertNotNil(repository.error)
    }

    func testInvalidServerDoesNotPersistAndUIOnlyPreferencesRoundTrip() async throws {
        let store = Store()
        let repository = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        repository.setEnabled(true)
        for url in ["http://vault.example", "https://u:p@vault.example", "https://vault.example/?token=value",
                    "https://vault.example/#secret"] {
            XCTAssertThrowsError(try repository.update(NonSecretSettings(serverURL: url)))
        }
        XCTAssertThrowsError(try repository.update(NonSecretSettings(iconsURL: "http://icons.example")))
        let settings = NonSecretSettings(serverURL: "https://vault.example", accountEmail: "a@example.com", appearance: .dark)
        try repository.update(settings)
        XCTAssertEqual(repository.settings, settings)
        try await Task.sleep(for: .seconds(2.2))
        let other = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        other.setEnabled(true)
        XCTAssertEqual(other.settings, settings)
    }
    func testSecurityClampAndAbsentLegacyKeys() throws {
        let store = Store()
        let repo = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        repo.setEnabled(true)
        var local = repo.settings; local.lockTimeout = 60; local.revealTimeout = 10
        try repo.update(local)
        let remote = SettingsSyncEnvelope(settings: AppSettings(), modifiedAt: .distantFuture, writer: "remote")
        var raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(remote)) as! [String: Any]
        raw["settings"] = ["lockTimeout": 0, "biometricUnlockPreferred": true]
        repo.biometricSupported = { false }
        store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONSerialization.data(withJSONObject: raw)
        store.onExternalChange?()
        XCTAssertEqual(repo.settings.lockTimeout, 60)
        XCTAssertEqual(repo.settings.revealTimeout, 10)
        XCTAssertFalse(repo.settings.biometricUnlockPreferred)
        XCTAssertNotNil(repo.securityNotice)
    }
    func testFutureSchemaPreventsPublication() async throws {
        let store = Store()
        var future = AppSettings(); future.schemaVersion = 99
        store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONEncoder().encode(SettingsSyncEnvelope(settings: future, modifiedAt: .distantFuture, writer: "future"))
        let repo = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        repo.setEnabled(true)
        var next = repo.settings; next.appearance = .dark
        try repo.update(next)
        try await Task.sleep(for: .seconds(2.2))
        XCTAssertTrue(store.writtenKeys.isEmpty)
    }
    func testNewLocalEditsCanSyncAfterFutureRecordIsRemoved() throws {
        let store = Store()
        let key = SettingsSyncRepositoryImpl.cloudKey
        var future = AppSettings()
        future.schemaVersion = 99
        store.values[key] = try JSONEncoder().encode(SettingsSyncEnvelope(settings: future, modifiedAt: .now, writer: "future"))
        let repository = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        repository.setEnabled(true)
        defer { repository.setEnabled(false) }
        repository.publish()
        XCTAssertTrue(store.writtenKeys.isEmpty)
        store.remove(forKey: key)
        store.onExternalChange?()
        XCTAssertTrue(store.writtenKeys.isEmpty)
        var next = repository.settings
        next.appearance = .dark
        try repository.update(next)
        repository.publish()
        XCTAssertEqual(store.writtenKeys, [key])
        let saved = try JSONDecoder().decode(SettingsSyncEnvelope.self, from: XCTUnwrap(store.values[key]))
        XCTAssertEqual(saved.settings.appearance, .dark)
    }

    func testRemoteServerStillNeedsApprovalAfterRestart() async throws {
        let store = Store(), defaults = InMemoryDefaults()
        do {
            let repo = SettingsSyncRepositoryImpl(store: store, defaults: defaults)
            let vm = SettingsSyncViewModel(repository: repo, defaults: defaults)
            vm.edit { $0.serverURL = "https://local.example" }
            vm.setEnabled(true)
            let proposal = SettingsSyncEnvelope(settings: AppSettings(serverURL: "https://remote.example"),
                                                modifiedAt: .distantFuture, writer: "remote")
            store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONEncoder().encode(proposal)
            store.onExternalChange?()
            XCTAssertEqual(vm.settings.serverURL, "https://local.example")
            XCTAssertEqual(vm.pendingServer?.serverURL, "https://remote.example")
        }
        let repo = SettingsSyncRepositoryImpl(store: store, defaults: defaults)
        let vm = SettingsSyncViewModel(repository: repo, defaults: defaults)
        XCTAssertEqual(vm.settings.serverURL, "https://local.example")
        XCTAssertEqual(vm.pendingServer?.serverURL, "https://remote.example")
        vm.canApplyServer = { true }
        await vm.applyRemoteServer()
        let reopened = SettingsSyncViewModel(repository: SettingsSyncRepositoryImpl(store: store, defaults: defaults),
                                              defaults: defaults)
        XCTAssertEqual(reopened.settings.serverURL, "https://remote.example")
        XCTAssertNil(reopened.pendingServer)
    }

    func testUnavailableWithCachedSettingsIsVisibleOnLaunch() throws {
        let store = Store(), defaults = InMemoryDefaults()
        store.available = false
        defaults.set(true, forKey: "vaultpass.settingsSyncEnabled")
        let cached = SettingsSyncEnvelope(settings: AppSettings(), modifiedAt: .now, writer: "device")
        store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONEncoder().encode(cached)
        let repo = SettingsSyncRepositoryImpl(store: store, defaults: defaults)
        let vm = SettingsSyncViewModel(repository: repo, defaults: defaults)
        XCTAssertNotNil(repo.error)
        XCTAssertNotNil(vm.errorMessage)
        store.available = true
        vm.setEnabled(true)
        XCTAssertNil(vm.errorMessage)
    }

    func testRemoteServerRequiresLocalApproval() async throws {
        let store = Store()
        let repo = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        let vm = SettingsSyncViewModel(repository: repo, defaults: InMemoryDefaults())
        repo.setEnabled(true)
        store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONEncoder().encode(SettingsSyncEnvelope(settings: AppSettings(serverURL: "https://remote.example"), modifiedAt: .distantFuture, writer: "remote"))
        store.onExternalChange?()
        XCTAssertEqual(vm.settings.serverURL, "")
        XCTAssertNotNil(vm.pendingServer)
        vm.edit { $0.appearance = .dark }
        XCTAssertEqual(vm.pendingServer?.serverURL, "https://remote.example")
        XCTAssertEqual(repo.settings.serverURL, "https://remote.example")
        await vm.applyRemoteServer()
        XCTAssertEqual(vm.settings.serverURL, "")
        vm.canApplyServer = { true }
        await vm.applyRemoteServer()
        XCTAssertEqual(vm.settings.serverURL, "https://remote.example")
    }

    func testDebounceCoalescesWritesAndPreservesUnknownKeys() async throws {
        let store = Store()
        let remote = SettingsSyncEnvelope(settings: AppSettings(), modifiedAt: Date(), writer: "remote")
        var raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(remote)) as! [String: Any]
        raw["settings"] = ["appearance": "light", "extensionSetting": "preserved"]
        store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONSerialization.data(withJSONObject: raw)
        let repo = SettingsSyncRepositoryImpl(store: store, defaults: InMemoryDefaults())
        repo.setEnabled(true)
        var next = repo.settings
        for length in 20...25 { next.pwgenLength = length; try repo.update(next) }
        XCTAssertTrue(store.writtenKeys.isEmpty)
        try await Task.sleep(for: .seconds(2.2))
        XCTAssertEqual(store.writtenKeys.count, 1)
        let published = try JSONSerialization.jsonObject(with: XCTUnwrap(store.values[SettingsSyncRepositoryImpl.cloudKey])) as! [String: Any]
        XCTAssertEqual((published["settings"] as? [String: Any])?["extensionSetting"] as? String, "preserved")
    }
    func testLocalPasswordLengthClampsWithSpecificError() {
        let defaults = InMemoryDefaults()
        defaults.set(999, forKey: "pwgen.length")
        let repo = SettingsSyncRepositoryImpl(store: Store(), defaults: defaults)
        XCTAssertEqual(repo.settings.pwgenLength, 128)
        XCTAssertEqual(defaults.integer(forKey: "pwgen.length"), 128)
        XCTAssertEqual(repo.error?.localizedDescription, SettingsSyncError.passwordLengthClamped.localizedDescription)
    }


    func testAlreadyClampedGeneratorRepairsDefaults() throws {
        let defaults = InMemoryDefaults()
        let repo = SettingsSyncRepositoryImpl(store: Store(), defaults: defaults)
        var next = repo.settings
        next.pwgenLength = 128
        try repo.update(next)
        defaults.set(129, forKey: "pwgen.length")
        let reopened = SettingsSyncRepositoryImpl(store: Store(), defaults: defaults)
        XCTAssertEqual(reopened.settings.pwgenLength, 128)
        XCTAssertEqual(defaults.integer(forKey: "pwgen.length"), 128)
    }

    /// - Parameter turnedOff: starts with history turned off, as the opt-in tests below need
    ///   (it is on by default since searches are always kept).
    private func history(_ store: Store, _ defaults: UserDefaults = InMemoryDefaults(),
                         turnedOff: Bool = true) async -> CloudHistoryRepository {
        if turnedOff, defaults.object(forKey: CloudHistoryRepository.enabledKey) == nil {
            defaults.set(false, forKey: CloudHistoryRepository.enabledKey)
        }
        let crypto = VaultPassCryptoServiceImpl()
        await crypto.unlockWith(keys: CryptoKeys(encryptionKey: Data(repeating: 4, count: 32),
                                                 macKey: Data(repeating: 5, count: 32)))
        return CloudHistoryRepository(store: store, defaults: defaults, crypto: crypto)
    }

    private var historyAccount: Account {
        Account(userId: "sample-account", email: "", name: nil,
                serverEnvironment: ServerEnvironment(base: URL(string: "https://example.test")!))
    }

    func testRapidSelectionPublishesOnce() async throws {
        let store = Store(), defaults = InMemoryDefaults()
        let repo = await history(store, defaults)
        repo.setEnabled(true)
        repo.open(historyAccount)
        await repo.waitUntilReady()
        let count = store.writtenKeys.count
        for i in 0..<10 { repo.recordViewed("item-\(i)") }
        XCTAssertEqual(store.writtenKeys.count, count)
        for _ in 0..<100 where store.writtenKeys.count == count {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.writtenKeys.count, count + 1)
        repo.close()
        XCTAssertEqual(store.writtenKeys.count, count + 1)
    }

    func testSelectionDefersWriteAndFlushesOnClose() async {
        let store = Store(), defaults = InMemoryDefaults()
        let repo = await history(store, defaults)
        repo.setEnabled(true)
        repo.open(historyAccount)
        await repo.waitUntilReady()
        let before = store.values
        repo.recordViewed("first")
        repo.recordViewed("second")
        XCTAssertEqual(repo.snapshot.viewed, ["second", "first"])
        XCTAssertEqual(store.values, before)
        repo.close()
        repo.open(historyAccount)
        await repo.waitUntilReady()
        XCTAssertEqual(repo.snapshot.viewed, ["second", "first"])
    }

    func testHistoryOptInLockAndAccountSeparation() async throws {
        let store = Store(), defaults = InMemoryDefaults()
        let repo = await history(store, defaults)
        repo.open(historyAccount)
        repo.record("offline", in: .search)
        XCTAssertTrue(store.values.isEmpty)
        repo.setEnabled(true)
        await repo.waitUntilReady()
        repo.record("query-sample", in: .search)
        repo.record("viewed-sample", in: .viewed)
        repo.record("used-sample", in: .used)
        XCTAssertEqual(store.values.count, 1)
        let key = try XCTUnwrap(store.values.keys.first)
        XCTAssertFalse(key.contains("sample-account"))
        for value in ["query-sample", "viewed-sample", "used-sample"] {
            XCTAssertNil(store.values[key]?.range(of: Data(value.utf8)))
        }
        repo.close()
        XCTAssertTrue(repo.snapshot.search.isEmpty)
        let other = await history(store, defaults)
        other.open(Account(userId: "sample-account", email: "", name: nil,
                           serverEnvironment: ServerEnvironment(base: URL(string: "https://other.test")!)))
        await other.waitUntilReady()
        XCTAssertTrue(other.snapshot.search.isEmpty)
        other.open(historyAccount)
        await other.waitUntilReady()
        XCTAssertEqual(other.snapshot.search, ["query-sample"])
        XCTAssertEqual(other.snapshot.viewed, ["viewed-sample"])
        XCTAssertEqual(other.snapshot.used, ["used-sample"])
        other.setEnabled(false)
        let writes = store.writtenKeys.count
        other.record("disabled", in: .search)
        XCTAssertEqual(store.writtenKeys.count, writes)
    }

    func testSearchesAreKeptByDefaultUpTo200AndItemListsTo10() async {
        let store = Store()
        let repo = await history(store, turnedOff: false)
        XCTAssertTrue(repo.enabled, "searches are always kept unless turned off")
        repo.open(historyAccount)
        await repo.waitUntilReady()
        for index in 0..<230 { repo.record("search \(index)", in: .search) }
        for index in 0..<15 { repo.record("item-\(index)", in: .viewed) }
        XCTAssertEqual(repo.snapshot.search.count, HistoryLimits.searches)
        XCTAssertEqual(repo.snapshot.search.first, "search 229", "newest first")
        XCTAssertEqual(repo.snapshot.viewed.count, HistoryLimits.items)
        let reopened = await history(store, turnedOff: false)
        reopened.open(historyAccount)
        await reopened.waitUntilReady()
        XCTAssertEqual(reopened.snapshot.search.count, HistoryLimits.searches, "another device sees all 200 through iCloud")
    }

    func testLongSearchesStillFitOneSealedRecord() async throws {
        let store = Store()
        let repo = await history(store, turnedOff: false)
        repo.open(historyAccount)
        await repo.waitUntilReady()
        // 250 characters of a three-byte script: 200 of them would far exceed 65,536 bytes.
        for index in 0..<200 { repo.record("\(index) " + String(repeating: "검", count: 250), in: .search) }
        XCTAssertGreaterThan(repo.snapshot.search.count, 10)
        XCTAssertEqual(repo.snapshot.search.first?.hasPrefix("199 "), true)
        let record = try XCTUnwrap(store.values.values.first)
        XCTAssertLessThanOrEqual(record.count, 65_536, "still saved")
    }

    func testSearchesFullOfEscapedCharactersStillSync() async throws {
        let store = Store()
        let repo = await history(store, turnedOff: false)
        var errors: [String] = []
        repo.onError = { if let message = $0 { errors.append(message) } }
        repo.open(historyAccount)
        await repo.waitUntilReady()
        // Slashes and quotes take two bytes each once encoded: the raw byte budget alone
        // would let this record pass 65,536 bytes and stop syncing.
        for index in 0..<200 { repo.record("\(index) " + String(repeating: "/\"", count: 120), in: .search) }
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        let record = try XCTUnwrap(store.values.values.first)
        XCTAssertLessThanOrEqual(record.count, 65_536)
        XCTAssertGreaterThan(repo.snapshot.search.count, 10)
        XCTAssertEqual(repo.snapshot.search.first?.hasPrefix("199 "), true)
        let other = await history(store, turnedOff: false)
        other.open(historyAccount)
        await other.waitUntilReady()
        XCTAssertEqual(other.snapshot.search.first, repo.snapshot.search.first, "the newest reached iCloud")
    }

    /// AutoFill reads the app's opt-in from the App Group and the same encrypted history.
    func testHistoryIsSharedWithTheAutoFillExtension() async throws {
        let store = Store(), shared = InMemoryDefaults()
        let crypto = VaultPassCryptoServiceImpl()
        await crypto.unlockWith(keys: CryptoKeys(encryptionKey: Data(repeating: 4, count: 32),
                                                 macKey: Data(repeating: 5, count: 32)))
        let app = CloudHistoryRepository(store: store, defaults: InMemoryDefaults(), crypto: crypto, shared: shared)
        app.open(historyAccount)
        app.setEnabled(true)
        await app.waitUntilReady()
        app.record("router", in: .search)
        let autofill = await history(store, shared)
        XCTAssertTrue(autofill.enabled, "the opt-in reaches the extension")
        autofill.open(historyAccount)
        await autofill.waitUntilReady()
        XCTAssertEqual(autofill.snapshot.search, ["router"])
        autofill.record("bank", in: .search)
        app.close(); app.open(historyAccount)
        await app.waitUntilReady()
        XCTAssertEqual(app.snapshot.search, ["bank", "router"], "a search made in AutoFill shows in the app")
        app.setEnabled(false)
        XCTAssertFalse(shared.bool(forKey: "vaultpass.syncEncryptedHistory.v1"))
    }

    func testHistoryMergesIndependentDevicesAndClearsWithoutResurrection() async {
        let a = Store(), b = Store()
        let first = await history(a), second = await history(b)
        for client in [first, second] {
            client.setEnabled(true)
            client.open(historyAccount)
            await client.waitUntilReady()
        }
        first.record("one", in: .search)
        second.record("two", in: .search)
        second.record("item", in: .viewed)
        a.values.merge(b.values) { _, new in new }
        a.onExternalChange?()
        XCTAssertEqual(Set(first.snapshot.search), ["one", "two"])
        first.remove("TWO", from: .search)
        b.values.merge(a.values) { _, new in new }
        b.onExternalChange?()
        XCTAssertEqual(second.snapshot.search, ["one"])
        second.clear([.search, .viewed])
        a.values.merge(b.values) { _, new in new }
        a.onExternalChange?()
        XCTAssertTrue(first.snapshot.search.isEmpty)
        XCTAssertTrue(first.snapshot.viewed.isEmpty)
        for i in 0...14 { first.record("term-\(i)", in: .viewed) }
        XCTAssertEqual(first.snapshot.viewed.count, HistoryLimits.items)
        XCTAssertEqual(first.snapshot.viewed.first, "term-14")
        first.open(historyAccount)
        first.close()
        await first.waitUntilReady()
        XCTAssertTrue(first.snapshot.search.isEmpty)
    }

    func testCorruptHistoryDoesNotReplaceLocalCopyOrGetOverwritten() async throws {
        let store = Store()
        let repo = await history(store)
        var error: String?
        repo.onError = { error = $0 }
        repo.setEnabled(true)
        repo.open(historyAccount)
        await repo.waitUntilReady()
        repo.record("term", in: .search)
        let key = try XCTUnwrap(store.writtenKeys.first)
        let original = store.values[key]
        store.values[key] = Data([0, 1])
        store.onExternalChange?()
        XCTAssertNotNil(error)
        XCTAssertEqual(repo.snapshot.search, ["term"], "the local copy stays")
        // History goes on under a new name instead of pausing for good; the damaged record is
        // never overwritten.
        repo.record("another", in: .search)
        XCTAssertEqual(store.values[key], Data([0, 1]))
        XCTAssertEqual(Set(store.values.keys).count, 2)
        store.values[key] = original
        store.onExternalChange?()
        XCTAssertNil(error)
        XCTAssertEqual(repo.snapshot.search, ["another", "term"])
    }

    /// Another device's damaged record is skipped; this device keeps recording.
    func testDamagedRecordFromAnotherDeviceDoesNotPauseHistory() async throws {
        let store = Store()
        let repo = await history(store)
        var error: String?
        repo.onError = { error = $0 }
        repo.setEnabled(true)
        repo.open(historyAccount)
        await repo.waitUntilReady()
        repo.record("term", in: .search)
        let own = try XCTUnwrap(store.writtenKeys.first)
        let dot = try XCTUnwrap(own.lastIndex(of: "."))
        let prefix = String(own[..<dot]) + "."
        store.values[prefix + "other-device"] = Data([0, 1])
        store.onExternalChange?()
        XCTAssertNotNil(error, "the skipped record is reported")
        repo.record("next", in: .search)
        XCTAssertEqual(repo.snapshot.search, ["next", "term"], "this device still records")
    }

    func testHistoryAndSettingsUseIndependentSwitchesAndNotifications() async throws {
        let store = Store(), defaults = InMemoryDefaults()
        let settings = SettingsSyncRepositoryImpl(store: store, defaults: defaults)
        let repo = await history(store, defaults)
        let model = SettingsSyncViewModel(repository: settings, defaults: defaults, history: repo)
        model.setHistoryEnabled(true)
        repo.open(historyAccount)
        await repo.waitUntilReady()
        XCTAssertTrue(model.historyReady)
        XCTAssertFalse(model.isEnabled)
        repo.record("example", in: .search)
        XCTAssertNil(store.values[SettingsSyncRepositoryImpl.cloudKey])
        model.setEnabled(true)
        var remote = settings.settings
        remote.appearance = .dark
        let envelope = SettingsSyncEnvelope(settings: remote, modifiedAt: Date().addingTimeInterval(10), writer: "other")
        store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONEncoder().encode(envelope)
        store.onExternalChange?()
        XCTAssertEqual(settings.settings.appearance, .dark)
        XCTAssertEqual(repo.snapshot.search, ["example"])
        model.setHistoryEnabled(false)
        XCTAssertFalse(model.historyReady)
        XCTAssertTrue(model.isEnabled)
    }

    func testUnrelatedCloudNotificationDoesNotRepeatSettingsOrHistoryRefresh() async throws {
        let store = Store(), defaults = InMemoryDefaults()
        let settings = SettingsSyncRepositoryImpl(store: store, defaults: defaults)
        settings.setEnabled(true)
        let remote = SettingsSyncEnvelope(settings: settings.settings, modifiedAt: Date().addingTimeInterval(10), writer: "other")
        store.values[SettingsSyncRepositoryImpl.cloudKey] = try JSONEncoder().encode(remote)
        store.onExternalChange?()
        let repo = await history(store, defaults)
        repo.setEnabled(true)
        repo.open(historyAccount)
        await repo.waitUntilReady()
        var updates = 0, snapshots = 0
        settings.onRemoteChange = { updates += 1 }
        repo.onSnapshot = { _ in snapshots += 1 }
        for _ in 0..<10 { store.onExternalChange?() }
        XCTAssertEqual(updates, 0)
        XCTAssertEqual(snapshots, 0)
    }

    func testHistoryEventsDuringUnlockPublishOneSnapshot() async {
        let store = Store()
        let repo = await history(store)
        repo.setEnabled(true)
        repo.open(historyAccount)
        for i in 0..<20 { repo.record("query-\(i)", in: .search) }
        repo.record("selected", in: .viewed)
        await repo.waitUntilReady()
        XCTAssertEqual(store.writtenKeys.count, 1)
        XCTAssertEqual(repo.snapshot.search.count, 20, "all kept (up to 200)")
        XCTAssertEqual(repo.snapshot.viewed, ["selected"])
    }

    func testServerSaveRetriesUnchangedDraftAfterFailure() async {
        let repository = SettingsSyncRepositoryImpl(store: Store(), defaults: InMemoryDefaults())
        let vm = SettingsSyncViewModel(repository: repository, defaults: InMemoryDefaults())
        vm.canApplyServer = { true }
        var attempts = 0
        vm.writeActiveServer = { _ in
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileWriteUnknown) }
        }
        var draft = vm.settings
        draft.serverURL = "https://vault.example"
        let first = await vm.save(draft)
        XCTAssertFalse(first)
        XCTAssertNotNil(vm.errorMessage)
        let second = await vm.save(draft)
        XCTAssertTrue(second)
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(repository.settings.serverURL, draft.serverURL)
    }
}
