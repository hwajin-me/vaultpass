import Foundation
import Observation
import os

/// What the toolbar popover fills.
nonisolated enum SafariFillKind: String, CaseIterable, Identifiable, Sendable {
    case login, otp, card, identity
    case passport = "passport-number", license = "license-number", ssn
    case krResident = "kr-rrn", jpMyNumber = "jp-my-number", jpResidence = "jp-residence-card"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .login: "Logins"
        case .otp: "One-Time Codes"
        case .card: "Cards"
        case .identity: "Identities and Addresses"
        case .passport: "Passport Number"
        case .license: "Driver’s Licence Number"
        case .ssn: "Social Security Number"
        case .krResident: "Resident Registration Number (주민등록번호)"
        case .jpMyNumber: "My Number (個人番号)"
        case .jpResidence: "Residence Card Number (在留カード番号)"
        }
    }
    /// Document kinds: each fill is confirmed by name, top frame only.
    var sensitiveName: String? {
        switch self {
        case .passport: "passport number"
        case .license: "driver’s licence number"
        case .ssn: "Social Security number"
        case .krResident: "resident registration number (주민등록번호)"
        case .jpMyNumber: "My Number (個人番号)"
        case .jpResidence: "residence card number (在留カード番号)"
        default: nil
        }
    }
    static let documents: [SafariFillKind] = [.passport, .license, .ssn, .krResident, .jpMyNumber, .jpResidence]
}

/// State and actions of the Safari toolbar popover. All page access goes through
/// `SafariPageChannel`, all vault access through the app; nothing here is stored on disk
/// except the last kind chosen.
@MainActor @Observable
final class SafariPopoverModel {
    struct Dependencies {
        var channel: any SafariFrameChannel
        var app = SafariAppClient()
        var openApp: @MainActor () -> Void = {}
        var launchSettingsHost: @MainActor () async -> Bool = { false }
        var dismiss: @MainActor () -> Void = {}
        /// Reveals and icons belong to a single listing, even if the row IDs stay the same.
        var clearRowState: @MainActor () -> Void = {}
        /// Called with the item id after a login was filled (not in private windows); the
        /// extension passes `LoginUsage.record`, so the shared "last used" order learns from it.
        var recordUse: @MainActor (String) -> Void = { _ in }
        var defaults: UserDefaults = .standard
        /// "Sign in with" automation; kept alive by `SafariExtensionState` across popovers.
        var signIn: SafariSignInDriver?
        var retryInterval: Duration = .seconds(2)
        var retryLimit: Duration = .seconds(90)
        /// The page script answers in milliseconds; a page without it (opened before access
        /// was granted) must not hold the popover long.
        var replyTimeout: Duration = .milliseconds(1500)
        /// Upper bound for frames to answer; the wait ends early once every frame did.
        var frameWindow: Duration = .milliseconds(300)
        var now: @MainActor () -> ContinuousClock.Instant = { .now }
        /// True when the app recorded that its Safari connection failed to open.
        var bridgeProblem: @MainActor () -> Bool = { false }
        /// How long "Verification code copied" stays before the popover closes after a fill.
        var copiedNoteDuration: Duration = .milliseconds(1200)
        /// Extra fields of an inline-menu row from the Safari display settings: `icon` (a data:
        /// URL of an icon VaultPass already holds), `monogram` and `color`. Never a web address.
        var inlineRowFields: @MainActor (Row) -> [String: String] = { _ in [:] }
        /// Vault contexts and site rules (Settings › Vault Contexts), read at every listing.
        var contexts: @MainActor () -> VaultContextConfiguration = { VaultContextStore().configuration() }
        /// Each window's context choice; shared by every opening while Safari runs.
        var windowContexts: SafariWindowContexts = .shared
        /// "Submit forms after filling" (`SafariAutoSubmitPreference`), read after each fill.
        var autoSubmit: @MainActor () -> Bool = { false }
        /// After every login fill (popover, inline menu, ⌘\): the extension starts watching for
        /// the submission and remembers the login for the tab's next sign-in step.
        var loginFilled: @MainActor (SafariFilledLogin) -> Void = { _ in }
    }

    enum Phase: Equatable {
        case loading, ready
        /// Not an http(s) page, or no page.
        case notWebPage
        /// Safari withholds the URL: VaultPass has no access to this website.
        case noAccess
        /// Access exists but the page has no VaultPass script: it was open before access was granted.
        case needsReload
        case locked, notRunning, untrusted
        /// VaultPass runs but did not get to the request in time. Not the same as locked: the list
        /// is asked for again by itself.
        case busy
        /// VaultPass could not open its connection for Safari when it last started.
        case bridgeFailed
    }

    nonisolated struct Row: Identifiable, Equatable, Sendable {
        /// Unique in the list: an identity can appear both for its passport number and for its
        /// address, so rows of a second kind carry that kind in front.
        let id: String
        let itemID: String
        let kind: SafariFillKind
        let title: String
        let subtitle: String?
        /// The app's one-use grant for this row; an old one is renewed by the app at fill time.
        var requestID: String
        var badge: String?
        var favorite = false
        /// The saved site when it differs from the page's host (sibling subdomain, base domain).
        var savedHost: String?
        /// Saved for another subdomain of the same site: listed, never preselected.
        var sibling = false
        /// "Sign in with Google — ann@…": the item signs in through another account.
        var signIn: String?
        /// Set when the sign-in driver can continue this login automatically.
        var automatic: SafariSignInOption?
        /// The login has a passkey whose relying party is this site.
        var passkey = false
        /// Saved hosts and tags, for searching only.
        var keywords: [String] = []
        var used = false

        /// What the row promises, in plain words: what VaultPass does by itself and what it never does.
        var automaticNote: String? {
            guard let automatic, automatic.ready, let provider = automatic.provider else { return nil }
            return automatic.fills
                ? "Signs in automatically: VaultPass presses \(provider.name) on this page and fills \(provider.name)’s own sign-in page. It never approves permission screens or retries a rejected password."
                : "Starts automatically: VaultPass presses \(provider.name) on this page; you finish with \(provider.name)."
        }
    }

    struct Prompt: Identifiable, Equatable {
        let id = UUID()
        let message: String
        /// Labels in order; the first is the default action, the last cancels.
        let choices: [String]
    }

    struct Notice: Equatable {
        let text: String
        let isError: Bool
        var title: String? = nil
    }

    private(set) var phase: Phase = .loading {
        didSet { if phase == .ready { endUnlockWait() } }
    }
    private(set) var waitingForUnlock = false
    @ObservationIgnored private var unlockWait: Task<Void, Never>?

    private func endUnlockWait() {
        unlockWait?.cancel()
        unlockWait = nil
        waitingForUnlock = false
    }
    private(set) var origin: String?
    private(set) var isPrivate = false
    var kind: SafariFillKind = .login
    private static let narrowingNotice = Notice(text: "Narrowed to the user name typed on the page. Clear the search to see every login.", isError: false)
    var search = "" {
        didSet {
            guard search != oldValue else { return }
            if notice == Self.narrowingNotice { notice = nil }
            filterRows()
        }
    }
    private(set) var rows: [Row] = [] {
        didSet { refreshHaystacks(); filterRows() }
    }
    /// The rows remembered from this site's last listing, shown until the app answers. They
    /// cannot be filled: choosing one waits for the fresh list (`pendingChoice`).
    private(set) var rowsAreProvisional = false
    /// `rows` narrowed by `search`. Small lists are filtered at once; a long one off the main
    /// actor, while the rows found last stay visible.
    private(set) var visibleRows: [Row] = []
    /// What the page asks for; empty until it was read.
    private(set) var offer = SafariPageOffer()
    private(set) var notice: Notice?
    /// Spoken by VoiceOver when set (the popover view posts it): news the user would not see
    /// otherwise, such as a copied verification code.
    private(set) var announcement: String?
    private(set) var signInNotice: String?
    private(set) var prompt: Prompt?
    private(set) var busy = false
    /// A note under the list, e.g. why embedded card fields may be missing.
    private(set) var hint: String?

    /// Logins with a passkey for this site, when the page takes one: shown above the list. The
    /// sign-in itself is macOS's AutoFill sheet, so these rows explain instead of filling.
    var passkeyRows: [Row] {
        offer.passkey == nil ? [] : Array(rows.lazy.filter { $0.kind == .login && $0.passkey }.prefix(3))
    }
    /// "Sign in with passkey", the top row: the vault holds a passkey for this site and the
    /// page offers its own passkey sign-in (`SafariPageSnapshot.passkey`). Choosing it starts
    /// that sign-in on the page; macOS's sheet and VaultPass's CredentialProvider do the rest.
    private(set) var passkeySignIn: SafariPasskeyLookup?

    /// The user's vault contexts; empty hides the header's switcher and changes nothing.
    private(set) var contexts: [VaultContext] = []
    /// This window's switcher setting.
    private(set) var contextChoice: VaultContextChoice = .automatic
    /// The context for this page and why; its `hint` is the header's "Work · company.com rule".
    private(set) var vaultContext = SafariContextResolution(context: nil, reason: .notConfigured)
    /// The window the popover belongs to; nil when Safari does not say (no switching then).
    private(set) var window: SafariWindowID?
    /// Sign-in frames of other origins on this page (`SafariLoginFrames`): offered by name only,
    /// "Fill in accounts.example.com frame", and then listed for that frame's own origin.
    private(set) var frameChoices: [String] = []
    var passkeyHelp: String {
        offer.passkey == .autofill
            ? "Click the user name box on the page and choose this passkey in the macOS AutoFill list."
            : "Choose the page’s passkey button, then pick VaultPass in the macOS sheet."
    }
    /// Keyboard focus starts on the first row, except a login saved for another host: a
    /// sibling subdomain's account is never preselected.
    var preselected: String? {
        guard let first = visibleRows.first(where: { !$0.used }) else { return nil }
        return first.sibling ? nil : first.id
    }
    var offersLoginActions: Bool { (kind == .login || offer.isSignUp) && origin != nil && [Phase.ready, .locked].contains(phase) }
    /// A sign-up form: a generated password is the first thing offered.
    var suggestsNewPassword: Bool { offer.isSignUp && offersLoginActions }

    private let dependencies: Dependencies
    @ObservationIgnored private var tab: SafariTabID?
    @ObservationIgnored private var targets: [SafariFillKind: Target] = [:]
    @ObservationIgnored private var filtering: Task<Void, Never>?
    @ObservationIgnored private var filterPass: UInt64 = 0
    /// A listing runs: a failure then belongs to the list, not to a fill.
    @ObservationIgnored private var isListing = false
    /// What each site's page asked for last, so the next opening lists that at once. Kinds
    /// only, in memory only, and nothing from private windows.
    @ObservationIgnored private var kindsByOrigin: [String: SafariFillKind] = [:]
    /// The app's state when the popover closed: "locked" shows at once instead of a skeleton.
    @ObservationIgnored private var lastPhase: Phase = .loading
    @ObservationIgnored private var promptAnswer: CheckedContinuation<Int?, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var retryUntil: ContinuousClock.Instant?
    /// Changes when the popover opens or closes. Every flow captures it and re-checks it after
    /// each suspension, so a late reply can neither fill rows of a closed popover nor carry
    /// values it already received into the page.
    @ObservationIgnored private var session: UInt64 = 0
    /// Changes with every listing; an older listing still in flight stops at its next check.
    private(set) var listing: UInt64 = 0
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    /// The latest listing's request to the app: cancelled by a newer listing and on closing, so
    /// an outdated one does not stay in line ahead of it.
    @ObservationIgnored private var listingRequest: Task<[String: SafariJSON], any Error>?
    /// The last list per site and kind, so the next opening shows rows before the app answers.
    /// In memory only, never for private windows; dropped on the app's lock signal and on any
    /// listing that fails, and replaced by the app's answer on every opening.
    @ObservationIgnored private var remembered: [String: (rows: [Row], at: ContinuousClock.Instant)] = [:]
    /// The payment frame the user just confirmed, as validated then: the fill that follows
    /// sends to that document without reading every frame again.
    @ObservationIgnored private var chosenFrame: (origin: String, snapshot: SafariPageSnapshot, at: ContinuousClock.Instant)?
    /// A provisional row the user chose before the fresh list arrived: chosen again from it.
    /// Observed: the popover says that the choice waits for the check.
    private var pendingChoice: (itemID: String, kind: SafariFillKind)?
    /// Between an opening (or refresh) and closing: what the popover shows belongs to the
    /// vault session it was listed in.
    @ObservationIgnored private var isShown = false
    /// Search text per row, folded once per row instead of once per keystroke.
    @ObservationIgnored private var haystacks: [String: (texts: [String], haystack: SafariRowFilter.Haystack)] = [:]
    /// The top page's snapshot from the latest listing, reused by a fill while fresh.
    @ObservationIgnored private var page: (snapshot: SafariPageSnapshot, at: ContinuousClock.Instant)?
    /// Skeleton rows shown while listing: as many as the last list had (bounded).
    private(set) var placeholderCount = 3
    @ObservationIgnored private let signposter = OSSignposter(subsystem: "com.vaultpass", category: "SafariPerformance")
    /// Remembered rows older than this are not shown. Kept short on purpose: they appear before
    /// the app confirms the vault is unlocked, and the lock signal that wipes them is never sent
    /// if VaultPass crashes, so this bounds how long names could linger after a crash.
    static let rememberedLifetime: Duration = .seconds(60)
    static let maxRemembered = 32
    /// Lists up to this long are searched on the main actor: folding is done once per row, so
    /// matching hundreds of rows takes well under a millisecond, less than a task hop.
    static let synchronousSearchLimit = 600

