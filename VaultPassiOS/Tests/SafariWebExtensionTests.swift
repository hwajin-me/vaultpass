import XCTest
@testable import VaultPass

final class SafariWebExtensionTests: XCTestCase {
    func testMessageValidation() {
        XCTAssertNil(WebVaultRequest(["action": "unknown"]))
        XCTAssertNil(WebVaultRequest(["action": "list", "url": "http://example.com", "tab": 1]))
        XCTAssertNil(WebVaultRequest(["action": "list", "url": "https://example.com", "tab": true]))
        XCTAssertNotNil(WebVaultRequest(["action": "list", "url": "https://example.com", "tab": 1]))
    }
    func testOriginCanonicalization() {
        XCTAssertEqual(WebVaultRequest.origin("https://EXAMPLE.com/path"), "https://example.com:443")
        XCTAssertNil(WebVaultRequest.origin("https://user:secret@example.com"))
        XCTAssertNil(WebVaultRequest.origin("javascript:alert(1)"))
    }
    @MainActor func testKilledProcessRequiresUnlock() async {
        let service = SafariWebVaultSession()
        let reply = await service.respond(["action": "list", "url": "https://example.com", "tab": 1])
        XCTAssertEqual(reply["status"] as? String, "locked")
        XCTAssertNil(reply["password"])
        XCTAssertNil(reply["totp"])
    }
}

@MainActor private final class WebVaultFake: CredentialVault {
    var hasPartialVault = false
    var unlockDelay: Duration?
    var ignoresCancellation = false
    var started = false
    var unlockedAccountID: String? = "account"
    var revoked = false
    var validationDelay: Duration?
    var lockDelay: Duration?
    var lockOperation: ((Int) async -> Void)?
    var locks = 0
    var reprompt = 0
    var unreadable = false
    private final class Unreadable: CipherPreservedState { nonisolated var hasUnreadableFields: Bool { true } }
    var login = LoginContent(username: "user", password: "never-display-this-secret",
                             uris: [LoginURI(uri: "https://example.com", matchType: nil)],
                             totp: nil, notes: nil, customFields: [])
    func unlock(password: Data, scope: CredentialListScope) async throws -> [VaultItem] { [] }
    func unlockWithBiometrics(scope: CredentialListScope) async throws -> [VaultItem] {
        started = true
        if let unlockDelay {
            if ignoresCancellation {
                await withCheckedContinuation { continuation in
                    Task {
                        try? await Task.sleep(for: unlockDelay)
                        continuation.resume()
                    }
                }
            } else { try await Task.sleep(for: unlockDelay) }
        }
        var login = login
        if unreadable { login.updateContext = CipherUpdateContext(state: Unreadable()) }
        return [VaultItem(id: "item", name: "Example", isFavorite: false, isDeleted: false,
                   creationDate: .distantPast, revisionDate: .distantPast, content: .login(login), reprompt: reprompt)]
    }
    func credential(record: String) async throws -> LoginContent {
        if revoked { throw OfflineCredentialError.unavailable }
        return login
    }
    var forms: [VaultItem] = []
    private(set) var formReads = 0
    func formItems() async throws -> [VaultItem] {
        formReads += 1
        if revoked { throw OfflineCredentialError.unavailable }
        return forms
    }
    func validate() async throws {
        if let validationDelay { try await Task.sleep(for: validationDelay) }
        if revoked { throw OfflineCredentialError.unavailable }
    }
    func lock() async {
        locks += 1
        if let lockOperation { await lockOperation(locks); return }
        if let lockDelay {
            if ignoresCancellation {
                await withCheckedContinuation { continuation in
                    Task {
                        try? await Task.sleep(for: lockDelay)
                        continuation.resume()
                    }
                }
            } else { try? await Task.sleep(for: lockDelay) }
        }
    }
}

extension SafariWebExtensionTests {
    /// Lock is sent without a page from internal Safari pages and plain-http tabs.
    @MainActor func testBareLockWorksWithoutAPageAndNothingElseDoes() async {
        let vault = WebVaultFake()
        let service = SafariWebVaultSession(vault: vault, now: { Date() })
        let base: [String: Any] = ["url": "https://example.com", "tab": 1]
        let unlocked = await service.respond(base.merging(["action": "unlock"]) { _, b in b })
        XCTAssertEqual(unlocked["status"] as? String, "unlocked")
        // Unlock itself locks first: count only the bare lock under test.
        let locksBefore = vault.locks
        let locked = await service.respond(["action": "lock"])
        XCTAssertEqual(locked["status"] as? String, "locked")
        XCTAssertEqual(vault.locks, locksBefore + 1, "The bare lock must reach the vault")
        let afterLock = await service.respond(base.merging(["action": "list"]) { _, b in b })
        XCTAssertEqual(afterLock["status"] as? String, "locked")
        let list = await service.respond(["action": "list"])
        XCTAssertEqual(list["status"] as? String, "invalid", "Only lock may skip request validation")
    }

