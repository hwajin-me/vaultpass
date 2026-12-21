import Foundation
import Observation
import os

/// Sends one sign-in message (`SafariSignInRequest` shape: version, action, tabID, …) to VaultPass's
/// `SafariSignInFlows` and returns its reply. The wiring maps transport failures to a reply
/// with status "unavailable", "untrusted" or "locked"; it never throws.
typealias SafariSignInSender = @MainActor ([String: SafariJSON]) async -> [String: SafariJSON]

/// Whether a listed site login can be continued automatically, and if not, why.
nonisolated struct SafariSignInOption: Equatable, Sendable {
    let provider: SafariSignInProvider?
    let ready: Bool
    /// A `SafariSignInMessages` code when not ready ("reprompt", "hidden", "uri", "chain", "link").
    let reason: String?
    /// False: VaultPass presses the site's button only, because the item has no provider login to
    /// fill, or the provider has no page VaultPass may fill.
    var fills = true
}

/// What the popover shows. `text` holds no vault value.
nonisolated struct SafariSignInStatus: Equatable, Sendable {
    let code: String
    let text: String
    let ok: Bool
    let active: Bool
}

/// "Sign in with" driver: presses the provider button on the starting site, then follows the
/// same tab, or the one window opened right after the press, through the provider's pages, asking
/// VaultPass for one value per step. Replaces background.js and signin-popup.js.
///
/// Security rules kept here (the app enforces its own copy in `SafariSignInFlows`):
/// - Origins come only from `SafariPageChannel.info` (Safari), compared exactly with
///   `SafariSignInProvider.origins`; the content script's own origin claim must agree.
/// - After every await the flow identity, the bound tab and (before values leave) Safari's
///   origin are checked again; `stop` ends only the flow ID it is given.
/// - Each step once; consent and other stops are classified before credential fields; a plan
///   names exact elements of one snapshot (document token + sequence), which the script
///   refuses for any other document or newer snapshot; ambiguity is a stop.
/// - About two minutes; the app's flow expires by itself if this process ends, so a crash or
///   unload fails closed. Lock and account switch surface as "locked"/"expired" replies.
/// - Values released by VaultPass live only in local variables of one step; nothing is stored or
///   logged, and the starting site never receives them.
@MainActor @Observable
final class SafariSignInDriver {
    nonisolated struct Timing: Sendable {
        var stepWait: TimeInterval = 10
        var firstPoll: TimeInterval = 0.25
        var maxPoll: TimeInterval = 1
        var loop: TimeInterval = 0.3
        var navigationHint: TimeInterval = 8
        /// How long Safari may withhold the tab's address before VaultPass asks for website access.
        var accessGrace: TimeInterval = 3
        /// A window opened this soon after the press may be the provider's sign-in window.
        var childWindow: TimeInterval = 15
        /// Slightly under the app's 120 s so the app never outlives the driver's view.
        var lifetime: TimeInterval = 118
        var command: Duration = .seconds(2)
    }

    private(set) var status: SafariSignInStatus?
    var isRunning: Bool { flow != nil }

    private let channel: any SafariPageChannel
    private let request: SafariSignInSender
    private let now: @MainActor () -> Date
    private let sleep: @MainActor (TimeInterval) async -> Void
    private let timing: Timing
    @ObservationIgnored private var flow: Flow?
    @ObservationIgnored private var optionsTab: (tab: SafariTabID, origin: String)?
    @ObservationIgnored private var driveTask: Task<Void, Never>?
    /// Bumped by every start and cancel: a start still awaiting VaultPass or Safari when the user
    /// cancels (or starts again) sees a different value and abandons itself.
    @ObservationIgnored private var generation = 0
    private let logger = Logger(subsystem: "com.vaultpass", category: "SafariSignIn")

