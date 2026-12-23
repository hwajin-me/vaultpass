import Foundation
import os.log

// Cipher endpoints: fetch, create (personal and organization), update, partial update and move, collections, share, delete and restore.
// Split out of VaultPassAPIClient.swift; shared state and request plumbing stay there.
extension VaultPassAPIClientImpl {
    // MARK: - encryptedFor

    /// Newer Bitwarden servers (Vaultwarden 1.37 among them, web-v2025.6.0 and later) reject cipher
    /// writes without `encryptedFor`, the id of the authenticated user, with
    /// `missing field encryptedFor`. The id is the `sub` claim of the access token (a JWT).
    ///
    /// Security goal: the server compares `encryptedFor` with the user behind the access token and refuses a
    /// cipher that was not encrypted for that user. The token is only read locally here to learn the id; it is
    /// never logged and goes nowhere beyond the `Authorization` header it already travels in.
    private func currentUserId() -> String? {
        guard let token = accessToken else { return nil }
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = claims["sub"] as? String else { return nil }
        return sub
    }

    /// Encodes `body` as JSON and adds `encryptedFor`. For the org wrapper
    /// (`{ cipher: ..., collectionIds: ... }`) pass `nestedIn: "cipher"`.
    private func encodeCipherBody<T: Encodable>(_ body: T, nestedIn key: String? = nil) throws -> Data {
        let data = try JSONEncoder().encode(body)
        guard let userId = currentUserId(),
              var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
        if let key {
            guard var nested = object[key] as? [String: Any] else { return data }
            nested["encryptedFor"] = userId
            // `attachments` in a request is a legacy ID-to-name map; the response array does not
            // decode there. Rewrapped keys travel in `attachments2` instead.
            nested["attachments"] = nil
            object[key] = nested
        } else {
            object["encryptedFor"] = userId
            object["attachments"] = nil
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// Bitwarden answers 400 "…is out of date", Vaultwarden 400 "…out of date. Resync the client…".
    static func isRevisionConflict(code: Int, body: String) -> Bool {
        code == 409 || (code == 400 && ["out of date", "resync", "revision"].contains { body.localizedCaseInsensitiveContains($0) })
    }

    // MARK: - updateCipher

    func fetchCipher(id: String) async throws -> RawCipher {
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        var request = baseRequest(url: apiRoot(base).appendingPathComponent("ciphers/\(id)"))
        authorize(&request)
        return try await perform(request: request)
    }

    func updateCipher(id: String, cipher: RawCipher) async throws -> RawCipher {
        try requireTrustedCipher(id)
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        try requireTrustedOrganization(cipher.organizationId)
        let url = apiRoot(base).appendingPathComponent("ciphers/\(id)")

        if DebugConfig.isEnabled {
            logger.debug("[debug] updateCipher → PUT \(url.absoluteString, privacy: .private)")
        }

        var request = baseRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&request)

        // Encode the re-encrypted RawCipher as the request body.
        // Field values are already EncStrings — no plaintext leaves the device.
        guard var object = try JSONSerialization.jsonObject(with: encodeCipherBody(cipher)) as? [String: Any] else { throw APIError.decodingFailed }
        object["lastKnownRevisionDate"] = cipher.revisionDate
        request.httpBody = try JSONSerialization.data(withJSONObject: object)

        let updated: RawCipher
        do { updated = try await perform(request: request) }
        catch APIError.httpError(let code, let body) where Self.isRevisionConflict(code: code, body: body) {
            throw VaultError.revisionConflict
        }
        if DebugConfig.isEnabled {
            logger.debug("[debug] updateCipher ← id=\(updated.id, privacy: .private)")
        }
        return updated
    }

    // MARK: - updateCipherCollections

    func updateCipherCollections(id: String, collectionIds: [String]) async throws {
        try requireTrustedCipher(id)
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        let url = apiRoot(base).appendingPathComponent("ciphers/\(id)/collections")
        var request = baseRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&request)
        let body = ["collectionIds": collectionIds]
        request.httpBody = try JSONEncoder().encode(body)
        try await performEmpty(request: request)
    }