    @MainActor func testIdleLockAndAccountRevocation() async {
        let vault = WebVaultFake()
        var date = Date()
        let service = SafariWebVaultSession(vault: vault, now: { date })
        let base: [String: Any] = ["url": "https://example.com", "tab": 1]
        _ = await service.respond(base.merging(["action": "unlock"]) { _, b in b })
        date.addTimeInterval(61)
        let expired = await service.respond(base.merging(["action": "list"]) { _, b in b })
        XCTAssertEqual(expired["status"] as? String, "locked")
        _ = await service.respond(base.merging(["action": "unlock"]) { _, b in b })
        vault.revoked = true
        let revoked = await service.respond(base.merging(["action": "list"]) { _, b in b })
        XCTAssertEqual(revoked["status"] as? String, "openApp")
        XCTAssertGreaterThan(vault.locks, 0)
    }
    @MainActor func testStepTimeoutOriginChangeAndSingleUse() async {
        for changedOrigin in [false, true] {
            let vault = WebVaultFake()
            var date = Date()
            let service = SafariWebVaultSession(vault: vault, now: { date })
            func request(_ action: String) -> [String: Any] { ["url": "https://example.com", "tab": 1, "action": action] }
            _ = await service.respond(request("unlock"))
            var fill = request("fill"); fill["item"] = "item"
            let step = await service.respond(fill)
            XCTAssertEqual(step["status"] as? String, "step")
            var answer = request("step"); answer["session"] = step["session"]
            if changedOrigin { answer["url"] = "https://other.example" }
            else { date.addTimeInterval(11) }
            let result = await service.respond(answer)
            XCTAssertEqual(result["status"] as? String, "expired")
            let replay = await service.respond(answer)
            XCTAssertEqual(replay["status"] as? String, "expired")
        }
    }
    /// The item must match the page at the step too: a page can change its path (pushState)
    /// within the origin, and a login can be saved for one path only.
    @MainActor func testStepIsRefusedWhenThePageLeftTheSavedPath() async {
        let vault = WebVaultFake()
        vault.login = LoginContent(username: "user", password: "never-display-this-secret",
                                   uris: [LoginURI(uri: "https://example.com/team/", matchType: .startsWith)],
                                   totp: nil, notes: nil, customFields: [])
        for (path, expected) in [("https://example.com/team/in", "expired"), ("https://example.com/other", "refused")] {
            let service = SafariWebVaultSession(vault: vault, now: { Date() })
            let page: [String: Any] = ["url": "https://example.com/team/", "tab": 1]
            _ = await service.respond(page.merging(["action": "unlock"]) { _, b in b })
            let step = await service.respond(page.merging(["action": "fill", "item": "item"]) { _, b in b })
            XCTAssertEqual(step["status"] as? String, "step")
            // No page reply: on the saved path the request gets as far as "expired".
            let result = await service.respond(["url": path, "tab": 1, "action": "step", "session": step["session"] as? String ?? ""])
            XCTAssertEqual(result["status"] as? String, expected)
        }
    }
    @MainActor func testRefusalsAndNoSecretInSummary() async throws {
        for reprompt in [0, 1] {
            let vault = WebVaultFake(); vault.reprompt = reprompt; vault.unreadable = reprompt == 0
            vault.hasPartialVault = true
            let service = SafariWebVaultSession(vault: vault, now: { Date() })
            let listing = await service.respond(["url": "https://example.com", "tab": 1, "action": "unlock"])
            let encoded = try JSONSerialization.data(withJSONObject: listing)
            XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("never-display-this-secret"))
            let result = await service.respond(["url": "https://example.com", "tab": 1, "action": "fill", "item": "item"])
            XCTAssertEqual(result["status"] as? String, "refused")
        }
    }
    func testMessageBoundsAndUnknownFields() {
        XCTAssertNil(WebVaultRequest(["action": "list", "url": "https://example.com", "tab": 1, "password": "x"]))
        XCTAssertNil(WebVaultRequest(["action": "fill", "url": "https://example.com", "tab": 1, "item": String(repeating: "x", count: 129)]))
    }
}


extension SafariWebExtensionTests {
    /// The in-field menu learns only whether it is on; no page, tab or vault data is needed or sent.
    @MainActor func testInlineStateAnswersTheSettingOnly() async {
        let service = SafariWebVaultSession(vault: WebVaultFake(), now: { Date() })
        let off = await service.respond(["action": "inlineState"])
        XCTAssertEqual(off["enabled"] as? Bool, false, "Off by default")
        service.inlineEnabled = { true }
        let on = await service.respond(["action": "inlineState"])
        XCTAssertEqual(on["enabled"] as? Bool, true)
        XCTAssertEqual(Set(on.keys), ["status", "enabled"])
        let extra = await service.respond(["action": "inlineState", "url": "https://example.com", "tab": 1])
        XCTAssertEqual(extra["status"] as? String, "invalid")
    }

