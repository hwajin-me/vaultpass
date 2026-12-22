import Combine
import Foundation
import os.log

// MARK: - Inputs

/// What Security Check may do with the vault right now.
nonisolated enum SecurityCheckAccess: Equatable, Sendable {
    case online
    /// Read-only cached vault; local checks still work on the last synced copy.
    case offline
    case locked

    init(isLocked: Bool = false, mode: VaultAccessMode) {
        if isLocked { self = .locked } else { self = mode == .online ? .online : .offline }
    }
}

/// Plain inputs, so wiring stays a few lines.
nonisolated struct SecurityCheckDependencies: Sendable {
    /// All vault items (trash included or not; trashed items are ignored).
    let items: @Sendable () async throws -> [VaultItem]
    /// Organization collections, used for "hide passwords" permissions. Empty is safe: the
    /// server's own per-item flag still applies.
    var collections: @Sendable () async throws -> [OrgCollection] = { [] }
    /// Nil hides the breach check (for example in tests or a build without network access).
    var breachCheck: (any CheckBreachedPasswordsUseCase)?
    /// Where dismissed findings are kept; the demo has a store of its own.
    /// `UserDefaults` is documented as thread-safe but not marked Sendable.
    nonisolated(unsafe) let defaults: UserDefaults

    init(items: @escaping @Sendable () async throws -> [VaultItem],
         collections: @escaping @Sendable () async throws -> [OrgCollection] = { [] },
         breachCheck: (any CheckBreachedPasswordsUseCase)? = nil,
         defaults: UserDefaults = AppDefaults.store) {
        self.defaults = defaults
        self.items = items
        self.collections = collections
        self.breachCheck = breachCheck
    }
}

// MARK: - View model

/// Drives Security Check: runs the on-device analysis off the main actor, runs the optional
/// breach check on request, and applies the user's ignore choices.
///
/// Security (Constitution §III):
/// - Published state holds item IDs, names, categories and dates only; never a password.
///   Passwords are read inside `@concurrent` helpers and dropped when they return.
/// - Everything is cleared on lock and sign-out (`.vaultDidLock`), and every task checks a
///   session generation before publishing, so a run that finishes after a lock is discarded.
/// - Nothing about items or findings is logged.
@MainActor
final class SecurityCheckViewModel: ObservableObject {

    nonisolated enum Phase: Equatable {
        case idle
        case analyzing
        case ready
        case failed(String)
        case locked
    }

    nonisolated enum BreachPhase: Equatable {
        /// No breach check service was provided.
        case unavailable
        case notChecked
        case checking(completed: Int, total: Int)
        case checked(at: Date, passwords: Int)
        case failed(String)
    }

    nonisolated struct Row: Identifiable, Equatable {
        let issue: SecurityIssue
        let name: String
        let type: ItemType
        let detail: String
        var id: String { issue.id }
        var itemID: String { issue.itemID }
        var accessibilityLabel: String { "\(name), \(detail)" }
    }

    nonisolated struct Section: Identifiable, Equatable {
        let kind: SecurityIssueKind
        let rows: [Row]
        var id: SecurityIssueKind { kind }
    }

    nonisolated struct Summary: Equatable {
        let itemCount: Int
        let passwordCount: Int
        /// Distinct items with at least one visible, non-informational finding.
        let attentionCount: Int
        let generatedAt: Date
    }

    // MARK: Published state

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var access: SecurityCheckAccess = .online
    @Published private(set) var sections: [Section] = []
    /// Individually ignored findings that still exist, so they can be shown again.
    @Published private(set) var ignoredRows: [Row] = []
    @Published private(set) var summary: Summary?
    @Published private(set) var breachPhase: BreachPhase
    /// Re-prompt logins left out of the last breach check.
    @Published private(set) var skippedProtectedCount = 0
    @Published private(set) var dismissals: SecurityCheckDismissals

    // MARK: Private state

