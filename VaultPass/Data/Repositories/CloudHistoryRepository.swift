import CryptoKit
import Foundation
import os

/// Each installation writes one encrypted value per vault. Independent keys let the KVS
/// reconcile offline writes from different devices without discarding either device's changes.
@MainActor
final class CloudHistoryRepository: ActivityHistoryRepository {
    private struct Entry: Codable, Equatable {
        let time: Int64
        let value: String? // nil marks a removal, retaining only its digest inside the sealed payload.
    }

    private struct Bucket: Codable, Equatable {
        var cleared: Int64 = 0
        var entries: [String: Entry] = [:]
        /// How many values the writer keeps (`HistoryLimits`). Nil from builds that kept ten
        /// searches: their trim cutoff is in `cleared`, and taking it would cut every device's
        /// searches back to ten.
        var keeps: Int?

        var ordered: [(key: String, value: Entry)] {
            entries.sorted { a, b in
                a.value.time == b.value.time ? a.key < b.key : a.value.time > b.value.time
            }
        }

        func id(_ value: String, list: HistoryList) -> String {
            let normalized = list == .search ? value.folding(options: .caseInsensitive, locale: nil) : value
            return Data(SHA256.hash(data: Data(normalized.utf8))).base64EncodedString()
        }

        mutating func merge(_ other: Bucket, list: HistoryList) {
            // A user's "Clear" on an older build is not distinguishable from its trim cutoff;
            // only its entries are taken for searches until that device updates.
            if list != .search || other.keeps != nil { cleared = max(cleared, other.cleared) }
            entries.merge(other.entries) { a, b in
                if a.time != b.time { return a.time > b.time ? a : b }
                if a.value == nil || b.value == nil { return a.value == nil ? a : b }
                return (a.value ?? "") > (b.value ?? "") ? a : b
            }
            entries = entries.filter { $0.value.time > cleared }
        }

        /// Keeps about `fraction` of the values (never fewer than ten); false when nothing is
        /// left to drop.
        mutating func shrink(keeping fraction: Double) -> Bool {
            let live = ordered.filter { $0.value.value != nil }
            guard live.count > HistoryLimits.items else { return false }
            let keep = max(HistoryLimits.items, min(live.count - 1, Int(Double(live.count) * fraction)))
            cleared = max(cleared, live[keep].value.time)
            entries = entries.filter { $0.value.time > cleared }
            return true
        }

        mutating func trim(_ list: HistoryList) {
            keeps = HistoryLimits.count(list)
            // Retain only the newest values (`HistoryLimits`). A cutoff also prevents stale
            // replicas from bringing back evicted rows after a later deletion.
            let live = ordered.filter { $0.value.value != nil }
            var keep = min(live.count, HistoryLimits.count(list))
            // Long searches in a 3-byte script must still fit one sealed record (65,536 bytes).
            var bytes = 0
            for (index, entry) in live.prefix(keep).enumerated() {
                bytes += (entry.value.value?.utf8.count ?? 0) + 96
                if bytes > HistoryLimits.listBytes { keep = index; break }
            }
            if live.count > keep, keep >= 0 {
                cleared = max(cleared, live[keep].value.time)
                entries = entries.filter { $0.value.time > cleared }
            }
            let removed = ordered.filter { $0.value.value == nil }
            if removed.count > 32 {
                cleared = max(cleared, removed[32].value.time)
                entries = entries.filter { $0.value.time > cleared }
            }
        }
    }

    private struct Ledger: Codable, Equatable {
        var buckets: [HistoryList: Bucket] = [:]
        var latest: Int64 {
            buckets.values.map { max($0.cleared, $0.entries.values.map(\.time).max() ?? 0) }.max() ?? 0
        }
        var timesAreInRange: Bool {
            let range: ClosedRange<Int64> = 0...(Int64.max / 2)
            return buckets.values.allSatisfy { bucket in
                range.contains(bucket.cleared) && bucket.entries.values.allSatisfy { range.contains($0.time) }
            }
        }
        func values(_ list: HistoryList) -> [String] {
            buckets[list]?.ordered.compactMap { $0.value.value } ?? []
        }
        mutating func merge(_ other: Ledger) {
            for (list, bucket) in other.buckets { buckets[list, default: Bucket()].merge(bucket, list: list) }
        }
    }