    /// Ends the current flow when the popover closed (or reopened) during a suspension.
    private struct Ended: Error {}
    private let logger = Logger(subsystem: "com.vaultpass", category: "SafariPopover")
    private static let lastKindKey = "vaultpass.safari.lastKind"

    /// Where the listed items would be filled: the top page, or a confirmed card frame.
    private struct Target: Equatable {
        let tab: SafariTabID
        let kind: SafariFillKind
        let topOrigin: String
        let frameOrigin: String
        var confirmHTTP: Bool
        /// A frame of the top page's own origin holds the login form (`SafariLoginFrames`).
        var inFrame = false
        var isFrame: Bool { frameOrigin != topOrigin }
        /// Filled through the frame's document rather than the top page.
        var toFrame: Bool { isFrame || inFrame }
    }

    init(_ dependencies: Dependencies) {
        self.dependencies = dependencies
        kind = dependencies.defaults.string(forKey: Self.lastKindKey).flatMap(SafariFillKind.init(rawValue:)) ?? .login
    }

    // MARK: - Lifecycle

    /// The popover opens. The skeleton shows at once; the app lists by host while the page is
    /// read at the same time, and the page's kind only refines the list afterwards.
    func open() async {
        reset()
        // Connecting (both signatures are verified) overlaps Safari's tab and page lookups.
        dependencies.app.warm()
        let interval = signposter.beginInterval("popover-open")
        defer { signposter.endInterval("popover-open", interval) }
        signInNotice = dependencies.signIn?.status?.text
        let opening = session
        await list(detectKind: true)
        // Only a user-opened popover may start verification. Refreshes never re-prompt.
        guard opening == session, !Task.isCancelled, phase == .locked else { return }
        await requestUnlock(automatic: true)
    }

    /// The popover closed: end every flow of this session, drop listed grants, a pending
    /// question and the retry loop.
    func close() {
        isShown = false
        endFlows()
        rows = []
        targets = [:]
        page = nil
        busy = false
        isListing = false
        lastPhase = phase
        phase = .loading
        notice = nil
        rowsAreProvisional = false
        pendingChoice = nil
        chosenFrame = nil
    }

    /// Ends every flow of this session: a late reply, a waiting question, the retry loop.
    private func endFlows() {
        endUnlockWait()
        session &+= 1
        answer(nil)
        for task in tasks.values { task.cancel() }
        tasks = [:]
        listingRequest?.cancel(); listingRequest = nil
        retry?.cancel(); retry = nil; retryUntil = nil
    }

    /// Runs a popover action as a task owned by this session: closing cancels it, and the
    /// session check inside the action stops it at its next suspension.
    func perform(_ work: @escaping @MainActor (SafariPopoverModel) async -> Void) {
        let key = UUID()
        tasks[key] = Task { [weak self] in
            guard let self else { return }
            await work(self)
            self.tasks[key] = nil
        }
    }

    private func ensureLive(_ session: UInt64) throws {
        guard session == self.session else { throw Ended() }
    }

    func kindChanged() async {
        dependencies.defaults.set(kind.rawValue, forKey: Self.lastKindKey)
        targets = [:]
        retryUntil = nil
        await list(detectKind: false)
    }

    private func reset() {
        endUnlockWait()
        session &+= 1
        busy = false
        retry?.cancel(); retry = nil; retryUntil = nil
        rows = []; notice = nil; hint = nil; prompt = nil; targets = [:]; origin = nil; page = nil; announcement = nil
        rowsAreProvisional = false; pendingChoice = nil; chosenFrame = nil
        search = ""; offer = SafariPageOffer()
        phase = Self.staysWhileListing(lastPhase) ? lastPhase : .loading
    }

    // MARK: - Listing

    func refresh() async { await list(detectKind: false) }

    private func list(detectKind: Bool) async {
        isShown = true
        retry?.cancel(); retry = nil
        listingRequest?.cancel(); listingRequest = nil
        dependencies.clearRowState()
        listing &+= 1
        let session = self.session, listing = self.listing
        /// False once the popover closed or a newer listing started: stop without touching state.
        func live() -> Bool { session == self.session && listing == self.listing }
        let interval = signposter.beginInterval("list")
        defer { signposter.endInterval("list", interval) }
        isListing = true
        defer { if live() { isListing = false } }
        // An explanation ("locked", "busy") stays while VaultPass is asked again; a skeleton would
        // only flicker.
        if !Self.staysWhileListing(phase) { phase = .loading }
        rows = []
        rowsAreProvisional = false
        pendingChoice = nil
        hint = nil
        notice = nil
        page = nil
        offer = SafariPageOffer()
        passkeySignIn = nil
        frameChoices = []
        let activeTab = await dependencies.channel.activeTab()
        guard live() else { return }
        guard let tab = activeTab else { return finish(.notWebPage) }
        self.tab = tab
        let pageInfo = await dependencies.channel.info(of: tab)
        guard live() else { return }
        guard let info = pageInfo else { return finish(.noAccess) }
        isPrivate = info.isPrivate
        guard let origin = info.origin else { return finish(.notWebPage) }
        self.origin = origin
        let resolved = await resolveContext(tab: tab, origin: origin)
        guard live() else { return }
        (contexts, contextChoice, window, vaultContext) = (resolved.contexts, resolved.choice, resolved.window, resolved.resolution)
        if detectKind, let known = kindsByOrigin[origin] { kind = known }
        let requested = kind
        showRemembered(origin: origin, kind: requested)
        // In parallel: the page snapshot (one message) and the app's list (one socket request).
        async let reading = snapshotResult(tab: tab, origin: origin)
        if !([.login, .otp].contains(requested) && Self.insecure(origin)) {
            await fetchRows(requested, tab: tab, origin: origin, first: true, live: live)
        }
        let taken = await reading
        guard live() else { return }
        let top: SafariPageSnapshot
        switch taken {
        case .success(let snapshot): top = snapshot
        case .failure(SafariPageChannelError.timeout): return finish(.needsReload)
        case .failure(SafariPageChannelError.noAccess): return finish(.noAccess)
        case .failure: return finish(.notWebPage, notice: Notice(text: "The page changed. Choose Refresh.", isError: true))
        }
        page = (top, dependencies.now())
        let path = info.url.path
        let found = await Task.detached(priority: .userInitiated) { SafariPageOffer(top, siteOrigin: origin, path: path) }.value
        guard live() else { return }
        offer = found
        if detectKind, kind == requested, let detected = found.kinds.first {
            if !isPrivate {
                if kindsByOrigin.count >= 100 { kindsByOrigin.removeAll() }
                kindsByOrigin[origin] = detected
            }
            if detected != requested {
                // The page asks for another kind: list that instead (the user's last choice is kept).
                kind = detected
                isListing = true
                if !Self.staysWhileListing(phase) { phase = .loading }
                rows = []
                if !([.login, .otp].contains(detected) && Self.insecure(origin)) {
                    await fetchRows(detected, tab: tab, origin: origin, first: true, live: live)
                    guard live() else { return }
                }
            }
        }
        if kind == .login, top.passkey != nil, origin.hasPrefix("https://") {
            await lookUpPasskeys(tab: tab, origin: origin, live: live)
            guard live() else { return }
        }
        if kind == .login, origin.hasPrefix("https://"), !top.frames.isEmpty, !SafariLoginFrames.hasLoginFields(top) {
            await findLoginFrames(top, tab: tab, origin: origin, live: live)
            guard live() else { return }
        }
        if [.login, .otp].contains(kind) && Self.insecure(origin) {
            // Saving and generating still work; filling a login over HTTP does not.
            return finish(.ready, notice: Notice(text: "Logins and one-time codes are filled only on HTTPS pages (or this computer).", isError: true))
        }
        if kind == .card, !Self.hasCardFields(top), !top.frames.isEmpty {
            hint = "The card fields may be in an embedded payment frame: choose a card and VaultPass asks before filling it."
        }
        guard phase == .ready else { return }
        if kind == found.kinds.first {
            // The same form's other half: a checkout's address, a passport holder's details.
            for other in found.kinds.dropFirst() {
                await fetchRows(other, tab: tab, origin: origin, first: false, live: live)
                guard live() else { return }
            }
        }
        preferPageProviders()
        await narrowToTypedUser(top, tab: tab, origin: origin, live: live)
    }

    /// The page only offers providers (no password box): logins that sign in through one of
    /// them come first. With a password box the app's own order stands.
    private func preferPageProviders() {
        guard kind == .login, !offer.providers.isEmpty, !offer.hasPasswordField else { return }
        func offered(_ row: Row) -> Bool {
            guard row.kind == .login, let automatic = row.automatic, let provider = automatic.provider else { return false }
            return offer.providers.contains(provider)
        }
        // The account suggested for a running sign-in keeps its place.
        let leading = rows.filter { $0.badge == Self.suggestedBadge }
        let rest = rows.filter { $0.badge != Self.suggestedBadge }
        let ordered = leading + rest.filter(offered) + rest.filter { !offered($0) }
        if ordered.map(\.id) != rows.map(\.id) { rows = ordered }
    }

    /// What the user typed into the page's user name box narrows the list, as a search they can
    /// see and clear. Only that one box is read, on this opening of the popover; the text stays
    /// in the popover and is never sent to VaultPass or logged.
    private func narrowToTypedUser(_ snapshot: SafariPageSnapshot, tab: SafariTabID, origin: String, live: () -> Bool) async {
        guard kind == .login || kind == .otp, rows.count > 1, search.isEmpty, let element = offer.typedUser else { return }
        let command = SafariReadLoginCommand(document: snapshot.document, sequence: snapshot.sequence, elements: [element])
        let reply: [String: SafariJSON]
        do {
            reply = try await dependencies.channel.send(SafariPageMessage.readLogin, command.payload, to: tab,
                                                        expectedOrigin: origin, timeout: dependencies.replyTimeout)
        } catch {
            logger.debug("User name box not read: \(String(describing: type(of: error)), privacy: .public)")
            return
        }
        guard live(), search.isEmpty, let result = SafariCommandResult(json: reply), result.status == "ok",
              let typed = result.values.first?.trimmingCharacters(in: .whitespacesAndNewlines), !typed.isEmpty,
              typed.count <= SafariSavePolicy.maxUsername,
              rows.contains(where: { $0.subtitle?.localizedCaseInsensitiveContains(typed) == true }) else { return }
        search = typed
        if notice == nil { notice = Self.narrowingNotice }
    }