    @MainActor private final class Flow {
        let id: String
        let provider: SafariSignInProvider
        let siteTab: SafariTabID
        let siteOrigin: String
        let expires: Date
        let otp: Bool
        let fills: Bool
        var target: SafariTabID
        var child: SafariTabID?
        var reached = false
        var used: Set<SafariSignInStep> = []
        var signature: String?
        var pressedAt: Date?
        var hinted = false
        var knownTabs: Set<SafariTabID> = []
        var withheldSince: Date?

        init(id: String, provider: SafariSignInProvider, siteTab: SafariTabID, siteOrigin: String, expires: Date, otp: Bool, fills: Bool) {
            self.id = id; self.provider = provider; self.siteTab = siteTab; self.siteOrigin = siteOrigin
            self.expires = expires; self.otp = otp; self.fills = fills; self.target = siteTab
        }
    }

    init(channel: any SafariPageChannel, request: @escaping SafariSignInSender, timing: Timing = Timing(),
         now: @escaping @MainActor () -> Date = { Date() },
         sleep: @escaping @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.channel = channel; self.request = request; self.timing = timing; self.now = now; self.sleep = sleep
    }

    // MARK: Popover API

    /// Which listed site logins on `tab` can be continued automatically. Empty on any problem:
    /// the popover then keeps the ordinary fill (it names the button to press).
    func options(for tab: SafariTabID) async -> [String: SafariSignInOption] {
        guard let origin = await channel.info(of: tab)?.origin else { optionsTab = nil; return [:] }
        optionsTab = (tab, origin)
        let reply = await request(["version": .number(1), "action": .string("signInOptions"), "tabID": number(tab), "origin": .string(origin)])
        guard reply["status"]?.string == "ok", let rows = reply["items"]?.array else { return [:] }
        var result: [String: SafariSignInOption] = [:]
        for row in rows.prefix(100) {
            guard let row = row.object, let id = row["id"]?.string else { continue }
            let provider = row["provider"]?.string.flatMap(SafariSignInProvider.init(rawValue:))
            let ready = row["ready"]?.bool == true && provider != nil
            result[id] = SafariSignInOption(provider: provider, ready: ready, reason: ready ? nil : row["reason"]?.string ?? "link",
                                            fills: (row["fills"]?.bool ?? true) && provider?.fillsCredentials != false)
        }
        return result
    }

    /// Starts the flow for `itemID` on the tab last passed to `options(for:)`, after the user's
    /// click. Returns the status shown for it.
    @discardableResult
    func start(itemID: String) async -> SafariSignInStatus {
        generation += 1
        let ticket = generation
        if let flow { await stop(flow.id, "cancelled", outcome: "cancelled", silent: true) }
        guard generation == ticket else { return publish("cancelled", nil) }
        guard let chosen = optionsTab, !itemID.isEmpty, itemID.utf8.count <= 256 else { return publish("rejected", nil) }
        let (tab, expected) = (chosen.tab, chosen.origin)
        let site = await channel.info(of: tab)
        guard generation == ticket else { return publish("cancelled", nil) }
        guard let info = site else {
            return publish("websiteAccess", nil, host: URLComponents(string: expected)?.host)
        }
        guard let siteOrigin = info.origin, siteOrigin == expected else { return publish("changed", nil) }
        let reply = await request(["version": .number(1), "action": .string("signInStart"), "tabID": number(tab),
                                   "origin": .string(siteOrigin), "itemID": .string(itemID)])
        guard reply["status"]?.string == "ok" else {
            return generation == ticket ? publish(reply["status"]?.string ?? "rejected", nil) : publish("cancelled", nil)
        }
        guard generation == ticket, let id = reply["flow"]?.string, !id.isEmpty, id.utf8.count <= 64,
              let provider = reply["provider"]?.string.flatMap(SafariSignInProvider.init(rawValue:)), self.flow == nil,
              // Signing in to the provider itself is an ordinary fill.
              !provider.origins.contains(siteOrigin) else {
            // Cancelled, or another click began a flow, while this one awaited VaultPass: end the
            // flow VaultPass just opened so it holds nothing for the remaining two minutes.
            if let id = reply["flow"]?.string {
                let outcome = generation == ticket ? "failed" : "cancelled"
                _ = await request(["version": .number(1), "action": .string("signInEnd"), "flow": .string(id), "tabID": number(tab), "outcome": .string(outcome)])
            }
            return generation == ticket ? publish("rejected", nil) : publish("cancelled", nil)
        }
        let flow = Flow(id: id, provider: provider, siteTab: tab, siteOrigin: siteOrigin,
                        expires: now().addingTimeInterval(timing.lifetime), otp: reply["otp"]?.bool == true,
                        fills: (reply["fills"]?.bool ?? true) && provider.fillsCredentials)
        self.flow = flow
        publish("running", provider, active: true)
        flow.knownTabs = await allTabs()
        guard current(id) else { return status ?? publish("cancelled", provider) }
        let pressed = await pressButton(flow, path: info.url.path)
        guard current(id) else { return status ?? publish("cancelled", provider) }
        switch pressed {
        case "clicked" where !flow.fills:
            // Apple's frame or system sheet, a company's own page, an app: VaultPass's part ends here.
            await stop(id, provider == .apple ? "apple" : "handover", outcome: "stopped")
        case "frame" where !flow.fills:
            await stop(id, "frameHandover", outcome: "stopped")
        case "clicked", "frame":
            flow.pressedAt = now()
            publish(pressed, provider, active: true)
            driveTask = Task { [weak self] in await self?.drive(id) }
        default:
            await stop(id, pressed, outcome: "stopped")
        }
        return status ?? publish("rejected", provider)
    }

