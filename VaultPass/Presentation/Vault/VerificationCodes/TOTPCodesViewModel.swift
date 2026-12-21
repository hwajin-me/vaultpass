import Combine
import Foundation
import Observation
import os.log

// MARK: - TOTPCodeState

/// What the UI shows for one item: a current code, or "unavailable" when the seed cannot be used.
enum TOTPCodeState: Equatable {
    case code(TOTPCode)
    case unavailable

    /// The same thing on screen. Seconds do not count: the rings tick by themselves.
    func looksLike(_ other: TOTPCodeState) -> Bool {
        switch (self, other) {
        case (.code(let a), .code(let b)): a.digits == b.digits && a.period == b.period
        case (.unavailable, .unavailable): true
        default: false
        }
    }
}

/// The state of one item. A list row observes only its own slot, so a new code or a row scrolling
/// in updates that row and not the whole list. `state` is nil until the first code is there.
@MainActor
@Observable
final class TOTPCodeSlot {
    fileprivate(set) var state: TOTPCodeState?
}

// MARK: - TOTPCodesViewModel

/// Keeps the current TOTP code of every tracked item up to date at period boundaries.
///
/// One tracker serves both the detail-pane card (one item) and the Verification Codes list
/// (many items), so there is a single refresh loop to start, stop, and test.
///
/// Lifecycle (FR-010, FR-011): callers `start(items:)` from a view's `.task` and `stop()` when
/// the view disappears, the app is hidden or minimized, or the vault locks. `stop()` clears
/// every published code, so nothing stale is left to show on return.
///
/// Security: parsed seeds and codes live only in memory and are cleared on stop or lock.
/// Neither seeds nor codes are logged.
@MainActor
final class TOTPCodesViewModel: ObservableObject {

    // MARK: - Published state

    /// Keyed by item id. Only items that have a seed appear here.
    @Published private(set) var states: [String: TOTPCodeState] = [:] {
        didSet {
            for (id, slot) in slots {
                let state = states[id]
                if let state, let shown = slot.state, state.looksLike(shown) { continue }
                if state == nil, slot.state == nil { continue }
                slot.state = state
            }
        }
    }

    private var slots: [String: TOTPCodeSlot] = [:]

    /// The observable state of one item; the same object for the same ID.
    func slot(for id: String) -> TOTPCodeSlot {
        if let slot = slots[id] { return slot }
        let slot = TOTPCodeSlot()
        slot.state = states[id]
        slots[id] = slot
        return slot
    }

    // MARK: - Dependencies

    private let generate: any GenerateTOTPCodeUseCase
    private let now: @MainActor () -> Date
    private let logger = Logger(subsystem: "com.vaultpass", category: "TOTPCodesViewModel")

    // MARK: - Loop state

    private struct Entry {
        let seed: String
        let configuration: TOTPConfiguration?
        let code: TOTPCode
        let step: Int64
    }
    private var cached: [String: Entry] = [:]
    private var generation = 0
    private var lockObserver: AnyCancellable?
    private var loop: Task<Void, Never>?
    /// Set only by `stop()` and cleared by `start(items:)`. While set, passes are ignored so a
    /// late in-flight pass cannot repopulate codes after the view has gone away.
    private var isStopped = false
    /// Counts `stop()` calls, so a copy that was generating a code then gives up even when the
    /// tracker has been started again since.
    private var stopCount = 0
    private var lastLoggedUnavailableCount = 0
    /// Counts completed passes; the test seam `waitForFirstPass()` observes it.
    private var passCount = 0
    private var passBaseline = 0

    /// - Parameters:
    ///   - generate: Produces the code for a seed at a moment in time.
    ///   - now: The clock. Injected so tests control time; defaults to the device clock
    ///     (the app does not correct for clock error).
    init(generate: any GenerateTOTPCodeUseCase, now: @escaping @MainActor () -> Date = { Date() }) {
        self.generate = generate
        self.now = now
        lockObserver = NotificationCenter.default.publisher(for: .vaultDidLock).sink { [weak self] _ in
            // Locking tears down every row, so no view still holds a slot: dropping them
            // here is the one safe moment (a row only reads its slot when it is built).
            Task { @MainActor [weak self] in self?.stop(); self?.slots.removeAll() }
        }
    }

    deinit {
        loop?.cancel()
    }

    // MARK: - Control