    // MARK: - Search

    /// Folds each row's search text once, when the rows change; a keystroke then only matches.
    private func refreshHaystacks() {
        var next: [String: (texts: [String], haystack: SafariRowFilter.Haystack)] = [:]
        next.reserveCapacity(rows.count)
        for row in rows {
            let texts = row.searchTexts
            if let known = haystacks[row.id], known.texts == texts { next[row.id] = known; continue }
            next[row.id] = (texts, SafariRowFilter.Haystack(texts))
        }
        haystacks = next
    }

    private func filterRows() {
        filtering?.cancel(); filtering = nil
        filterPass &+= 1
        guard let filter = SafariRowFilter(search) else {
            visibleRows = rows
            return
        }
        let searched = rows.map { row in (id: row.id, haystack: haystacks[row.id]?.haystack ?? SafariRowFilter.Haystack(row.searchTexts)) }
        if rows.count <= Self.synchronousSearchLimit {
            let found = filter.matching(searched)
            visibleRows = rows.filter { found.contains($0.id) }
            return
        }
        // Changes to shown rows (used, a new grant, gone) show at once, the new result when ready.
        let current = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        visibleRows = visibleRows.compactMap { current[$0.id] }
        let pass = filterPass
        filtering = Task { [weak self] in
            // The detached task is not a child: cancel it with this one, so a newer keystroke
            // stops the outdated pass instead of letting it finish.
            let work = Task.detached(priority: .userInitiated) { filter.matching(searched) }
            let found = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, pass == self.filterPass else { return }
            self.visibleRows = self.rows.filter { found.contains($0.id) }
        }
    }

    /// Waits for the latest search, if one runs (tests).
    func searchSettled() async { await filtering?.value }

    /// One summaries request for the top page; rows show as soon as it answers. `first`: the
    /// kind the list is about; later kinds are added below it, and stay out when they fail.
    private func fetchRows(_ kind: SafariFillKind, tab: SafariTabID, origin: String, first: Bool, live: () -> Bool) async {
        let listed = Target(tab: tab, kind: kind, topOrigin: origin, frameOrigin: origin, confirmHTTP: false)
        let reply: [String: SafariJSON]
        let app = dependencies.app, message = request("summaries", listed, extra: Self.contextField(vaultContext))
        let asking = Task { try await app.request(message) }
        listingRequest = asking
        do {
            reply = try await asking.value
        } catch {
            if live() && first { dropProvisional(); appFailure(error) }
            if !first { logger.debug("Second list not shown: \(String(describing: type(of: error)), privacy: .public)") }
            return
        }
        guard live(), self.kind == kind || !first else { return }
        guard reply["status"]?.string == "ok" else {
            if first { dropProvisional(); appStatus(reply["status"]?.string) }
            return
        }
        let listedRows = (reply["items"]?.array ?? []).compactMap { Self.row($0, kind: kind, first: first) }
        targets[kind] = listed
        guard first else {
            if rows.isEmpty && !listedRows.isEmpty { notice = nil }
            rows += listedRows
            return
        }
        retryUntil = nil
        rowsAreProvisional = false
        rows = listedRows
        remember(listedRows, origin: origin, kind: kind)
        placeholderCount = min(max(rows.count, 1), Self.maxPlaceholders)
        if rows.isEmpty {
            if listed.kind == .login, listed.frameOrigin == origin {
                notice = Notice(text: "Save a login from this page or add this site to an existing login in VaultPass.",
                                isError: false, title: "No saved logins")
            } else {
                notice = Notice(text: emptyText(listed), isError: false)
            }
        } else if rows.first?.badge == Self.suggestedBadge {
            notice = Notice(text: "Suggested: the account you chose to sign in with.", isError: false)
        }
        phase = .ready
        // Shown: from here a failure belongs to what the user chooses.
        isListing = false
        if let pending = pendingChoice {
            pendingChoice = nil
            if let fresh = rows.first(where: { $0.itemID == pending.itemID && $0.kind == pending.kind }) {
                perform { await $0.choose(fresh) }
            } else {
                notice = Notice(text: "The item you chose no longer matches this page.", isError: true)
            }
        }
        // "Sign in with" automation refines the rows in its own task: neither this listing
        // nor a kind correction after it waits for the driver.
        if let driver = dependencies.signIn, kind == .login {
            let session = self.session, listing = self.listing, key = UUID()
            tasks[key] = Task { [weak self] in
                let options = await driver.options(for: tab)
                guard let self else { return }
                self.tasks[key] = nil
                guard session == self.session, listing == self.listing, self.kind == kind else { return }
                for index in self.rows.indices {
                    let option = self.rows[index].kind == kind ? options[self.rows[index].itemID] : nil
                    self.rows[index].automatic = option.flatMap { $0.ready ? $0 : nil }
                }
                self.preferPageProviders()
            }
        }
    }

    // MARK: - Remembered rows

    private static func rememberedKey(_ origin: String, _ kind: SafariFillKind) -> String { kind.rawValue + " " + origin }

    /// Shows this site's last list while the app is asked again; the app's answer replaces it.
    private func showRemembered(origin: String, kind: SafariFillKind) {
        let key = Self.rememberedKey(origin, kind)
        guard !isPrivate, phase == .loading, rows.isEmpty, let kept = remembered[key] else { return }
        guard dependencies.now() - kept.at < Self.rememberedLifetime, !kept.rows.isEmpty else { remembered[key] = nil; return }
        rowsAreProvisional = true
        rows = kept.rows
        phase = .ready
    }

    private func remember(_ listed: [Row], origin: String, kind: SafariFillKind) {
        let key = Self.rememberedKey(origin, kind)
        guard !isPrivate, !listed.isEmpty else { remembered[key] = nil; return }
        if remembered[key] == nil, remembered.count >= Self.maxRemembered { remembered.removeAll() }
        // Only what the list shows: the old grants are useless to a later opening.
        remembered[key] = (listed.map { row in var kept = row; kept.used = false; kept.automatic = nil; return kept }, dependencies.now())
    }

    /// The app could not list: nothing remembered may stand in for its answer, here or later.
    private func dropProvisional() {
        remembered.removeAll()
        pendingChoice = nil
        guard rowsAreProvisional else { return }
        rowsAreProvisional = false
        rows = []
    }

    /// The app's lock, unlock or account switch (`SafariVaultSignal`). Nothing listed under the
    /// previous vault session may stay on screen or be filled: remembered rows go, and an open
    /// popover drops everything it shows, ends its flows (late replies are ignored) and lists
    /// again against the current session, which shows "locked" when VaultPass is locked.
    func vaultChanged() {
        // A closed popover must not replay its old lock prompt after authentication.
        lastPhase = .loading
        remembered.removeAll()
        // The in-page list's names and usernames do not outlive a lock or account switch; a
        // newer listing number also voids any choice the page still sends for the old one.
        inlineRows = []; inlineTarget = nil; inlineAsked = nil; inlinePasskeyListing = nil
        inlineListing &+= 1
        guard isShown else { return }
        endFlows()
        reset()
        busy = false; isListing = false; chosenFrame = nil
        signInNotice = nil
        phase = .loading
        perform { await $0.refresh() }
    }

    /// Shown under remembered rows until the app has confirmed them; nil otherwise.
    var provisionalStatus: String? {
        guard rowsAreProvisional else { return nil }
        return pendingChoice == nil ? "Checking matches…" : "Checking matches… VaultPass fills your choice once it is confirmed."
    }

    private func snapshotResult(tab: SafariTabID, origin: String) async -> Result<SafariPageSnapshot, any Error> {
        do { return .success(try await topSnapshot(tab: tab, origin: origin, controls: true)) } catch { return .failure(error) }
    }

    private func finish(_ phase: Phase, notice: Notice? = nil) {
        self.phase = phase
        self.notice = notice
    }

    private func emptyText(_ target: Target) -> String {
        switch target.kind {
        case .login: "No login matches \(target.frameOrigin). Add this website to a login in VaultPass."
        case .otp: "No login for \(target.frameOrigin) has a one-time code."
        default: "Nothing to fill. Add an item of this kind in VaultPass, or choose another kind."
        }
    }

    private static let suggestedBadge = "Suggested for this sign-in"
    static let maxPlaceholders = 6

    /// States that say why there is no list. They hold no vault value.
    private static func staysWhileListing(_ phase: Phase) -> Bool { [.busy, .locked, .notRunning, .bridgeFailed].contains(phase) }

    private static func row(_ value: SafariJSON, kind: SafariFillKind, first: Bool) -> Row? {
        guard let object = value.object, let id = object["id"]?.string, let title = object["title"]?.string,
              let requestID = object["requestID"]?.string else { return nil }
        let last4 = object["last4"]?.string.map { " •••• " + $0 } ?? ""
        // An item saved without a name (common after an import) is shown by its website, never
        // as an empty row.
        let named = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (object["host"]?.string).flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Untitled")
            : title
        let badge = object["suggested"]?.bool == true ? suggestedBadge
            : object["recent"]?.bool == true ? (kind == .otp ? "The login you just used" : "Last used here") : nil
        return Row(id: first ? id : kind.rawValue + ":" + id, itemID: id, kind: kind, title: named + last4, subtitle: object["subtitle"]?.string, requestID: requestID, badge: badge,
                   favorite: object["favorite"]?.bool == true, savedHost: object["host"]?.string,
                   sibling: object["sibling"]?.bool == true, signIn: object["signIn"]?.string,
                   passkey: object["passkey"]?.bool == true, keywords: (object["keywords"]?.array ?? []).prefix(16).compactMap(\.string))
    }

    static func hasCardFields(_ snapshot: SafariPageSnapshot) -> Bool {
        SafariPageAnalysis.entries(snapshot).contains { $0.key?.hasPrefix("cc-") == true }
    }

    /// Cards in a payment provider's frame: looked for only when a card is chosen and the
    /// page itself has no card fields, and filled only after the user confirms the frame by
    /// name. Frames answer within a short window; one that never answers is left out.
    private func chooseFrame(_ base: Target, top: SafariPageSnapshot, session: UInt64) async throws -> Target {
        let frames = try await frameSnapshots(tab: base.tab, origin: base.topOrigin, expected: top.frames.count + 1)
        try ensureLive(session)
        let others = Array(Set(SafariCardFrames.candidates(top: top, topOrigin: base.topOrigin, frames: frames).map(\.origin))).sorted()
        guard !others.isEmpty else {
            if !top.frames.isEmpty {
                hint = "Card fields inside an embedded payment frame need VaultPass to have access to that frame’s website too: Safari Settings > Extensions > VaultPass Safari AutoFill. Reload the page afterwards."
            }
            throw FillProblem(text: "No card fields are visible on this page.")
        }
        let labels = others.map { "Embedded frame from \($0)" } + ["Cancel"]
        let picked = await ask("The card fields are in an embedded payment frame. Fill the card there?", labels)
        try ensureLive(session)
        guard let picked, picked < labels.count - 1 else { throw FillProblem(text: "Not filled. Choose Refresh to pick again.") }
        let frameOrigin = others[picked]
        let confirmed = await ask("Send card details to \(frameOrigin), embedded in \(base.topOrigin)?", ["Allow", "Cancel"])
        try ensureLive(session)
        guard confirmed == 0 else { throw FillProblem(text: "Not filled. Choose Refresh to pick again.") }
        if let frame = SafariCardFrames.candidates(top: top, topOrigin: base.topOrigin, frames: frames).first(where: { $0.origin == frameOrigin }) {
            chosenFrame = (frameOrigin, frame.snapshot, dependencies.now())
        }
        return Target(tab: base.tab, kind: base.kind, topOrigin: base.topOrigin, frameOrigin: frameOrigin, confirmHTTP: base.confirmHTTP)
    }