    private let dependencies: SecurityCheckDependencies
    private let defaults: UserDefaults
    private let now: () -> Date
    private let logger = Logger(subsystem: "com.vaultpass", category: "SecurityCheck")

    private var report: SecurityReport?
    /// Breached item ID -> item revision when it was checked. A later edit drops the finding.
    private var breached: [String: Date] = [:]
    private var lastBreachOutcome: BreachPhase?
    private var isVaultLocked = false

    /// Bumped on lock, sign-out and disappearance; results from an older session are dropped.
    private var session = 0
    private var analysisRun = 0
    private var breachRun = 0
    /// Exposed for tests to await completion.
    private(set) var analysisTask: Task<Void, Never>?
    private(set) var breachTask: Task<Void, Never>?
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []
    /// Read in the nonisolated `deinit` to remove the observers; never mutated.
    private nonisolated(unsafe) let notificationCenter: NotificationCenter

    init(dependencies: SecurityCheckDependencies,
         defaults: UserDefaults? = nil,
         notificationCenter: NotificationCenter = .default,
         now: @escaping () -> Date = { Date() }) {
        self.dependencies = dependencies
        let defaults = defaults ?? dependencies.defaults
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.now = now
        self.dismissals = SecurityCheckDismissals(defaults: defaults)
        self.breachPhase = dependencies.breachCheck == nil ? .unavailable : .notChecked
        observers.append(notificationCenter.addObserver(forName: .vaultDidLock, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.vaultDidLock() }
        })
        observers.append(notificationCenter.addObserver(forName: .vaultDidUnlock, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.vaultDidUnlock() }
        })
    }

    deinit {
        analysisTask?.cancel()
        breachTask?.cancel()
        for observer in observers { notificationCenter.removeObserver(observer) }
    }

    // MARK: Lifecycle

    /// Called by the view on appear and whenever the access state or vault contents change.
    func update(access: SecurityCheckAccess) {
        self.access = access
        if access == .locked {
            clear()
        } else {
            refresh()
        }
    }

    /// Forgets every finding and stops all work. Used on lock and sign-out.
    func clear() {
        session += 1
        analysisTask?.cancel()
        breachTask?.cancel()
        analysisTask = nil
        breachTask = nil
        report = nil
        breached = [:]
        lastBreachOutcome = nil
        sections = []
        ignoredRows = []
        summary = nil
        skippedProtectedCount = 0
        breachPhase = dependencies.breachCheck == nil ? .unavailable : .notChecked
        phase = .locked
    }

    /// Stops running work when the screen goes away; findings already shown stay until lock.
    func cancelWork() {
        session += 1
        analysisTask?.cancel()
        breachTask?.cancel()
        analysisTask = nil
        breachTask = nil
        if case .checking = breachPhase { breachPhase = lastBreachOutcome ?? .notChecked }
        if phase == .analyzing { phase = report == nil ? .idle : .ready }
    }

    private func vaultDidLock() {
        isVaultLocked = true
        clear()
    }

    private func vaultDidUnlock() {
        isVaultLocked = false
        guard access != .locked else { return }
        phase = .idle
        refresh()
    }

    // MARK: Local analysis

    /// Re-runs the on-device analysis, replacing any run in progress.
    func refresh() {
        guard access != .locked, !isVaultLocked else {
            if phase != .locked { clear() }
            return
        }
        analysisTask?.cancel()
        analysisRun += 1
        let run = analysisRun, session = self.session
        let dependencies = self.dependencies
        let date = now()
        phase = .analyzing
        analysisTask = Task { [weak self] in
            do {
                let report = try await Self.analyze(dependencies, now: date)
                guard let self, self.isCurrent(session: session, analysisRun: run) else { return }
                self.report = report
                self.phase = .ready
                self.rebuild()
            } catch is CancellationError {
                // Superseded, locked or left the screen; nothing to publish.
            } catch {
                guard let self, self.isCurrent(session: session, analysisRun: run) else { return }
                if case VaultError.vaultLocked? = error as? VaultError {
                    self.clear()
                    return
                }
                self.logger.error("Security Check analysis failed: \(String(describing: type(of: error)), privacy: .public)")
                self.phase = .failed("Security Check couldn’t read your vault. \(error.localizedDescription)")
            }
        }
    }

    private func isCurrent(session: Int, analysisRun: Int) -> Bool {
        !Task.isCancelled && session == self.session && analysisRun == self.analysisRun && !isVaultLocked
    }

    /// Reads the vault and analyses it on the concurrent pool, never on the main actor.
    @concurrent nonisolated private static func analyze(_ dependencies: SecurityCheckDependencies,
                                                         now: Date) async throws -> SecurityReport {
        let items = try await dependencies.items()
        let collections = try await dependencies.collections()
        try Task.checkCancellation()
        let report = try SecurityCheckAnalyzer.analyze(items, collections: collections, now: now)
        let names = Dictionary(items.map { ($0.id, Self.displayName(for: $0)) }, uniquingKeysWith: { first, _ in first })
        return SecurityReport(issues: report.issues,
                              items: report.items.mapValues { item in
                                  SecurityItemSummary(id: item.id, name: names[item.id] ?? "Untitled",
                                                      type: item.type, revisionDate: item.revisionDate)
                              }, passwordCount: report.passwordCount, generatedAt: report.generatedAt)
    }

    /// Only non-secret display metadata is retained with findings.
    nonisolated static func displayName(for item: VaultItem) -> String {
        let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        if case .login(let login) = item.content {
            let username = login.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !username.isEmpty { return username }
            for entry in login.uris {
                let uri = entry.uri.trimmingCharacters(in: .whitespacesAndNewlines)
                let url = URL(string: uri.contains("://") ? uri : "https://" + uri)
                if let host = url?.host, !host.isEmpty { return host }
            }
        }
        return "Untitled"
    }

    // MARK: Breach check

    var isBreachCheckRunning: Bool {
        if case .checking = breachPhase { return true }
        return false
    }

    /// Starts the online breach check. Only ever called from an explicit user action.
    func startBreachCheck() {
        guard let useCase = dependencies.breachCheck, access != .locked, !isVaultLocked, !isBreachCheckRunning else { return }
        breachRun += 1
        let run = breachRun, session = self.session
        let dependencies = self.dependencies
        breachPhase = .checking(completed: 0, total: 0)
        let progress: @Sendable (BreachCheckProgress) -> Void = { [weak self] value in
            Task { @MainActor [weak self] in self?.applyProgress(value, session: session, run: run) }
        }
        breachTask = Task { [weak self] in
            do {
                let outcome = try await Self.checkBreaches(dependencies, useCase: useCase, progress: progress)
                guard let self, self.isCurrent(session: session, breachRun: run) else { return }
                self.breached = outcome.breached
                self.skippedProtectedCount = outcome.skippedProtectedCount
                let finished = BreachPhase.checked(at: self.now(), passwords: outcome.checkedPasswordCount)
                self.lastBreachOutcome = finished
                self.breachPhase = finished
                self.rebuild()
            } catch is CancellationError {
                // Cancelled by the user, a lock or leaving the screen.
            } catch {
                guard let self, self.isCurrent(session: session, breachRun: run) else { return }
                if case VaultError.vaultLocked? = error as? VaultError {
                    self.clear()
                    return
                }
                self.logger.error("Breach check failed: \(String(describing: type(of: error)), privacy: .public)")
                self.breachPhase = .failed(error.localizedDescription)
            }
        }
    }

    func cancelBreachCheck() {
        guard isBreachCheckRunning else { return }
        breachRun += 1
        breachTask?.cancel()
        breachTask = nil
        breachPhase = lastBreachOutcome ?? .notChecked
    }

    private func applyProgress(_ value: BreachCheckProgress, session: Int, run: Int) {
        guard session == self.session, run == breachRun, isBreachCheckRunning else { return }
        breachPhase = .checking(completed: value.completed, total: value.total)
    }

    private func isCurrent(session: Int, breachRun: Int) -> Bool {
        !Task.isCancelled && session == self.session && breachRun == self.breachRun && !isVaultLocked
    }

    private nonisolated struct BreachOutcome: Sendable {
        let breached: [String: Date]
        let checkedPasswordCount: Int
        let skippedProtectedCount: Int
    }

    /// Reads passwords, checks them and returns item IDs only, all off the main actor. The
    /// candidate list (the only structure holding passwords) never leaves this function.
    @concurrent nonisolated private static func checkBreaches(
        _ dependencies: SecurityCheckDependencies,
        useCase: any CheckBreachedPasswordsUseCase,
        progress: @escaping @Sendable (BreachCheckProgress) -> Void
    ) async throws -> BreachOutcome {
        let items = try await dependencies.items()
        let collections = try await dependencies.collections()
        let set = SecurityCheckAnalyzer.breachCandidates(in: items, collections: collections)
        let result = try await useCase.execute(set.candidates, progress: progress)
        var breached: [String: Date] = [:]
        for id in result.breachedItemIDs {
            if let revision = set.revisions[id] { breached[id] = revision }
        }
        return BreachOutcome(breached: breached, checkedPasswordCount: result.checkedPasswordCount,
                             skippedProtectedCount: set.skippedProtectedCount)
    }

    // MARK: Ignoring

    func ignore(_ issue: SecurityIssue) { mutateDismissals { $0.ignore(issue) } }
    func restore(_ issue: SecurityIssue) { mutateDismissals { $0.restore(issue) } }
    func ignore(_ kind: SecurityIssueKind) { mutateDismissals { $0.ignore(kind) } }
    func restore(_ kind: SecurityIssueKind) { mutateDismissals { $0.restore(kind) } }
    func restoreAllIgnored() { mutateDismissals { $0.restoreAll() } }

    private func mutateDismissals(_ change: (inout SecurityCheckDismissals) -> Void) {
        var updated = dismissals
        change(&updated)
        guard updated != dismissals else { return }
        dismissals = updated
        updated.save(to: defaults)
        rebuild()
    }

    nonisolated struct IgnoredCategory: Identifiable, Equatable {
        let kind: SecurityIssueKind
        /// Findings currently hidden by ignoring the category.
        let count: Int
        var id: SecurityIssueKind { kind }
    }

    /// Every ignored category, with the number of findings it currently hides.
    var ignoredCategories: [IgnoredCategory] {
        guard let report else { return [] }
        let issues = allIssues(in: report)
        return SecurityIssueKind.allCases.filter { dismissals.isIgnored($0) }.map { kind in
            IgnoredCategory(kind: kind, count: issues.filter { $0.kind == kind }.count)
        }
    }

    func row(withID id: String) -> Row? {
        for section in sections { if let row = section.rows.first(where: { $0.id == id }) { return row } }
        return nil
    }

    // MARK: Building rows

    private func allIssues(in report: SecurityReport) -> [SecurityIssue] {
        let breachIssues = breached.compactMap { id, revision -> SecurityIssue? in
            // Edited since the check: the password may have changed, so the finding is stale.
            guard report.items[id]?.revisionDate == revision else { return nil }
            return SecurityIssue(itemID: id, kind: .breached, detail: .none)
        }
        return breachIssues + report.issues
    }

    private func rebuild() {
        guard let report else {
            sections = []
            ignoredRows = []
            summary = nil
            return
        }
        var rowsByKind: [SecurityIssueKind: [Row]] = [:]
        var ignored: [Row] = []
        var attention = Set<String>()
        for issue in allIssues(in: report) {
            guard let item = report.items[issue.itemID], !dismissals.isIgnored(issue.kind) else { continue }
            let row = Row(issue: issue, name: item.name, type: item.type, detail: Self.detail(for: issue))
            if dismissals.isIgnored(issue) {
                ignored.append(row)
            } else {
                rowsByKind[issue.kind, default: []].append(row)
                if !issue.kind.isInformational { attention.insert(issue.itemID) }
            }
        }
        sections = SecurityIssueKind.allCases.compactMap { kind in
            guard let rows = rowsByKind[kind], !rows.isEmpty else { return nil }
            return Section(kind: kind, rows: rows.sorted(by: Self.order))
        }
        ignoredRows = ignored.sorted(by: Self.order)
        summary = Summary(itemCount: report.items.count, passwordCount: report.passwordCount,
                          attentionCount: attention.count, generatedAt: report.generatedAt)
    }

    /// Reused rows stay together by shared password, everything else is alphabetical.
    private static func order(_ a: Row, _ b: Row) -> Bool {
        if case .reused(let ga, _) = a.issue.detail, case .reused(let gb, _) = b.issue.detail, ga != gb {
            return ga < gb
        }
        if a.issue.kind != b.issue.kind {
            return SecurityIssueKind.allCases.firstIndex(of: a.issue.kind)! < SecurityIssueKind.allCases.firstIndex(of: b.issue.kind)!
        }
        let byName = a.name.localizedStandardCompare(b.name)
        return byName == .orderedSame ? a.id < b.id : byName == .orderedAscending
    }

    // MARK: Text

    private static let utc = TimeZone(secondsFromGMT: 0)!

    static func detail(for issue: SecurityIssue) -> String {
        switch issue.detail {
        case .reused(_, let size):
            let others = size - 1
            return others == 1 ? "Same password as 1 other item" : "Same password as \(others) other items"
        case .insecureWebsites(let count):
            return count == 1 ? "A website uses http://" : "\(count) websites use http://"
        case .expiry(let date, let monthOnly):
            let text = monthOnly
                ? date.formatted(Date.FormatStyle(timeZone: utc).month(.abbreviated).year())
                : date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: utc))
            return issue.kind == .expired ? "Expired \(text)" : "Expires \(text)"
        case .lastEdited(let date):
            return "Last edited \(date.formatted(date: .abbreviated, time: .omitted))"
        case .none:
            switch issue.kind {
            case .breached: return "Found in a known data breach"
            case .weak: return "Could be guessed quickly"
            default: return issue.kind.title
            }
        }
    }
}