    func testManifestLeastPrivilege() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("SafariExtension/Resources/manifest.json"))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(manifest["permissions"] as? [String])), Set(["nativeMessaging", "activeTab", "scripting"]))
        XCTAssertNil(manifest["host_permissions"])
        // The in-field menu: HTTPS top frames only, and Safari asks the user which sites to allow.
        let scripts = try XCTUnwrap(manifest["content_scripts"] as? [[String: Any]])
        XCTAssertEqual(scripts.count, 1)
        XCTAssertEqual(scripts[0]["matches"] as? [String], ["https://*/*"])
        XCTAssertEqual(scripts[0]["all_frames"] as? Bool, false)
        XCTAssertEqual(scripts[0]["js"] as? [String], ["bridge.js", "vaultpass-page.js", "inline.js"])
        let background = try XCTUnwrap(manifest["background"] as? [String: Any])
        XCTAssertEqual(background["service_worker"] as? String, "background.js")
    }

    /// One damaged item elsewhere in the vault must not disable filling for the others.
    @MainActor func testPartialVaultStillFillsReadableLogins() async {
        let vault = WebVaultFake(); vault.hasPartialVault = true
        let service = SafariWebVaultSession(vault: vault, now: { Date() })
        _ = await service.respond(["url": "https://example.com", "tab": 1, "action": "unlock"])
        let result = await service.respond(["url": "https://example.com", "tab": 1, "action": "fill", "item": "item"])
        XCTAssertEqual(result["status"] as? String, "step")
    }
}

extension SafariWebExtensionTests {
    @MainActor func testVaultTimeoutClearsBusyAndLocks() async {
        let vault = WebVaultFake()
        vault.unlockDelay = .seconds(1)
        vault.ignoresCancellation = true
        let service = SafariWebVaultSession(vault: vault, now: { Date() }, timeout: .milliseconds(20), unlockTimeout: .milliseconds(20))
        let start = ContinuousClock.now
        let result = await service.respond(["action": "unlock", "url": "https://example.com", "tab": 1])
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))
        XCTAssertEqual(result["status"] as? String, "unavailable")
        XCTAssertGreaterThan(vault.locks, 0)
        let next = await service.respond(["action": "list", "url": "https://example.com", "tab": 1])
        XCTAssertEqual(next["status"] as? String, "locked")
    }
    @MainActor func testLockAndCancelBypassBusyAndPreventLateUnlock() async {
        let vault = WebVaultFake()
        vault.unlockDelay = .milliseconds(100)
        let service = SafariWebVaultSession(vault: vault, now: { Date() })
        let unlocking = Task { @MainActor in (await service.respond(["action": "unlock", "url": "https://example.com", "tab": 1]))["status"] as? String }
        let waitLimit1 = ContinuousClock.now.advanced(by: .seconds(5))  // Time-bounded: a regression fails below instead of hanging.
        while !vault.started, ContinuousClock.now < waitLimit1 { await Task.yield() }
        guard !(!vault.started) else { return XCTFail("Timed out waiting for the operation under test") }
        let cancel = await service.respond(["action": "cancel", "url": "https://example.com", "tab": 1])
        XCTAssertEqual(cancel["status"] as? String, "ok")
        let locked = await service.respond(["action": "lock", "url": "https://example.com", "tab": 1])
        XCTAssertEqual(locked["status"] as? String, "locked")
        let lateUnlock = await unlocking.value
        XCTAssertNotEqual(lateUnlock, "unlocked", "An unlock that finishes after Lock must not report an open vault")
        let next = await service.respond(["action": "list", "url": "https://example.com", "tab": 1])
        XCTAssertEqual(next["status"] as? String, "locked")
    }
}