    func cancel() async {
        generation += 1
        if let flow { await stop(flow.id, "cancelled", outcome: "cancelled") }
    }

    /// Tests: waits for the running drive loop, if any.
    func waitUntilIdle() async { await driveTask?.value }

    // MARK: Site

    private func pressButton(_ flow: Flow, path: String) async -> String {
        do {
            let reply = try await channel.send(SafariPageMessage.snapshot, SafariSnapshotRequest(controls: true).payload,
                                               to: flow.siteTab, expectedOrigin: flow.siteOrigin, timeout: timing.command)
            guard current(flow.id) else { return "cancelled" }
            guard let snapshot = await Self.snapshot(reply), snapshot.isTop, snapshot.scriptOrigin == flow.siteOrigin else { return "changed" }
            switch SafariSignInRules.findButton(snapshot, provider: flow.provider, siteOrigin: flow.siteOrigin, path: path) {
            case .press(let element):
                let command = SafariPressCommand(document: snapshot.document, sequence: snapshot.sequence, element: element)
                let result = try await channel.send(SafariPageMessage.press, command.payload, to: flow.siteTab,
                                                    expectedOrigin: flow.siteOrigin, timeout: timing.command)
                guard SafariCommandResult(json: result)?.status == "ok" else { return "changed" }
                return "clicked"
            case .ambiguous: return "ambiguous"
            case .none: return "none"
            case .signup: return "signup"
            case .foreign: return "foreign"
            case .frame: return "frame"
            }
        } catch SafariPageChannelError.noAccess {
            return "websiteAccess"
        } catch {
            return "changed"
        }
    }

    /// The script answers `{status, snapshot: {…}}`.
    /// Decoded away from the main actor: the sign-in loop polls, and a snapshot is large.
    private static func snapshot(_ reply: [String: SafariJSON]) async -> SafariPageSnapshot? {
        guard let json = reply["snapshot"]?.object else { return nil }
        return await SafariPageSnapshot.decode(json)
    }

    // MARK: Provider pages