    /// Starts (or restarts) the period-based refresh for `items`.
    func start(items: [VaultItem]) {
        loop?.cancel()
        generation += 1
        isStopped = false
        passBaseline = passCount
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshNow(items: items)
                guard !Task.isCancelled, !items.isEmpty else { return }
                let delay = self.delayUntilNextCode()
                try? await Task.sleep(for: delay)
            }
        }
    }

    /// Visibility is independent of key-window activity or occlusion by another app.
    func setVisible(_ visible: Bool, items: [VaultItem]) {
        if visible { start(items: items) } else { stop() }
    }

    /// Stops refreshing and removes every published code.
    func stop() {
        generation += 1
        cached.removeAll()
        isStopped = true
        stopCount += 1
        loop?.cancel()
        loop = nil
        states = [:]
    }

    /// The clipboard value (digits only) valid at this moment, or nil when the item has no
    /// usable code. `states` may still hold the code of the last period (the refresh runs at
    /// period boundaries, and not while the Mac sleeps), so the clock is read again here and a new code
    /// is generated, and shown, when the period has moved on.
    func currentCopyValue(for itemId: String) async -> String? {
        guard var entry = cached[itemId] else { return nil }
        let stops = stopCount
        while true {
            let moment = now()
            let step = Self.seconds(at: moment) / Int64(entry.code.period)
            // Checked again after generating: the period can also change while waiting.
            if step == entry.step { return entry.code.copyValue }
            do {
                let (code, configuration) = try await self.code(seed: entry.seed, configuration: entry.configuration, at: moment)
                guard stopCount == stops, let current = cached[itemId] else { return nil }
                // The item was edited or synced meanwhile: never copy a code of the old seed.
                guard current.seed == entry.seed else { entry = current; continue }
                entry = Entry(seed: entry.seed, configuration: configuration, code: code, step: step)
                cached[itemId] = entry
                states[itemId] = .code(code)
            } catch {
                guard stopCount == stops else { return nil }
                logger.error("Verification code could not be generated for copying")
                if cached[itemId]?.seed == entry.seed {
                    cached[itemId] = nil
                    states[itemId] = .unavailable
                }
                return nil
            }
        }
    }

    private static func seconds(at moment: Date) -> Int64 {
        max(0, Int64(moment.timeIntervalSince1970.rounded(.down)))
    }

    /// One code, reusing an already parsed seed when the use case supports it.
    private func code(seed: String, configuration: TOTPConfiguration?,
                      at moment: Date) async throws -> (TOTPCode, TOTPConfiguration?) {
        guard let prepared = generate as? any PreparedTOTPCodeUseCase else {
            return (try await generate.execute(seed: seed, at: moment), nil)
        }
        let parsed = try configuration ?? TOTPSeedParser.parse(seed)
        return (try await prepared.execute(configuration: parsed, at: moment), parsed)
    }

    // MARK: - One pass

    /// Recomputes the code for every item that has a seed, reading the clock once.
    /// Exposed (not private) so tests can drive passes without waiting for the loop.
    func refreshNow(items: [VaultItem]) async {
        await refreshPass(items: items, retryIfExpired: true)
    }

    private func refreshPass(items: [VaultItem], retryIfExpired: Bool) async {
        guard !isStopped else { return }
        let currentGeneration = generation
        let moment = now()
        let seconds = Self.seconds(at: moment)
        var nextCache: [String: Entry] = [:]
        var next: [String: TOTPCodeState] = [:]
        var unavailable = 0

        for item in items {
            guard !Task.isCancelled, !isStopped, generation == currentGeneration else { return }
            guard case .login(let login) = item.content,
                  let seed = login.totp,
                  !seed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            do {
                let previous = cached[item.id].flatMap { $0.seed == seed ? $0 : nil }
                let code: TOTPCode
                let configuration: TOTPConfiguration?
                if let previous, seconds / Int64(previous.code.period) == previous.step {
                    configuration = previous.configuration
                    code = TOTPCode(digits: previous.code.digits, period: previous.code.period,
                        secondsRemaining: previous.code.period - Int(seconds % Int64(previous.code.period)))
                } else {
                    (code, configuration) = try await self.code(seed: seed, configuration: previous?.configuration, at: moment)
                }
                next[item.id] = .code(code)
                nextCache[item.id] = Entry(seed: seed, configuration: configuration, code: code,
                    step: seconds / Int64(code.period))
            } catch {
                next[item.id] = .unavailable
                unavailable += 1
            }
        }

        // The task may have been cancelled or stopped while we awaited the use case.
        guard !isStopped, !Task.isCancelled, generation == currentGeneration else { return }
        // Generation can span a period boundary. Never overwrite a newer copy with expired digits.
        let finished = Self.seconds(at: now())
        if finished != seconds, nextCache.values.contains(where: { finished / Int64($0.code.period) != $0.step }) {
            // Menu copy also uses a single refresh without a background loop.
            if retryIfExpired {
                await refreshPass(items: items, retryIfExpired: false)
            } else {
                needsImmediateRefresh = true
                // The pass ended, though it published nothing; waiters must still wake.
                passCount += 1
            }
            return
        }
        needsImmediateRefresh = false
        cached = nextCache
        let changed = next.keys != states.keys || next.contains { id, value in
            states[id].map { !$0.looksLike(value) } ?? true
        }
        if changed { states = next }
        passCount += 1

        // Count only, never seeds or codes (Constitution §III, §V). Logged on change to avoid
        // one line per second.
        if unavailable != lastLoggedUnavailableCount {
            lastLoggedUnavailableCount = unavailable
            // Only an actual problem is an error; going back to zero is not worth a line.
            if unavailable > 0 {
                logger.error("Verification codes unavailable for \(unavailable, privacy: .public) item(s)")
            }
        }
    }

    /// Test seam: suspends until a pass has completed since the last `start(items:)`.
    func waitForFirstPass() async {
        while passCount == passBaseline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Timing

    private var needsImmediateRefresh = false

    /// Codes change only with their period, so the loop sleeps until the first one ends. The
    /// views count down by themselves; copying reads the clock again (`currentCopyValue`).
    private func delayUntilNextCode() -> Duration {
        if needsImmediateRefresh { return .zero }
        let moment = now()
        let seconds = Self.seconds(at: moment)
        var wait = states.count > cached.count ? 30.0 : Double.infinity
        for entry in cached.values {
            let period = entry.code.period
            guard seconds / Int64(period) == entry.step else { return .zero }
            wait = min(wait, Double(period) - moment.timeIntervalSince1970.truncatingRemainder(dividingBy: Double(period)))
        }
        guard wait.isFinite else { return .seconds(30) }
        return .milliseconds(Int((max(wait, 0) * 1000).rounded(.up)) + 5)
    }
}