extension SafariWebExtensionTests {
    @MainActor func testSlowLockSupersededByFastLockStaysLocked() async {
        let vault = WebVaultFake()
        var releaseFirst: CheckedContinuation<Void, Never>?
        var firstCompleted = false
        vault.lockOperation = { call in
            if call == 1 {
                await withCheckedContinuation { releaseFirst = $0 }
                firstCompleted = true
            }
        }
        let service = SafariWebVaultSession(vault: vault, now: { Date() })
        let base: [String: Any] = ["url": "https://example.com", "tab": 1]
        let first = Task { @MainActor in (await service.respond(base.merging(["action": "lock"]) { _, b in b }))["status"] as? String }
        let waitLimit2 = ContinuousClock.now.advanced(by: .seconds(5))  // Time-bounded: a regression fails below instead of hanging.
        while releaseFirst == nil, ContinuousClock.now < waitLimit2 { await Task.yield() }
        guard !(releaseFirst == nil) else { return XCTFail("Timed out waiting for the operation under test") }
        let second = await service.respond(base.merging(["action": "lock"]) { _, b in b })
        XCTAssertEqual(second["status"] as? String, "locked")
        releaseFirst?.resume()
        _ = await first.value
        let waitLimit3 = ContinuousClock.now.advanced(by: .seconds(5))  // Time-bounded: a regression fails below instead of hanging.
        while !firstCompleted, ContinuousClock.now < waitLimit3 { await Task.yield() }
        guard !(!firstCompleted) else { return XCTFail("Timed out waiting for the operation under test") }
        let result = await service.respond(base.merging(["action": "list"]) { _, b in b })
        XCTAssertEqual(result["status"] as? String, "locked")
    }

    @MainActor func testFastLockSupersededByFailingLockStaysUnavailable() async {
        let vault = WebVaultFake()
        var releaseFirst: CheckedContinuation<Void, Never>?
        var firstCompleted = false
        vault.lockOperation = { call in
            if call == 1 {
                await withCheckedContinuation { releaseFirst = $0 }
                firstCompleted = true
            } else {
                // CredentialVault.lock cannot throw; a deadline failure poisons the session.
                try? await Task.sleep(for: .seconds(1))
            }
        }
        let service = SafariWebVaultSession(vault: vault, now: { Date() }, timeout: .milliseconds(50))
        let base: [String: Any] = ["url": "https://example.com", "tab": 1]
        let first = Task { @MainActor in (await service.respond(base.merging(["action": "lock"]) { _, b in b }))["status"] as? String }
        let waitLimit4 = ContinuousClock.now.advanced(by: .seconds(5))  // Time-bounded: a regression fails below instead of hanging.
        while releaseFirst == nil, ContinuousClock.now < waitLimit4 { await Task.yield() }
        guard !(releaseFirst == nil) else { return XCTFail("Timed out waiting for the operation under test") }
        let second = Task { @MainActor in (await service.respond(base.merging(["action": "lock"]) { _, b in b }))["status"] as? String }
        let waitLimit5 = ContinuousClock.now.advanced(by: .seconds(5))  // Time-bounded: a regression fails below instead of hanging.
        while vault.locks < 2, ContinuousClock.now < waitLimit5 { await Task.yield() }
        guard !(vault.locks < 2) else { return XCTFail("Timed out waiting for the operation under test") }
        // Complete the first lock quickly, while the newer lock is still pending.
        releaseFirst?.resume()
        let waitLimit6 = ContinuousClock.now.advanced(by: .seconds(5))  // Time-bounded: a regression fails below instead of hanging.
        while !firstCompleted, ContinuousClock.now < waitLimit6 { await Task.yield() }
        guard !(!firstCompleted) else { return XCTFail("Timed out waiting for the operation under test") }
        _ = await first.value
        let failed = await second.value
        XCTAssertEqual(failed, "unavailable")
        let result = await service.respond(base.merging(["action": "list"]) { _, b in b })
        XCTAssertEqual(result["status"] as? String, "unavailable")
        XCTAssertNil(result["items"])
    }

    @MainActor func testFailedLockPoisonsSessionUntilRetrySucceeds() async {
        let vault = WebVaultFake()
        let service = SafariWebVaultSession(vault: vault, now: { Date() }, timeout: .milliseconds(20))
        let base: [String: Any] = ["url": "https://example.com", "tab": 1]
        _ = await service.respond(base.merging(["action": "unlock"]) { _, b in b })
        vault.ignoresCancellation = true
        vault.lockDelay = .seconds(1)
        let failed = await service.respond(base.merging(["action": "lock"]) { _, b in b })
        XCTAssertEqual(failed["status"] as? String, "unavailable")
        let blocked = await service.respond(base.merging(["action": "list"]) { _, b in b })
        XCTAssertEqual(blocked["status"] as? String, "unavailable")
        XCTAssertNil(blocked["items"])
        vault.lockDelay = nil
        let recovered = await service.respond(base.merging(["action": "list"]) { _, b in b })
        XCTAssertEqual(recovered["status"] as? String, "locked")
        XCTAssertGreaterThanOrEqual(vault.locks, 4)
    }