    func tryBulkDeleteCiphers(ids: [String], permanent: Bool) async throws -> Bool {
        guard ids.count > 1 else { return false }
        for id in ids { try requireTrustedCipher(id) }
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        let path = permanent ? "ciphers" : "ciphers/delete"
        var request = baseRequest(url: apiRoot(base).appendingPathComponent(path))
        request.httpMethod = permanent ? "DELETE" : "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&request)
        request.httpBody = try JSONEncoder().encode(["ids": ids])
        do {
            try await performEmpty(request: request)
            return true
        } catch APIError.httpError(let code, _) where [404, 405, 501].contains(code) {
            return false
        }
    }

    // MARK: - softDeleteCipher

    func softDeleteCipher(id: String) async throws {
        try requireTrustedCipher(id)
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        // PUT /api/ciphers/{id}/delete — soft-delete (moves to Trash, sets deletedDate).
        // Do NOT use DELETE /api/ciphers/{id} here; that endpoint permanently removes the cipher.
        let url = apiRoot(base).appendingPathComponent("ciphers/\(id)/delete")

        if DebugConfig.isEnabled {
            logger.debug("[debug] softDeleteCipher → PUT \(url.absoluteString, privacy: .private)")
        }

        var request = baseRequest(url: url)
        request.httpMethod = "PUT"
        authorize(&request)

        try await performEmpty(request: request)
        if DebugConfig.isEnabled {
            logger.debug("[debug] softDeleteCipher ← ok id=\(id, privacy: .private)")
        }
    }

    // MARK: - permanentDeleteCipher

    func permanentDeleteCipher(id: String) async throws {
        try requireTrustedCipher(id)
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        let url = apiRoot(base).appendingPathComponent("ciphers/\(id)")

        if DebugConfig.isEnabled {
            logger.debug("[debug] permanentDeleteCipher → DELETE \(url.absoluteString, privacy: .private)")
        }

        var request = baseRequest(url: url)
        request.httpMethod = "DELETE"
        authorize(&request)

        try await performEmpty(request: request)
        if DebugConfig.isEnabled {
            logger.debug("[debug] permanentDeleteCipher ← ok id=\(id, privacy: .private)")
        }
    }

    // MARK: - restoreCipher

    func restoreCipher(id: String) async throws {
        try requireTrustedCipher(id)
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        let url = apiRoot(base).appendingPathComponent("ciphers/\(id)/restore")

        if DebugConfig.isEnabled {
            logger.debug("[debug] restoreCipher → PUT \(url.absoluteString, privacy: .private)")
        }

        var request = baseRequest(url: url)
        request.httpMethod = "PUT"
        authorize(&request)
        // No body — the server identifies the cipher by URL path only.
        // Sending Content-Type: application/json with a body causes Vaultwarden to return 400.

        try await performEmpty(request: request)
        if DebugConfig.isEnabled {
            logger.debug("[debug] restoreCipher ← ok id=\(id, privacy: .private)")
        }
    }

    // MARK: - archiveCipher / unarchiveCipher

    /// PUT `/api/ciphers/{id}/archive` and `/api/ciphers/{id}/unarchive`, no body.
    ///
    /// API reference (Bitwarden open source, `bitwarden/server` `CiphersController`:
    /// `PutArchive` / `PutUnarchive`, gated by the `ArchiveVaultItems` feature flag, and the
    /// clients' `DefaultCipherArchiveService`): the server sets or clears `archivedDate` on the
    /// cipher and returns a `CipherMiniResponseModel`; bulk variants `PUT /ciphers/archive` and
    /// `/ciphers/unarchive` take `{ "ids": [...] }`. Taken from that source, not from a live
    /// server in this change; the bulk routes are not used, like Trash, so each item reports
    /// its own failure. The response body is not read: the repository refetches the cipher.
    ///
    /// Servers without the feature (Vaultwarden, or the flag off) answer 404 or 405, which the
    /// repository turns into `VaultError.archiveUnsupported`. No local-only flag is ever kept.
    func archiveCipher(id: String) async throws {
        try await putArchiveState(id: id, action: "archive")
    }

    func unarchiveCipher(id: String) async throws {
        try await putArchiveState(id: id, action: "unarchive")
    }