    private func drive(_ id: String) async {
        guard let flow, flow.id == id else { return }
        while current(id) {
            if now() > flow.expires { await stop(id, "expired", outcome: "failed"); return }
            if !flow.reached && flow.child == nil, await detectChild(flow) { return }
            guard current(id) else { return }
            let target = flow.target
            let open = await channel.window(of: target) != nil
            guard current(id) else { return }
            guard open else {
                await stop(id, flow.child != nil ? "closed" : "cancelled", outcome: flow.child != nil ? "stopped" : "cancelled")
                return
            }
            let info = await channel.info(of: target)
            guard current(id), flow.target == target else { continue }
            guard let info else {
                // Safari withholds the address of a site VaultPass may not access.
                if flow.reached { await stop(id, "finished", outcome: "success"); return }
                let since = flow.withheldSince ?? now()
                flow.withheldSince = since
                if now().timeIntervalSince(since) >= timing.accessGrace {
                    await stop(id, "websiteAccess", outcome: "stopped"); return
                }
                await sleep(timing.loop)
                continue
            }
            flow.withheldSince = nil
            guard let origin = info.origin, flow.provider.origins.contains(origin) else {
                if flow.reached {
                    let home = info.origin.map { SafariSignInRules.sameSite($0, flow.siteOrigin) } ?? false
                    await stop(id, home ? "success" : "left", outcome: home ? "success" : "stopped")
                    return
                }
                if !flow.hinted, let pressed = flow.pressedAt, now().timeIntervalSince(pressed) > timing.navigationHint {
                    flow.hinted = true
                    publish("noNavigation", flow.provider, active: true)
                }
                await sleep(timing.loop)
                continue
            }
            flow.reached = true
            if await round(flow, tab: target, origin: origin, url: info.url) { return }
        }
    }

    /// A site that opens the provider in its own window. Safari reports no opener, so bind only
    /// when exactly one tab appeared since the press and it is on an exact provider origin whose
    /// return address (when the URL exposes one) belongs to the starting site. Two candidates,
    /// or a provider tab next to other new tabs, are ambiguous: stop and let the user continue.
    /// Returns true when the flow ended.
    private func detectChild(_ flow: Flow) async -> Bool {
        guard let pressed = flow.pressedAt, now().timeIntervalSince(pressed) <= timing.childWindow else { return false }
        let id = flow.id
        let fresh = (await allTabs()).subtracting(flow.knownTabs).sorted { $0.rawValue < $1.rawValue }
        guard current(id), flow.child == nil else { return !current(id) }
        var candidates: [SafariTabID] = []
        for tab in fresh {
            let info = await channel.info(of: tab)
            guard current(id), flow.child == nil else { return !current(id) }
            guard let info, let origin = info.origin, flow.provider.origins.contains(origin),
                  SafariSignInRules.returnsTo(info.url, siteOrigin: flow.siteOrigin) else { continue }
            candidates.append(tab)
        }
        guard !candidates.isEmpty else { return false }
        guard candidates.count == 1, fresh.count == 1, !flow.reached, flow.used.isEmpty else {
            await stop(id, "windows", outcome: "stopped")
            return true
        }
        let child = candidates[0]
        flow.child = child
        let reply = await request(["version": .number(1), "action": .string("signInBind"), "flow": .string(id),
                                   "tabID": number(flow.siteTab), "childTabID": number(child)])
        guard current(id) else { return true }
        guard reply["status"]?.string == "ok" else { await stop(id, "rejected", outcome: "failed"); return true }
        flow.target = child
        return false
    }