    @MainActor func testLockDuringCodeGenerationPreventsDelivery() async throws {
        let vault = WebVaultFake()
        vault.login = LoginContent(username: "user", password: "secret",
            uris: [LoginURI(uri: "https://example.com", matchType: nil)],
            totp: "JBSWY3DPEHPK3PXP", notes: nil, customFields: [])
        var generating = false
        var resume: CheckedContinuation<String, Never>?
        let service = SafariWebVaultSession(vault: vault, now: { Date() }, generateCode: { _ in
            generating = true
            return await withCheckedContinuation { resume = $0 }
        })
        let base: [String: Any] = ["url": "https://example.com", "tab": 1]
        _ = await service.respond(base.merging(["action": "unlock"]) { _, b in b })
        let start = await service.respond(base.merging(["action": "code", "item": "item"]) { _, b in b })
        let token = try XCTUnwrap(start["session"] as? String)
        let rect: [String: Any] = ["x": 0, "y": 0, "width": 800, "height": 600]
        let snapshot: [String: Any] = ["document": "document123", "sequence": 0,
            "scriptOrigin": "https://example.com", "viewport": rect, "formCount": 0, "fields": []]
        let step = Task { @MainActor in
            let response = await service.respond(base.merging(["action": "step", "session": token,
                "reply": ["status": "ok", "snapshot": snapshot]]) { _, b in b })
            return (response["status"] as? String, response["payload"] == nil)
        }
        let waitLimit7 = ContinuousClock.now.advanced(by: .seconds(5))  // Time-bounded: a regression fails below instead of hanging.
        while !generating, ContinuousClock.now < waitLimit7 { await Task.yield() }
        guard !(!generating) else { return XCTFail("Timed out waiting for the operation under test") }
        _ = await service.respond(base.merging(["action": "lock"]) { _, b in b })
        resume?.resume(returning: "123456")
        let result = await step.value
        XCTAssertEqual(result.0, "locked")
        XCTAssertTrue(result.1)
    }

    @MainActor func testUnlockUsesSeparateTimeout() async {
        let vault = WebVaultFake()
        vault.unlockDelay = .milliseconds(80)
        let service = SafariWebVaultSession(vault: vault, now: { Date() }, timeout: .milliseconds(20), unlockTimeout: .seconds(1))
        let result = await service.respond(["url": "https://example.com", "tab": 1, "action": "unlock"])
        XCTAssertEqual(result["status"] as? String, "unlocked")
    }
}

extension SafariWebExtensionTests {
    @MainActor func testIdleTaskLocksWithoutPoisoningSession() async throws {
        let vault = WebVaultFake()
        let service = SafariWebVaultSession(vault: vault, now: { Date() }, idleTimeout: .milliseconds(40))
        let base: [String: Any] = ["url": "https://example.com", "tab": 1]
        _ = await service.respond(base.merging(["action": "unlock"]) { _, b in b })
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(vault.locks, 2)
        let result = await service.respond(base.merging(["action": "list"]) { _, b in b })
        XCTAssertEqual(result["status"] as? String, "locked")
        // A poisoned session would retry locking before noticing the empty item list.
        XCTAssertEqual(vault.locks, 3)
    }
}

extension SafariWebExtensionTests {
    @MainActor func testUnlockAndValidationShareOneDeadline() async {
        let vault = WebVaultFake()
        vault.unlockDelay = .milliseconds(80)
        vault.validationDelay = .milliseconds(150)
        let service = SafariWebVaultSession(vault: vault, now: { Date() },
            timeout: .seconds(1), unlockTimeout: .milliseconds(200))
        let result = await service.respond(["action": "unlock", "url": "https://example.com", "tab": 1])
        XCTAssertEqual(result["status"] as? String, "unavailable")
        XCTAssertNil(result["items"])
    }
}


extension SafariWebExtensionTests {
    @MainActor func testFirstListIsLockedWithoutUnlockingOrError() async throws {
        let vault = WebVaultFake()
        let service = SafariWebVaultSession(vault: vault, now: { Date() })
        let reply = await service.respond(["action": "list", "url": "https://example.com", "tab": 1])
        XCTAssertEqual(reply["status"] as? String, "locked")
        XCTAssertNil(reply["reason"])
        XCTAssertFalse(vault.started)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(reply))
        _ = try JSONSerialization.data(withJSONObject: reply)
    }

    @MainActor func testEveryResponseCrossesJSONBoundary() async throws {
        let service = SafariWebVaultSession(vault: WebVaultFake(), now: { Date() })
        for action in ["list", "unlock", "fill", "code", "step", "cancel", "lock", "invalid"] {
            let reply = await service.respond(["action": action, "url": "https://example.com", "tab": 1, "item": "item"])
            XCTAssertTrue(JSONSerialization.isValidJSONObject(reply), action)
            _ = try JSONSerialization.data(withJSONObject: reply)
        }
        let unsafeValues: [Any] = [Date(), Data(), Double.nan, Double.infinity, [1: "value"], Int64.max]
        for unsafe in unsafeValues {
            let reply = SafariWebResponse.jsonSafe(["status": "deliver", "payload": unsafe])
            XCTAssertEqual(reply["reason"] as? String, "internal")
            XCTAssertTrue(JSONSerialization.isValidJSONObject(reply))
        }
        XCTAssertTrue(JSONSerialization.isValidJSONObject(SafariWebResponse.jsonSafe(["status": "ok", "payload": NSNull()])))
    }
}

