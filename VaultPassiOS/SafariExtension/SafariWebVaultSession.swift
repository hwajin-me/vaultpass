import Foundation
import CoreFoundation
import os
import LocalAuthentication
import Security

nonisolated struct WebVaultRequest {
    let action: String
    let url: String
    let origin: String
    let tab: Int
    let item: String?
    let session: String?
    let reply: [String: SafariJSON]?
    /// What the in-field menu fills (`SafariFillRequest.kinds` but codes); logins when absent.
    let kind: String
    /// The in-field menu showed what goes where and the user chose it a second time.
    let confirmed: Bool
    /// "email": an identity chosen in an e-mail box fills its e-mail address only.
    let field: String?
    /// A sign-in's next step filled without a tap (background.js): only a login that would be
    /// chosen on its own for this page (`isAutoSelectable`: not a sibling subdomain's).
    let automatic: Bool
    /// Cards and ID numbers: filled only with `confirmed` (SECURITY.md).
    static let confirmedKinds: Set<String> = SafariFillRequest.sensitiveKinds.union(["card"])
    init?(_ raw: [String: Any]) {
        var budget = SafariJSON.Budget(nodes: 60000, characters: 1000000)
        guard let value = SafariJSON(foundation: raw, depth: 24, budget: &budget)?.object,
              Set(value.keys).isSubset(of: ["action", "url", "tab", "item", "session", "reply", "kind", "confirmed", "field", "automatic"]),
              let action = value["action"]?.string,
              ["unlock", "lock", "list", "fill", "code", "step", "cancel"].contains(action),
              let url = value["url"]?.string, url.utf8.count <= 2048,
              let origin = Self.origin(url), let tab = value["tab"]?.index else { return nil }
        if let item = value["item"], item.string == nil || item.string!.count > 128 { return nil }
        if let id = value["session"], id.string == nil || id.string!.count > 64 { return nil }
        if let reply = value["reply"], reply.object == nil { return nil }
        if let kind = value["kind"], kind.string.map({ !SafariFillRequest.kinds.subtracting(["otp"]).contains($0) }) ?? true { return nil }
        if let confirmed = value["confirmed"], confirmed.bool == nil { return nil }
        kind = value["kind"]?.string ?? "login"; confirmed = value["confirmed"]?.bool == true
        if let field = value["field"], field.string != "email" || kind != "identity" { return nil }
        field = value["field"]?.string
        if let automatic = value["automatic"], automatic.bool == nil || kind != "login" || action != "fill" { return nil }
        automatic = value["automatic"]?.bool == true
        self.action = action; self.url = url; self.origin = origin; self.tab = tab
        item = value["item"]?.string; session = value["session"]?.string; reply = value["reply"]?.object
    }
    static func origin(_ text: String) -> String? {
        guard let u = URLComponents(string: text), u.scheme?.lowercased() == "https",
              let host = u.host?.lowercased(), !host.isEmpty, u.user == nil, u.password == nil else { return nil }
        return "https://\(host):\(u.port ?? 443)"
    }
}