    /// One state on the provider's page. Returns true when the flow ended.
    private func round(_ flow: Flow, tab: SafariTabID, origin: String, url: URL) async -> Bool {
        let id = flow.id
        func live() -> Bool { current(id) && flow.target == tab }
        guard flow.fills else { await stop(id, "apple", outcome: "stopped"); return true }
        // A provider URL that names where it returns must name the starting site.
        guard SafariSignInRules.returnsTo(url, siteOrigin: flow.siteOrigin) else { await stop(id, "wrongSite", outcome: "stopped"); return true }
        let inspected: (snapshot: SafariPageSnapshot, view: SafariSignInView)?
        do {
            inspected = try await inspect(flow, tab: tab, origin: origin)
        } catch SafariPageChannelError.noAccess {
            await stop(id, "websiteAccess", outcome: "stopped"); return true
        } catch {
            // Navigated, not ready yet, or cancelled: look again from the top.
            await sleep(timing.loop)
            return !current(id)
        }
        guard live() else { return true }
        guard let inspected else { await stop(id, "stalled", outcome: "failed"); return true }
        let (snapshot, view) = (inspected.snapshot, inspected.view)
        guard let step = view.state.step else { await stop(id, view.state.rawValue, outcome: "stopped"); return true }
        if step == .otp && !flow.otp { await stop(id, "otpMissing", outcome: "stopped"); return true }
        if flow.used.contains(step) { await stop(id, "again", outcome: "failed"); return true }
        flow.used.insert(step)
        // The released values exist only inside `plan`, a local of this round; every exit below
        // drops it. (Swift strings cannot be zeroed; their lifetime is kept to this scope.)
        let released = await release(step, flow: flow, tab: tab, origin: origin, snapshot: snapshot)
        guard live() else { return true }
        let plan: SafariSignInPlan
        switch released {
        case .failure(let error): await stop(id, error.code, outcome: "failed"); return true
        case .success(let value): plan = value
        }
        if case .stop(let code) = plan { await stop(id, code, outcome: "stopped"); return true }
        // Last checks before values leave this process: Safari's same origin, then VaultPass confirms
        // the flow is still valid (not locked, not switched, not expired), then the same flow and tab.
        let still = await channel.info(of: tab)?.origin
        guard live() else { return true }
        guard still == origin else { return false }
        let check = await request(["version": .number(1), "action": .string("signInCheck"), "flow": .string(id), "tabID": number(tab),
                                   "origin": .string(origin), "step": .string(step.rawValue)])
        guard live() else { return true }
        guard check["status"]?.string == "ok" else {
            await stop(id, Self.stopCode(check["status"]?.string), outcome: "failed")
            return true
        }
        do {
            switch plan {
            case .stop:
                return true
            case .press(let element):
                guard try await press(element, snapshot, tab: tab, origin: origin) else { await stop(id, "unknown", outcome: "stopped"); return true }
            case .fill(let assignments, let element):
                let command = SafariFillCommand(document: snapshot.document, sequence: snapshot.sequence, assignments: assignments)
                let result = try await channel.send(SafariPageMessage.fill, command.payload, to: tab, expectedOrigin: origin, timeout: timing.command)
                guard live() else { return true }
                let applied = SafariCommandResult(json: result)
                guard applied?.status == "ok", Set(applied?.applied ?? []) == Set(assignments.map(\.element)) else {
                    await stop(id, "unknown", outcome: "stopped"); return true
                }
                guard try await press(element, snapshot, tab: tab, origin: origin) else { await stop(id, "unknown", outcome: "stopped"); return true }
            }
        } catch {
            guard current(id) else { return true }
            await stop(id, "unknown", outcome: "stopped")
            return true
        }
        guard live() else { return true }
        flow.signature = view.signature
        return false
    }

    /// Asks VaultPass for one step and plans it on `snapshot`. The reply dictionary does not outlive
    /// this call; only the plan does.
    private func release(_ step: SafariSignInStep, flow: Flow, tab: SafariTabID, origin: String,
                         snapshot: SafariPageSnapshot) async -> Result<SafariSignInPlan, ReleaseError> {
        let reply = await request(["version": .number(1), "action": .string("signInStep"), "flow": .string(flow.id), "tabID": number(tab),
                                   "origin": .string(origin), "step": .string(step.rawValue)])
        guard reply["status"]?.string == "ok", let fields = reply["fields"]?.object else { return .failure(ReleaseError(Self.stopCode(reply["status"]?.string))) }
        return .success(SafariSignInRules.plan(step, snapshot: snapshot, values: fields.compactMapValues(\.string)))
    }

    nonisolated struct ReleaseError: Error {
        let code: String
        init(_ code: String) { self.code = code }
    }

    nonisolated static func stopCode(_ status: String?) -> String {
        ["locked": "locked", "appBusy": "appBusy", "expired": "expired", "used": "again", "missing": "missing"][status ?? ""] ?? "rejected"
    }