    private func putArchiveState(id: String, action: String) async throws {
        try requireTrustedCipher(id)
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        let url = apiRoot(base).appendingPathComponent("ciphers/\(id)/\(action)")
        var request = baseRequest(url: url)
        request.httpMethod = "PUT"
        authorize(&request)
        // No body, as for restore: the cipher is identified by the path only.
        try await performEmpty(request: request)
        if DebugConfig.isEnabled {
            logger.debug("[debug] \(action, privacy: .public)Cipher ← ok id=\(id, privacy: .private)")
        }
    }

    // MARK: - createCipher

    func createCipher(cipher: RawCipher) async throws -> RawCipher {
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        try requireTrustedOrganization(cipher.organizationId)
        let url = apiRoot(base).appendingPathComponent("ciphers")

        if DebugConfig.isEnabled {
            logger.debug("[debug] createCipher → POST \(url.absoluteString, privacy: .private)")
        }

        var request = baseRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&request)
        request.httpBody = try encodeCipherBody(cipher)

        let created: RawCipher = try await perform(request: request)
        if DebugConfig.isEnabled {
            logger.debug("[debug] createCipher ← id=\(created.id, privacy: .private)")
        }
        return created
    }

    func shareCipher(id: String, cipher: RawCipher, collectionIds: [String]) async throws -> RawCipher {
        try requireTrustedCipher(id)
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        try requireTrustedOrganization(cipher.organizationId)
        var request = baseRequest(url: apiRoot(base).appendingPathComponent("ciphers")
            .appendingPathComponent(id).appendingPathComponent("share"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&request)
        guard var object = try JSONSerialization.jsonObject(with: encodeCipherBody(
            OrgCipherCreateRequest(cipher: cipher, collectionIds: collectionIds), nestedIn: "cipher")) as? [String: Any],
              var nested = object["cipher"] as? [String: Any] else { throw APIError.decodingFailed }
        nested["lastKnownRevisionDate"] = cipher.revisionDate
        // A server could list one attachment id twice; the first wins instead of a crash.
        nested["attachments2"] = Dictionary((cipher.attachments ?? []).map {
            ($0.id, ["fileName": $0.fileName, "key": $0.key])
        }, uniquingKeysWith: { first, _ in first })
        object["cipher"] = nested
        request.httpBody = try JSONSerialization.data(withJSONObject: object)
        do { return try await perform(request: request) }
        catch APIError.httpError(let code, let body) where Self.isRevisionConflict(code: code, body: body) {
            throw VaultError.revisionConflict
        }
    }

    // MARK: - createOrgCipher

    /// Wrapper body for `POST /api/ciphers/create` — Bitwarden expects `{ "cipher": ..., "collectionIds": [...] }`.
    private struct OrgCipherCreateRequest: Encodable {
        let cipher: RawCipher
        let collectionIds: [String]
    }

    func createOrgCipher(cipher: RawCipher) async throws -> RawCipher {
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        try requireTrustedOrganization(cipher.organizationId)
        let url = apiRoot(base).appendingPathComponent("ciphers/create")

        if DebugConfig.isEnabled {
            logger.debug("[debug] createOrgCipher → POST \(url.absoluteString, privacy: .private)")
        }

        var request = baseRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&request)
        let body = OrgCipherCreateRequest(cipher: cipher, collectionIds: cipher.collectionIds)
        request.httpBody = try encodeCipherBody(body, nestedIn: "cipher")

        let created: RawCipher = try await perform(request: request)
        if DebugConfig.isEnabled {
            logger.debug("[debug] createOrgCipher ← id=\(created.id, privacy: .private)")
        }
        return created
    }

    // MARK: - Cipher partial / move

    func updateCipherPartial(id: String, folderId: String?, favorite: Bool) async throws {
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        let url = apiRoot(base).appendingPathComponent("ciphers/\(id)/partial")
        var request = baseRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&request)
        var body: [String: Any] = ["favorite": favorite]
        body["folderId"] = folderId as Any
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        try await performEmpty(request: request)
    }

    func moveCiphersToFolder(ids: [String], folderId: String?) async throws {
        guard let base = baseURL else { throw APIError.baseURLNotSet }
        let url = apiRoot(base).appendingPathComponent("ciphers/move")
        var request = baseRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&request)
        var body: [String: Any] = ["ids": ids]
        if let folderId { body["folderId"] = folderId }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        try await performEmpty(request: request)
    }
}