/// One in-memory session per extension process; no continuations survive a page round trip.
@MainActor final class SafariWebVaultSession {
    static let shared = SafariWebVaultSession()
    private let vault: any CredentialVault
    private let now: @MainActor () -> Date
    private let timeout: Duration
    private let unlockTimeout: Duration
    private let idleTimeout: Duration
    private let generateCode: @MainActor (String) async throws -> String
    /// "Show VaultPass in form fields" (`SafariInlineMenuPreference`, off by default).
    var inlineEnabled: @MainActor () -> Bool = { SafariInlineMenuPreference.isEnabled() }
    private var poisoned = false
    /// Locks still running. While one runs the session is poisoned by design, but the answer to a
    /// request it interrupted is "locked", not the "unavailable" that means a lock failed.
    private var locksInFlight = 0
    private var generation = 0
    private enum CallError: Error { case timeout, locked }
    @MainActor private final class CallResult<T> { var value: Result<T, Error>? }
    init() {
        let vault: any CredentialVault
        #if DEBUG
        // XCUITest seam (SafariFixture): compiled out of Release.
        vault = SafariFixture.isActive() ? SafariFixtureVault() : OfflineCredentialVault()
        #else
        vault = OfflineCredentialVault()
        #endif
        self.vault = vault; now = { Date() }; timeout = .seconds(20); unlockTimeout = .seconds(65); idleTimeout = .seconds(60)
        generateCode = Self.generateCode
    }
    init(vault: any CredentialVault, now: @escaping @MainActor () -> Date, timeout: Duration = .seconds(20), unlockTimeout: Duration = .seconds(65), idleTimeout: Duration = .seconds(60),
         generateCode: (@MainActor (String) async throws -> String)? = nil) {
        self.vault = vault; self.now = now; self.timeout = timeout; self.unlockTimeout = unlockTimeout; self.idleTimeout = idleTimeout
        self.generateCode = generateCode ?? Self.generateCode
    }
    private var items: [VaultItem] = []
    private var lastUse = Date.distantPast
    private var idleTask: Task<Void, Never>?
    private var pending: (id: String, item: String, code: Bool, origin: String, tab: Int, deadline: Date, kind: String, emailOnly: Bool)?
    /// The card or ID number fill the in-field menu was asked to confirm (`formResponse`): only a
    /// `confirmed` fill of that item, kind, tab and site, within `confirmWindow`, goes ahead.
    private var asked: (item: String, kind: String, tab: Int, origin: String, deadline: Date)?
    private static let confirmWindow: TimeInterval = 30
    private var busy = false