extension SafariWebExtensionTests {
    @MainActor func testGitHubOffersCodeFromRedactedListing() async {
        let vault = WebVaultFake()
        vault.login = LoginContent(username: "alice", password: nil,
                                   uris: [LoginURI(uri: "https://github.com/login", matchType: nil)],
                                   totp: nil, notes: nil, customFields: [], hasUsableOneTimeCode: true)
        let service = SafariWebVaultSession(vault: vault, now: { Date() })
        let reply = await service.respond(["action": "unlock", "url": "https://github.com/sessions/two-factor/app", "tab": 1])
        let rows = reply["items"] as? [[String: Any]]
        XCTAssertEqual(rows?.first?["matched"] as? Bool, true)
        XCTAssertEqual(rows?.first?["code"] as? Bool, true)
    }

    @MainActor func testSiteListingReusesRankingWithoutGrantingOtherSites() async {
        let vault = WebVaultFake()
        let service = SafariWebVaultSession(vault: vault, now: { Date() })
        for (action, host, expected) in [("unlock", "example.com", true), ("list", "unrelated.test", false)] {
            let reply = await service.respond(["action": action, "url": "https://" + host, "tab": 1])
            let rows = reply["items"] as? [[String: Any]]
            XCTAssertEqual(rows?.first?["matched"] as? Bool, expected)
        }
    }

    private static func card() -> VaultItem {
        VaultItem(id: "visa", name: "Visa", isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: .distantPast,
                  content: .card(CardContent(cardholderName: "Ann Lee", brand: "Visa", number: "4111111111111111", expMonth: "12",
                                             expYear: "2030", code: "123", notes: nil, customFields: [])))
    }
    private static func identity(passport: String?) -> VaultItem {
        VaultItem(id: "me", name: "Me", isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: .distantPast,
                  content: .identity(IdentityContent(title: nil, firstName: "Ann", middleName: nil, lastName: "Lee", address1: "1 Main St",
                                                     address2: nil, address3: nil, city: nil, state: nil, postalCode: nil, country: nil,
                                                     company: nil, email: "ann@example.com", phone: nil, ssn: nil, username: nil,
                                                     passportNumber: passport, licenseNumber: nil, notes: nil, customFields: [])))
    }
    /// A page snapshot as vaultpass-page.js sends it, one text field per `autocomplete` token.
    private static func snapshot(_ tokens: [String]) -> [String: Any] {
        let fields: [[String: Any]] = tokens.enumerated().map { i, token in
            let rect: [String: Any] = ["x": 10, "y": 10 + i * 40, "width": 160, "height": 30]
            return ["element": i + 1, "tag": "input", "type": token.hasSuffix("password") ? "password" : "text", "autocomplete": token, "form": 0, "rect": rect,
                    "name": "", "idAttribute": "", "ariaLabel": "", "disabled": false, "readOnly": false,
                    "visibility": ["rendered": true, "hiddenByStyle": false, "opacity": 1, "visibleRect": rect, "clipped": false,
                                   "sampledPoints": 9, "ownPoints": 9]]
        }
        return ["document": "0123456789abcdef0123456789abcdef", "sequence": 1, "scriptOrigin": "https://example.com", "isTop": true,
                "viewport": ["x": 0, "y": 0, "width": 390, "height": 844], "formCount": 1, "fields": fields]
    }

