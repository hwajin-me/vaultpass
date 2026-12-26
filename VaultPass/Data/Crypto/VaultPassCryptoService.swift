import Foundation
import CommonCrypto
import CryptoKit
import Security
import Argon2Swift
import os.log

// MARK: - VaultPassCryptoServiceError

/// Errors thrown by `VaultPassCryptoService` operations.
nonisolated enum VaultPassCryptoServiceError: Error, Equatable {
    /// PBKDF2 or Argon2id key derivation failed.
    case kdfFailed
    /// HKDF key expansion failed.
    case hkdfFailed
    /// The encUserKey EncString could not be parsed or decrypted.
    case invalidEncUserKey
    /// The decrypted user key is not 64 bytes (encKey + macKey).
    case invalidSymmetricKeyLength
    /// The vault is locked — no key material is available.
    case vaultLocked
    /// The server asked for key-derivation costs below Bitwarden's client minimums.
    case kdfTooWeak
    /// The account key is in Bitwarden's legacy unauthenticated (type 0) format.
    case legacyEncryptionKey
}

nonisolated extension VaultPassCryptoServiceError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .kdfFailed: "Your master password could not be processed with this account's settings."
        case .hkdfFailed: "Key derivation failed."
        case .invalidEncUserKey: "Your account key could not be decrypted. Check your master password."
        case .invalidSymmetricKeyLength: "Your account key has an unexpected format."
        case .vaultLocked: "VaultPass is locked."
        case .kdfTooWeak:
            "The server asked for weaker master password protection than Bitwarden allows. VaultPass did not send anything derived from your password. Check the server address."
        case .legacyEncryptionKey:
            "This account still uses Bitwarden's old unauthenticated encryption key. Sign in to the Bitwarden web vault once to upgrade it, then try again."
        }
    }
}

// MARK: - KDF policy

/// Client-side floor for server-supplied key-derivation costs, and the comparison used to
/// notice when an account's costs get weaker.
///
/// - Security goal: the prelogin response is unauthenticated server data. A malicious or
///   compromised server could ask for PBKDF2 with 1 iteration and receive a login hash that
///   is cheap to brute-force offline. Nothing derived from the password is computed (or
///   sent) below these minimums.
/// - Source: Bitwarden clients, `libs/key-management/src/models/kdf-config.ts`
///   (`PBKDF2KdfConfig.PRELOGIN_ITERATIONS_MIN = 5000`, default 600,000;
///   `Argon2KdfConfig` minimums: iterations 2, memory 16 MiB, parallelism 1), the same
///   minimums `bitwarden/sdk-internal` enforces. Taken from the published source as of
///   2025; re-check when Bitwarden raises them.
nonisolated enum KdfPolicy {
    static let pbkdf2MinimumIterations = 5_000
    /// Bitwarden's current default; lower values are allowed but warned about.
    static let pbkdf2RecommendedIterations = 600_000
    static let argon2MinimumIterations = 2
    static let argon2MinimumMemoryMiB = 16
    static let argon2MinimumParallelism = 1

    static func meetsMinimum(_ kdf: KdfParams) -> Bool {
        switch kdf.type {
        case .pbkdf2:
            return kdf.iterations >= pbkdf2MinimumIterations
        case .argon2id:
            guard let memory = kdf.memory, let parallelism = kdf.parallelism else { return false }
            return kdf.iterations >= argon2MinimumIterations && memory >= argon2MinimumMemoryMiB
                && parallelism >= argon2MinimumParallelism
        }
    }

    /// True when `new` is cheaper to attack than `old`: fewer PBKDF2 iterations, less
    /// Argon2id memory or fewer iterations, or a switch from Argon2id to PBKDF2.
    static func isWeaker(_ new: KdfParams, than old: KdfParams) -> Bool {
        switch (old.type, new.type) {
        case (.pbkdf2, .pbkdf2):
            return new.iterations < old.iterations
        case (.argon2id, .argon2id):
            return new.iterations < old.iterations || (new.memory ?? 0) < (old.memory ?? 0)
        case (.argon2id, .pbkdf2):
            return true
        case (.pbkdf2, .argon2id):
            return false
        }
    }

    static func isBelowRecommended(_ kdf: KdfParams) -> Bool {
        kdf.type == .pbkdf2 && kdf.iterations < pbkdf2RecommendedIterations
    }

    static func describe(_ kdf: KdfParams) -> String {
        switch kdf.type {
        case .pbkdf2:
            return "PBKDF2, \(kdf.iterations.formatted()) iterations"
        case .argon2id:
            return "Argon2id, \(kdf.iterations) iterations, \(kdf.memory ?? 0) MiB, parallelism \(kdf.parallelism ?? 0)"
        }
    }
}

// MARK: - VaultPassCryptoService Protocol

/// Provides cryptographic operations for the Bitwarden vault:
/// key derivation, key stretching, server hash computation, and vault lock/unlock.
///
/// Implemented as an `actor` to protect the in-memory key material from data races.
/// All async methods must be called with `await`.
protocol VaultPassCryptoService: Actor {

    /// Whether the vault is currently unlocked (key material is in memory).
    var isUnlocked: Bool { get }
    var sessionGeneration: UInt64 { get }

    /// Derives a 32-byte master key from the user's email + password using the
    /// specified KDF (PBKDF2-SHA256 or Argon2id).
    ///
    /// Per the Bitwarden Security Whitepaper §4: the master key is the root secret
    /// from which all other keys are derived.  It is **never** sent to the server.
    ///
    /// - Security goal: accepting `Data` (not `String`) lets the caller zero the
    ///   password bytes after the KDF call returns, reducing the window during which
    ///   plaintext password bytes live in the heap (Constitution §III). `String` is
    ///   immutable and cannot be reliably zeroed.
    ///
    /// - Parameters:
    ///   - password: The user's master password as UTF-8 bytes.
    ///   - email:    The user's lowercase email address (used as the PBKDF2 salt).
    ///   - kdf:      KDF parameters (algorithm, iterations, optional memory/parallelism).
    /// - Returns: 32-byte master key `Data`.
    func makeMasterKey(password: Data, email: String, kdf: KdfParams) async throws -> Data