    private static func generateCode(_ seed: String) async throws -> String {
        try await GenerateTOTPCodeUseCaseImpl(crypto: VaultPassCryptoServiceImpl()).execute(seed: seed, at: Date()).digits
    }
    @discardableResult private func lock(deadline: ContinuousClock.Instant? = nil) async -> Bool {
        poisoned = true
        locksInFlight += 1; defer { locksInFlight -= 1 }
        generation += 1
        let version = generation
        idleTask?.cancel(); idleTask = nil; items = []; pending = nil; asked = nil
        lastUse = .distantPast
        do {
            // A superseded lock that finishes late must not lock again: a newer unlock may own the vault now.
            try await bounded(deadline: deadline, relocksWhenStale: false) { await self.vault.lock() }
            if version == generation { poisoned = false }
            return true
        }
        catch CallError.locked where version != generation {
            // Superseded by a newer lock: the outcome that matters is that one's.
            await waitForLocks(otherThanCurrent: 1)
            return !poisoned
        }
        catch { Logger(subsystem: "com.vaultpass", category: "SafariWebVault").error("Vault lock did not complete; local session cleared"); return false }
    }
    /// Waits, bounded, until only `otherThanCurrent` locks (the caller's own) are still running,
    /// so a status reflects whether the vault really locked rather than a lock still in progress.
    private func waitForLocks(otherThanCurrent own: Int = 0) async {
        let limit = ContinuousClock.now.advanced(by: timeout)
        // A cancelled caller stops waiting (Task.sleep would throw at once and the loop would spin);
        // its answer then reflects whatever `poisoned` says, which stays true until a lock succeeds.
        while locksInFlight > own, ContinuousClock.now < limit {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
        }
        // Known limits, both fail closed and return nothing: a biometric unlock abandoned by a Lock
        // may finish later and re-lock right away (see `bounded`), so the vault can hold keys for that
        // instant after "locked". A newer unlock cannot open the vault while a lock is pending either:
        // every request locks first while `poisoned` is set (the popup also holds Unlock back).
    }
    /// Main-actor polling bounds busy even when the operation ignores cancellation.
    /// The operation still checks ownership on late completion and re-locks if needed.
    private func bounded<T: Sendable>(deadline: ContinuousClock.Instant? = nil, relocksWhenStale: Bool = true, _ operation: @escaping @MainActor () async throws -> T) async throws -> T {
        let deadline = deadline ?? ContinuousClock.now.advanced(by: timeout)
        let result = CallResult<T>()
        let version = generation
        let work = Task { @MainActor in
            let outcome: Result<T, any Error>
            do { outcome = .success(try await operation()) } catch { outcome = .failure(error) }
            // Stale on success or failure alike: a call that threw after a lock or timeout may
            // still have opened the vault part-way, so the cleanup is the same on both paths.
            if Task.isCancelled || version != generation {
                if relocksWhenStale { await vault.lock() } // A late biometric completion must not reopen the vault.
                result.value = .failure(CallError.locked)
            } else { result.value = outcome }
        }
        defer { work.cancel() }
        // Let the operation run before the first deadline check: an instant result must not
        // wait a poll interval, nor fail because an earlier step used up a shared deadline.
        await Task.yield()
        while result.value == nil {
            try Task.checkCancellation()
            guard version == generation else { throw CallError.locked }
            guard ContinuousClock.now < deadline else { throw CallError.timeout }
            try await Task.sleep(until: min(deadline, ContinuousClock.now.advanced(by: .milliseconds(20))), clock: .continuous)
        }
        // The deadline bounds the wait only: a result that is already here is not discarded
        // because the last sleep ran past it. Ownership is still checked.
        guard version == generation else { throw CallError.locked }
        return try result.value!.get()
    }
    private func touch() {
        lastUse = now()
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: self?.idleTimeout ?? .seconds(60)) } catch { return }
            self?.idleTask = nil
            _ = await self?.lock()
        }
    }
    func respond(_ raw: [String: Any]) async -> [String: Any] {
        let reply = SafariWebResponse.jsonSafe(await response(raw))
        // The request's action and the reply's status only: never items, values or addresses.
        Logger(subsystem: "com.vaultpass", category: "SafariWebVault")
            .debug("\(raw["action"] as? String ?? "?", privacy: .public) → \(reply["status"] as? String ?? "?", privacy: .public)\((reply["enabled"] as? Bool).map { $0 ? "+" : "-" } ?? "", privacy: .public)")
        return reply
    }
    private func response(_ raw: [String: Any]) async -> [String: Any] {
        // Lock needs no page: it must work from an internal Safari page or a plain-http tab too,
        // where the popup has no usable URL to send.
        if raw.count == 1, raw["action"] as? String == "lock" {
            return await lock(deadline: ContinuousClock.now.advanced(by: timeout)) ? ["status": "locked"] : SafariWebResponse.failure("internal")
        }
        // The in-field menu (inline.js) asks once per page whether the user turned it on in
        // VaultPass's settings. Nothing about the vault or the page is read or returned.
        if raw.count == 1, raw["action"] as? String == "inlineState" {
            return ["status": "ok", "enabled": inlineEnabled()]
        }
        guard let r = WebVaultRequest(raw) else { return ["status": "invalid"] }
        let deadline = ContinuousClock.now.advanced(by: r.action == "unlock" ? unlockTimeout : timeout)
        if r.action == "lock" { return await lock(deadline: deadline) ? ["status": "locked"] : SafariWebResponse.failure("internal") }
        if r.action == "cancel" { pending = nil; return ["status": "ok"] }
        guard !busy else { return ["status": "busy"] }
        busy = true; defer { busy = false }
        do {
            if poisoned, !(await lock(deadline: deadline)) { return SafariWebResponse.failure("internal") }
            if r.action == "unlock" {
                guard await lock(deadline: deadline) else { return SafariWebResponse.failure("internal") }
                // Build static dictionaries while the system presents biometric authentication.
                Task(priority: .utility) { await SafariPageAnalysis.prepare() }
                items = try await bounded(deadline: deadline) {
                    let scope = CredentialListScope(includesAll: true, formItems: true)
                    // "Fill without verification" for the Safari extension, while VaultPass is
                    // unlocked; otherwise Face ID or Touch ID as before.
                    do { return try await self.vault.unlockWithoutVerification(kinds: [.browserForms], scope: scope) } catch {
                        // A cancelled or timed-out request must not go on to Face ID.
                        if Task.isCancelled || error is CancellationError { throw error }
                        // Expected when not allowed or VaultPass is locked: ask instead.
                        Logger(subsystem: "com.vaultpass", category: "SafariWebVault")
                            .debug("No AutoFill grant: \(String(describing: type(of: error)), privacy: .public)")
                    }
                    return try await self.vault.unlockWithBiometrics(scope: scope)
                }
                touch()
            }
            let requestGeneration = generation
            // A vault that just opened with nothing to list is unlocked, not locked: answering
            // "locked" put the Unlock button back after every successful Face ID.
            guard now().timeIntervalSince(lastUse) < 60, !items.isEmpty || r.action == "unlock" else {
                return await lock(deadline: deadline) ? ["status": "locked"] : SafariWebResponse.failure("internal")
            }
            if r.kind != "login" {
                return try await formResponse(r, deadline: deadline, generation: requestGeneration)
            }
            // Account, app revocation and absolute expiry; fill and code recheck them around decryption.
            guard items.contains(where: { if case .login = $0.content { true } else { false } }) else {
                // An empty list, not a bare status: the popup reads the latter as still locked.
                return r.action == "list" || r.action == "unlock" ? ["status": "unlocked", "items": [[String: Any]]()]
                    : ["status": "empty"]
            }
            try await bounded(deadline: deadline) { try await self.vault.validate() }
            touch()
            if r.action == "list" || r.action == "unlock" {
                let logins = items.filter { if case .login = $0.content { return true }; return false }
                let ranked = LoginMatchRanking.rank(logins, services: [r.url], priorityFieldNames: SharedPreferences.fieldIntegrations().readNames(.priority))
                let rows = ranked.compactMap { ranked -> [String: Any]? in
                    let item = ranked.item
                    guard case .login(let login) = item.content else { return nil }
                    // Reuse only this listing's ranking. Fill still checks the current URL independently.
                    let matched = ranked.reason.match != nil
                    // `code`: the popup offers "Fill Code" only for logins that have one.
                    return ["id": item.id, "name": item.name, "username": login.username ?? "", "matched": matched,
                            "code": login.hasUsableOneTimeCode, "autoSelectable": ranked.reason.isAutoSelectable && login.passkeys.isEmpty,
                            "refused": item.reprompt != 0 ? "reprompt" : item.hasUnreadableFields ? "unreadable" : ""]
                }
                return ["status": "unlocked", "items": rows]
            }
            if r.action == "fill" || r.action == "code" {
                guard let id = r.item, let item = items.first(where: { $0.id == id }),
                      item.reprompt == 0, !item.hasUnreadableFields,
                      case .login(let login) = item.content, login.uris.contains(where: { $0.matches(service: r.url) }) else {
                    return ["status": "refused"]
                }
                // Without a tap, as the Mac's sign-in steps (`SafariAutomaticFill`): never into a sibling subdomain.
                if r.automatic, LoginMatchRanking.rank([item], services: [r.url]).first?.reason.isAutoSelectable != true {
                    return ["status": "refused"]
                }
                let idToken = UUID().uuidString
                pending = (idToken, id, r.action == "code", r.origin, r.tab, now().addingTimeInterval(10), "login", false)
                return ["status": "step", "session": idToken, "name": "vaultpass.snapshot", "payload": [:]]
            }
            guard r.action == "step", let p = pending, p.kind == "login" else { pending = nil; return ["status": "expired"] }
            pending = nil // one use, including malformed, expired or navigated replies
            guard p.id == r.session, p.tab == r.tab, p.origin == r.origin, p.deadline > now() else { return ["status": "expired"] }
            // Matched again on the page's address now: within one origin a page can change its
            // path (pushState) after the user chose, and a login can be saved for a path only.
            guard let item = items.first(where: { $0.id == p.item }), case .login(let saved) = item.content,
                  saved.uris.contains(where: { $0.matches(service: r.url) }) else { return ["status": "refused"] }
            guard let reply = r.reply, reply["status"]?.string == "ok", let json = reply["snapshot"]?.object,
                  let snapshot = SafariPageSnapshot(json: json), Self.sameOrigin(snapshot.scriptOrigin, p.origin) else {
                return ["status": "expired"]
            }
            let login = try await bounded(deadline: deadline) { try await self.vault.credential(record: p.item) }
            var values: [String: String] = [:]
            if p.code {
                guard let seed = login.totp else { return ["status": "empty"] }
                values["one-time-code"] = try await bounded(deadline: deadline) { try await self.generateCode(seed) }
                guard requestGeneration == generation, !poisoned else { throw CallError.locked }
            } else {
                values["username"] = login.username; values["current-password"] = login.password
            }
            let plan = await SafariPageAnalysis.makePlan(values: values, snapshot: snapshot)
            guard requestGeneration == generation, !poisoned else { throw CallError.locked }
            guard !Task.isCancelled, ContinuousClock.now < deadline, p.deadline > now() else { return ["status": "expired"] }
            guard case .fill(let assignments) = plan else {
                return ["status": "empty"]
            }
            let command = SafariFillCommand(document: snapshot.document, sequence: snapshot.sequence, assignments: assignments)
            guard requestGeneration == generation, !poisoned else { throw CallError.locked }
            // A sign-in's first step (the user name only, no password box yet): the in-field menu
            // keeps the choice for the next step (background.js), as the Mac extension does.
            let identifierStep = !p.code && !Self.asksForPassword(snapshot)
            return ["status": "deliver", "name": "vaultpass.fill", "payload": command.payload.mapValues(\.foundation),
                    "identifierStep": identifierStep]
        } catch CallError.locked {
            // A Lock interrupted this request: answer "locked" only once that lock has succeeded.
            await waitForLocks()
            return poisoned ? SafariWebResponse.failure("internal") : SafariWebResponse.failure("session-expired", status: "locked")
        } catch CallError.timeout {
            await lock(deadline: .now.advanced(by: .seconds(15))); return SafariWebResponse.failure("native-timeout")
        } catch {
            await lock(deadline: .now.advanced(by: .seconds(15)))
            let reason: String
            if let error = error as? LAError, [.userCancel, .appCancel, .systemCancel].contains(error.code) {
                reason = "biometrics-cancelled"
            } else if let error = error as? KeychainError, error == .unexpectedStatus(errSecUserCanceled) {
                reason = "biometrics-cancelled"
            } else if let error = error as? OfflineCredentialError, error == .noVaultOnDevice {
                reason = "no-vault-on-device"
            } else if let error = error as? OfflineCredentialError, error == .sessionExpired {
                reason = "session-expired"
            } else if let error = error as? KeychainError, error == .itemNotFound {
                reason = "biometrics-unavailable"
            } else { reason = "internal" }
            return SafariWebResponse.failure(reason, status: "openApp")
        }
    }
    private static func sameOrigin(_ url: String, _ origin: String) -> Bool { WebVaultRequest.origin(url) == origin }

    /// A visible, enabled current-password box (`SafariLoginStepPolicy.asksForPassword` on the Mac):
    /// a hidden one kept for password managers on the user name step does not count.
    static func asksForPassword(_ snapshot: SafariPageSnapshot) -> Bool {
        SafariPageAnalysis.entries(snapshot).contains { entry in
            entry.key == "current-password" && SafariPageAnalysis.usable(entry.field, viewport: snapshot.viewport)
        }
    }

    /// Cards, identities and ID numbers for the in-field menu (inline.js through background.js).
    /// The same session, origin, tab and one-use step as logins; the values are the Mac app's
    /// (`SafariFillProjection.fields`). The vault decrypts these items for each answer and the
    /// session keeps none of them. Cards and ID numbers need `confirmed` (SECURITY.md), and a card
    /// fills only a page whose own top frame holds card fields (the menu runs in the top frame only).
    private func formResponse(_ r: WebVaultRequest, deadline: ContinuousClock.Instant, generation requestGeneration: Int) async throws -> [String: Any] {
        func readable() async throws -> [VaultItem] {
            let forms = try await bounded(deadline: deadline) { try await self.vault.formItems() }
            guard requestGeneration == generation, !poisoned else { throw CallError.locked }
            touch()
            return forms.filter { item in
                guard SafariFillProjection.eligible(item, kind: r.kind, origin: r.url), !item.hasUnreadableFields else { return false }
                // From an e-mail box only the address is filled: an identity without one is not offered.
                return r.field != "email" || SafariFillProjection.fields(item, kind: r.kind)["email"]?.isEmpty == false
            }
        }
        switch r.action {
        case "list", "unlock":
            let rows = try await readable()
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map { item -> [String: Any] in
                    let summary = SafariFillProjection.summary(item)
                    let detail = summary.last4.map { last4 in [summary.subtitle, "•••• \(last4)"].compactMap { $0 }.joined(separator: " ") }
                    return ["id": item.id, "name": item.name, "username": detail ?? summary.subtitle ?? "", "matched": true, "refused": ""]
                }
            return ["status": "unlocked", "items": rows]
        case "fill":
            guard let id = r.item else { return ["status": "refused"] }
            guard try await readable().contains(where: { $0.id == id }) else { return ["status": "refused"] }
            if WebVaultRequest.confirmedKinds.contains(r.kind) {
                // The first choice only asks; a confirmation counts for the question this session asked.
                let previous = asked
                asked = nil
                guard r.confirmed, let previous, previous.item == id, previous.kind == r.kind, previous.tab == r.tab,
                      previous.origin == r.origin, previous.deadline > now() else {
                    asked = (id, r.kind, r.tab, r.origin, now().addingTimeInterval(Self.confirmWindow))
                    return ["status": "confirm"]
                }
            }
            let token = UUID().uuidString
            pending = (token, id, false, r.origin, r.tab, now().addingTimeInterval(10), r.kind, r.field == "email")
            return ["status": "step", "session": token, "name": "vaultpass.snapshot", "payload": [:]]
        case "step":
            guard let p = pending else { return ["status": "expired"] }
            pending = nil // one use, as for logins
            guard p.kind == r.kind, p.id == r.session, p.tab == r.tab, p.origin == r.origin, p.deadline > now(),
                  let reply = r.reply, reply["status"]?.string == "ok", let json = reply["snapshot"]?.object,
                  let snapshot = SafariPageSnapshot(json: json), Self.sameOrigin(snapshot.scriptOrigin, p.origin) else {
                return ["status": "expired"]
            }
            guard let item = try await readable().first(where: { $0.id == p.item }) else { return ["status": "refused"] }
            if p.kind == "card", !SafariPageAnalysis.entries(snapshot).contains(where: { $0.key?.hasPrefix("cc-") == true }) {
                return ["status": "empty"]
            }
            var values = SafariFillProjection.fields(item, kind: p.kind)
            if p.emailOnly { values = values.filter { $0.key == "email" } }
            let plan = await SafariPageAnalysis.makePlan(values: values, snapshot: snapshot)
            guard requestGeneration == generation, !poisoned else { throw CallError.locked }
            guard !Task.isCancelled, ContinuousClock.now < deadline, p.deadline > now() else { return ["status": "expired"] }
            guard case .fill(let assignments) = plan else { return ["status": "empty"] }
            let command = SafariFillCommand(document: snapshot.document, sequence: snapshot.sequence, assignments: assignments)
            return ["status": "deliver", "name": "vaultpass.fill", "payload": command.payload.mapValues(\.foundation)]
        default:
            return ["status": "invalid"]
        }
    }
}


/// Fail closed at the native messaging boundary; only JSON values cross into Safari.
nonisolated enum SafariWebResponse {
    static func failure(_ reason: String, status: String = "unavailable") -> [String: Any] {
        Logger(subsystem: "com.vaultpass", category: "SafariWebVault").error("Request failed: \(reason, privacy: .public)")
        return ["status": status, "reason": reason]
    }
    static func jsonSafe(_ response: [String: Any]) -> [String: Any] {
        guard SafariJSON(foundation: response) != nil,
              JSONSerialization.isValidJSONObject(response) else { return failure("internal") }
        return response
    }
}
