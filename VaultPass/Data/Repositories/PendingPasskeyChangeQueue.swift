import CryptoKit
import Foundation
import Darwin
import os.log

nonisolated enum PendingPasskeyChangeError: Error, LocalizedError {
    case revoked, invalidPayload, cipherDeleted(String), rejected(status: Int)
    var errorDescription: String? {
        switch self {
        case .cipherDeleted: "The passkey login was deleted on the server."
        case .revoked: "Pending passkey changes were revoked."
        case .invalidPayload: "The pending passkey change is invalid."
        case .rejected(let status): "A pending passkey change was rejected by the server (\(status))."
        }
    }
}

nonisolated struct PendingPasskeyChange: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case passkeyAdded, counterUpdated, passwordAdded

        /// The only copy of something AutoFill already confirmed to the user or the site. Locking
        /// ends the extension's session but must not delete these: the site would keep a passkey
        /// that exists nowhere else. A lost counter update is recovered by the next assertion.
        var survivesLock: Bool { self != .counterUpdated }
    }
    // Fresh randomized ciphertext identifies this POST even when the server assigns a new ID.
    static func matchesPassword(_ target: RawCipher, _ candidate: RawCipher) -> Bool {
        candidate.type == 1 && candidate.organizationId == nil && candidate.name == target.name &&
        candidate.login?.password == target.login?.password && candidate.login?.username == target.login?.username &&
        candidate.login?.uris?.map { $0.uri } == target.login?.uris?.map { $0.uri }
    }

    static func validatePassword(_ cipher: RawCipher, isNew: Bool, account: String?) throws {
        guard isNew, account?.isEmpty == false, cipher.organizationId == nil, cipher.type == 1,
              cipher.deletedDate == nil, cipher.login?.password != nil,
              (cipher.login?.fido2Credentials ?? []).isEmpty else { throw PendingPasskeyChangeError.invalidPayload }
    }

    // Older builds scan only .json and quarantine unknown record kinds.
    var filename: String { id.uuidString + (kind == .passwordAdded ? ".password" : ".json") }

    var accountID: String? = nil
    let id: UUID
    var failureReason: String? = nil
    var isNewCipher: Bool? = nil
    let cipherId: String
    let revisionDate: String?
    let encryptedCipher: Data
    let credentialID: Data
    let kind: Kind
    let createdAt: Date
    var revocationGeneration: Data

    static func receiptName(_ localID: String) -> String {
        "created-" + Data(localID.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_") + ".receipt"
    }
}