    /// Stretches a 32-byte master key into a 64-byte `CryptoKeys` pair using HKDF
    /// (RFC 5869) with independent "enc" and "mac" info labels.
    ///
    /// Per the Bitwarden Security Whitepaper §4: "Key Stretching" — the stretched
    /// key provides independent encryption and MAC keys so that the two operations
    /// are cryptographically separated (NIST SP 800-107 §5.3).
    ///
    /// - Parameter masterKey: 32-byte master key.
    /// - Returns: `CryptoKeys` with a 32-byte `encryptionKey` and 32-byte `macKey`.
    func stretchKey(masterKey: Data) async throws -> CryptoKeys

    /// Computes the server authentication hash sent to the identity server during login.
    ///
    /// Per the Bitwarden Security Whitepaper §4: serverHash =
    ///   PBKDF2-SHA256(masterKey, password, iterations=1, len=32), then base64-encoded.
    ///
    /// This value proves knowledge of the master password without revealing the master
    /// key itself.  The server never stores the master key or the plaintext password.
    ///
    /// - Parameters:
    ///   - masterKey: 32-byte derived master key.
    ///   - password:  The user's master password as UTF-8 bytes (used as the PBKDF2 "salt").
    /// - Returns: Base64-encoded 32-byte hash string (44 chars with padding).
    func makeServerHash(masterKey: Data, password: Data) async throws -> String

    /// Decrypts the `encUserKey` EncString (from the sync response profile) using the
    /// stretched master keys, and returns the 64-byte vault symmetric `CryptoKeys`.
    ///
    /// Per the Bitwarden Security Whitepaper §5: the encUserKey is a Type-2 EncString
    /// that contains the 64-byte user symmetric key (encKey || macKey).
    ///
    /// - Parameters:
    ///   - encUserKey:    The EncString from `SyncResponse.profile.key`.
    ///   - stretchedKeys: The stretched master key pair used to decrypt it.
    /// - Returns: The 64-byte vault `CryptoKeys`.
    func decryptSymmetricKey(encUserKey: String, stretchedKeys: CryptoKeys) async throws -> CryptoKeys

    /// Decrypts a list of raw ciphers using the current vault keys.
    ///
    /// Organisation ciphers (`organizationId != nil`) are silently skipped in v1.
    /// Per-cipher decryption failures are non-fatal: failed items are excluded and counted.
    ///
    /// - Parameter ciphers: Raw encrypted ciphers from the sync response.
    /// - Returns: Tuple of successfully decrypted `VaultItem`s and a failure count.
    /// - Throws: `VaultPassCryptoServiceError.vaultLocked` if the vault is not unlocked.
    func decryptList(ciphers: [RawCipher]) async throws -> (items: [VaultItem], failedCount: Int, cipherKeys: [String: Data], failures: [CipherDecryptionFailure])

    /// Decrypts folder names from the sync response.
    ///
    /// Per-folder decryption failures are non-fatal: failed folders are excluded and counted.
    /// - Parameter folders: Raw encrypted folders from the sync response.
    /// - Returns: Tuple of successfully decrypted `Folder`s and a failure count.
    /// - Throws: `VaultPassCryptoServiceError.vaultLocked` if the vault is not unlocked.
    func decryptFolders(folders: [RawFolder]) async throws -> (folders: [Folder], failedCount: Int)

    /// Loads `keys` into memory, marking the vault as unlocked.
    func unlockWith(keys: CryptoKeys) async

    /// Zeroes and discards all in-memory key material, locking the vault.
    ///
    /// After this call, `isUnlocked` returns `false` and any attempt to decrypt
    /// vault items will throw `VaultPassCryptoServiceError.vaultLocked`.
    func lockVault() async

    /// Returns the current vault symmetric key pair for callers that need to perform
    /// encryption (e.g. the reverse cipher mapper for PUT /ciphers/{id}).
    ///
    /// - Throws: `VaultPassCryptoServiceError.vaultLocked` if the vault is locked.
    func currentKeys() async throws -> CryptoKeys

    // MARK: - Org key crypto (org-support)

    /// Decrypts the user's RSA private key from its EncString representation.
    ///
    /// The profile's `privateKey` EncString is a Type-2 (AES-256-CBC + HMAC-SHA256) EncString
    /// encrypted with the vault symmetric key. Decrypting it yields raw PKCS#8 DER bytes for
    /// the user's RSA-2048 private key.
    ///
    /// - Security goal: the decrypted private key bytes are used only within `unwrapOrgKey`
    ///   to decrypt org symmetric keys. The caller must zero the returned `Data` after use.
    ///   The bytes are NEVER logged (Constitution §III, §VII).
    ///
    /// - Parameters:
    ///   - encPrivateKey: EncString from `SyncResponse.profile.privateKey`.
    ///   - vaultKeys:     The vault symmetric `CryptoKeys` used to decrypt it.
    /// - Returns: Raw PKCS#8 DER bytes of the RSA private key.
    /// - Throws: `VaultPassCryptoServiceError` on decryption failure.
    func decryptRSAPrivateKey(encPrivateKey: String, vaultKeys: CryptoKeys) async throws -> Data