    /// `privateWindow`: the inline menu's own page; the popover's by default.
    private func request(_ action: String, _ target: Target, extra: [String: SafariJSON] = [:], privateWindow: Bool? = nil) -> [String: SafariJSON] {
        var message: [String: SafariJSON] = [
            "action": .string(action), "origin": .string(target.frameOrigin), "topOrigin": .string(target.topOrigin),
            "kind": .string(target.kind.rawValue), "confirmHTTP": .bool(target.confirmHTTP), "confirmFrame": .bool(target.isFrame),
            "tabID": .number(Double(target.tab.rawValue % 1_000_000_000)), "frameID": .number(target.isFrame ? 1 : 0),
            "privateWindow": .bool(privateWindow ?? isPrivate),
        ]
        message.merge(extra) { _, new in new }
        return message
    }

    // MARK: - Vault contexts

    private struct ResolvedContext {
        var contexts: [VaultContext]
        var choice: VaultContextChoice
        var window: SafariWindowID?
        var resolution: SafariContextResolution
    }

    /// The context for `tab`'s page: its window's choice, else the site rules and default.
    /// Windows Safari no longer lists lose their choice here.
    private func resolveContext(tab: SafariTabID, origin: String) async -> ResolvedContext {
        let configuration = dependencies.contexts()
        guard !configuration.isEmpty else {
            return ResolvedContext(contexts: [], choice: .automatic, window: nil,
                                   resolution: SafariContextResolution(context: nil, reason: .notConfigured))
        }
        let open = await dependencies.channel.windows()
        dependencies.windowContexts.keepOnly(open)
        let window = await dependencies.channel.window(of: tab)
        let choice = dependencies.windowContexts.choice(for: window)
        let resolution = SafariContextResolution.resolve(configuration, choice: choice, host: URLComponents(string: origin)?.host)
        return ResolvedContext(contexts: configuration.contexts, choice: choice, window: window, resolution: resolution)
    }

    /// The listing names the resolved context; the app orders (or narrows) the rows by it.
    private static func contextField(_ resolution: SafariContextResolution) -> [String: SafariJSON] {
        resolution.context.map { ["context": .string($0.id)] } ?? [:]
    }

    /// The header's switcher: remembered for this window while it is open, then lists again.
    func chooseContext(_ choice: VaultContextChoice) async {
        guard let window, choice != contextChoice else { return }
        dependencies.windowContexts.set(choice, for: window)
        await refresh()
    }

    // MARK: - After a login fill