// MARK: - Category text

extension SecurityIssueKind {
    var title: String {
        switch self {
        case .breached: "Breached Passwords"
        case .reused: "Reused Passwords"
        case .weak: "Weak Passwords"
        case .insecureWebsite: "Unsecured Websites"
        case .expired: "Expired"
        case .expiringSoon: "Expiring Soon"
        case .unchangedPassword: "Not Changed in a While"
        }
    }

    var explanation: String {
        switch self {
        case .breached:
            "These passwords appear in known data breaches. Change them first."
        case .reused:
            "Used on more than one item. If one site leaks it, the others are exposed too."
        case .weak:
            "Short or predictable, so they could be guessed. This is an estimate; a password not listed here isn’t guaranteed to be strong."
        case .insecureWebsite:
            "Saved with http://, which sends data unencrypted. Switch to https:// if the site supports it."
        case .expired:
            "Cards and documents past their expiry date."
        case .expiringSoon:
            "Cards and documents that expire within the next few months (six months for passports)."
        case .unchangedPassword:
            "For information only: these logins haven’t been edited in over \(SecurityCheckAnalyzer.Policy.unchangedPasswordYears) years. Changing them isn’t required."
        }
    }

    var symbol: String {
        switch self {
        case .breached: "exclamationmark.shield"
        case .reused: "arrow.triangle.2.circlepath"
        case .weak: "lock.open"
        case .insecureWebsite: "network.slash"
        case .expired: "calendar.badge.exclamationmark"
        case .expiringSoon: "calendar.badge.clock"
        case .unchangedPassword: "clock.arrow.circlepath"
        }
    }
}