    /// Unwraps an organization's symmetric key using the user's RSA private key.
    ///
    /// The org key EncString (Type-4) contains the org's 64-byte symmetric key encrypted
    /// with RSA-OAEP-SHA1 using the user's RSA-2048 public key.
    ///
    /// - Algorithm: `SecKeyCreateDecryptedData` with `kSecKeyAlgorithmRSAEncryptionOAEPSHA1`.
    ///   SHA-1 is used here because it is the Bitwarden protocol requirement (Security Whitepaper §4),
    ///   not a free choice. RSA-OAEP with SHA-1 remains secure for key transport when used as
    ///   specified; the weakness of standalone SHA-1 collision resistance does not apply here.
    ///   Reference: Bitwarden Security Whitepaper §4 — "Organization Key Wrapping".
    ///
    /// - PKCS#8 stripping: Bitwarden stores the RSA private key as a PKCS#8-wrapped DER blob.
    ///   `SecKeyCreateWithData` requires the raw RSA key material without the PKCS#8 header.
    ///   The header is stripped by skipping the outer SEQUENCE → SEQUENCE (AlgorithmIdentifier)
    ///   → BITSTRING wrapper to reach the raw PKCS#1 RSAPrivateKey DER bytes.
    ///
    /// - What is NOT done: This function does not cache the RSA private key — callers must
    ///   pass the already-decrypted key bytes and zero them immediately after use.
    ///
    /// - Parameters:
    ///   - encOrgKey:     Type-4 EncString from `RawOrganization.key`.
    ///   - rsaPrivateKey: PKCS#8 DER bytes of the user's RSA private key (from `decryptRSAPrivateKey`).
    /// - Returns: The 64-byte `CryptoKeys` pair for the organization.
    /// - Throws: `VaultPassCryptoServiceError` on RSA decryption failure.
    func unwrapOrgKey(encOrgKey: String, rsaPrivateKey: Data) async throws -> CryptoKeys

    // MARK: - Attachment crypto (vault-document-storage)
    //
    // Declared `nonisolated` so they can be called synchronously from any concurrency
    // context — they access no actor-isolated state and can therefore be tested via
    // `any VaultPassCryptoService` without requiring `await`.

    /// Generates a cryptographically random 64-byte per-attachment key.
    ///
    /// See `AttachmentCrypto.swift` for the full specification.
    nonisolated func generateAttachmentKey() throws -> Data

    /// Encrypts file data using AES-256-CBC + HMAC-SHA256 (Encrypt-then-MAC).
    /// Binary layout: `IV (16) ‖ ciphertext ‖ HMAC-SHA256 (32)`.
    nonisolated func encryptData(_ data: Data, attachmentKey: Data) throws -> Data

    /// Decrypts a binary blob produced by `encryptData`.
    /// Verifies HMAC before decrypting (Encrypt-then-MAC).
    nonisolated func decryptData(_ data: Data, attachmentKey: Data) throws -> Data

    /// Wraps the per-attachment key as a type-2 EncString using the cipher's `CryptoKeys`.
    nonisolated func encryptAttachmentKey(_ key: Data, cipherKey: CryptoKeys) throws -> String

    /// Unwraps a per-attachment key from its EncString representation.
    nonisolated func decryptAttachmentKey(_ encString: String, cipherKey: CryptoKeys) throws -> Data

    /// Encrypts a plaintext file name as a type-2 EncString for upload metadata.
    nonisolated func encryptFileName(_ name: String, cipherKey: CryptoKeys) throws -> String

    // MARK: - One-time-code HMAC (TOTP)

    /// Computes HMAC(`key`, `message`) with the given hash and returns the full MAC
    /// (20, 32 or 64 bytes).
    ///
    /// - Security goal: derive a time-based one-time code (RFC 6238) from a stored seed.
    ///   Stateless — it uses neither the vault keys nor any actor state, so it is `nonisolated`
    ///   and works without an unlocked vault; the caller already holds the decrypted seed.
    /// - Standards: HMAC per RFC 2104; hash choice per RFC 6238 §1.2.
    /// - SHA-1: it is the RFC 6238 default and what nearly every service issues. SHA-1's known
    ///   weakness is collision resistance, which HMAC does not rely on, so HMAC-SHA-1 remains
    ///   a sound MAC here. Rejecting it would make most real seeds unusable.
    nonisolated func hmac(_ algorithm: TOTPHashAlgorithm, key: Data, message: Data) -> Data
}

// MARK: - VaultPassCryptoServiceImpl