/// Ciphertext-only outbox. Each operation owns one file, so app and extension never
/// rewrite a shared array. Atomic rename publishes complete records; 0600 is set
/// before any bytes are written. No vault key or decrypted credential is persisted.
actor PendingPasskeyChangeQueue {
    private let location: any EncryptedVaultCacheLocation
    init(location: any EncryptedVaultCacheLocation = AppGroupVaultCacheLocation()) { self.location = location }

    enum Lock: String { case drain, store }

    /// Lock order: drain then store, never the reverse. Only app consumers take
    /// drain.lock; store.lock must never span network, unlock, or UI work.
    func acquireLock(_ lock: Lock) async throws -> Int32 {
        let directory = try location.directory.appendingPathComponent("PendingPasskeys")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let fd = open(directory.appendingPathComponent(lock.rawValue + ".lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        do {
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard lock == .store, (errno == EWOULDBLOCK || errno == EAGAIN), ContinuousClock.now < deadline else {
                    throw CocoaError(.fileLocking)
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            return fd
        } catch {
            close(fd)
            Logger(subsystem: "com.vaultpass", category: "PasskeyQueue").error("Queue lock acquisition failed")
            throw error
        }
    }

    func createAttemptState(_ id: UUID) async throws -> Int? {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        let url = try location.directory.appendingPathComponent("PendingPasskeys/\(id).attempt")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(Int.self, from: Data(contentsOf: url))
    }

    /// Zero means the POST may have reached the server (also covers app crashes).
    /// A persisted 4xx blocks automatic retries while retaining the operation.
    func recordCreateAttempt(_ id: UUID, status: Int = 0) async throws {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        let url = try location.directory.appendingPathComponent("PendingPasskeys/\(id).attempt")
        try secureWrite(JSONEncoder().encode(status), to: url)
    }

    func resetPasswordAttempt(_ record: PendingPasskeyChange) async throws {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        guard record.kind == .passwordAdded, record.failureReason == nil,
              try recordsUnlocked().contains(where: { $0.id == record.id && $0.accountID == record.accountID &&
                  $0.revocationGeneration == record.revocationGeneration && $0.failureReason == nil }) else {
            throw PendingPasskeyChangeError.revoked
        }
        try removeAttempt(record.id)
    }

    private func removeAttempt(_ id: UUID) throws {
        let url = try location.directory.appendingPathComponent("PendingPasskeys/\(id).attempt")
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    func retryPassword(_ id: UUID, accountID: String) async throws {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        guard var record = try recordsUnlocked().first(where: {
            $0.id == id && $0.kind == .passwordAdded && $0.accountID == accountID &&
                $0.failureReason == PendingPasskeyIssue.unconfirmedPassword
        }) else { throw PendingPasskeyChangeError.revoked }
        try removeAttempt(id)
        record.failureReason = nil
        let url = try location.directory.appendingPathComponent("PendingPasskeys/\(record.filename)")
        try secureWrite(JSONEncoder().encode(record), to: url)
    }

    private func generationUnlocked() throws -> Data {
        let url = try location.directory.appendingPathComponent("credential-generation")
        return FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : Data()
    }

    func enqueue(cipher: RawCipher, credentialID: Data, kind: PendingPasskeyChange.Kind,
                 expectedGeneration: Data, isNewCipher: Bool = false, wrappingKeys: CryptoKeys? = nil, accountID: String? = nil,
                 validatePublish: @Sendable () async throws -> Void = {}) async throws {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        if kind == .passwordAdded {
            try PendingPasskeyChange.validatePassword(cipher, isNew: isNewCipher, account: accountID)
        }
        var cipher = cipher
        try Self.validateCiphertext(JSONEncoder().encode(cipher))
        guard try generationUnlocked() == expectedGeneration else { throw PendingPasskeyChangeError.revoked }
        if kind == .counterUpdated, let wrappingKeys {
            let token = Data((cipher.id + ":" + credentialID.base64EncodedString()).utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
            let highWater = try location.directory.appendingPathComponent("PendingPasskeys/" + token + ".counter")
            if FileManager.default.fileExists(atPath: highWater.path) {
                let previous = try JSONDecoder().decode(PendingPasskeyChange.self, from: Data(contentsOf: highWater))
                if previous.revocationGeneration == expectedGeneration && previous.accountID == accountID {
                    let fresh = try JSONDecoder().decode(RawCipher.self, from: previous.encryptedCipher)
                    let proposed = PendingPasskeyChange(id: UUID(), cipherId: cipher.id, revisionDate: cipher.revisionDate,
                        encryptedCipher: try JSONEncoder().encode(cipher), credentialID: credentialID, kind: kind,
                        createdAt: Date(), revocationGeneration: expectedGeneration)
                    cipher = try await CipherMapper().reapplyingPendingPasskey(proposed, target: cipher, fresh: fresh, keys: wrappingKeys) ?? fresh
                }
            }
            let maximum = PendingPasskeyChange(accountID: accountID, id: UUID(), cipherId: cipher.id, revisionDate: cipher.revisionDate,
                encryptedCipher: try JSONEncoder().encode(cipher), credentialID: credentialID, kind: kind,
                createdAt: Date(), revocationGeneration: expectedGeneration)
            try secureWrite(JSONEncoder().encode(maximum), to: highWater)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: highWater.path)
        }
        let payload = try JSONEncoder().encode(cipher)
        try Self.validateCiphertext(payload)
        let record = PendingPasskeyChange(accountID: accountID, id: UUID(), isNewCipher: isNewCipher, cipherId: cipher.id, revisionDate: cipher.revisionDate,
            encryptedCipher: payload, credentialID: credentialID, kind: kind, createdAt: Date(),
            revocationGeneration: expectedGeneration)
        let directory = try location.directory.appendingPathComponent("PendingPasskeys", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(".\(record.id).tmp")
        let target = directory.appendingPathComponent(record.filename)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: JSONEncoder().encode(record))
        try handle.synchronize()
        guard try generationUnlocked() == expectedGeneration else { throw PendingPasskeyChangeError.revoked }
        // Fast local session validation only; no network, unlock, or UI awaits.
        try await validatePublish()
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: target)
    }


    func createdCipherID(for localID: String) async throws -> String? {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        let url = try location.directory.appendingPathComponent("PendingPasskeys/created-" + Data(localID.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_") + ".receipt")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return String(data: try Data(contentsOf: url), encoding: .utf8)
    }

    func recordCreatedCipherID(_ serverID: String, for localID: String) async throws {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        guard !serverID.isEmpty else { throw PendingPasskeyChangeError.invalidPayload }
        let url = try location.directory.appendingPathComponent("PendingPasskeys/created-" + Data(localID.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_") + ".receipt")
        try secureWrite(Data(serverID.utf8), to: url)
    }

    private func recordsUnlocked() throws -> [PendingPasskeyChange] {
        let directory = try location.directory.appendingPathComponent("PendingPasskeys")
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let current = try generationUnlocked()
        var result: [PendingPasskeyChange] = []
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where ["json", "password"].contains(file.pathExtension) {
            let data: Data
            do { data = try Data(contentsOf: file) }
            catch let error as NSError where error.code == NSFileReadNoSuchFileError {
                Logger(subsystem: "com.vaultpass", category: "PasskeyQueue").debug("Queue record disappeared")
                continue
            }
            var record: PendingPasskeyChange
            do { record = try JSONDecoder().decode(PendingPasskeyChange.self, from: data) }
            catch {
                Logger(subsystem: "com.vaultpass", category: "PasskeyQueue").error("Malformed queue record quarantined")
                let quarantine = directory.appendingPathComponent("Quarantine")
                try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try FileManager.default.moveItem(at: file, to: quarantine.appendingPathComponent(file.lastPathComponent))
                continue
            }
            // The payload belongs to its account. Bind this read to the current
            // session so another lock still interrupts an in-flight drain.
            if record.kind.survivesLock, record.accountID != nil, record.filename == file.lastPathComponent {
                record.revocationGeneration = current
            }
            if record.revocationGeneration != current { try FileManager.default.removeItem(at: file); continue }
            result.append(record)
        }
        return result.sorted { $0.createdAt == $1.createdAt ? $0.id.uuidString < $1.id.uuidString : $0.createdAt < $1.createdAt }
    }

    func failedIssues(accountID: String? = nil) async throws -> [PendingPasskeyIssue] {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        let records = try recordsUnlocked()
        let folder = try location.directory.appendingPathComponent("PendingPasskeys/Quarantine")
        let corrupt = FileManager.default.fileExists(atPath: folder.path)
            ? try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map { PendingPasskeyIssue(id: Self.quarantineID($0), reason: "Malformed pending passkey record quarantined.") } : []
        return corrupt + records.compactMap { record in
            guard !record.kind.survivesLock || record.accountID == nil || record.accountID == accountID else { return nil }
            return record.failureReason.map { PendingPasskeyIssue(id: record.id, reason: $0) }
        }
    }

    /// The same ID at every sync, so the issue shown to the user can be discarded.
    private static func quarantineID(_ file: URL) -> UUID {
        if let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) { return id }
        let digest = Array(SHA256.hash(data: Data(file.lastPathComponent.utf8)))
        return digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    func quarantine(_ record: PendingPasskeyChange, reason: String) async throws {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        guard try recordsUnlocked().contains(where: { $0.id == record.id && $0.accountID == record.accountID && $0.revocationGeneration == record.revocationGeneration }) else { return }
        var failed = record
        failed.failureReason = reason
        let url = try location.directory.appendingPathComponent("PendingPasskeys/\(record.filename)")
        try secureWrite(JSONEncoder().encode(failed), to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func discard(_ id: UUID, accountID: String? = nil) async throws {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        guard let job = try recordsUnlocked().first(where: { $0.id == id && $0.failureReason != nil }) else {
            // A malformed file has no record; without this its warning came back at every sync.
            let folder = try location.directory.appendingPathComponent("PendingPasskeys/Quarantine")
            guard FileManager.default.fileExists(atPath: folder.path) else { return }
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                where Self.quarantineID(file) == id { try FileManager.default.removeItem(at: file) }
            return
        }
        if job.kind == .passwordAdded, accountID == nil || accountID != job.accountID {
            throw PendingPasskeyChangeError.revoked
        }
        try acknowledgeUnlocked(id)
    }

    private func acknowledgeUnlocked(_ id: UUID) throws {
        let directory = try location.directory.appendingPathComponent("PendingPasskeys")
        let passwordFile = directory.appendingPathComponent(id.uuidString + ".password")
        let url = FileManager.default.fileExists(atPath: passwordFile.path)
            ? passwordFile : directory.appendingPathComponent(id.uuidString + ".json")
        if FileManager.default.fileExists(atPath: url.path) {
            let record = try JSONDecoder().decode(PendingPasskeyChange.self, from: Data(contentsOf: url))
            let token = Data((record.cipherId + ":" + record.credentialID.base64EncodedString()).utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
            let receipt = "created-" + Data(record.cipherId.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_") + ".receipt"
            let remaining = try recordsUnlocked().filter { $0.id != id }
            var cleanup = [id.uuidString + ".attempt"]
            if !remaining.contains(where: { $0.cipherId == record.cipherId && $0.credentialID == record.credentialID }) {
                cleanup.append(token + ".counter")
            }
            if !remaining.contains(where: { $0.cipherId == record.cipherId }) { cleanup.append(receipt) }
            // Remove the password job before its retry evidence. A crash may leave
            // an orphan receipt, but can never turn an accepted POST into a fresh one.
            if record.kind == .passwordAdded { try FileManager.default.removeItem(at: url) }
            for name in cleanup {
                let side = url.deletingLastPathComponent().appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: side.path) { try FileManager.default.removeItem(at: side) }
            }
        }
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    func generation() async throws -> Data {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        return try generationUnlocked()
    }

    func records() async throws -> [PendingPasskeyChange] {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        return try recordsUnlocked()
    }

    func acknowledge(_ id: UUID) async throws {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        try acknowledgeUnlocked(id)
    }

    /// Validate the snapshot again under the same lock as deletion: revocation or
    /// account changes during a network request must never acknowledge new state.
    func acknowledge(_ record: PendingPasskeyChange) async throws -> Bool {
        let lock = try await acquireLock(.store)
        defer { close(lock) }
        guard try recordsUnlocked().contains(where: {
            $0.id == record.id && $0.accountID == record.accountID &&
            $0.revocationGeneration == record.revocationGeneration
        }) else { return false }
        try acknowledgeUnlocked(record.id)
        return true
    }

    private func secureWrite(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID()).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { unlink(temp.path) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Fail closed for unknown string fields. Only API metadata is exempt from
    /// EncString parsing (Bitwarden cipher format §4); private keys remain wrapped.
    static func validateCiphertext(_ payload: Data) throws {
        let rootMetadata: Set<String> = ["id", "organizationId", "folderId", "collectionIds", "creationDate", "revisionDate", "deletedDate"]
        func visit(_ value: Any, path: [String]) throws {
            if let string = value as? String {
                let key = path.last ?? ""
                let metadata = (path.count == 1 && rootMetadata.contains(key)) ||
                    (key == "creationDate" && path.contains("fido2Credentials")) ||
                    (key == "passwordRevisionDate" && path == ["login", key]) ||
                    (key == "lastUsedDate" && path.contains("passwordHistory")) ||
                    (path.count == 2 && path.first == "attachments" && ["id", "size", "sizeName", "url"].contains(key))
                if !metadata { _ = try EncString(string: string) }
            } else if let object = value as? [String: Any] {
                for (key, child) in object { try visit(child, path: path + [key]) }
            } else if let array = value as? [Any] {
                for child in array { try visit(child, path: path) }
            }
        }
        do { try visit(JSONSerialization.jsonObject(with: payload), path: []) }
        catch { throw PendingPasskeyChangeError.invalidPayload }
    }
}