    private func press(_ element: Int, _ snapshot: SafariPageSnapshot, tab: SafariTabID, origin: String) async throws -> Bool {
        let command = SafariPressCommand(document: snapshot.document, sequence: snapshot.sequence, element: element)
        let result = try await channel.send(SafariPageMessage.press, command.payload, to: tab, expectedOrigin: origin, timeout: timing.command)
        return SafariCommandResult(json: result)?.status == "ok"
    }

    /// Waits (bounded) until the page shows a recognisable state other than the last acted on,
    /// stable for two snapshots. Polls back off from 250 ms to 1 s. Returns nil when the page did
    /// not move on in time. The returned snapshot is the latest, so its elements are the ones
    /// the content script still holds.
    private func inspect(_ flow: Flow, tab: SafariTabID, origin: String) async throws -> (snapshot: SafariPageSnapshot, view: SafariSignInView)? {
        let started = now()
        var candidate: String?
        var delay = timing.firstPoll
        while true {
            guard current(flow.id), flow.target == tab else { throw CancellationError() }
            guard let info = await channel.info(of: tab), info.origin == origin else { throw SafariPageChannelError.navigated }
            let reply = try await channel.send(SafariPageMessage.snapshot, SafariSnapshotRequest(controls: true, pageText: true).payload,
                                               to: tab, expectedOrigin: origin, timeout: timing.command)
            guard current(flow.id), flow.target == tab else { throw CancellationError() }
            // Top frame only; the script's origin claim must agree with Safari's.
            guard let snapshot = await Self.snapshot(reply), snapshot.isTop, snapshot.scriptOrigin == origin else { throw SafariPageChannelError.malformedReply }
            // A cut-off snapshot may miss a consent button or an error: never act on it.
            let view = snapshot.truncated ? SafariSignInView(state: .unknown, signature: "truncated")
                                          : SafariSignInRules.classify(snapshot, path: info.url.path)
            let moved = view.signature != flow.signature
            if moved && view.state != .unknown && candidate == view.signature { return (snapshot, view) }
            candidate = moved ? view.signature : nil
            if now().timeIntervalSince(started) >= timing.stepWait { return moved ? (snapshot, view) : nil }
            await sleep(delay)
            delay = min(timing.maxPoll, delay * 1.5)
        }
    }

    // MARK: Helpers

    private func current(_ id: String) -> Bool { flow?.id == id }

    private func number(_ tab: SafariTabID) -> SafariJSON { .number(Double(tab.rawValue)) }

    private func allTabs() async -> Set<SafariTabID> {
        var result: Set<SafariTabID> = []
        for window in await channel.windows() { result.formUnion(await channel.tabs(in: window)) }
        return result
    }

    /// Ends one specific flow. A late caller holding an older flow ID never ends a newer flow.
    private func stop(_ id: String, _ code: String, outcome: String, silent: Bool = false) async {
        guard let flow, flow.id == id else { return }
        self.flow = nil
        logger.info("Sign-in flow ended: \(code, privacy: .public)")
        _ = await request(["version": .number(1), "action": .string("signInEnd"), "flow": .string(id), "tabID": number(flow.target),
                           "outcome": .string(outcome)])
        guard !silent else { return }
        let host = code == "websiteAccess" ? (flow.reached || flow.pressedAt != nil
            ? flow.provider.origins.sorted().first.flatMap { URLComponents(string: $0)?.host }
            : URLComponents(string: flow.siteOrigin)?.host) : nil
        publish(code, flow.provider, ok: outcome == "success", host: host)
    }

    @discardableResult
    private func publish(_ code: String, _ provider: SafariSignInProvider?, ok: Bool = false, active: Bool = false, host: String? = nil) -> SafariSignInStatus {
        let text = code == "running" ? "VaultPass is signing in through \(provider?.name ?? "the provider")…"
                                     : SafariSignInMessages.text(code, provider: provider?.name, host: host)
        let value = SafariSignInStatus(code: code, text: text, ok: ok, active: active)
        status = value
        return value
    }
}
