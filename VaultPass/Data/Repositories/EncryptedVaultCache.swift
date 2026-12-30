import Foundation
import Darwin
import CryptoKit
import os

/// Ciphertext-only storage shared with the offline credential provider.
nonisolated protocol EncryptedVaultCacheLocation: Sendable {
    var directory: URL { get throws }
    /// Folders of earlier versions whose snapshot files `EncryptedVaultCache` moves into
    /// `directory` under its write lock. Reading this never moves or creates anything.
    var legacyDirectories: [URL] { get throws }
}

nonisolated extension EncryptedVaultCacheLocation {
    var legacyDirectories: [URL] { [] }
}

nonisolated struct AppContainerVaultCacheLocation: EncryptedVaultCacheLocation {
    var directory: URL {
        get throws {
            try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: true)
                .appendingPathComponent("VaultPass/EncryptedVault", isDirectory: true)
        }
    }
}

/// Contains the exact encrypted API response, never mapped/decrypted vault entities.
nonisolated struct EncryptedVaultSnapshot: Codable, Sendable {
    var authenticatedEnvelope: String? = nil
    let accountID: String
    let revisionDate: Date
    let payload: Data
    /// Set by `EncryptedVaultCache.write`; a snapshot without it is never read back.
    var integrity: SnapshotIntegrity? = nil
}

/// Authenticates every byte of a snapshot file, including the plaintext metadata the server
/// sends next to the ciphertext (ids, re-prompt and deleted flags, URI match rules,
/// organization permissions), and orders snapshots against rollback.
nonisolated struct SnapshotIntegrity: Codable, Sendable, Equatable {
    let version: Int
    /// Monotonic per account; the latest value is also kept in the Keychain.
    let generation: UInt64
    /// HMAC-SHA256 over the domain label, account, server binding, generation, revision
    /// date, envelope and payload (see `EncryptedVaultCache.message`).
    let tag: Data
}