    /// Tells the extension (submission watch, next sign-in step), then, with "Submit forms
    /// after filling" on, presses the filled form's own submit control: in the document that was
    /// filled and no other, once. The page script refuses a partial fill, several password
    /// forms or a form without one submit control; a refusal is only logged.
    private func afterLoginFill(itemID: String, target: Target, sent: SentFill) async {
        guard target.kind == .login else { return }
        let password = SafariAutoSubmit.fillsPassword(sent.command, in: sent.snapshot)
        dependencies.loginFilled(SafariFilledLogin(
            tab: target.tab, itemID: itemID, origin: target.frameOrigin, topOrigin: target.topOrigin, inFrame: target.toFrame,
            filledPassword: password, pageHasPassword: SafariLoginStepPolicy.asksForPassword(sent.snapshot)))
        guard SafariAutoSubmit.shouldSubmit(enabled: dependencies.autoSubmit(), kind: target.kind, filledPassword: password) else { return }
        let payload: [String: SafariJSON] = ["document": .string(sent.command.document), "sequence": .number(Double(sent.command.sequence))]
        do {
            let reply = target.toFrame
                ? try await dependencies.channel.sendToDocument(SafariPageMessage.submit, payload, to: target.tab,
                                                                expectedOrigin: target.topOrigin, timeout: dependencies.replyTimeout)
                : try await dependencies.channel.send(SafariPageMessage.submit, payload, to: target.tab,
                                                      expectedOrigin: target.topOrigin, timeout: dependencies.replyTimeout)
            if reply["status"]?.string != "ok" {
                let reason = reply["reason"]?.string.flatMap { SafariAutoSubmit.refusals.contains($0) ? $0 : nil } ?? (reply["status"]?.string ?? "")
                logger.info("Form not submitted: \(reason, privacy: .public)")
            }
        } catch {
            logger.debug("Form not submitted: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    // MARK: - Sign-in frames

    /// The top page has no sign-in form but frames do: a same-origin one becomes the fill target
    /// of the listed logins; other origins become choice rows.
    private func findLoginFrames(_ top: SafariPageSnapshot, tab: SafariTabID, origin: String, live: () -> Bool) async {
        do {
            let frames = try await frameSnapshots(tab: tab, origin: origin, expected: top.frames.count + 1)
            guard live() else { return }
            let found = SafariLoginFrames.find(top: top, topOrigin: origin, frames: frames)
            if let same = found.sameOrigin, var listed = targets[.login], listed.tab == tab, listed.topOrigin == origin {
                listed.inFrame = true
                targets[.login] = listed
                chosenFrame = (same.origin, same.snapshot, dependencies.now())
            }
            frameChoices = found.otherOrigins
        } catch {
            logger.debug("Sign-in frames not read: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// "Fill in <host> frame": lists the logins saved for that frame's own origin (the app's
    /// URI rules decide), filled only into that frame.
    func chooseLoginFrame(_ frameOrigin: String) async {
        guard !busy, frameChoices.contains(frameOrigin), let tab, let topOrigin = origin else { return }
        let session = self.session
        busy = true
        defer { if session == self.session { busy = false } }
        let target = Target(tab: tab, kind: .login, topOrigin: topOrigin, frameOrigin: frameOrigin, confirmHTTP: false)
        do {
            try await verify(target)
            let reply = try await dependencies.app.request(request("summaries", target))
            try ensureLive(session)
            guard reply["status"]?.string == "ok" else { return appStatus(reply["status"]?.string) }
            let listed = (reply["items"]?.array ?? []).compactMap { Self.row($0, kind: .login, first: true) }.filter { $0.signIn == nil }
            kind = .login
            targets[.login] = target
            frameChoices = []
            rows = listed
            notice = Notice(text: listed.isEmpty
                            ? "No logins are saved for \(URLComponents(string: frameOrigin)?.host ?? frameOrigin)."
                            : "Logins for the sign-in frame from \(frameOrigin). Choose one to fill it there.", isError: false)
        } catch let error where session != self.session {
            logger.debug("Frame listing ended, the popover closed: \(String(describing: type(of: error)), privacy: .public)")
        } catch let problem as FillProblem {
            notice = Notice(text: problem.text, isError: true)
        } catch {
            appFailure(error)
        }
    }

    // MARK: - Passkeys

    /// Asks the app whether it holds a passkey for this site: a count and login names only.
    /// A failure only leaves the row out; the listing's own request reports the app's state.
    private func lookUpPasskeys(tab: SafariTabID, origin: String, live: () -> Bool) async {
        do {
            let reply = try await dependencies.app.request(SafariPasskeyLookup.request(origin: origin, tab: tab, privateWindow: isPrivate))
            guard live() else { return }
            if let found = SafariPasskeyLookup(reply: reply), found.count > 0 { passkeySignIn = found }
        } catch {
            logger.error("Passkey lookup failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// "Sign in with passkey": focuses the page's webauthn box or presses its passkey button,
    /// read afresh (the script names elements by its latest reading), then closes the popover
    /// so the system sheet has the page. Nothing is filled and no value leaves VaultPass.
    func signInWithPasskey() async {
        guard !busy, passkeySignIn != nil, let tab, let origin, origin.hasPrefix("https://") else { return }
        let session = self.session
        busy = true
        defer { if session == self.session { busy = false } }
        do {
            try await verify(Target(tab: tab, kind: .login, topOrigin: origin, frameOrigin: origin, confirmHTTP: false))
            let top = try await topSnapshot(tab: tab, origin: origin)
            try ensureLive(session)
            let pressed = try await SafariPasskeyPress.press(top, channel: dependencies.channel, tab: tab, origin: origin,
                                                             timeout: dependencies.replyTimeout)
            try ensureLive(session)
            guard pressed else { throw FillProblem(text: "This page no longer offers a passkey sign-in. Choose Refresh.") }
            dependencies.dismiss()
        } catch let error where session != self.session {
            logger.debug("Passkey sign-in ended, the popover closed: \(String(describing: type(of: error)), privacy: .public)")
        } catch let problem as FillProblem {
            notice = Notice(text: problem.text, isError: true)
        } catch {
            appFailure(error)
        }
    }

    // MARK: - Filling

    /// Messages for a fill: page origin check, one app request (which renews an old grant
    /// itself), one fill message; the page snapshot from opening is reused
    /// while fresh, since the script re-checks every element before writing.
    func choose(_ row: Row) async {
        // The row's current state decides, not the caller's copy: a used grant is never retried.
        if rowsAreProvisional {
            // Remembered rows carry no grant for this tab: fill once the fresh list is in.
            pendingChoice = (row.itemID, row.kind)
            return
        }
        guard !busy, let listed = targets[row.kind], let index = rows.firstIndex(where: { $0.id == row.id }), !rows[index].used else { return }
        let session = self.session
        busy = true
        defer { if session == self.session { busy = false } }
        let interval = signposter.beginInterval("fill")
        defer { signposter.endInterval("fill", interval) }
        // Each listed item is a one-use grant.
        rows[index].used = true
        do {
            if row.automatic != nil, let driver = dependencies.signIn {
                let result = await driver.start(itemID: row.itemID)
                try ensureLive(session)
                let started = result.active || ["clicked", "frame", "apple", "handover"].contains(result.code)
                // A refusal about the item itself falls back to the ordinary fill (it names the button).
                let fallback = ["reprompt", "hidden", "uri", "chain", "link"].contains(result.code)
                notice = Notice(text: result.text, isError: !started && !fallback)
                signInNotice = result.text
                if started { dependencies.dismiss(); return }
                // Nothing was sent for this row, so it can be chosen again.
                if result.code == "appBusy", let index = rows.firstIndex(where: { $0.id == row.id }) { rows[index].used = false }
                if !fallback { return }
            }
            var target = listed
            if target.kind == .card {
                let cached = cachedTop
                var top: SafariPageSnapshot
                if let cached { top = cached } else { top = try await readTop(target, session: session) }
                // A form rendered after the popover opened is not in the reused snapshot.
                if cached != nil, !Self.hasCardFields(top) { top = try await readTop(target, session: session) }
                if !Self.hasCardFields(top) { target = try await chooseFrame(target, top: top, session: session) }
            }
            if ![.login, .otp].contains(target.kind), [target.frameOrigin, target.topOrigin].contains(where: { $0.hasPrefix("http:") }) {
                let answer = await ask("This page is not encrypted (HTTP). Send details to \(target.frameOrigin) anyway?", ["Send over HTTP", "Cancel"])
                try ensureLive(session)
                guard answer == 0 else { throw FillProblem(text: "Not filled. Choose Refresh to pick again.") }
                target = Target(tab: target.tab, kind: target.kind, topOrigin: target.topOrigin, frameOrigin: target.frameOrigin, confirmHTTP: true)
            }
            if let secret = target.kind.sensitiveName {
                let question = "Fill the \(secret) from “\(row.title)” into \(target.frameOrigin)? The site can read it once filled."
                let answer = await ask(question, ["Fill \(secret)", "Cancel"])
                try ensureLive(session)
                guard answer == 0 else { throw FillProblem(text: "Not filled. Choose Refresh to pick again.") }
            }
            let reply: [String: SafariJSON]
            do {
                reply = try await askFill(for: row, target: target, session: session)
            } catch is AppBusy {
                // The request never ran, so nothing is repeated: ask once more, after all checks.
                notice = Notice(text: "VaultPass is busy. Trying again…", isError: false)
                reply = try await askFill(for: row, target: target, session: session)
            }
            notice = nil
            if reply["status"]?.string == "noMatch" {
                throw FillProblem(text: "“\(row.title)” no longer matches this page. Choose Refresh.")
            }
            guard reply["status"]?.string == "ok" else { return appStatus(reply["status"]?.string) }
            if let signIn = reply["signIn"]?.string {
                notice = Notice(text: signIn + ": choose that button on this page. On the sign-in page, VaultPass lists that account first.", isError: false)
                return
            }
            var values: [String: String] = [:]
            for (key, value) in reply["fields"]?.object ?? [:] { if let text = value.string { values[key] = text } }
            let sent = try await apply(values, target: target, session: session)
            // A private window leaves no trace in the shared last-used dates.
            if target.kind == .login && !isPrivate { dependencies.recordUse(row.itemID) }
            await afterLoginFill(itemID: row.itemID, target: target, sent: sent)
            try ensureLive(session)
            if reply["codeCopied"]?.bool == true {
                // VaultPass copied the login's verification code after filling: the user learns it
                // here, before the popover closes, or would not know the clipboard changed.
                notice = Notice(text: "Filled \(row.title). Verification code copied.", isError: false)
                announcement = "Verification code copied"
                try await Task.sleep(for: dependencies.copiedNoteDuration)
                try ensureLive(session)
            } else {
                notice = Notice(text: "Filled \(row.title).", isError: false)
            }
            dependencies.dismiss()
        } catch let error where session != self.session {
            logger.debug("Fill ended, the popover closed: \(String(describing: type(of: error)), privacy: .public)")
        } catch is AppBusy {
            // VaultPass never saw the grant, so the row can be chosen again.
            if let index = rows.firstIndex(where: { $0.id == row.id }) { rows[index].used = false }
            notice = Notice(text: Self.statusText("appBusy"), isError: true)
        } catch let problem as FillProblem {
            notice = Notice(text: problem.text, isError: true)
        } catch {
            appFailure(error)
        }
    }

    /// VaultPass answered "appBusy": it did not run the request and never will.
    private struct AppBusy: Error {}

    /// One fill request, with every check before it: Safari's current origin, then a live grant.
    /// Values received after the popover closed are dropped here, never written.
    private func askFill(for row: Row, target: Target, session: UInt64) async throws -> [String: SafariJSON] {
        try await verify(target)
        try ensureLive(session)
        // The listed grant, even when old or for another frame: the app renews it within this
        // request after matching the item to this target again (one round trip, not two).
        let requestID = rows.first(where: { $0.id == row.id })?.requestID ?? row.requestID
        var extra: [String: SafariJSON] = ["itemID": .string(row.itemID), "requestID": .string(requestID), "renew": .bool(true)]
        if target.kind.sensitiveName != nil { extra["confirmSensitive"] = .bool(true) }
        // The window's context now: the app refuses a login that context hides since the listing.
        extra.merge(Self.contextField(vaultContext)) { _, new in new }
        let reply = try await dependencies.app.request(request("fill", target, extra: extra))
        try ensureLive(session)
        if reply["status"]?.string == "appBusy" { throw AppBusy() }
        return reply
    }

    struct FillProblem: Error { let text: String }

    /// The top page as last read, while fresh.
    private var cachedTop: SafariPageSnapshot? {
        guard let page, dependencies.now() - page.at < Self.snapshotReuse else { return nil }
        return page.snapshot
    }

    /// Reads the top page now.
    private func readTop(_ target: Target, session: UInt64) async throws -> SafariPageSnapshot {
        page = nil
        let top = try await topSnapshot(tab: target.tab, origin: target.topOrigin)
        try ensureLive(session)
        page = (top, dependencies.now())
        return top
    }

    /// Plans against a snapshot of the target document and sends exactly that plan. A reused
    /// snapshot can be out of date: the form rendered later (nothing to fill), or the page was
    /// replaced ("stale" or "gone", answered before anything is written). Then the page is read
    /// and planned once more. A fill that wrote anything, or got no answer, is never repeated.
    @discardableResult
    private func apply(_ values: [String: String], target: Target, session: UInt64) async throws -> SentFill {
        if target.toFrame {
            // Into a frame: card values, or a login's user name and password, nothing else.
            let values = target.kind == .login ? SafariLoginFrames.values(values) : values
            guard !values.isEmpty, target.kind == .login || values.keys.allSatisfy({ $0.hasPrefix("cc-") }) else {
                throw FillProblem(text: "VaultPass fills only card fields and sign-in forms in embedded frames.")
            }
            // The frame validated moments ago: the fill names its document, so a frame that
            // navigated or was replaced since answers "gone" or "stale" before anything is
            // written, and then every frame is read and validated again below.
            if let chosen = chosenFrame, chosen.origin == target.frameOrigin, dependencies.now() - chosen.at < Self.snapshotReuse {
                chosenFrame = nil
                do {
                    return try await send(values, to: chosen.snapshot, target: target, session: session, rereads: true)
                } catch let stale as StaleSnapshot {
                    logger.debug("Reused frame snapshot: \(stale.status, privacy: .public); reading the frames again")
                }
            }
            let top = try await topSnapshot(tab: target.tab, origin: target.topOrigin)
            try ensureLive(session)
            let frames = try await frameSnapshots(tab: target.tab, origin: target.topOrigin, expected: top.frames.count + 1)
            try ensureLive(session)
            if target.kind == .login {
                // Exactly one sign-in frame of that origin, bound to its iframe: two would leave
                // unclear which form the user meant.
                let matching = SafariLoginFrames.candidates(top: top, topOrigin: target.topOrigin, frames: frames)
                    .filter { $0.origin == target.frameOrigin }
                guard matching.count == 1, let frame = matching.first else { throw FillProblem(text: "The sign-in frame changed. Choose Refresh.") }
                return try await send(values, to: frame.snapshot, target: target, session: session)
            }
            guard let frame = SafariCardFrames.candidates(top: top, topOrigin: target.topOrigin, frames: frames)
                .first(where: { $0.origin == target.frameOrigin }) else { throw FillProblem(text: "The payment frame changed. Choose Refresh.") }
            return try await send(values, to: frame.snapshot, target: target, session: session)
        }
        if let reused = cachedTop {
            do {
                return try await send(values, to: reused, target: target, session: session, rereads: true)
            } catch let stale as StaleSnapshot {
                logger.debug("Reused snapshot: \(stale.status, privacy: .public); reading the page again")
            }
        }
        let top = try await readTop(target, session: session)
        return try await send(values, to: top, target: target, session: session)
    }

    /// The fill that reached the page: its command and the reading it was planned against.
    private struct SentFill {
        let command: SafariFillCommand
        let snapshot: SafariPageSnapshot
    }

    private struct StaleSnapshot: Error { let status: String }
    /// A snapshot taken when the popover opened serves a fill this long.
    static let snapshotReuse: Duration = .seconds(10)

    /// `rereads`: the caller reads the page again when this snapshot turns out to be out of date.
    @discardableResult
    private func send(_ values: [String: String], to snapshot: SafariPageSnapshot, target: Target, session: UInt64,
                      rereads: Bool = false) async throws -> SentFill {
        let plan = await SafariPageAnalysis.makePlan(values: values, snapshot: snapshot)
        try ensureLive(session)
        switch plan {
        case .nothing where rereads: throw StaleSnapshot(status: "nothing to fill")
        case .nothing: throw FillProblem(text: "Nothing was filled: no visible matching fields here, or the page changed.")
        case .ambiguous:
            throw FillProblem(text: "This page’s ID box could mean more than one kind of number. VaultPass filled nothing; type the \(target.kind.sensitiveName ?? "number") yourself.")
        case .fill(let assignments):
            let command = SafariFillCommand(document: snapshot.document, sequence: snapshot.sequence, assignments: assignments)
            let reply = target.toFrame
                ? try await dependencies.channel.sendToDocument(SafariPageMessage.fill, command.payload, to: target.tab,
                                                                expectedOrigin: target.topOrigin, timeout: dependencies.replyTimeout)
                : try await dependencies.channel.send(SafariPageMessage.fill, command.payload, to: target.tab,
                                                      expectedOrigin: target.topOrigin, timeout: dependencies.replyTimeout)
            try ensureLive(session)
            let result = SafariCommandResult(json: reply)
            switch result?.status {
            case "ok":
                page = nil   // The page changed by our own writes.
                return SentFill(command: command, snapshot: snapshot)
            case "stale" where rereads, "gone" where rereads: throw StaleSnapshot(status: result?.status ?? "")
            case "changed" where result?.applied.isEmpty == false:
                // The page reacted to a write by changing a later target: VaultPass stopped there.
                throw FillProblem(text: "The page changed while VaultPass was filling it, so VaultPass stopped. Some fields may be filled; check them, then choose Refresh.")
            default: throw FillProblem(text: "The page changed before VaultPass could fill it. Choose Refresh.")
            }
        }
    }

    // MARK: - Inline menu

    /// The inline menu's last listing: the same one-use grants as popover rows, kept apart from
    /// the popover's own list, and named to the page only by position (`ref`) and `listing`.
    @ObservationIgnored private var inlineRows: [Row] = []
    @ObservationIgnored private var inlineTarget: Target?
    @ObservationIgnored private var inlinePrivate = false
    @ObservationIgnored private var inlineListing = 0
    @ObservationIgnored private var inlineBusy = false
    /// The row whose confirmation the menu shows now (`inlineConfirms`).
    @ObservationIgnored private var inlineAsked: InlineAsked?
    /// The listing is an e-mail box's (`inlineEmail`): an identity chosen there fills its e-mail
    /// address only, not the name, address and phone of every other field on the page.
    @ObservationIgnored private var inlineEmailOnly = false
    /// Rows of the last inline listing left out because they sign in through another account.
    @ObservationIgnored private var inlineSignInRows = 0
    /// The listing whose "Sign in with passkey" row the page may choose.
    @ObservationIgnored private var inlinePasskeyListing: Int?

    /// Kinds the inline menu lists and fills: everything but one-time codes, which the popover
    /// fills (an icon would cover the digits). Cards and document numbers are confirmed inside
    /// the menu by name first (`inlineConfirms`); a card form in a frame goes to the popover,
    /// which asks which frame.
    static let inlineKinds: Set<SafariFillKind> = Set(SafariFillKind.allCases).subtracting([.otp])
    static let inlineItems = 8
    /// "email": an e-mail box with no password next to it. It may be the first step of a
    /// sign-in or a form asking only for an address, so both logins and identities are listed.
    static let inlineEmail: [SafariFillKind] = [.login, .identity]

    /// Kinds whose inline fill waits for a second, separate choice that names what is sent:
    /// a misdirected click (a page that moved its own content under the pointer) then fills nothing.
    static func inlineConfirms(_ kind: SafariFillKind) -> Bool {
        kind == .card || kind.sensitiveName != nil
    }

    /// Answers one request of the inline menu (vaultpass-page.js "Inline menu") from the top page
    /// of `tab`, which `SafariInlineMenu` checked is the active tab and the sender.
    ///
    /// Security: the page sees item names and user names only (`title`, `subtitle`): never a
    /// password or another field value, which go into the page only through `vaultpass.fill`, as
    /// from the popover. Every fill uses a grant from the listing and the checks of the
    /// popover's fill (Safari's current origin, the app's grant, a plan on a fresh snapshot).
    /// Plain HTTP pages get no list: the popover asks before anything is sent there.
    func inline(_ request: [String: SafariJSON], tab: SafariTabID, enabled: Bool) async -> [String: SafariJSON] {
        let action = request["action"]?.string
        if action == "state" { return ["status": .string("ok"), "enabled": .bool(enabled)] }
        if action == "unlock" {
            guard enabled else { return ["status": .string("off")] }
            let status = request["openApp"]?.bool == true ? nil : await unlockStatus()
            if status != "ok" && status != "pending" { dependencies.openApp() }
            return ["status": .string(status == "ok" ? "ok" : "pending")]
        }
        guard enabled else { return ["status": .string("off")] }
        switch action {
        case "list":
            let name = request["kind"]?.string ?? ""
            if name == "email" { return await inlineList(Self.inlineEmail, tab: tab) }
            guard let kind = SafariFillKind(rawValue: name), Self.inlineKinds.contains(kind) else { return Self.inlineInvalid }
            return await inlineList([kind], tab: tab)
        case "fill":
            guard let ref = request["ref"]?.number, let listing = request["listing"]?.number else { return Self.inlineInvalid }
            return await inlineFill(ref: Int(exactly: ref) ?? -1, listing: Int(exactly: listing) ?? -1, tab: tab,
                                    confirmed: request["confirmed"]?.bool == true)
        case "generate":
            return await inlineGenerate(tab: tab)
        case "passkey":
            guard let listing = request["listing"]?.number else { return Self.inlineInvalid }
            return await inlinePasskey(listing: Int(exactly: listing) ?? -1, tab: tab)
        default:
            return Self.inlineInvalid
        }
    }

    private static let inlineInvalid: [String: SafariJSON] = ["status": .string("invalid")]

    /// ⌘\ in the page of `tab` (`SafariShortcut`): lists like the inline menu and fills the
    /// row the popover would preselect through the inline menu's checked fill. "choose" when
    /// that row is not clearly the one (or the page has no list: locked, HTTP, no match); the
    /// caller then opens the popover, so the keystroke always leads somewhere.
    func shortcut(tab: SafariTabID) async -> [String: SafariJSON] {
        let listed = await inlineList([.login], tab: tab)
        guard listed["status"]?.string == "ok", let listing = listed["listing"]?.number else { return ["status": .string("choose")] }
        let candidates = inlineRows.map { SafariShortcut.Candidate(sibling: $0.sibling, marked: $0.badge != nil) }
        guard case .fill(let ref) = SafariShortcut.decide(candidates, hiddenRows: inlineSignInRows) else { return ["status": .string("choose")] }
        return await inlineFill(ref: ref, listing: Int(listing), tab: tab)
    }

    /// The app request for a row action (`SafariRowActions`): the row's own listing grant and
    /// target, so the app checks it as for a fill. Nil for rows that cannot ask: not a login,
    /// kept from an earlier popover (their grants are gone), or listed for another tab.
    func rowActionRequest(_ row: Row, action: String, field: String) -> [String: SafariJSON]? {
        guard row.kind == .login, !rowsAreProvisional, let target = targets[.login], target.tab == tab,
              let current = rows.first(where: { $0.id == row.id }) else { return nil }
        // The window's current context, so a switch after listing narrows copy and reveal too.
        var extra: [String: SafariJSON] = ["itemID": .string(current.itemID), "requestID": .string(current.requestID),
                                           "field": .string(field)]
        extra.merge(Self.contextField(vaultContext)) { _, new in new }
        return request(action, target, extra: extra)
    }

    /// Row icons the app already holds in memory (`SafariIconStore.loader`). One request per
    /// row kind and per `SafariFillSession.maxIconItems` rows, each row named by its own
    /// listing grant and target as a row action names it, so the app checks the grants and
    /// the window's context. Rows that cannot ask (kept from an earlier popover, another tab)
    /// get no icon; a failed request costs only its own rows' icons, which keep the fallback.
    func icons(for itemIDs: [String]) async -> [String: SafariIconStore.Icons] {
        guard !rowsAreProvisional, let tab else { return [:] }
        let wanted = Set(itemIDs)
        var seen: Set<String> = []
        var byKind: [SafariFillKind: [Row]] = [:]
        for row in rows where wanted.contains(row.itemID) {
            // An identity listed for two kinds needs one icon only.
            guard seen.insert(row.itemID).inserted else { continue }
            byKind[row.kind, default: []].append(row)
        }
        var answer: [String: SafariIconStore.Icons] = [:]
        for kind in SafariFillKind.allCases {
            guard let listed = byKind[kind], let target = targets[kind], target.tab == tab else { continue }
            for start in stride(from: 0, to: listed.count, by: SafariFillSession.maxIconItems) {
                let chunk = listed[start..<min(start + SafariFillSession.maxIconItems, listed.count)]
                var extra: [String: SafariJSON] = ["itemIDs": .array(chunk.map { .string($0.itemID) }),
                                                   "requestIDs": .array(chunk.map { .string($0.requestID) })]
                extra.merge(Self.contextField(vaultContext)) { _, new in new }
                let message = request("icons", target, extra: extra)
                do {
                    let reply = try await dependencies.app.request(message)
                    guard reply["status"]?.string == "ok", let icons = reply["icons"]?.object else {
                        logger.info("Row icons not given: \(reply["status"]?.string ?? "no status", privacy: .public)")
                        continue
                    }
                    for row in chunk {
                        guard let entry = icons[row.itemID]?.object else { continue }
                        answer[row.itemID] = SafariIconStore.Icons(custom: Self.iconBytes(entry["custom"]),
                                                                   favicon: Self.iconBytes(entry["favicon"]))
                    }
                } catch {
                    logger.error("Row icons not loaded: \(String(describing: type(of: error)), privacy: .public)")
                }
            }
        }
        return answer
    }

    /// One icon of the app's answer: base64 of at most 64 KB (the store checks the bytes again).
    private static func iconBytes(_ value: SafariJSON?) -> Data? {
        guard let text = value?.string, text.utf8.count <= 87_384 else { return nil }
        return Data(base64Encoded: text)
    }

    private static func inlineProblem(_ text: String) -> [String: SafariJSON] {
        ["status": .string("failed"), "text": .string(text)]
    }

    /// At most `inlineItems` rows, each listed kind keeping a share (`inlineReserved`) so that
    /// many logins cannot push every identity out of an e-mail box's list.
    static func inlineShare<T>(_ byKind: [[T]]) -> [T] {
        guard byKind.count > 1 else { return Array((byKind.first ?? []).prefix(inlineItems)) }
        let later = byKind.dropFirst().reduce(0) { $0 + min($1.count, inlineReserved) }
        var rows = Array(byKind[0].prefix(inlineItems - later))
        for list in byKind.dropFirst() { rows += list.prefix(inlineItems - rows.count) }
        return rows
    }
    static let inlineReserved = 3

    private struct InlineAsked: Equatable {
        let listing: Int
        let ref: Int
    }

    /// The confirmation the menu shows for `row`: what is sent, from which item, to which site.
    private static func inlineQuestion(row: Row, kind: SafariFillKind, origin: String) -> [String: SafariJSON] {
        let host = URL(string: origin)?.host() ?? origin
        let what = kind.sensitiveName ?? "card"
        let text = kind == .card
            ? "Fill the card “\(row.title)” into \(host)? The site can read the card number once filled."
            : "Fill the \(what) from “\(row.title)” into \(host)? The site can read it once filled."
        return ["status": .string("confirm"), "text": .string(text), "button": .string(kind == .card ? "Fill card" : "Fill \(what)")]
    }

    private static let inlineHTTP = "This page is not encrypted (HTTP). Use VaultPass’s toolbar button to fill it."

    /// Lists `kinds` in that order, each through its own listing grant, at most `inlineItems` rows in all.
    private func inlineList(_ kinds: [SafariFillKind], tab: SafariTabID) async -> [String: SafariJSON] {
        guard let first = kinds.first else { return Self.inlineInvalid }
        guard let info = await dependencies.channel.info(of: tab), let origin = info.origin else { return Self.inlineProblem("VaultPass cannot read this page.") }
        guard origin.hasPrefix("https:") else { return Self.inlineProblem(Self.inlineHTTP) }
        // In parallel with the list: whether the page offers its own passkey sign-in.
        async let reading = kinds.contains(.login) ? passkeyReading(tab: tab, origin: origin) : false
        var listed: [Row] = []
        var byKind: [[Row]] = []
        let resolved = await resolveContext(tab: tab, origin: origin)
        for kind in kinds {
            let target = Target(tab: tab, kind: kind, topOrigin: origin, frameOrigin: origin, confirmHTTP: false)
            let reply: [String: SafariJSON]
            do {
                reply = try await dependencies.app.request(request("summaries", target, extra: Self.contextField(resolved.resolution),
                                                                   privateWindow: info.isPrivate))
            } catch {
                _ = await reading
                logger.error("Inline list failed: \(String(describing: type(of: error)), privacy: .public)")
                return ["status": .string("unavailable")]
            }
            switch reply["status"]?.string ?? "" {
            case "ok": break
            case "locked":
                _ = await reading
                return ["status": .string("locked")]
            case let status:
                _ = await reading
                return ["status": .string("unavailable"), "text": .string(Self.statusText(status))]
            }
            let rows = (reply["items"]?.array ?? []).compactMap { Self.row($0, kind: kind, first: true) }
            listed += rows
            // "Sign in with" rows press a button on the page, which the popover explains first.
            byKind.append(rows.filter { $0.signIn == nil })
        }
        let offersPasskey = await reading
        inlineSignInRows = listed.count - byKind.reduce(0) { $0 + $1.count }
        inlineRows = Self.inlineShare(byKind)
        inlineEmailOnly = kinds.count > 1
        // The listing's page; each row fills as its own kind (`inlineFill`).
        inlineTarget = Target(tab: tab, kind: first, topOrigin: origin, frameOrigin: origin, confirmHTTP: false)
        inlineAsked = nil
        inlinePrivate = info.isPrivate
        inlineListing &+= 1
        inlinePasskeyListing = nil
        let items: [SafariJSON] = inlineRows.enumerated().map { index, row in
            var fields: [String: SafariJSON] = ["ref": .number(Double(index)), "title": .string(row.title), "subtitle": .string(row.subtitle ?? "")]
            for (key, value) in dependencies.inlineRowFields(row) where ["icon", "monogram", "color"].contains(key) {
                fields[key] = .string(value)
            }
            return .object(fields)
        }
        var answer: [String: SafariJSON] = ["status": .string("ok"), "listing": .number(Double(inlineListing)), "items": .array(items)]
        // Decide before truncation. Never bypass a provider, sibling or passkey choice.
        if kinds == [.login], listed.count == 1, let only = listed.first,
           !only.sibling, only.signIn == nil, !only.passkey, !offersPasskey {
            answer["single"] = .bool(true)
        }
        if offersPasskey, let found = await inlinePasskeys(tab: tab, origin: origin, privateWindow: info.isPrivate) {
            // The top row; choosing it sends {action: "passkey", listing}.
            inlinePasskeyListing = inlineListing
            answer["passkey"] = .object(["title": .string("Sign in with passkey"), "subtitle": .string(found.subtitle ?? "")])
        }
        return answer
    }

    private func inlineFill(ref: Int, listing: Int, tab: SafariTabID, confirmed: Bool = false) async -> [String: SafariJSON] {
        guard !inlineBusy, listing == inlineListing, inlineRows.indices.contains(ref), let listed = inlineTarget, listed.tab == tab,
              !inlineRows[ref].used else { return Self.inlineProblem("This list is out of date. Open it again.") }
        let row = inlineRows[ref]
        let target = Target(tab: listed.tab, kind: row.kind, topOrigin: listed.topOrigin, frameOrigin: listed.frameOrigin, confirmHTTP: false)
        if Self.inlineConfirms(row.kind) {
            // Only a confirmation this menu showed for this row counts; anything else shows it (again).
            let asked = InlineAsked(listing: listing, ref: ref)
            guard confirmed, inlineAsked == asked else {
                inlineAsked = asked
                return Self.inlineQuestion(row: row, kind: row.kind, origin: target.topOrigin)
            }
            inlineAsked = nil
        }
        inlineBusy = true
        defer { inlineBusy = false }
        // One grant, one fill, as in the popover.
        inlineRows[ref].used = true
        do {
            try await verify(target)
            var extra: [String: SafariJSON] = ["itemID": .string(row.itemID), "requestID": .string(row.requestID), "renew": .bool(true)]
            if target.kind.sensitiveName != nil { extra["confirmSensitive"] = .bool(true) }
            // The tab window's context now, not the listing's: a later switch is honoured.
            let resolved = await resolveContext(tab: tab, origin: target.topOrigin)
            extra.merge(Self.contextField(resolved.resolution)) { _, new in new }
            let reply = try await dependencies.app.request(request("fill", target, extra: extra, privateWindow: inlinePrivate))
            switch reply["status"]?.string ?? "" {
            case "ok": break
            case "locked": return ["status": .string("locked")]
            case "noMatch": return Self.inlineProblem("“\(row.title)” no longer matches this page.")
            case let status: return Self.inlineProblem(Self.statusText(status))
            }
            if reply["signIn"] != nil { return Self.inlineProblem("This login signs in through another account. Use VaultPass’s toolbar button.") }
            var values: [String: String] = [:]
            for (key, value) in reply["fields"]?.object ?? [:] { if let text = value.string { values[key] = text } }
            if inlineEmailOnly && row.kind == .identity {
                values = values.filter { $0.key == "email" }
                if values.isEmpty { return Self.inlineProblem("“\(row.title)” has no e-mail address.") }
            }
            // A fresh reading: the page changed at least by the focus that opened the menu.
            let top = try await topSnapshot(tab: target.tab, origin: target.topOrigin)
            // Card fields in a frame: the popover asks which frame; the menu fills the top page only.
            if target.kind == .card && !Self.hasCardFields(top) {
                throw FillProblem(text: "This card form is in an embedded frame. Use VaultPass’s toolbar button to fill it.")
            }
            let sent = try await send(values, to: top, target: target, session: session)
            if target.kind == .login && !inlinePrivate { dependencies.recordUse(row.itemID) }
            await afterLoginFill(itemID: row.itemID, target: target, sent: sent)
            // The page shows "Verification code copied" for a moment; no code goes there.
            return ["status": .string("ok"), "codeCopied": .bool(reply["codeCopied"]?.bool == true)]
        } catch let problem as FillProblem {
            return Self.inlineProblem(problem.text)
        } catch {
            logger.error("Inline fill failed: \(String(describing: type(of: error)), privacy: .public)")
            return Self.inlineProblem("VaultPass could not fill this page. Use VaultPass’s toolbar button.")
        }
    }

    /// Whether the top page offers a passkey sign-in; a page that cannot be read offers none.
    private func passkeyReading(tab: SafariTabID, origin: String) async -> Bool {
        do {
            return try await topSnapshot(tab: tab, origin: origin).passkey != nil
        } catch {
            logger.debug("Inline passkey reading failed: \(String(describing: type(of: error)), privacy: .public)")
            return false
        }
    }

    private func inlinePasskeys(tab: SafariTabID, origin: String, privateWindow: Bool) async -> SafariPasskeyLookup? {
        do {
            let reply = try await dependencies.app.request(SafariPasskeyLookup.request(origin: origin, tab: tab, privateWindow: privateWindow))
            return SafariPasskeyLookup(reply: reply).flatMap { $0.count > 0 ? $0 : nil }
        } catch {
            // Only the row is left out; the list itself was answered.
            logger.error("Inline passkey lookup failed: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }

    /// The inline menu's "Sign in with passkey": the listing that offered it, the same tab and
    /// origin, a fresh reading, then `vaultpass.passkey`. No value goes to the page.
    private func inlinePasskey(listing: Int, tab: SafariTabID) async -> [String: SafariJSON] {
        guard !inlineBusy, listing == inlineListing, inlinePasskeyListing == listing, let target = inlineTarget, target.tab == tab else {
            return Self.inlineProblem("This list is out of date. Open it again.")
        }
        inlineBusy = true
        defer { inlineBusy = false }
        // One start per listing, as one grant per row.
        inlinePasskeyListing = nil
        do {
            try await verify(target)
            let top = try await topSnapshot(tab: tab, origin: target.topOrigin)
            guard try await SafariPasskeyPress.press(top, channel: dependencies.channel, tab: tab, origin: target.topOrigin,
                                                     timeout: dependencies.replyTimeout) else {
                return Self.inlineProblem("This page no longer offers a passkey sign-in.")
            }
            return ["status": .string("ok")]
        } catch let problem as FillProblem {
            return Self.inlineProblem(problem.text)
        } catch {
            logger.error("Inline passkey sign-in failed: \(String(describing: type(of: error)), privacy: .public)")
            return Self.inlineProblem("VaultPass could not start the passkey sign-in. Use the page’s own passkey button.")
        }
    }

    /// The popover's Generate Password, started from the page: the app's generator under the
    /// account's policy, both new-password boxes filled, then VaultPass's Save Login window.
    private func inlineGenerate(tab: SafariTabID) async -> [String: SafariJSON] {
        guard !busy, await dependencies.channel.activeTab() == tab else { return Self.inlineProblem("VaultPass is busy. Try again in a moment.") }
        // Plain HTTP would make the popover ask first, and the popover is closed.
        guard let origin = await dependencies.channel.info(of: tab)?.origin, origin.hasPrefix("https:") else {
            return Self.inlineProblem(Self.inlineHTTP)
        }
        notice = nil
        await generatePassword()
        if let notice, notice.isError { return Self.inlineProblem(notice.text) }
        return ["status": .string("ok")]
    }

    // MARK: - Save Login and Generate Password

    func saveLogin() async {
        guard !busy else { return }
        let session = self.session
        busy = true
        defer { if session == self.session { busy = false } }
        do {
            let picked = try await loginTarget()
            try ensureLive(session)
            guard let base = picked else { return }
            let snapshot = try await topSnapshot(tab: base.tab, origin: base.topOrigin)
            try ensureLive(session)
            guard let read = SafariPageAnalysis.loginRead(snapshot) else {
                throw FillProblem(text: "Type your username and password into the page first, then choose Save Login.")
            }
            let command = SafariReadLoginCommand(document: snapshot.document, sequence: snapshot.sequence, elements: read.elements)
            let reply = try await dependencies.channel.send(SafariPageMessage.readLogin, command.payload, to: base.tab,
                                                            expectedOrigin: base.topOrigin, timeout: dependencies.replyTimeout)
            // Typed values read after the popover closed are dropped, never sent.
            try ensureLive(session)
            guard let result = SafariCommandResult(json: reply), result.status == "ok" else { throw FillProblem(text: "The page changed. Choose Save Login again.") }
            switch read.evaluate(result.values) {
            case .failure(.empty): throw FillProblem(text: "Type your username and password into the page first, then choose Save Login.")
            case .failure(.mismatch): throw FillProblem(text: "The new password and its confirmation differ on this page. Correct them, then choose Save Login.")
            case .failure(.tooLong): throw FillProblem(text: "This username or password is too long for VaultPass to save.")
            case .success(let login):
                try await verify(base)
                try ensureLive(session)
                let answer = try await dependencies.app.request(request("save", base, extra: ["username": .string(login.username), "password": .string(login.password)]))
                try ensureLive(session)
                try saved(answer)
                notice = Notice(text: "Check VaultPass’s Save Login window: nothing is saved until you confirm there.", isError: false)
                dependencies.dismiss()
            }
        } catch let error where session != self.session {
            logger.debug("Save Login ended, the popover closed: \(String(describing: type(of: error)), privacy: .public)")
        } catch SafariFillError.noAnswer {
            notice = Notice(text: "VaultPass did not answer in time. If its Save Login window is not open, choose Save Login again.", isError: true)
        } catch let problem as FillProblem {
            notice = Notice(text: problem.text, isError: true)
        } catch {
            appFailure(error)
        }
    }

    func generatePassword() async {
        guard !busy else { return }
        let session = self.session
        busy = true
        defer { if session == self.session { busy = false } }
        do {
            let picked = try await loginTarget()
            try ensureLive(session)
            guard let base = picked else { return }
            let before = try await topSnapshot(tab: base.tab, origin: base.topOrigin)
            try ensureLive(session)
            let info = SafariPageAnalysis.signupInfo(before)
            var limits: [String: SafariJSON] = [:]
            if let rules = info?.rules { limits["rules"] = .string(rules) }
            if let min = info?.minLength { limits["minLength"] = .number(Double(min)) }
            if let max = info?.maxLength { limits["maxLength"] = .number(Double(max)) }
            let generated = try await dependencies.app.request(request("generate", base, extra: limits))
            guard generated["status"]?.string == "ok", let token = generated["saveToken"]?.string,
                  let password = generated["password"]?.string else {
                try ensureLive(session)
                return appStatus(generated["status"]?.string)
            }
            var username = ""
            var filled = false
            var fillProblem: String?
            do {
                // Closed meanwhile: nothing is written into the page, but the password still
                // reaches VaultPass's save sheet below, so it is not lost.
                try ensureLive(session)
                let snapshot = try await topSnapshot(tab: base.tab, origin: base.topOrigin)
                try ensureLive(session)
                if let plan = SafariPageAnalysis.newPasswordPlan(password, snapshot: snapshot) {
                    let command = SafariFillCommand(document: snapshot.document, sequence: snapshot.sequence, assignments: plan.assignments)
                    let reply = try await dependencies.channel.send(SafariPageMessage.fill, command.payload, to: base.tab,
                                                                    expectedOrigin: base.topOrigin, timeout: dependencies.replyTimeout)
                    filled = SafariCommandResult(json: reply)?.status == "ok"
                    if filled, let user = plan.user, user.hasValue, session == self.session {
                        let read = SafariReadLoginCommand(document: snapshot.document, sequence: snapshot.sequence, elements: [user.element])
                        let values = try await dependencies.channel.send(SafariPageMessage.readLogin, read.payload, to: base.tab,
                                                                         expectedOrigin: base.topOrigin, timeout: dependencies.replyTimeout)
                        username = SafariCommandResult(json: values)?.values.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    }
                }
            } catch {
                // VaultPass still opens the save sheet with this password; say why the page is empty.
                fillProblem = "The page changed while VaultPass filled it."
                logger.error("Generated password not filled: \(String(describing: type(of: error)), privacy: .public)")
            }
            // Whatever happened on the page, the generated password must reach the save sheet:
            // a task of its own, so closing the popover does not cancel this request.
            let app = dependencies.app
            let message = request("save", base, extra: ["saveToken": .string(token), "username": .string(String(username.prefix(SafariSavePolicy.maxUsername)))])
            let answer: [String: SafariJSON]
            do { answer = try await Task { try await app.request(message) }.value } catch SafariFillError.noAnswer {
                answer = ["status": .string("appBusy")]
            }
            try ensureLive(session)
            if answer["status"]?.string == "locked" {
                throw FillProblem(text: filled ? "The page has the new password but VaultPass locked and did not keep it. Unlock VaultPass, then generate a new one."
                                               : Self.statusText("locked"))
            }
            guard answer["status"]?.string == "ok" else {
                let status = answer["status"]?.string
                let reason = status == "appBusy" ? "VaultPass is busy." : Self.statusText(status)
                throw FillProblem(text: reason + " VaultPass keeps the generated password for 5 minutes and opens its Save Login window as soon as it can.")
            }
            notice = Notice(text: filled ? "Filled a new password. Save it in VaultPass’s Save Login window, then submit the page."
                                         : [fillProblem, "No new-password box could take it. Save it in VaultPass’s window, where you can copy it."].compactMap { $0 }.joined(separator: " "),
                            isError: !filled)
            if filled { dependencies.dismiss() }
        } catch let error where session != self.session {
            logger.debug("Generate Password ended, the popover closed: \(String(describing: type(of: error)), privacy: .public)")
        } catch let problem as FillProblem {
            notice = Notice(text: problem.text, isError: true)
        } catch {
            appFailure(error)
        }
    }

    /// Top frame of an http(s) page; HTTP asks first (the save sheet warns again).
    private func loginTarget() async throws -> Target? {
        guard let tab = await dependencies.channel.activeTab(), let info = await dependencies.channel.info(of: tab), let origin = info.origin else {
            throw FillProblem(text: "Open a web page first.")
        }
        isPrivate = info.isPrivate
        var confirmHTTP = false
        if origin.hasPrefix("http:") {
            if Self.insecure(origin) {
                guard await ask("This page is not encrypted (HTTP). Others on the network can see what is sent. Continue?", ["Continue over HTTP", "Cancel"]) == 0 else {
                    notice = Notice(text: "Cancelled. Nothing was read.", isError: false)
                    return nil
                }
            }
            confirmHTTP = true
        }
        return Target(tab: tab, kind: .login, topOrigin: origin, frameOrigin: origin, confirmHTTP: confirmHTTP)
    }

    private func saved(_ answer: [String: SafariJSON]) throws {
        guard answer["status"]?.string == "ok" else { throw FillProblem(text: Self.statusText(answer["status"]?.string)) }
    }

    // MARK: - Shared

    /// Safari, not the page, must still report the same origin before values go anywhere.
    private func verify(_ target: Target) async throws {
        guard let info = await dependencies.channel.info(of: target.tab), info.origin == target.topOrigin else {
            throw FillProblem(text: "The page changed. Choose Refresh.")
        }
    }

    private func topSnapshot(tab: SafariTabID, origin: String, controls: Bool = false) async throws -> SafariPageSnapshot {
        let reply = try await dependencies.channel.send(SafariPageMessage.snapshot, SafariSnapshotRequest(controls: controls).payload,
                                                        to: tab, expectedOrigin: origin, timeout: dependencies.replyTimeout)
        guard let object = reply["snapshot"]?.object, let snapshot = await SafariPageSnapshot.decode(object),
              snapshot.isTop, snapshot.scriptOrigin == origin else { throw SafariPageChannelError.malformedReply }
        return snapshot
    }

    private func frameSnapshots(tab: SafariTabID, origin: String, expected: Int) async throws -> [SafariPageSnapshot] {
        let replies = try await dependencies.channel.broadcast(SafariPageMessage.snapshot, SafariSnapshotRequest().payload, to: tab,
                                                               expectedOrigin: origin, window: dependencies.frameWindow, expected: expected)
        // Decoded away from the main actor (`SafariPageSnapshot.decode`): a frame's snapshot can
        // hold tens of thousands of values, and the popover must not stutter while they parse.
        var snapshots: [SafariPageSnapshot] = []
        for reply in replies {
            if let json = reply["snapshot"]?.object, let snapshot = await SafariPageSnapshot.decode(json), !snapshot.isTop {
                snapshots.append(snapshot)
            }
        }
        return snapshots
    }

    static func insecure(_ origin: String) -> Bool {
        guard let parts = URLComponents(string: origin), parts.scheme == "http" else { return false }
        return !["localhost", "127.0.0.1", "[::1]", "::1"].contains(parts.host ?? "")
    }

    static func statusText(_ status: String?) -> String {
        switch status {
        case "locked": "VaultPass is locked, so nothing was kept. Unlock VaultPass, then try again."
        case "unavailable": "VaultPass is not running. Open it and unlock your vault."
        case "untrusted": "VaultPass could not be verified. Install VaultPass and its Safari extension from the same signed build."
        case "readOnly": "VaultPass is offline and read-only. Nothing was saved. Connect, sync and try again."
        case "unsatisfiable": "VaultPass cannot make a password that meets this page’s rules. Nothing was filled."
        case "appBusy": "VaultPass is busy, so nothing was done. Try again in a moment."
        case "noAnswer": "VaultPass did not answer in time, so nothing was filled. Choose Refresh, then try again."
        case "busy": "Several Save Login windows are waiting in VaultPass. Finish those, then try again."
        default: "VaultPass refused the request. Choose Refresh; if it repeats, reload the page."
        }
    }

    private func appStatus(_ status: String?) {
        switch status {
        case "locked": phase = .locked; scheduleRetry()
        case "unavailable": phase = dependencies.bridgeProblem() ? .bridgeFailed : .notRunning; scheduleRetry()
        case "untrusted": phase = .untrusted
        // While listing: say so and ask again. An action on a shown list only gets a notice.
        case "appBusy" where listingPhase, "noAnswer" where listingPhase: phase = .busy; scheduleRetry()
        default: notice = Notice(text: Self.statusText(status), isError: true); if listingPhase { phase = .ready }
        }
    }

    private var listingPhase: Bool { isListing || phase == .loading || phase == .busy }

    private func appFailure(_ error: any Error) {
        switch error {
        case SafariFillError.unavailable: appStatus("unavailable")
        case SafariFillError.untrusted: appStatus("untrusted")
        case SafariFillError.invalid: appStatus("rejected")
        case let channel as SafariPageChannelError:
            notice = Notice(text: channel == .noAccess ? "VaultPass has no access to this website." : "The page changed. Choose Refresh.", isError: true)
            if listingPhase { phase = .ready }
        case SafariFillError.noAnswer: appStatus("noAnswer")
        default:
            logger.error("App request failed: \(String(describing: type(of: error)), privacy: .public)")
            appStatus("rejected")
        }
    }

    /// While the popover stays open, wait for VaultPass to start, unlock or catch up.
    private func scheduleRetry() {
        let now = ContinuousClock.now
        if retryUntil == nil { retryUntil = now + dependencies.retryLimit }
        guard let until = retryUntil, now < until else { retryUntil = nil; return }
        let interval = waitingForUnlock ? min(dependencies.retryInterval, .milliseconds(600)) : dependencies.retryInterval
        retry?.cancel()
        retry = Task { [weak self] in
            do { try await Task.sleep(for: interval) } catch { return }   // Cancelled: closed or refreshed.
            guard let self, !Task.isCancelled else { return }
            // No longer the waiting retry: the listing it starts must not cancel this very task.
            self.retry = nil
            await self.refresh()
        }
    }

    private func unlockStatus() async -> String? {
        let reply = try? await dependencies.app.request(["action": .string("requestUnlock")])
        return reply?["status"]?.string
    }

    func requestUnlock(automatic: Bool = false) async {
        guard isShown, phase == .locked, !waitingForUnlock else { return }
        waitingForUnlock = true
        unlockWait = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            self?.endUnlockWait()
        }
        let current = session
        let status = await unlockStatus()
        guard !Task.isCancelled, current == session, isShown, phase == .locked else { return }
        if status != "pending" && status != "ok" {
            if automatic { endUnlockWait(); return }
            dependencies.openApp()
        }
        // A user action starts a new retry window even after the original one expired.
        retryUntil = ContinuousClock.now + dependencies.retryLimit
        await refresh()
    }

    func openVaultPass() {
        dependencies.openApp()
        retryUntil = ContinuousClock.now + dependencies.retryLimit
        scheduleRetry()
    }

    func openExtensionSettings() async {
        guard isShown, phase == .noAccess, !busy else { return }
        let current = session
        busy = true
        notice = nil
        defer { if current == session { busy = false } }
        // Only retry a missing connection. A lost reply may mean Safari already opened.
        for attempt in 0...8 {
            guard current == session, isShown, phase == .noAccess, !Task.isCancelled else { return }
            do {
                let reply = try await dependencies.app.request(["action": .string("openExtensionSettings")])
                guard current == session, isShown, phase == .noAccess, !Task.isCancelled else { return }
                if reply["status"]?.string == "ok" {
                    dependencies.dismiss()
                    return
                }
                break
            } catch SafariFillError.unavailable {
                if attempt == 0 {
                    guard await dependencies.launchSettingsHost() else { break }
                }
                try? await Task.sleep(for: .milliseconds(250))
            } catch { break }
        }
        guard current == session, isShown, phase == .noAccess, !Task.isCancelled else { return }
        let text = "Couldn’t open settings. Go to Safari → Settings → Extensions and select VaultPass Safari AutoFill."
        notice = Notice(text: text, isError: true)
        announcement = text
    }

    /// "Reload Page" in the reload-required state. That page has no VaultPass script (it was open
    /// before access was granted), so no message can reach it; Safari's own reload can, and the
    /// script loads with the new page. The popover then closes: its contents describe the old
    /// page. A failure stays in the popover so the user knows to reload by hand.
    func reloadPage() async {
        let session = self.session
        do {
            guard let tab else { throw SafariPageChannelError.noPage }
            try await dependencies.channel.reload(tab)
            guard session == self.session else { return }
            dependencies.dismiss()
        } catch {
            // Only the error's type: nothing about the page goes to the log.
            logger.error("Page reload failed: \(String(describing: type(of: error)), privacy: .public)")
            guard session == self.session else { return }
            notice = Notice(text: "Safari couldn’t reload this page. Reload it yourself (Command-R), then open VaultPass again.", isError: true)
        }
    }

    // MARK: - Questions

    private func ask(_ message: String, _ choices: [String]) async -> Int? {
        answer(nil)
        return await withCheckedContinuation { continuation in
            promptAnswer = continuation
            prompt = Prompt(message: message, choices: choices)
        }
    }

    /// The user's choice by index; nil cancels.
    func answer(_ index: Int?) {
        guard let continuation = promptAnswer else { prompt = nil; return }
        promptAnswer = nil
        let choices = prompt?.choices.count ?? 0
        prompt = nil
        continuation.resume(returning: index.flatMap { $0 >= 0 && $0 < choices ? $0 : nil })
    }
}

extension SafariPopoverModel.Row {
    /// What a search looks at: title, user name or detail, provider, saved hosts and tags.
    nonisolated var searchTexts: [String] { [title, subtitle ?? "", signIn ?? "", savedHost ?? ""] + keywords }
}

/// The popover's search: every word must occur somewhere in a row. Uses the app search's own
/// folding, so case, accents, width, kana and Korean initial consonants ("ㄱㅁ" finds "국민")
/// behave the same in both.
nonisolated struct SafariRowFilter: Sendable {
    private nonisolated struct Word: Sendable {
        let bytes: [UInt8]
        let initials: [UInt8]?
        /// Full syllables of the word, which must match exactly even in an initials search.
        let syllables: [Range<Int>]
    }
    private let words: [Word]

    /// Nil when there is nothing to search for.
    init?(_ text: String) {
        words = SearchFolding.fold(String(text.prefix(512))).split(separator: " ").map { part in
            let bytes = Array(part.utf8)
            guard SearchFolding.containsInitialConsonant(String(part)) else { return Word(bytes: bytes, initials: nil, syllables: []) }
            return Word(bytes: bytes, initials: SearchFolding.initialConsonantProjection(bytes) ?? bytes,
                        syllables: SearchFolding.syllableRanges(bytes))
        }
        if words.isEmpty { return nil }
    }

    /// A row's search text, folded once. Folding (case, accents, width, kana) is the costly
    /// part of a search; the rows do not change while the user types.
    nonisolated struct Haystack: Sendable, Equatable {
        let folded: [UInt8]
        /// `folded` projected to Korean initial consonants, for an initials search ("ㄱㅁ");
        /// nil when there is no projection, and `folded` is searched instead.
        let initials: [UInt8]?

        init(_ texts: [String]) {
            // The separator never occurs in folded text, so no word matches across two fields.
            var folded: [UInt8] = []
            for text in texts where !text.isEmpty {
                folded += SearchFolding.foldedBytes(text)
                folded.append(SearchFolding.fieldSeparator)
            }
            self.folded = folded
            initials = SearchFolding.initialConsonantProjection(folded)
        }
    }

    func matching(_ rows: [(id: String, haystack: Haystack)]) -> Set<String> {
        var found: Set<String> = []
        for row in rows {
            if Task.isCancelled { break }
            if matches(row.haystack) { found.insert(row.id) }
        }
        return found
    }

    func matches(_ texts: [String]) -> Bool { matches(Haystack(texts)) }

    func matches(_ haystack: Haystack) -> Bool {
        let initials = haystack.initials ?? haystack.folded
        return words.allSatisfy { contains($0, folded: haystack.folded, initials: initials) }
    }

    private func contains(_ word: Word, folded: [UInt8], initials: [UInt8]) -> Bool {
        guard let needle = word.initials else { return SearchFolding.find(word.bytes, in: folded) != nil }
        var from = 0
        while let offset = SearchFolding.find(needle, in: initials, from: from) {
            if word.syllables.allSatisfy({ range in
                folded[(offset + range.lowerBound)..<(offset + range.upperBound)].elementsEqual(word.bytes[range])
            }) { return true }
            from = offset + 1
        }
        return false
    }
}