    private let logger = Logger(subsystem: "com.vaultpass", category: "History")
    static let enabledKey = "vaultpass.syncEncryptedHistory.v1"
    /// One sealed record (nonce and tag add 28 bytes to the payload).
    private static let recordLimit = 65_536
    private static let payloadLimit = recordLimit - 64
    /// A record no device has written for this long belongs to a device that is gone (a
    /// reinstall writes under a new name): removed, so the 1 MB iCloud store does not fill up.
    private static let day: Int64 = 24 * 3600 * 1_000_000
    private static let abandonedAfter: Int64 = 180 * day
    private static let writerKey = "vaultpass.historyWriter.v1"
    private let store: any SettingsKeyValueStore
    private let defaults: UserDefaults
    private let crypto: any VaultPassCryptoService
    private var scope: Data?
    private var key: SymmetricKey?
    private var prefix = ""
    private var ledger = Ledger()
    // KVS notifications include unrelated preferences. Compare ciphertext before decrypting.
    private var received: [String: Data]?
    private var ready = false {
        didSet { if oldValue != ready { onReady?(ready) } }
    }
    private var opening: Task<Void, Never>?
    private var pending: [(HistoryList, String?, Bool)] = []
    private(set) var enabled: Bool
    var onReady: ((Bool) -> Void)?
    var onSnapshot: ((HistorySnapshot) -> Void)?
    var onError: ((String?) -> Void)?
    var snapshot: HistorySnapshot {
        HistorySnapshot(search: ledger.values(.search), viewed: ledger.values(.viewed), used: ledger.values(.used))
    }

    /// The App Group defaults the AutoFill extension reads the opt-in from (it opens the same
    /// encrypted history: `OfflineCredentialVault`); nil in the extension itself and in tests.
    private let shared: UserDefaults?