    @MainActor func testInlineFormKindsListAndFillThroughTheStep() async throws {
        let vault = WebVaultFake()
        vault.forms = [Self.card(), Self.identity(passport: nil)]
        let service = SafariWebVaultSession(vault: vault, now: { Date() })
        func request(_ action: String, _ kind: String) -> [String: Any] { ["url": "https://example.com/pay", "tab": 1, "action": action, "kind": kind] }
        let unlocked = await service.respond(request("unlock", "identity"))
        let rows = try XCTUnwrap(unlocked["items"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["id"] as? String }, ["me"], "Only identities for an address form")
        XCTAssertEqual(Set(rows[0].keys), ["id", "name", "username", "matched", "refused"])
        let cards = await service.respond(request("list", "card"))
        let cardRows = try XCTUnwrap(cards["items"] as? [[String: Any]])
        XCTAssertEqual(cardRows.first?["username"] as? String, "Visa •••• 1111")
        XCTAssertFalse("\(cards)".contains("4111111111111111"), "No card number in a listing")
        let passports = await service.respond(request("list", "passport-number"))
        XCTAssertEqual((passports["items"] as? [[String: Any]])?.count, 0, "An identity without a passport number is not listed")

        var fill = request("fill", "card"); fill["item"] = "visa"
        var cold = fill; cold["confirmed"] = true
        let unasked = await service.respond(cold)
        XCTAssertEqual(unasked["status"] as? String, "confirm", "A confirmation nobody asked for does not count")
        var other = request("fill", "card"); other["item"] = "visa"; other["tab"] = 2; other["confirmed"] = true
        let elsewhere = await service.respond(other)
        XCTAssertEqual(elsewhere["status"] as? String, "confirm", "Nor one from another tab")
        let unconfirmed = await service.respond(fill)
        XCTAssertEqual(unconfirmed["status"] as? String, "confirm", "A card fills only after the menu's confirmation")
        fill["confirmed"] = true
        let step = await service.respond(fill)
        XCTAssertEqual(step["status"] as? String, "step")
        var answer = request("step", "card"); answer["session"] = step["session"]
        answer["reply"] = ["status": "ok", "snapshot": Self.snapshot(["cc-number", "cc-exp", "cc-csc"])]
        let delivered = await service.respond(answer)
        XCTAssertEqual(delivered["status"] as? String, "deliver")
        let assignments = (delivered["payload"] as? [String: Any])?["assignments"] as? [[String: Any]] ?? []
        XCTAssertEqual(Set(assignments.compactMap { $0["value"] as? String }), ["4111111111111111", "12/30", "123"])
        let replay = await service.respond(answer)
        XCTAssertEqual(replay["status"] as? String, "expired", "One step per choice")

        // A login step cannot be answered as a card, nor a card step with a page without card fields.
        fill["confirmed"] = nil
        _ = await service.respond(fill)
        fill["confirmed"] = true
        let again = await service.respond(fill)
        var noCard = request("step", "card"); noCard["session"] = again["session"]
        noCard["reply"] = ["status": "ok", "snapshot": Self.snapshot(["email"])]
        let refused = await service.respond(noCard)
        XCTAssertEqual(refused["status"] as? String, "empty")
    }