/// Persists only server ciphertext. Password verification remains the authenticated
/// EncString user-key unwrap in AuthRepository (Bitwarden Security Whitepaper §4).
/// This is not a password verifier and contains no password hash or unwrapped keys.
///
/// Integrity (red-team finding: a process able to write the App Group file could remove the
/// re-prompt flag or bring back a deleted login):
/// - Security goal: the app and its extensions accept only a snapshot this app wrote, for this
///   account and server, and never an older one than the last written.
/// - Algorithm: HMAC-SHA256 (CryptoKit, RFC 2104) with a random 256-bit key kept in the shared
///   Keychain access group (data-protection keychain, this device only, no per-item ACL, so no
///   new prompts). Inputs are length-prefixed after a domain label, so no field can be shifted
///   into another. The server binding is the account's stored server configuration.
/// - Rollback: a per-account generation is written to the file first and then to the Keychain.
///   A reader accepts `file >= keychain`. A crash between the two leaves file N+1 and Keychain N,
///   which is still accepted; writing the Keychain first would instead reject the newest file
///   (fail closed, the app writes again). An older copy (file < Keychain) is always refused.
/// - Anything not verifiable (no tag, unknown version, no key, wrong account) reads as "no
///   snapshot": the extension asks the user to open VaultPass, and the app syncs and writes again.
/// - `wipe()` deletes the key, so every snapshot from before a sign-out stops verifying.
/// - Intentionally NOT done: the key is not derived from the user key, because the app must
///   verify the file before it is unlocked (offline unlock) and extensions before decrypting.
actor EncryptedVaultCache {
    private let location: any EncryptedVaultCacheLocation
    private let keychain: any KeychainService
    private let logger = Logger(subsystem: "com.vaultpass", category: "OfflineCache")
    private(set) var generation: UInt64 = 0

    nonisolated enum IntegrityKey {
        static let macKey = "vaultpass:offlineSnapshot:macKey"
        static func generation(_ accountID: String) -> String { KeychainKey.user(accountID, "offlineSnapshotGeneration") }
        static func server(_ accountID: String) -> String { KeychainKey.user(accountID, "serverEnvironment") }
        static let domain = "vaultpass.offline-snapshot.v1"
    }

    init(location: any EncryptedVaultCacheLocation = AppGroupVaultCacheLocation(),
         keychain: (any KeychainService)? = nil) {
        self.location = location
        #if DEBUG
        // Tests share the app's bundle identifier; they must never reach the real Keychain.
        self.keychain = keychain ?? (AppDefaults.isTesting ? EphemeralKeychain(defaultServerBinding: true) : KeychainServiceImpl())
        #else
        self.keychain = keychain ?? KeychainServiceImpl()
        #endif
    }

    /// A logout invalidates outstanding sync writes, so an in-flight fetch cannot
    /// recreate the cache after its account session has been cleared.
    func write(_ snapshot: EncryptedVaultSnapshot, expectedGeneration: UInt64? = nil) async throws {
        if let expectedGeneration, expectedGeneration != generation { throw SyncError.sessionChanged }
        let directory = try location.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        // One writer at a time across instances and processes: key creation, generation
        // allocation, file write and counter update form one transaction.
        let lock = try await acquireWriteLock(in: directory)
        defer { close(lock) }
        if let expectedGeneration, expectedGeneration != generation { throw SyncError.sessionChanged }
        migrateLegacySnapshotsLocked(in: directory)
        let url = directory.appendingPathComponent(Self.fileName(for: snapshot.accountID))
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        // macOS has no iOS Data Protection class; sandbox + owner-only permissions apply.
        // Everything that can fail runs before the file is touched, so a failure keeps the old file.
        guard let key = try macKey(create: true) else { throw OfflineCacheIntegrityError.invalidKey }
        let next = (try storedGeneration(snapshot.accountID) ?? 0) &+ 1
        var sealed = snapshot
        sealed.integrity = SnapshotIntegrity(version: 1, generation: next,
                                             tag: Data(HMAC<SHA256>.authenticationCode(for: try message(snapshot, generation: next), using: key)))
        try JSONEncoder().encode(sealed).write(to: url, options: options)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        // File first, then the counter (see the type comment for the crash analysis).
        var bigEndian = next.bigEndian
        try keychain.write(data: Data(bytes: &bigEndian, count: 8), key: IntegrityKey.generation(snapshot.accountID))
    }

    func read(accountID: String) async throws -> EncryptedVaultSnapshot? {
        let directory = try location.directory
        await migrateLegacySnapshots(in: directory)
        let url = directory.appendingPathComponent(Self.fileName(for: accountID))
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let snapshot = try JSONDecoder().decode(EncryptedVaultSnapshot.self, from: Data(contentsOf: url))
        guard snapshot.accountID == accountID else { return nil }
        guard try isAuthentic(snapshot) else {
            logger.error("Offline snapshot rejected: not verifiable or older than the last write")
            return nil
        }
        return snapshot
    }

    // MARK: - Files

    /// Every account keeps its own snapshot: with one shared file, syncing account B replaced
    /// A's copy, and switching to A offline found nothing usable. The name is a digest of the
    /// local account ID, because IDs can contain "@" (`AccountRegistry.localID`) and the
    /// shared App Group folder need not list them. Integrity is unchanged: the tag binds the
    /// account inside the file, not the file name.
    nonisolated static func fileName(for accountID: String) -> String {
        let digest = SHA256.hash(data: Data(accountID.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return "vault-\(digest).json"
    }

    /// The single snapshot file of versions before per-account files.
    nonisolated static let legacyFileName = "vault.json"

    /// Moves earlier versions' snapshot files into per-account files (see
    /// `LegacySnapshotMigration`), taking the write lock only when there is something to move.
    ///
    /// Fix (red team P2): migration used to run outside the lock, so a sync landing between its
    /// steps could be overwritten by an older copy while the Keychain counter kept the newer
    /// generation, and offline unlock then rejected the snapshot until the next sync. Now every
    /// migration and every write hold the same `flock`, in all processes.
    /// Failures are logged and keep the earlier files for the next attempt.
    private func migrateLegacySnapshots(in directory: URL) async {
        guard hasLegacySnapshots(in: directory) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            let lock = try await acquireWriteLock(in: directory)
            defer { close(lock) }
            migrateLegacySnapshotsLocked(in: directory)
        } catch {
            logger.error("Offline snapshot migration postponed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Caller holds the write lock (`write` calls this inside its transaction, so the lock is
    /// never taken twice: a second `flock` descriptor in the same process would wait on itself).
    private func migrateLegacySnapshotsLocked(in directory: URL) {
        for source in legacySnapshotSources(in: directory) {
            LegacySnapshotMigration.migrateLogged(source: source, into: directory,
                                                  afterStaging: migrationHookForTesting)
        }
    }

    /// The app container's files first, then this folder's own `vault.json`.
    private func legacySnapshotSources(in directory: URL) -> [URL] {
        var sources: [URL] = []
        do {
            for folder in try location.legacyDirectories where folder.standardizedFileURL != directory.standardizedFileURL {
                sources += try LegacySnapshotMigration.snapshotFiles(in: folder)
            }
        } catch {
            logger.error("Earlier offline snapshot folder unreadable: \(error.localizedDescription, privacy: .public)")
        }
        let own = directory.appendingPathComponent(Self.legacyFileName)
        if FileManager.default.fileExists(atPath: own.path) { sources.append(own) }
        return sources
    }

    private func hasLegacySnapshots(in directory: URL) -> Bool { !legacySnapshotSources(in: directory).isEmpty }

    #if DEBUG
    /// Runs inside migration after a candidate is staged and before it is compared and installed.
    private var migrationHookForTesting: (@Sendable () -> Void)?
    func setMigrationHookForTesting(_ hook: (@Sendable () -> Void)?) { migrationHookForTesting = hook }
    #else
    private let migrationHookForTesting: (@Sendable () -> Void)? = nil
    #endif

    /// False for anything unverifiable; Keychain errors other than "not found" are thrown,
    /// never read as "no key" or "generation 0".
    private func isAuthentic(_ snapshot: EncryptedVaultSnapshot) throws -> Bool {
        guard let integrity = snapshot.integrity, integrity.version == 1, let key = try macKey(create: false) else { return false }
        // Only the current domain: snapshots of the old app live in its own App Group and
        // keychain, which this app cannot reach, so there is nothing legacy to verify.
        let current = try message(snapshot, generation: integrity.generation)
        guard HMAC<SHA256>.isValidAuthenticationCode(integrity.tag, authenticating: current, using: key) else { return false }
        return integrity.generation >= (try storedGeneration(snapshot.accountID) ?? 0)
    }

    /// `flock` on a file in the cache directory. The kernel releases it when the descriptor
    /// closes, including on a crash. Waits up to two seconds without blocking the actor's thread.
    private func acquireWriteLock(in directory: URL) async throws -> Int32 {
        let path = directory.appendingPathComponent("snapshot.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw OfflineCacheIntegrityError.lockUnavailable }
        let deadline = Date().addingTimeInterval(2)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let busy = errno == EWOULDBLOCK
            guard busy, Date() < deadline else {
                close(fd)
                throw OfflineCacheIntegrityError.lockUnavailable
            }
            do { try await Task.sleep(nanoseconds: 20_000_000) }
            catch {
                close(fd)
                throw error
            }
        }
        return fd
    }

    /// Domain label, then each field as an 8-byte big-endian length and its bytes.
    private func message(_ snapshot: EncryptedVaultSnapshot, generation: UInt64, domain: String = IntegrityKey.domain) throws -> Data {
        var data = Data()
        func append(_ field: Data) {
            var length = UInt64(field.count).bigEndian
            data.append(Data(bytes: &length, count: 8))
            data.append(field)
        }
        var number = generation.bigEndian
        var date = snapshot.revisionDate.timeIntervalSince1970.bitPattern.bigEndian
        append(Data(domain.utf8))
        append(Data(snapshot.accountID.utf8))
        // Required: without the account's server configuration there is nothing to bind to.
        append(try keychain.read(key: IntegrityKey.server(snapshot.accountID)))
        append(Data(bytes: &number, count: 8))
        append(Data(bytes: &date, count: 8))
        append(Data((snapshot.authenticatedEnvelope ?? "").utf8))
        append(snapshot.payload)
        return data
    }

    /// Nil only when no key exists and `create` is false.
    private func macKey(create: Bool) throws -> SymmetricKey? {
        do {
            let stored = try keychain.read(key: IntegrityKey.macKey)
            guard stored.count == 32 else { throw OfflineCacheIntegrityError.invalidKey }
            return SymmetricKey(data: stored)
        } catch KeychainError.itemNotFound {
            guard create else { return nil }
        }
        let key = SymmetricKey(size: .bits256)
        try keychain.write(data: key.withUnsafeBytes { Data($0) }, key: IntegrityKey.macKey)
        return key
    }

    /// Nil only when the item does not exist; any other Keychain error is thrown.
    private func storedGeneration(_ accountID: String) throws -> UInt64? {
        let data: Data
        do { data = try keychain.read(key: IntegrityKey.generation(accountID)) }
        catch KeychainError.itemNotFound { return nil }
        guard data.count == 8 else { throw OfflineCacheIntegrityError.invalidGeneration }
        return data.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    func pendingPasskeyQueue() -> PendingPasskeyChangeQueue { PendingPasskeyChangeQueue(location: location) }

    func revocationGeneration() throws -> Data {
        let url = try location.directory.appendingPathComponent("credential-generation")
        guard FileManager.default.fileExists(atPath: url.path) else { return Data() }
        return try Data(contentsOf: url)
    }

    func revokeCredentials(removingAccount: String? = nil, removeAll: Bool = false) async throws {
        let directory = try location.directory
        let queue = pendingPasskeyQueue()
        let fd = try await queue.acquireLock(.store)
        defer { close(fd) }
        let pending = directory.appendingPathComponent("PendingPasskeys")
        try Data(UUID().uuidString.utf8).write(to: directory.appendingPathComponent("credential-generation"), options: .atomic)
        // Revocation ends an extension session, not a completed AutoFill save.
        // Under store.lock keep its retry evidence until sign-out or acknowledgement.
        let files = try FileManager.default.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil)
        var retained = Set<String>()
        for file in files where file.pathExtension == "password" {
            if removeAll { try FileManager.default.removeItem(at: file); continue }
            let job = try JSONDecoder().decode(PendingPasskeyChange.self, from: Data(contentsOf: file))
            if let removingAccount, job.accountID == removingAccount {
                try FileManager.default.removeItem(at: file)
            } else {
                retained.insert(job.id.uuidString + ".attempt")
                retained.insert(PendingPasskeyChange.receiptName(job.cipherId))
            }
        }
        // Passkeys follow the same rule. An unreadable record is left for the queue to quarantine:
        // it must not stop the revocation.
        for file in files where file.pathExtension == "json" {
            if removeAll { try FileManager.default.removeItem(at: file); continue }
            let job: PendingPasskeyChange
            do { job = try JSONDecoder().decode(PendingPasskeyChange.self, from: Data(contentsOf: file)) }
            catch {
                logger.error("Pending record unreadable during revocation; left for quarantine")
                continue
            }
            if let removingAccount, job.accountID == removingAccount {
                try FileManager.default.removeItem(at: file)
            } else if job.kind.survivesLock, job.accountID != nil {
                retained.insert(job.id.uuidString + ".attempt")
                retained.insert(PendingPasskeyChange.receiptName(job.cipherId))
            }
        }
        for file in files where ["counter", "attempt", "receipt"].contains(file.pathExtension)
            && !retained.contains(file.lastPathComponent) {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// Removes every account's snapshot (the last sign-out, or a server change).
    func wipe() async throws {
        var revocationError: Error?
        do { try await revokeCredentials(removeAll: true) } catch { revocationError = error }
        generation &+= 1
        let directory = try location.directory
        // Keep snapshot removal and key deletion in the same transaction as writers.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let lock = try await acquireWriteLock(in: directory)
        defer { close(lock) }
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where Self.isSnapshotFile(file.lastPathComponent) {
            try FileManager.default.removeItem(at: file)
        }
        // Earlier versions' files would otherwise migrate back after sign-out.
        for folder in try location.legacyDirectories where folder.standardizedFileURL != directory.standardizedFileURL {
            for file in try LegacySnapshotMigration.snapshotFiles(in: folder) {
                try FileManager.default.removeItem(at: file)
            }
        }
        // A new key next time: no copy of an earlier snapshot verifies after sign-out.
        do { try keychain.delete(key: IntegrityKey.macKey) }
        catch { logger.info("Offline snapshot key already absent") }
        if let revocationError { throw revocationError }
    }

    /// Removes one account's snapshot when that account signs out; the other accounts keep
    /// theirs and stay readable offline (the shared key is kept). AutoFill sessions are revoked
    /// so an extension that unlocked the signed-out account must unlock again. In-flight writes
    /// are invalidated as for `wipe()`; a sync of another account then simply writes again.
    func wipe(accountID: String) async throws {
        var revocationError: Error?
        do { try await revokeCredentials(removingAccount: accountID) } catch { revocationError = error }
        generation &+= 1
        let directory = try location.directory
        if FileManager.default.fileExists(atPath: directory.path) || hasLegacySnapshots(in: directory) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            // Under the writers' lock: a write another process (AutoFill) already started must
            // finish before the file goes, not recreate the signed-out account's snapshot after.
            let lock = try await acquireWriteLock(in: directory)
            defer { close(lock) }
            // First move earlier versions' files, so this account's legacy copy is removed with it.
            migrateLegacySnapshotsLocked(in: directory)
            let url = directory.appendingPathComponent(Self.fileName(for: accountID))
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        if let revocationError { throw revocationError }
    }

    /// Includes migration temp files: they hold ciphertext too, and a crash can leave one.
    private nonisolated static func isSnapshotFile(_ name: String) -> Bool {
        LegacySnapshotMigration.isSnapshotFile(name) || LegacySnapshotMigration.isTemporaryFile(name)
    }
}

/// Uses the entitled group only when available. Snapshots left in the app container by
/// earlier versions are listed as `legacyDirectories`; `EncryptedVaultCache` moves them under
/// its write lock. This getter moves nothing: it is also used by other stores and by code that
/// already holds the lock.
nonisolated struct AppGroupVaultCacheLocation: EncryptedVaultCacheLocation {
    let groupContainer: @Sendable () -> URL?
    let legacyDirectory: @Sendable () throws -> URL

    init(groupContainer: @escaping @Sendable () -> URL? = {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.us.myong.vaultpass")
    }, legacyDirectory: @escaping @Sendable () throws -> URL = {
        try AppContainerVaultCacheLocation().directory
    }) {
        self.groupContainer = groupContainer
        self.legacyDirectory = legacyDirectory
    }

    var directory: URL {
        get throws {
            guard let container = groupContainer() else { return try legacyDirectory() }
            return container.appendingPathComponent("EncryptedVault", isDirectory: true)
        }
    }

    /// Fix (Codex P2): the app-container file and the group file can belong to different
    /// accounts; each goes to its own account's file instead of one being deleted.
    var legacyDirectories: [URL] {
        get throws { groupContainer() == nil ? [] : [try legacyDirectory()] }
    }
}

/// Moves snapshot files of earlier versions into per-account files without losing an account.
///
/// Earlier versions kept one `vault.json` per folder: the app container (before the App Group)
/// and the group folder (before per-account files), and the two can hold different accounts.
/// Each source is therefore routed by the account ID inside it, never by its location.
/// - Same account in two places: the newer copy wins, by integrity generation and then
///   revision date. Only the highest generation can verify anyway (`isAuthentic` rejects
///   anything below the Keychain counter), so keeping it never discards a usable snapshot.
/// - A source is deleted only after its content is installed or found superseded, so a failure
///   or crash leaves it for the next attempt; a retry finds an equal copy and only deletes.
/// - Callers hold `EncryptedVaultCache`'s write lock (the same `flock` every writer in every
///   process takes), so no sync can land between the comparison and the install. The install
///   itself is one atomic `rename`, so a crash leaves either the old or the new file.
/// - Not done: unreadable sources are not moved; nothing can tell their account, and they
///   would not verify. They stay in place and are logged; the next sync writes fresh files.
nonisolated enum LegacySnapshotMigration {
    enum Outcome: Equatable { case absent, installed, superseded }

    private static let logger = Logger(subsystem: "com.vaultpass", category: "OfflineCache")
    private static let temporaryPrefix = ".migrate-"

    static func isSnapshotFile(_ name: String) -> Bool {
        name == EncryptedVaultCache.legacyFileName || (name.hasPrefix("vault-") && name.hasSuffix(".json"))
    }

    static func isTemporaryFile(_ name: String) -> Bool { name.hasPrefix(temporaryPrefix) }

    /// Snapshot files in a folder of an earlier version; none when the folder does not exist.
    static func snapshotFiles(in directory: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { isSnapshotFile($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func migrateLogged(source: URL, into directory: URL, afterStaging: (() -> Void)? = nil) {
        do {
            switch try migrate(source: source, into: directory, afterStaging: afterStaging) {
            case .absent: break
            case .installed: logger.info("Offline snapshot moved to its account's file")
            case .superseded: logger.info("Older duplicate offline snapshot removed")
            }
        } catch {
            logger.error("Offline snapshot migration failed; the earlier file stays for the next attempt: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Caller holds the write lock of `directory` (see the type comment).
    @discardableResult
    static func migrate(source: URL, into directory: URL, afterStaging: (() -> Void)? = nil) throws -> Outcome {
        guard FileManager.default.fileExists(atPath: source.path) else { return .absent }
        let data: Data
        do { data = try Data(contentsOf: source) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .absent // another process migrated it after the existence check
        }
        let candidate = try JSONDecoder().decode(EncryptedVaultSnapshot.self, from: data)
        let destination = directory.appendingPathComponent(EncryptedVaultCache.fileName(for: candidate.accountID))
        // Already the account's own file in place: nothing to move, and never delete it.
        if source.standardizedFileURL == destination.standardizedFileURL { return .installed }
        let outcome = try install(data, candidate, at: destination, in: directory, afterStaging: afterStaging)
        do { try FileManager.default.removeItem(at: source) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {
            logger.info("Earlier offline snapshot already removed by another process")
        }
        return outcome
    }

    /// Newer by integrity generation, then revision date. A copy without integrity never wins
    /// against one with it, because it can never be read back.
    static func isNewer(_ lhs: EncryptedVaultSnapshot, than rhs: EncryptedVaultSnapshot) -> Bool {
        switch (lhs.integrity, rhs.integrity) {
        case let (left?, right?) where left.generation != right.generation: left.generation > right.generation
        case (nil, _?): false
        case (_?, nil): true
        default: lhs.revisionDate > rhs.revisionDate
        }
    }

    private enum Existing { case missing, replaceable, snapshot(EncryptedVaultSnapshot) }

    /// An unreadable file, or one naming another account, is unusable and may be replaced.
    private static func existing(at url: URL, accountID: String) -> Existing {
        guard let data = try? Data(contentsOf: url) else {
            return FileManager.default.fileExists(atPath: url.path) ? .replaceable : .missing
        }
        guard let snapshot = try? JSONDecoder().decode(EncryptedVaultSnapshot.self, from: data),
              snapshot.accountID == accountID else { return .replaceable }
        return .snapshot(snapshot)
    }

    private static func install(_ data: Data, _ candidate: EncryptedVaultSnapshot, at destination: URL,
                                in directory: URL, afterStaging: (() -> Void)?) throws -> Outcome {
        let temporary = directory.appendingPathComponent(temporaryPrefix + UUID().uuidString + ".json")
        try data.write(to: temporary, options: .atomic)
        defer { removeTemporary(temporary) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        afterStaging?()
        if case .snapshot(let current) = existing(at: destination, accountID: candidate.accountID),
           !isNewer(candidate, than: current) { return .superseded }
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return .installed
    }

    /// After a successful rename the temp file is gone; otherwise it holds a superseded copy.
    private static func removeTemporary(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch { logger.error("Offline snapshot temp file not removed: \(error.localizedDescription, privacy: .public)") }
    }
}

nonisolated enum OfflineCacheIntegrityError: Error { case invalidKey, invalidGeneration, lockUnavailable }

/// In-memory Keychain for the unit-test host only (see `EncryptedVaultCache.init`).
/// The default instance answers any account's server configuration with a fixed value,
/// because those tests keep account data in a separate mock Keychain.
nonisolated final class EphemeralKeychain: KeychainService, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private let defaultServerBinding: Bool
    init(defaultServerBinding: Bool = false) { self.defaultServerBinding = defaultServerBinding }
    func read(key: String) throws -> Data {
        if let value = lock.withLock({ items[key] }) { return value }
        if defaultServerBinding, key.hasSuffix(":serverEnvironment") { return Data("test-server".utf8) }
        throw KeychainError.itemNotFound
    }
    func write(data: Data, key: String) throws { lock.withLock { items[key] = data } }
    func delete(key: String) throws { _ = lock.withLock { items.removeValue(forKey: key) } }
}