    init(store: any SettingsKeyValueStore, defaults: UserDefaults, crypto: any VaultPassCryptoService,
         shared: UserDefaults? = nil) {
        self.store = store
        self.defaults = defaults
        self.crypto = crypto
        self.shared = shared
        // On unless turned off: searches are always kept (and synced, encrypted, through iCloud).
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        // Also copies an opt-in made before AutoFill shared the history.
        if let shared, shared.bool(forKey: Self.enabledKey) != enabled { shared.set(enabled, forKey: Self.enabledKey) }
        let settingsChanged = store.onExternalChange
        store.onExternalChange = { [weak self] in
            settingsChanged?()
            self?.receive()
        }
    }

    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        defaults.set(value, forKey: Self.enabledKey)
        shared?.set(value, forKey: Self.enabledKey)
        reset()
        if enabled { start() }
    }

    func open(_ account: Account) {
        reset()
        let server = account.serverEnvironment.apiURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        scope = Data(("VaultPass.history.v1\u{0}" + server + "\u{0}" + account.userId).utf8)
        if enabled { start() }
    }

    private func start() {
        guard let scope else { return }
        opening = Task { [weak self, crypto] in
            do {
                let generation = await crypto.sessionGeneration
                let keys = try await crypto.currentKeys()
                guard generation == (await crypto.sessionGeneration) else { throw VaultPassCryptoServiceError.vaultLocked }
                guard !Task.isCancelled, let self else { return }
                let master = SymmetricKey(data: keys.toData())
                key = HKDF<SHA256>.deriveKey(inputKeyMaterial: master, info: scope, outputByteCount: 32)
                let tag = HMAC<SHA256>.authenticationCode(for: scope, using: master)
                prefix = "vaultpass.history.v1." + Data(tag).base64EncodedString() + "."
                let available = store.synchronize()
                opening = nil
                receive()
                let changes = pending
                pending = []
                if ready, !changes.isEmpty {
                    for (list, value, removing) in changes { apply(list, value, removing: removing) }
                    publish()
                    onSnapshot?(snapshot)
                }
                if !available { onError?("iCloud history sync is unavailable. Changes may be delayed.") }
            } catch {
                guard !Task.isCancelled, let self else { return }
                logger.error("History could not open: \(String(describing: type(of: error)), privacy: .public)")
                opening = nil
                pending = []
                onError?("History sync could not start. Unlock the vault again to retry.")
            }
        }
    }

    func waitUntilReady() async { await opening?.value }

    private func reset() {
        if enabled, deferredWrite != nil { publish() }
        deferredWrite?.cancel()
        deferredWrite = nil
        opening?.cancel()
        opening = nil
        ready = false
        key = nil
        received = nil
        prefix = ""
        pending = []
        ledger = Ledger()
        onError?(nil)
    }

    func close() {
        scope = nil
        reset()
    }

    // Keep selection synchronous in memory. Batch rapid arrow-key changes into one
    // encrypted write, without postponing the deadline on every key press.
    private var deferredWrite: Task<Void, Never>?

    func recordViewed(_ id: String) {
        change(.viewed, id, removing: false, deferWrite: true)
    }

    func record(_ value: String, in list: HistoryList) { change(list, value, removing: false) }
    func remove(_ value: String, from list: HistoryList) { change(list, value, removing: true) }
    func clear(_ lists: [HistoryList]) {
        guard enabled, scope != nil else { return }
        if opening != nil {
            for list in lists { pending.append((list, nil, true)) }
            return
        }
        guard ready else { return }
        let time = nextTime
        for list in lists { ledger.buckets[list] = Bucket(cleared: time, keeps: HistoryLimits.count(list)) }
        publish()
        onSnapshot?(snapshot)
    }

    private var nextTime: Int64 {
        max(Int64(Date().timeIntervalSince1970 * 1_000_000), ledger.latest + 1)
    }

    private func change(_ list: HistoryList, _ value: String?, removing: Bool, deferWrite: Bool = false) {
        guard enabled, scope != nil, (value?.utf8.count ?? 0) <= 1024 else { return }
        if opening != nil {
            pending.append((list, value, removing))
            return
        }
        guard ready else { return }
        apply(list, value, removing: removing)
        guard deferWrite else { publish(); return }
        guard deferredWrite == nil else { return }
        deferredWrite = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.deferredWrite = nil
            self?.publish()
        }
    }

    private func apply(_ list: HistoryList, _ value: String?, removing: Bool) {
        let now = nextTime
        var bucket = ledger.buckets[list] ?? Bucket()
        if let value {
            bucket.entries[bucket.id(value, list: list)] = Entry(time: now, value: removing ? nil : value)
        } else {
            bucket = Bucket(cleared: now, keeps: HistoryLimits.count(list))
        }
        bucket.trim(list)
        ledger.buckets[list] = bucket
    }

    private var writer: String {
        if let id = defaults.string(forKey: Self.writerKey) { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: Self.writerKey)
        return id
    }

    private func publish() {
        deferredWrite?.cancel()
        deferredWrite = nil
        guard let key else { return }
        do {
            let name = prefix + writer
            var payload = try JSONEncoder().encode(ledger)
            // The byte budget in `trim` estimates; the encoded size decides. JSON escaping of
            // quotes and slashes can still overflow it: the oldest searches go first.
            // Sized from the overflow at once (5% spare), so it rarely takes a second pass.
            while payload.count > Self.payloadLimit, var searches = ledger.buckets[.search],
                  searches.shrink(keeping: Double(Self.payloadLimit) / Double(payload.count) * 0.95) {
                ledger.buckets[.search] = searches
                payload = try JSONEncoder().encode(ledger)
            }
            let box = try AES.GCM.seal(payload, using: key, authenticating: Data(name.utf8))
            guard let data = box.combined, data.count <= Self.recordLimit else { throw CocoaError(.fileWriteOutOfSpace) }
            store.set(data, forKey: name)
            received?[name] = data
        } catch {
            logger.error("History could not be saved: \(String(describing: type(of: error)), privacy: .public)")
            onError?("History could not be saved to iCloud.")
        }
    }

    private func receive() {
        guard enabled, let key else { return }
        var merged = Ledger()
        do {
            var payloads: [String: Data] = [:]
            for name in store.keys(withPrefix: prefix) {
                // An oversized or missing value is damaged; it is skipped like an unreadable one.
                payloads[name] = store.data(forKey: name).flatMap { $0.count <= 65536 ? $0 : Data() } ?? Data()
            }
            guard payloads != received else { return }
            var own = prefix + writer
            let now = Int64(Date().timeIntervalSince1970 * 1_000_000)
            var skipped = 0
            var abandoned: [(name: String, latest: Int64)] = []
            var newest: Int64 = 0
            for (name, data) in payloads {
                do {
                    let box = try AES.GCM.SealedBox(combined: data)
                    let bytes = try AES.GCM.open(box, using: key, authenticating: Data(name.utf8))
                    let incoming = try JSONDecoder().decode(Ledger.self, from: bytes)
                    // Every time must be a plausible clock value: a negative or huge one would
                    // overflow the time arithmetic below and in `nextTime`.
                    guard incoming.timesAreInRange else { throw CocoaError(.fileReadCorruptFile) }
                    // Another device's record from the far future would win every merge and drag
                    // this device's clock along: refused like a damaged one.
                    if name != own, incoming.latest > now + Self.day { throw CocoaError(.fileReadCorruptFile) }
                    merged.merge(incoming)
                    if name != own {
                        // Other devices only: this device's own record carries its own clock.
                        newest = max(newest, incoming.latest)
                        abandoned.append((name, incoming.latest))
                    }
                } catch {
                    // A damaged record is left as it is and skipped, so one bad writer does not
                    // stop this device's history. This device's own unreadable record is not
                    // overwritten either: it writes under a new name from now on.
                    logger.error("A history record could not be read: \(String(describing: type(of: error)), privacy: .public)")
                    if name == own {
                        // What this device last read stays (nothing is lost), and goes out
                        // under the new name on the next change.
                        merged.merge(ledger)
                        defaults.set(UUID().uuidString, forKey: Self.writerKey)
                        own = prefix + writer
                    }
                    skipped += 1
                }
            }
            // A record unchanged for half a year belongs to a device that is gone. Judged only
            // when another device wrote within a week by this clock, so a device whose clock
            // runs far ahead never removes the others.
            let clockIsPlausible = newest <= now + Self.day && now - newest <= 7 * Self.day
            let gone = clockIsPlausible ? abandoned.filter { now - $0.latest > Self.abandonedAfter }.map(\.name) : []
            if deferredWrite != nil { merged.merge(ledger) }
            for list in HistoryList.allCases { merged.buckets[list]?.trim(list) }
            received = payloads
            ledger = merged
            ready = true
            if !gone.isEmpty {
                // Their values live on in this device's record, published before they go.
                publish()
                for name in gone { store.remove(forKey: name); received?[name] = nil }
            }
            onSnapshot?(snapshot)
            onError?(skipped > 0 ? "History from another device could not be read and was skipped." : nil)
        } catch {
            // Preserve the last readable snapshot and never replace a damaged cloud record.
            logger.error("History sync paused: own record unreadable (\(String(describing: type(of: error)), privacy: .public))")
            received = nil
            ready = false
            onError?("An encrypted history update could not be read. History sync is paused.")
        }
    }
}