    @MainActor func testIdentityFromAnEmailBoxFillsTheAddressOnly() async throws {
        let vault = WebVaultFake()
        vault.forms = [Self.identity(passport: nil)]
        let service = SafariWebVaultSession(vault: vault, now: { Date() })
        let base: [String: Any] = ["url": "https://example.com", "tab": 1, "kind": "identity", "field": "email"]
        _ = await service.respond(base.merging(["action": "unlock"]) { _, b in b })
        let step = await service.respond(base.merging(["action": "fill", "item": "me"]) { _, b in b })
        XCTAssertEqual(step["status"] as? String, "step")
        let delivered = await service.respond(base.merging(["action": "step", "session": step["session"] ?? "",
            "reply": ["status": "ok", "snapshot": Self.snapshot(["email", "name", "address-line1"])]]) { _, b in b })
        let assignments = (delivered["payload"] as? [String: Any])?["assignments"] as? [[String: Any]] ?? []
        XCTAssertEqual(assignments.compactMap { $0["value"] as? String }, ["ann@example.com"])

        // An identity without an e-mail address is not offered in an e-mail box.
        vault.forms = [VaultItem(id: "bare", name: "Bare", isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: .distantPast,
                                 content: .identity(IdentityContent(title: nil, firstName: "Bo", middleName: nil, lastName: nil, address1: nil,
                                     address2: nil, address3: nil, city: nil, state: nil, postalCode: nil, country: nil, company: nil, email: nil,
                                     phone: nil, ssn: nil, username: nil, passportNumber: nil, licenseNumber: nil, notes: nil, customFields: []))),
                       Self.identity(passport: nil)]
        let listed = await service.respond(base.merging(["action": "list"]) { _, b in b })
        XCTAssertEqual((listed["items"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, ["me"])
    }

    /// A page asking for the user name only is a sign-in's first step: the menu keeps the login for
    /// the next one. A page with a visible password box is not.
    @MainActor func testLoginFillTellsAFirstSignInStep() async throws {
        for (tokens, first) in [(["username"], true), (["username", "current-password"], false)] {
            let vault = WebVaultFake()
            let service = SafariWebVaultSession(vault: vault, now: { Date() })
            let base: [String: Any] = ["url": "https://example.com", "tab": 1]
            _ = await service.respond(base.merging(["action": "unlock"]) { _, b in b })
            let step = await service.respond(base.merging(["action": "fill", "item": "item"]) { _, b in b })
            let delivered = await service.respond(base.merging(["action": "step", "session": step["session"] ?? "",
                "reply": ["status": "ok", "snapshot": Self.snapshot(tokens)]]) { _, b in b })
            XCTAssertEqual(delivered["status"] as? String, "deliver", "\(tokens)")
            XCTAssertEqual(delivered["identifierStep"] as? Bool, first, "\(tokens)")
        }
    }

    /// A fill without a tap (a sign-in's next step) never goes to a sibling subdomain's login.
    @MainActor func testAutomaticStepRefusesASiblingSubdomain() async {
        let vault = WebVaultFake()
        vault.login = LoginContent(username: "user", password: "pw", uris: [LoginURI(uri: "https://shop.example.com", matchType: nil)],
                                   totp: nil, notes: nil, customFields: [])
        let service = SafariWebVaultSession(vault: vault, now: { Date() })
        let sibling: [String: Any] = ["url": "https://blog.example.com", "tab": 1]
        let listing = await service.respond(sibling.merging(["action": "unlock"]) { _, b in b })
        XCTAssertEqual((listing["items"] as? [[String: Any]])?.first?["autoSelectable"] as? Bool, false)
        let tapped = await service.respond(sibling.merging(["action": "fill", "item": "item"]) { _, b in b })
        XCTAssertEqual(tapped["status"] as? String, "step", "a tap may choose it")
        let automatic = await service.respond(sibling.merging(["action": "fill", "item": "item", "automatic": true]) { _, b in b })
        XCTAssertEqual(automatic["status"] as? String, "refused")
        let own: [String: Any] = ["url": "https://shop.example.com", "tab": 1]
        let ownList = await service.respond(own.merging(["action": "list"]) { _, b in b })
        XCTAssertEqual((ownList["items"] as? [[String: Any]])?.first?["autoSelectable"] as? Bool, true)
        let same = await service.respond(own.merging(["action": "fill", "item": "item", "automatic": true]) { _, b in b })
        XCTAssertEqual(same["status"] as? String, "step")
        XCTAssertNil(WebVaultRequest(own.merging(["action": "list", "automatic": true]) { _, b in b }), "fills only")
    }

    @MainActor func testInlineFormKindIsValidated() {
        let base: [String: Any] = ["url": "https://example.com", "tab": 1, "action": "list"]
        XCTAssertNotNil(WebVaultRequest(base.merging(["kind": "kr-rrn"]) { _, b in b }))
        XCTAssertNil(WebVaultRequest(base.merging(["kind": "otp"]) { _, b in b }), "Codes are the popup's")
        XCTAssertNil(WebVaultRequest(base.merging(["kind": "secrets"]) { _, b in b }))
        XCTAssertNil(WebVaultRequest(base.merging(["confirmed": "yes"]) { _, b in b }))
        XCTAssertNil(WebVaultRequest(base.merging(["field": "email"]) { _, b in b }), "E-mail only applies to identities")
        XCTAssertNil(WebVaultRequest(base.merging(["kind": "identity", "field": "name"]) { _, b in b }))
    }

    func testMobilePlanForContactAndPaymentFields() {
        let viewport = SafariRect(x: 0, y: 0, width: 390, height: 844)
        func plan(_ tokens: [String], _ values: [String: String]) -> [String] {
            let fields = tokens.enumerated().map { i, token in
                var field = SafariFieldSnapshot(element: i, tag: "input", type: "text")
                field.autocomplete = token
                field.form = 0
                field.rect = SafariRect(x: 10, y: Double(10 + i * 40), width: 160, height: 30)
                field.visibility = SafariVisibility(rendered: true, hiddenByStyle: false, opacity: 1,
                    visibleRect: field.rect, clipped: false, sampledPoints: 9, ownPoints: 9)
                return field
            }
            let snapshot = SafariPageSnapshot(document: "0123456789abcdef0123456789abcdef", sequence: 1,
                scriptOrigin: "https://shop.test", isTop: true, ancestorOrigins: [], viewport: viewport,
                formCount: 1, fields: fields, frames: [])
            guard case .fill(let assignments) = SafariPageAnalysis.plan(values: values, snapshot: snapshot) else { return [] }
            return assignments.sorted { $0.element < $1.element }.map(\.value)
        }
        XCTAssertEqual(plan(["address-line2"], ["address-line1": "Road 1", "address-line2": "Unit 9"]), ["Unit 9"])
        XCTAssertEqual(plan(["given-name", "family-name", "email"], ["given-name": "Ann", "family-name": "Lee",
            "email": "ann@example.test"]), ["Ann", "Lee", "ann@example.test"])
        XCTAssertEqual(plan(["CC-EXP-MONTH", "cc-exp-year"], ["cc-exp-month": "4", "cc-exp-year": "32"]), ["04", "2032"])
    }
}