/// Concrete implementation of `VaultPassCryptoService`.
///
/// Key derivation algorithms:
/// - **PBKDF2-SHA256** (RFC 8018 §5.2, NIST SP 800-132): used when
///   `KdfParams.type == .pbkdf2`.  Implemented via CommonCrypto `CCKeyDerivationPBKDF`.
/// - **Argon2id** (RFC 9106): used when `KdfParams.type == .argon2id`.
///   Delegated to the vendored `Argon2Swift` library.
/// - **HKDF** (RFC 5869): used for key stretching in `stretchKey`.  Implemented
///   using CryptoKit `HKDF<SHA256>` which is the recommended approach on Apple
///   platforms (CryptoKit is FIPS 140-3 certified since macOS 12).
actor VaultPassCryptoServiceImpl: VaultPassCryptoService {

    private let logger = Logger(subsystem: "com.vaultpass", category: "VaultPassCryptoService")

    // MARK: - State

    /// The decrypted vault symmetric key pair, non-nil only when unlocked.
    /// Stored as `var` so it can be zeroed on lock.
    private var keys: CryptoKeys?
    private(set) var sessionGeneration: UInt64 = 0

    var isUnlocked: Bool { keys != nil }

    // MARK: - Lock / Unlock

    func unlockWith(keys: CryptoKeys) {
        sessionGeneration &+= 1
        self.keys = keys
        logger.info("Vault unlocked")
    }

    func lockVault() {
        sessionGeneration &+= 1
        // Zero both key buffers in the actor's stored property before releasing.
        // `self.keys` is the primary reference — zeroing it reduces the window during
        // which key material exists in a heap dump (Constitution §III). Any Data copies
        // passed to in-flight decryption tasks retain their own CoW buffers until those
        // tasks complete; those copies cannot be zeroed here.
        keys?.encryptionKey.wipe()
        keys?.macKey.wipe()
        keys = nil
        logger.info("Vault locked — key material zeroed")
    }

    func currentKeys() throws -> CryptoKeys {
        guard let vaultKeys = keys else {
            throw VaultPassCryptoServiceError.vaultLocked
        }
        return vaultKeys
    }

    // MARK: - decryptList

    /// Ciphers decrypted between cancellation checks. Small enough that a lock or account
    /// switch during a 10,000-item unlock stops within milliseconds; large enough that the
    /// checks and yields cost nothing measurable next to AES-CBC + HMAC per field.
    static let decryptChunkSize = 256

    #if DEBUG
    /// Test seam: runs at every chunk boundary, in the decrypting task, before its checks.
    private var chunkBoundaryHook: (@Sendable (_ index: Int) async -> Void)?
    func setChunkBoundaryHookForTesting(_ hook: (@Sendable (_ index: Int) async -> Void)?) { chunkBoundaryHook = hook }
    #endif

    /// Decrypts the personal ciphers of a sync. Organization ciphers are skipped (they use
    /// organization keys, decrypted elsewhere).
    ///
    /// - Security goal: a vault the user locks, or leaves by switching accounts, must not
    ///   finish decrypting afterwards. Every `decryptChunkSize` ciphers this checks for task
    ///   cancellation, then yields the actor so `lockVault()` and other crypto calls are not
    ///   queued behind a large vault, then checks that the session is still the one it started
    ///   in. A cancelled task or a changed session throws `CancellationError`: the work is
    ///   obsolete, not failed, and callers must not show it as a decryption error.
    /// - Algorithm: unchanged (`CipherMapper`, AES-256-CBC + HMAC-SHA256 per EncString).
    /// - Not done: the local copy of the keys cannot be zeroed when a lock happens during a
    ///   yield (see `lockVault()`); it is dropped when this call returns.
    func decryptList(ciphers: [RawCipher]) async throws -> (items: [VaultItem], failedCount: Int, cipherKeys: [String: Data], failures: [CipherDecryptionFailure]) {
        guard let vaultKeys = keys else {
            throw VaultPassCryptoServiceError.vaultLocked
        }
        let session = sessionGeneration
        try Task.checkCancellation()
        logger.info("decryptList: starting with \(ciphers.count) ciphers")
        // Chunks decrypt on several cores at once (each cipher is independent: AES-CBC + HMAC
        // per field), so a large vault unlocks in a fraction of the time. Chunks are started
        // from this actor, which checks cancellation and the session before each one, exactly
        // as the serial loop did; results are reassembled in the original order.
        let chunkCount = (ciphers.count + Self.decryptChunkSize - 1) / Self.decryptChunkSize
        // One core is left to the main thread so the UI keeps drawing during unlock and sync.
        let width = max(1, min(ProcessInfo.processInfo.activeProcessorCount - 1, 8))
        var chunks = [ChunkResult?](repeating: nil, count: chunkCount)
        try await withThrowingTaskGroup(of: (Int, ChunkResult).self) { group in
            var running = 0
            for chunk in 0..<chunkCount {
                let start = chunk * Self.decryptChunkSize
                if start > 0 {
                    #if DEBUG
                    await chunkBoundaryHook?(start)
                    #endif
                    try Task.checkCancellation()
                    // Actor re-entrancy is the point here: while suspended, lockVault() or
                    // unlockWith(keys:) may run, so the session is checked again afterwards.
                    await Task.yield()
                    guard sessionGeneration == session, keys != nil else {
                        logger.info("decryptList: stopped at \(start, privacy: .public) — the vault was locked or changed")
                        group.cancelAll()
                        throw CancellationError()
                    }
                    try Task.checkCancellation()
                }
                if running == width, let (index, result) = try await group.next() {
                    chunks[index] = result
                    running -= 1
                }
                let slice = Array(ciphers[start..<min(start + Self.decryptChunkSize, ciphers.count)])
                group.addTask { (chunk, Self.decryptChunk(slice, keys: vaultKeys)) }
                running += 1
            }
            for try await (index, result) in group { chunks[index] = result }
        }
        guard sessionGeneration == session, keys != nil else { throw CancellationError() }
        try Task.checkCancellation()
        var items: [VaultItem] = []
        items.reserveCapacity(ciphers.count)
        var cipherKeyMap: [String: Data] = [:]
        var failedCount = 0
        var failures: [CipherDecryptionFailure] = []
        for result in chunks.compactMap({ $0 }) {
            items.append(contentsOf: result.items)
            cipherKeyMap.merge(result.cipherKeys) { first, _ in first }
            failedCount += result.failedCount
            failures.append(contentsOf: result.failures)
        }
        for failure in failures {
            logger.error("Cipher \(failure.cipherID, privacy: .private) type=\(failure.cipherType, privacy: .public) organization=\(failure.isOrganization, privacy: .public) reason=\(failure.reason, privacy: .public) fields=\(failure.failedFieldNames.joined(separator: ", "), privacy: .public)")
        }
        logger.info("decryptList: completed — \(items.count) succeeded, \(failedCount) failed")
        return (items: items, failedCount: failedCount, cipherKeys: cipherKeyMap, failures: failures)
    }

    private struct ChunkResult: Sendable {
        var items: [VaultItem] = []
        var cipherKeys: [String: Data] = [:]
        var failedCount = 0
        var failures: [CipherDecryptionFailure] = []
    }

    /// One chunk, off the actor. Organization ciphers are skipped (organization keys).
    private nonisolated static func decryptChunk(_ ciphers: [RawCipher], keys: CryptoKeys) -> ChunkResult {
        let mapper = CipherMapper()
        var result = ChunkResult()
        for cipher in ciphers where cipher.organizationId == nil {
            // A lock cancels the group: stop here rather than finish a chunk with the old keys.
            if Task.isCancelled { break }
            do {
                let (item, cipherKey) = try mapper.map(raw: cipher, keys: keys)
                result.items.append(item)
                if let failure = CipherMapper.partialFailure(raw: cipher, item: item) { result.failures.append(failure) }
                // Only per-item keys are cached; vault-key-only ciphers fall back to the vault key.
                if cipher.key != nil { result.cipherKeys[cipher.id] = cipherKey }
            } catch {
                let failure = CipherMapper.failure(raw: cipher, error: error)
                result.failures.append(failure)
                if !failure.reason.hasPrefix("unsupportedCipherType(") { result.failedCount += 1 }
            }
        }
        return result
    }

    // MARK: - decryptFolders

    func decryptFolders(folders rawFolders: [RawFolder]) async throws -> (folders: [Folder], failedCount: Int) {
        guard let vaultKeys = keys else {
            throw VaultPassCryptoServiceError.vaultLocked
        }
        var folders: [Folder] = []
        var failedCount = 0
        for raw in rawFolders {
            do {
                let enc  = try EncString(string: raw.name)
                let data = try enc.decrypt(keys: vaultKeys)
                guard let name = String(data: data, encoding: .utf8) else {
                    failedCount += 1
                    continue
                }
                folders.append(Folder(id: raw.id, name: name))
            } catch {
                failedCount += 1
                logger.error("decryptFolders: folder decryption failed for id \(raw.id, privacy: .public)")
            }
        }
        return (folders: folders, failedCount: failedCount)
    }

    // MARK: - makeMasterKey

    /// Accepted Argon2id cost ranges, the same bounds Bitwarden's clients enforce (web vault KDF settings;
    /// minimums also match `ARGON2ID_MIN_*` in bitwarden/sdk-internal). A malicious or broken server could
    /// otherwise send values that crash the `UInt32` conversion or exhaust memory.
    private enum Argon2Limits {
        static let memoryMiB  = 16...1024
        static let iterations = 2...10
        static let parallelism = 1...16
    }

    func makeMasterKey(password: Data, email: String, kdf: KdfParams) async throws -> Data {
        // Bitwarden normalises the KDF salt as `trim().lowercase()` (bitwarden/sdk-internal, kdf.rs `derive`).
        guard let emailData = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().data(using: .utf8) else {
            throw VaultPassCryptoServiceError.kdfFailed
        }

        logger.debug("KDF: using \(String(describing: kdf.type)) with \(kdf.iterations) iterations")

        switch kdf.type {
        case .pbkdf2:
            // Prelogin costs are server-controlled. Bound work before integer conversion
            // (RFC 8018 §5.2); retain compatibility with older low-iteration accounts.
            // Floor per KdfPolicy (Bitwarden client minimum); ceiling bounds the work.
            guard KdfPolicy.meetsMinimum(kdf) else { throw VaultPassCryptoServiceError.kdfTooWeak }
            guard kdf.iterations <= 10_000_000,
                  let rounds = UInt32(exactly: kdf.iterations) else {
                throw VaultPassCryptoServiceError.kdfFailed
            }
            return try pbkdf2SHA256(
                password: password,
                salt:     emailData,
                rounds:   rounds,
                keyLen:   32
            )
        case .argon2id:
            guard KdfPolicy.meetsMinimum(kdf) else { throw VaultPassCryptoServiceError.kdfTooWeak }
            // Argon2id requires memory + parallelism params
            guard let memory      = kdf.memory,
                  let parallelism = kdf.parallelism,
                  Argon2Limits.memoryMiB.contains(memory),
                  Argon2Limits.iterations.contains(kdf.iterations),
                  Argon2Limits.parallelism.contains(parallelism) else {
                // The server supplies these values. Refuse out-of-range ones rather than trap in
                // Argon2Swift's `UInt32` conversion or try a multi-gigabyte allocation.
                throw VaultPassCryptoServiceError.kdfFailed
            }
            // Bitwarden's Argon2id differs from the plain call in two ways (bitwarden/sdk-internal,
            // crates/bitwarden-crypto/src/keys/kdf.rs, with a test vector): the salt is SHA-256(email)
            // and the server reports the memory cost in MiB while Argon2 takes KiB. Without both the
            // derived key is wrong and the login fails with "Username or password is incorrect".
            //
            // Security goal: derive exactly the master key every other Bitwarden client derives, so the server
            // hash and the unwrapping of the user key are correct. Nothing is weakened: the salt stays a
            // SHA-256 digest and the cost parameters are the account's own.
            return try argon2idDerive(
                password:    password,
                salt:        Data(SHA256.hash(data: emailData)),
                iterations:  kdf.iterations,
                memory:      memory * 1024,
                parallelism: parallelism
            )
        }
    }

    // MARK: - stretchKey

    func stretchKey(masterKey: Data) async throws -> CryptoKeys {
        // Bitwarden Key Stretching (Security Whitepaper §4):
        //   encKey = HKDF-Expand(PRK=masterKey, info="enc", len=32)
        //   macKey = HKDF-Expand(PRK=masterKey, info="mac", len=32)
        //
        // IMPORTANT: Bitwarden uses HKDF-Expand ONLY (RFC 5869 §2.3) — it skips the
        // Extract step and uses the 32-byte masterKey directly as the PRK.
        // CryptoKit's HKDF.deriveKey() performs full HKDF (Extract + Expand), which
        // produces different output and must NOT be used here.
        //
        // Reference: bitwarden/sdk-internal CryptoService.stretchKey / jslib hkdfExpand
        let encKey = hkdfExpand(prk: masterKey, info: Data("enc".utf8), outputLength: 32)
        let macKey = hkdfExpand(prk: masterKey, info: Data("mac".utf8), outputLength: 32)
        return CryptoKeys(encryptionKey: encKey, macKey: macKey)
    }

    /// HKDF-Expand only (RFC 5869 §2.3) for a single output block (≤ 32 bytes).
    ///
    /// `T(1) = HMAC-SHA256(key=PRK, data=info || 0x01)`
    ///
    /// Bitwarden passes the masterKey directly as PRK, bypassing the Extract phase.
    /// This matches the behaviour of `CryptoFunctionService.hkdfExpand` in bitwarden/sdk.
    private func hkdfExpand(prk: Data, info: Data, outputLength: Int) -> Data {
        precondition(outputLength <= 32, "Single-block HKDF-Expand limited to 32 bytes (SHA-256 hash length)")
        let input = info + Data([0x01])   // T(0)=empty || info || counter=1
        let mac   = HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: prk))
        return Data(mac).prefix(outputLength)
    }

    // MARK: - makeServerHash

    func makeServerHash(masterKey: Data, password: Data) async throws -> String {
        // serverHash = PBKDF2-SHA256(masterKey, password, 1 iteration, 32 bytes)
        // Per Bitwarden Security Whitepaper §4: "Local Password Hash"
        let hash = try pbkdf2SHA256(password: masterKey, salt: password, rounds: 1, keyLen: 32)
        return hash.base64EncodedString()
    }

    // MARK: - decryptSymmetricKey

    func decryptSymmetricKey(encUserKey: String, stretchedKeys: CryptoKeys) async throws -> CryptoKeys {
        if DebugConfig.isEnabled {
            logger.debug("[debug] decryptSymmetricKey: encUserKey type prefix=\(String(encUserKey.prefix(2)), privacy: .public) len=\(encUserKey.count, privacy: .public)")
        }
        let enc: EncString
        do {
            enc = try EncString(string: encUserKey)
        } catch {
            logger.error("Failed to parse encUserKey EncString: \(error, privacy: .private)")
            throw VaultPassCryptoServiceError.invalidEncUserKey
        }

        // Only the authenticated format is accepted for the user key. Old accounts whose key
        // is still type 0 must be upgraded by Bitwarden first (see legacyEncryptionKey).
        guard enc.encType == .aes256Cbc_HmacSha256_B64 else {
            logger.error("encUserKey is not type 2 (type \(enc.encType.rawValue, privacy: .public)); refused")
            throw enc.encType == .aes256Cbc_B64 ? VaultPassCryptoServiceError.legacyEncryptionKey
                : VaultPassCryptoServiceError.invalidEncUserKey
        }
        let keyData: Data
        do {
            keyData = try enc.decrypt(keys: stretchedKeys)
        } catch {
            logger.error("Failed to decrypt encUserKey: \(error, privacy: .private)")
            throw VaultPassCryptoServiceError.invalidEncUserKey
        }

        guard keyData.count == 64 else {
            logger.error("Decrypted symmetric key has wrong length: \(keyData.count, privacy: .public) bytes (expected 64)")
            throw VaultPassCryptoServiceError.invalidSymmetricKeyLength
        }

        return CryptoKeys(
            encryptionKey: Data(keyData.prefix(32)),
            macKey:        Data(keyData.dropFirst(32).prefix(32))
        )
    }

    // MARK: - Org key crypto (RSA-OAEP-SHA1)

    /// Decrypts the user's RSA private key from its EncString representation.
    ///
    /// - Security goal: the decrypted PKCS#8 DER bytes are returned to the caller who
    ///   must zero them immediately after passing to `unwrapOrgKey`. The bytes are NEVER
    ///   logged (Constitution §III — "no secrets in logs").
    ///
    /// - The `privateKey` field in the sync profile is a Type-2 EncString (AES-256-CBC +
    ///   HMAC-SHA256) encrypted with the vault symmetric key. Decrypting it yields the
    ///   PKCS#8 DER-encoded RSA-2048 private key.
    func decryptRSAPrivateKey(encPrivateKey: String, vaultKeys: CryptoKeys) throws -> Data {
        let enc: EncString
        do {
            enc = try EncString(string: encPrivateKey)
        } catch {
            logger.error("decryptRSAPrivateKey: failed to parse EncString: \(error, privacy: .private)")
            throw VaultPassCryptoServiceError.invalidEncUserKey
        }
        // The private key must be authenticated (type 2); a type-0 copy is a downgrade.
        guard enc.encType == .aes256Cbc_HmacSha256_B64 else {
            logger.error("decryptRSAPrivateKey: type \(enc.encType.rawValue, privacy: .public) refused")
            throw VaultPassCryptoServiceError.invalidEncUserKey
        }
        do {
            return try enc.decrypt(keys: vaultKeys)
        } catch {
            logger.error("decryptRSAPrivateKey: AES-CBC decryption failed: \(error, privacy: .private)")
            throw VaultPassCryptoServiceError.invalidEncUserKey
        }
    }

    /// Unwraps an organization's symmetric key using the user's RSA private key.
    ///
    /// - Algorithm: RSA-OAEP-SHA1 via `Security.framework`.
    ///   `kSecKeyAlgorithmRSAEncryptionOAEPSHA1` — SHA-1 is used here because it is the
    ///   Bitwarden protocol requirement (Security Whitepaper §4), not a free choice.
    ///   RSA-OAEP with SHA-1 is secure for key transport; the SHA-1 collision weakness
    ///   applies only to digital signatures, not OAEP key wrapping.
    ///   Reference: Bitwarden Security Whitepaper §4 — "Organization Key Wrapping".
    ///
    /// - PKCS#8 stripping: Bitwarden stores the RSA private key as a PKCS#8-wrapped blob.
    ///   `SecKeyCreateWithData` (kSecAttrKeyTypeRSA) requires the raw PKCS#1 RSAPrivateKey
    ///   DER bytes, not the PKCS#8 wrapper. The PKCS#8 outer structure is:
    ///     SEQUENCE {
    ///       INTEGER (version = 0)
    ///       SEQUENCE { OID rsaEncryption, NULL }  ← AlgorithmIdentifier
    ///       OCTET STRING { <PKCS#1 RSAPrivateKey> }
    ///     }
    ///   We skip the outer SEQUENCE + INTEGER + SEQUENCE (AlgorithmIdentifier) + OCTET STRING
    ///   header bytes to reach the raw PKCS#1 content.
    ///
    /// - Type-4 EncString: org key EncStrings use type "4." followed by base64-encoded
    ///   RSA ciphertext. There is no IV or MAC — the authentication is provided by the
    ///   RSA-OAEP padding scheme itself.
    func unwrapOrgKey(encOrgKey: String, rsaPrivateKey: Data) throws -> CryptoKeys {
        // Parse Type-4 EncString: "4.<base64-ciphertext>"
        let rsaCiphertext = try parseType4EncString(encOrgKey)

        // Strip PKCS#8 wrapper to obtain raw PKCS#1 RSAPrivateKey DER bytes.
        let pkcs1Bytes = try stripPKCS8Header(from: rsaPrivateKey)

        // Import the RSA private key via Security.framework.
        // kSecAttrKeyTypeRSA + kSecAttrKeyClassPrivate + raw PKCS#1 DER.
        var importError: Unmanaged<CFError>?
        let keyAttributes: [String: Any] = [
            kSecAttrKeyType as String:  kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 2048
        ]
        guard let secKey = SecKeyCreateWithData(pkcs1Bytes as CFData, keyAttributes as CFDictionary, &importError) else {
            let err = importError?.takeRetainedValue()
            logger.fault("unwrapOrgKey: SecKeyCreateWithData failed: \(err.debugDescription, privacy: .public)")
            throw VaultPassCryptoServiceError.invalidEncUserKey
        }

        // Decrypt org key bytes using RSA-OAEP-SHA1.
        // SHA-1 is mandated by the Bitwarden protocol — not a free choice.
        var decryptError: Unmanaged<CFError>?
        guard let orgKeyData = SecKeyCreateDecryptedData(
            secKey,
            .rsaEncryptionOAEPSHA1,
            rsaCiphertext as CFData,
            &decryptError
        ) as Data? else {
            let err = decryptError?.takeRetainedValue()
            logger.fault("unwrapOrgKey: RSA-OAEP-SHA1 decryption failed: \(err.debugDescription, privacy: .public)")
            throw VaultPassCryptoServiceError.invalidEncUserKey
        }

        guard orgKeyData.count == 64 else {
            logger.fault("unwrapOrgKey: decrypted org key has wrong length \(orgKeyData.count, privacy: .public) (expected 64)")
            throw VaultPassCryptoServiceError.invalidSymmetricKeyLength
        }

        return CryptoKeys(
            encryptionKey: Data(orgKeyData.prefix(32)),
            macKey:        Data(orgKeyData.dropFirst(32).prefix(32))
        )
    }

    /// Parses a Type-4 EncString ("4.<base64>") and returns the raw ciphertext bytes.
    ///
    /// Type-4 is used for RSA-encrypted payloads (org keys). Unlike Type-2 (AES-CBC),
    /// it has no IV or MAC — the format is simply "4." followed by base64.
    private func parseType4EncString(_ encString: String) throws -> Data {
        guard encString.hasPrefix("4.") else {
            logger.error("parseType4EncString: expected type-4 prefix, got \(String(encString.prefix(4)), privacy: .public)")
            throw VaultPassCryptoServiceError.invalidEncUserKey
        }
        let b64 = String(encString.dropFirst(2))
        guard let data = Data(base64Encoded: b64) else {
            logger.error("parseType4EncString: base64 decoding failed")
            throw VaultPassCryptoServiceError.invalidEncUserKey
        }
        return data
    }

    /// Strips the PKCS#8 outer wrapper from DER-encoded RSA private key bytes.
    ///
    /// PKCS#8 format: SEQUENCE { INTEGER(0), SEQUENCE{OID, NULL}, OCTET STRING { <PKCS#1> } }
    /// We need the raw PKCS#1 RSAPrivateKey DER bytes inside the OCTET STRING.
    ///
    /// DER tag-length-value parsing:
    /// - 0x30 = SEQUENCE
    /// - 0x02 = INTEGER
    /// - 0x30 = SEQUENCE (AlgorithmIdentifier)
    /// - 0x04 = OCTET STRING (contains PKCS#1 content)
    ///
    /// This parser is minimal and only handles the exact PKCS#8 structure Bitwarden produces.
    /// It does not attempt to handle all DER variants.
    private func stripPKCS8Header(from pkcs8: Data) throws -> Data {
        var idx = pkcs8.startIndex

        // Helper: advance past a TLV tag and length, returning the content start and length.
        func readTLV(expectedTag: UInt8) throws -> (contentStart: Data.Index, contentLength: Int) {
            guard idx < pkcs8.endIndex, pkcs8[idx] == expectedTag else {
                throw VaultPassCryptoServiceError.invalidEncUserKey
            }
            idx = pkcs8.index(after: idx)

            // Read length (BER/DER short or long form).
            guard idx < pkcs8.endIndex else { throw VaultPassCryptoServiceError.invalidEncUserKey }
            var length: Int
            let lenByte = pkcs8[idx]
            idx = pkcs8.index(after: idx)
            if lenByte & 0x80 == 0 {
                length = Int(lenByte)
            } else {
                let numBytes = Int(lenByte & 0x7F)
                // Four bytes cover any real key; more could overflow `length` into a negative value.
                guard (1...4).contains(numBytes) else { throw VaultPassCryptoServiceError.invalidEncUserKey }
                length = 0
                for _ in 0..<numBytes {
                    guard idx < pkcs8.endIndex else { throw VaultPassCryptoServiceError.invalidEncUserKey }
                    length = (length << 8) | Int(pkcs8[idx])
                    idx = pkcs8.index(after: idx)
                }
            }
            // The server supplies this length: past the end, the index arithmetic below would trap.
            guard length <= pkcs8.distance(from: idx, to: pkcs8.endIndex) else { throw VaultPassCryptoServiceError.invalidEncUserKey }
            return (idx, length)
        }

        // Outer SEQUENCE
        let (outerContent, _) = try readTLV(expectedTag: 0x30)
        _ = outerContent  // idx is already at content start

        // INTEGER (version = 0)
        let (_, intLen) = try readTLV(expectedTag: 0x02)
        idx = pkcs8.index(idx, offsetBy: intLen)  // skip version value

        // SEQUENCE (AlgorithmIdentifier)
        let (_, algLen) = try readTLV(expectedTag: 0x30)
        idx = pkcs8.index(idx, offsetBy: algLen)  // skip AlgorithmIdentifier

        // OCTET STRING containing PKCS#1 RSAPrivateKey
        let (pkcs1Start, pkcs1Length) = try readTLV(expectedTag: 0x04)
        let pkcs1End = pkcs8.index(pkcs1Start, offsetBy: pkcs1Length)
        return pkcs8[pkcs1Start..<pkcs1End]
    }

    // MARK: - PBKDF2-SHA256 (CommonCrypto)

    /// Derives a key using PBKDF2-SHA256 via CommonCrypto `CCKeyDerivationPBKDF`.
    ///
    /// CommonCrypto implements PBKDF2 as specified in RFC 8018 §5.2 and is validated
    /// under FIPS 140-2 as part of macOS's Common Crypto library.  This function is
    /// used for both the master key derivation (where `salt = email`) and the server
    /// hash (where `salt = password`, `rounds = 1`).
    ///
    /// - Parameters:
    ///   - password: Password bytes.
    ///   - salt:     Salt bytes.
    ///   - rounds:   Iteration count (≥ 1).
    ///   - keyLen:   Desired output key length in bytes (typically 32).
    /// - Throws: `VaultPassCryptoServiceError.kdfFailed` if CommonCrypto returns a non-zero status.
    private func pbkdf2SHA256(password: Data, salt: Data, rounds: UInt32, keyLen: Int) throws -> Data {
        var derivedKey = Data(count: keyLen)
        let status = derivedKey.withUnsafeMutableBytes { dkPtr in
            password.withUnsafeBytes { pwPtr in
                salt.withUnsafeBytes { saltPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwPtr.baseAddress?.assumingMemoryBound(to: Int8.self),
                        password.count,
                        saltPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        rounds,
                        dkPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        keyLen
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw VaultPassCryptoServiceError.kdfFailed
        }
        return derivedKey
    }

    // MARK: - Argon2id (Argon2Swift)

    /// Derives a key using Argon2id via the vendored `Argon2Swift` library.
    ///
    /// Argon2id (RFC 9106) is the recommended password hashing algorithm for
    /// memory-hard key derivation.  Bitwarden uses it as an alternative to PBKDF2
    /// for accounts that have opted in.  Parameters are stored in `KdfParams`.
    ///
    /// Note: The raw hash bytes are extracted (not the Argon2 encoded string) because
    /// only the 32-byte derived key material is needed, not the self-describing hash.
    ///
    /// - Parameters:
    ///   - password:    Password bytes.
    ///   - salt:        Salt bytes (typically the lowercased email).
    ///   - iterations:  Time cost (number of passes).
    ///   - memory:      Memory cost in KiB.
    ///   - parallelism: Degree of parallelism (number of threads).
    /// - Throws: `VaultPassCryptoServiceError.kdfFailed` if Argon2Swift returns an error.
    private func argon2idDerive(
        password:    Data,
        salt:        Data,
        iterations:  Int,
        memory:      Int,
        parallelism: Int
    ) throws -> Data {
        // Argon2Swift is imported from the local vendored package.
        // The `Argon2Swift.hash(password:salt:iterations:memory:parallelism:type:)`
        // API returns a `Argon2SwiftResult`; we take `.hashData` (raw bytes).
        // `hashPasswordBytes` maps directly to the reference argon2_hash C function.
        // `.id` selects Argon2id (the hybrid variant recommended by RFC 9106 §4).
        // `length: 32` produces a 256-bit derived key suitable for AES-256 key material.
        let result = try Argon2Swift.hashPasswordBytes(
            password:    password,
            salt:        Salt(bytes: salt),
            iterations:  iterations,
            memory:      memory,
            parallelism: parallelism,
            length:      32,
            type:        .id
        )
        return result.hashData()
    }
}

// SHA-256 over the decoded OpenSSH public key blob, per OpenSSH ssh-keygen.
extension VaultPassCryptoService {
    nonisolated static func openSSHKeyFingerprint(_ publicKey: String) throws -> String {
        let parts = publicKey.split(whereSeparator: { $0.isWhitespace })
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])), !blob.isEmpty else {
            throw CipherMapperError.invalidPublicKey
        }
        return "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
}
