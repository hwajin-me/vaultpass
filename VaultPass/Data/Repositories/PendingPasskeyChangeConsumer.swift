import Foundation
import Darwin
import os.log

struct PendingPasskeyDrainResult {
    var drainedCount = 0
    var issues: [PendingPasskeyIssue] = []
    var retryPending = false
}

actor PendingPasskeyChangeConsumer {
    private let queue: PendingPasskeyChangeQueue
    private var draining = false
    private let logger = Logger(subsystem: "com.vaultpass", category: "PendingPasskeys")
    init(queue: PendingPasskeyChangeQueue) { self.queue = queue }

    /// Reuse a drain snapshot and update it after each successful write.
    /// Reapply only the selected credential so concurrent server fields survive.
    /// Permanent failures are retained in quarantine; transient failures retry later.
    /// Summaries never include server bodies or credential identifiers.
    func drain(api: any VaultPassAPIClientProtocol, keys: CryptoKeys, orgKeys: [String: CryptoKeys], accountID: String? = nil, initialCiphers: [RawCipher]? = nil,
               validateSession: @Sendable () async throws -> Void) async throws -> PendingPasskeyDrainResult {
        guard !draining else { return PendingPasskeyDrainResult(retryPending: true) }
        draining = true
        defer { draining = false }
        var result = PendingPasskeyDrainResult()
        var ciphers = initialCiphers
        let drainLock: Int32
        do { drainLock = try await queue.acquireLock(.drain) }
        catch {
            logger.error("Pending passkey queue is temporarily unavailable")
            result.retryPending = true
            return result
        }
        defer { close(drainLock) }
        // Another account's saves wait for that account's own sync.
        let records = try await queue.records().filter {
            !$0.kind.survivesLock || $0.accountID == accountID || ($0.kind == .passkeyAdded && $0.accountID == nil)
        }
        var blockedCiphers = Set(records.filter { $0.failureReason != nil }.map(\.cipherId))
        var blockedCredentials = Set(records.filter { $0.failureReason != nil }.map(\.credentialID))
        result.issues = records.compactMap { record in
            record.failureReason.map { PendingPasskeyIssue(id: record.id, reason: $0) }
        }
        result.issues += try await queue.failedIssues(accountID: accountID).filter { issue in !result.issues.contains(where: { $0.id == issue.id }) }
        for record in records {
            // Legacy records cannot establish account ownership and must never replay.
            guard let accountID, record.accountID == accountID else {
                logger.error("Dropping pending passkey record with unknown or different account")
                _ = try await queue.acknowledge(record)
                continue
            }
            if record.failureReason != nil || blockedCiphers.contains(record.cipherId) || blockedCredentials.contains(record.credentialID) { continue }
            try await validateSession()
            guard try await queue.generation() == record.revocationGeneration else { throw PendingPasskeyChangeError.revoked }
            do {
                try PendingPasskeyChangeQueue.validateCiphertext(record.encryptedCipher)
                let target = try JSONDecoder().decode(RawCipher.self, from: record.encryptedCipher)
                if record.kind == .passwordAdded {
                    try PendingPasskeyChange.validatePassword(target, isNew: record.isNewCipher == true, account: accountID)
                    guard target.id == record.cipherId else { throw PendingPasskeyChangeError.invalidPayload }
                    if try await queue.createdCipherID(for: record.cipherId) != nil {
                        if try await queue.acknowledge(record) { result.drainedCount += 1 }
                        continue
                    }
                }
                if record.isNewCipher == true, try await queue.createdCipherID(for: record.cipherId) == nil {
                    guard record.kind == .passkeyAdded || record.kind == .passwordAdded else { throw PendingPasskeyChangeError.invalidPayload }
                    try await checkSession(validateSession)
                    guard try await queue.generation() == record.revocationGeneration else { throw PendingPasskeyChangeError.revoked }
                    if let status = try await queue.createAttemptState(record.id) {
                        if status != 0 { throw PendingPasskeyChangeError.rejected(status: status) }
                        // Sync must succeed before another POST. Only decrypt identifiers;
                        // unrelated private fields and malformed credentials stay opaque.
                        let snapshot = try await api.fetchSync()
                        ciphers = snapshot.ciphers
                        if record.kind == .passwordAdded {
                            // A deleted match also proves the POST succeeded. Never resurrect it.
                            let matches = snapshot.ciphers.filter { PendingPasskeyChange.matchesPassword(target, $0) }
                            guard matches.count <= 1 else { throw PendingPasskeyChangeError.invalidPayload }
                            if let match = matches.first {
                                try await queue.recordCreatedCipherID(match.id, for: record.cipherId)
                            }
                        } else {
                            for candidate in snapshot.ciphers where candidate.deletedDate == nil && candidate.organizationId == target.organizationId {
                                let wrapping: CryptoKeys
                                if let org = candidate.organizationId {
                                    guard let orgKey = orgKeys[org] else { throw VaultError.organizationKeyUnavailable(org) }
                                    wrapping = orgKey
                                } else { wrapping = keys }
                                if try await CipherMapper().containsPasskey(record.credentialID, in: candidate, wrappingKeys: wrapping) {
                                    try await queue.recordCreatedCipherID(candidate.id, for: record.cipherId)
                                    break
                                }
                            }
                        }
                        if try await queue.createdCipherID(for: record.cipherId) != nil {
                            _ = try await queue.acknowledge(record)
                            result.drainedCount += 1
                            continue
                        }
                        // A missing match cannot distinguish a failed POST from a later
                        // server edit. Keep the encrypted local login, never POST it twice.
                        if record.kind == .passwordAdded {
                            let reason = PendingPasskeyIssue.unconfirmedPassword
                            try await queue.quarantine(record, reason: reason)
                            result.issues.append(PendingPasskeyIssue(id: record.id, reason: reason))
                            continue
                        }
                    }
                    try await checkSession(validateSession)
                    guard try await queue.generation() == record.revocationGeneration else { throw PendingPasskeyChangeError.revoked }
                    try await queue.recordCreateAttempt(record.id)
                    let created: RawCipher
                    do { created = try await api.createCipher(cipher: target) }
                    catch let error as URLError where record.kind == .passwordAdded &&
                        [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code) {
                        try await queue.resetPasswordAttempt(record)
                        throw error
                    }
                    catch APIError.httpError(let status, _) where record.kind == .passwordAdded &&
                        [401, 408, 429].contains(status) {
                        try await queue.resetPasswordAttempt(record)
                        throw SyncError.networkUnavailable
                    }
                    catch APIError.httpError(let status, _) where (400..<500).contains(status) {
                        try await queue.recordCreateAttempt(record.id, status: status)
                        throw PendingPasskeyChangeError.rejected(status: status)
                    }
                    ciphers?.append(created)
                    try await queue.recordCreatedCipherID(created.id, for: record.cipherId)
                    if try await queue.acknowledge(record) { result.drainedCount += 1 }
                    continue
                }
                guard record.kind != .passwordAdded else { throw PendingPasskeyChangeError.invalidPayload }
                let serverID = try await queue.createdCipherID(for: record.cipherId) ?? record.cipherId
                if ciphers == nil { ciphers = try await api.fetchSync().ciphers }
                let fresh = ciphers?.first { $0.id == serverID && $0.deletedDate == nil }
                guard let fresh else { throw APIError.httpError(statusCode: 404, body: "") }
                let wrappingKeys: CryptoKeys
                if let org = fresh.organizationId {
                    guard let orgKey = orgKeys[org] else { throw VaultError.organizationKeyUnavailable(org) }
                    wrappingKeys = orgKey
                } else { wrappingKeys = keys }
                let merged = try await CipherMapper().reapplyingPendingPasskey(record, target: target, fresh: fresh, keys: wrappingKeys, resolvedCipherID: serverID)
                try await checkSession(validateSession)
                guard try await queue.generation() == record.revocationGeneration else { throw PendingPasskeyChangeError.revoked }
                if let merged {
                    let updated: RawCipher
                    do { updated = try await api.updateCipher(id: serverID, cipher: merged) }
                    catch let error where Self.isConflict(error) {
                        // A concurrent server edit invalidates the snapshot. Revalidate the
                        // credential against fresh fields before retrying this one PUT.
                        ciphers = try await api.fetchSync().ciphers
                        guard let latest = ciphers?.first(where: { $0.id == serverID && $0.deletedDate == nil }) else {
                            throw PendingPasskeyChangeError.cipherDeleted(serverID)
                        }
                        guard latest.organizationId == fresh.organizationId else {
                            throw PendingPasskeyChangeError.invalidPayload
                        }
                        let retry = try await CipherMapper().reapplyingPendingPasskey(record, target: target,
                            fresh: latest, keys: wrappingKeys, resolvedCipherID: serverID)
                        try await checkSession(validateSession)
                        guard try await queue.generation() == record.revocationGeneration else { throw PendingPasskeyChangeError.revoked }
                        if let retry { updated = try await api.updateCipher(id: serverID, cipher: retry) }
                        else { updated = latest }
                    }
                    ciphers?.removeAll { $0.id == serverID }
                    ciphers?.append(updated)
                }
                if try await queue.acknowledge(record) { result.drainedCount += 1 }
            } catch {
                if case APIError.httpError(statusCode: 401, body: _) = error { throw SyncError.networkUnavailable }
                // The token refresh failed or the session ended: not a verdict on this record.
                if error is SyncError { throw error }
                if let session = error as? SessionFailure { throw session.underlying }
                if case PendingPasskeyChangeError.revoked = error { throw error }
                if error is VaultPassCryptoServiceError { throw error }
                if case VaultError.vaultLocked = error { throw error }
                let reason: String?
                switch error {
                case APIError.httpError(let status, _) where (400..<500).contains(status):
                    reason = status == 404 ? "cipherDeleted" : "rejected"
                case PendingPasskeyChangeError.rejected: reason = "rejected"
                case PendingPasskeyChangeError.cipherDeleted: reason = "cipherDeleted"
                case PendingPasskeyChangeError.invalidPayload, is DecodingError, is PasskeyError:
                    reason = "invalidPayload"
                case VaultError.organizationKeyUnavailable: reason = "organizationKeyUnavailable"
                default: reason = nil
                }
                if let reason {
                    try await queue.quarantine(record, reason: reason)
                    result.issues.append(PendingPasskeyIssue(id: record.id, reason: reason))
                    blockedCiphers.insert(record.cipherId)
                    blockedCredentials.insert(record.credentialID)
                    logger.error("Pending passkey change quarantined: \(reason, privacy: .public)")
                } else {
                    logger.error("Pending passkey drain deferred")
                    result.retryPending = true
                    return result
                }
            }
        }
        return result
    }
    /// `updateCipher` reports a stale revision as `VaultError.revisionConflict`, not as its status.
    private static func isConflict(_ error: any Error) -> Bool {
        if case VaultError.revisionConflict = error { return true }
        if case APIError.httpError(statusCode: 409, body: _) = error { return true }
        return false
    }

    private struct SessionFailure: Error { let underlying: Error }
    private func checkSession(_ validate: @Sendable () async throws -> Void) async throws {
        do { try await validate() } catch { throw SessionFailure(underlying: error) }
    }

}
