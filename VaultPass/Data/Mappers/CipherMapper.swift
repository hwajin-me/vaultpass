/// Bitwarden cipher mapping and organization sharing (Security Whitepaper §4).
/// Type-2 EncStrings authenticate encrypted fields. Sharing rewraps per-item keys
/// or rekeys every legacy field; attachment blobs retain their independent keys.
import Foundation
import os.log

// MARK: - CipherMapperError

/// Errors that can be thrown by `CipherMapper.map(raw:keys:)`.
nonisolated enum CipherMapperError: LocalizedError, Equatable {
    /// The cipher belongs to an organisation and is intentionally skipped in
    /// the personal vault view (organizationId != nil).
    case organisationCipherSkipped
    /// The cipher has an unknown `type` integer.
    case unsupportedCipherType(Int)
    /// A required encrypted field could not be decrypted.
    case fieldDecryptionFailed(String)
    case partiallyDecryptedReadOnly
    case nameUndecryptable
    case cipherKeyUnwrapFailed
    case preservedCipherMismatch
    case invalidPublicKey

    var errorDescription: String? {
        switch self {
        case .partiallyDecryptedReadOnly: "Some fields could not be decrypted. This item is read-only to protect its encrypted data."
        case .invalidPublicKey: "The SSH public key is not in OpenSSH format."
        default: nil
        }
    }
}

/// Wire state stays in Data. Domain/Presentation can only retain its opaque handle.
nonisolated final class PreservedCipher: CipherPreservedState {
    let raw: RawCipher
    let failedFieldNames: [String]
    /// Sharing rekeys every field, so unlike an edit it must reject any failure.
    var hasUnreadableFields: Bool { CipherDecryptionFailure.blocksEditing(failedFieldNames) }
    init(_ raw: RawCipher, failedFieldNames: [String] = []) { self.raw = raw; self.failedFieldNames = failedFieldNames }
}

/// Passkeys received through Credential Exchange for an item that does not exist yet.
/// Private keys stay inside CryptoKit handles until `toRawCipher` encrypts them with the
/// new item's key; the handle is dropped with the import preview (and on lock).
nonisolated final class ImportedPasskeys: CipherPreservedState {
    let credentials: [CryptoKitPasskeyCredential]
    init(_ credentials: [CryptoKitPasskeyCredential]) { self.credentials = credentials }
}

// MARK: - CipherMapper

/// Transforms a `RawCipher` (wire-format, encrypted) into a `VaultItem` (domain,
/// decrypted) using the provided symmetric `CryptoKeys`.
///
/// **Responsibilities** (single responsibility per §III of the project constitution):
/// - Decrypt each EncString field using AES-256-CBC + HMAC-SHA256 (EncString type-2).
///   Decryption is eager (at sync time, inside the mapper) rather than lazy (at display
///   time, inside Views). This keeps `VaultItem` domain entities as plain decrypted
///   Swift structs, so the Presentation layer never imports or calls crypto code.
///   Decryption failures are surfaced once during sync rather than scattered across the UI.
/// - Map the raw `type` integer to a typed `ItemContent` enum case.
/// - Filter out organisation ciphers (`organizationId != nil`) — personal vault only.
/// - Map raw `RawField` array to `[CustomField]` domain values.
///
/// **What this class does NOT do**:
/// - Network I/O.
/// - Keychain access.
/// - KDF derivation.
// `Sendable`: all state is immutable (let properties, nonisolated(unsafe) static).
nonisolated final class CipherMapper: Sendable {

    // A fresh mapper owns each projection; the lock satisfies concurrent Sendable access.
    private final class Diagnostics: @unchecked Sendable {
        private let lock = NSLock()
        private var fields: [String] = []
        func record(_ field: String) { lock.lock(); defer { lock.unlock() }; if !fields.contains(field) { fields.append(field) } }
        var names: [String] { lock.lock(); defer { lock.unlock() }; return fields }
    }
    private let diagnostics: Diagnostics?
    init() { diagnostics = nil }
    private init(diagnostics: Diagnostics) { self.diagnostics = diagnostics }

    static func failure(raw: RawCipher, error: Error) -> CipherDecryptionFailure {
        let reason: String
        switch error {
        case CipherMapperError.unsupportedCipherType(let type): reason = "unsupportedCipherType(\(type))"
        case CipherMapperError.nameUndecryptable: reason = "nameUndecryptable"
        case CipherMapperError.cipherKeyUnwrapFailed: reason = "cipherKeyUnwrapFailed"
        case EncStringError.macMismatch: reason = "macMismatch"
        case EncStringError.malformedEncString: reason = "malformedEncString"
        case EncStringError.unsupportedEncType: reason = "wrongKeyType"
        case CipherMapperError.organisationCipherSkipped: reason = "organizationKeyUnavailable"
        default: reason = "damagedData"
        }
        return CipherDecryptionFailure(cipherID: raw.id, cipherType: raw.type,
            isOrganization: raw.organizationId != nil, reason: reason, failedFieldNames: [])
    }

    static func partialFailure(raw: RawCipher, item: VaultItem) -> CipherDecryptionFailure? {
        guard let state = item.content.updateContext?.state as? PreservedCipher,
              !state.failedFieldNames.isEmpty else { return nil }
        return CipherDecryptionFailure(cipherID: raw.id, cipherType: raw.type,
            isOrganization: raw.organizationId != nil, reason: "partialDecryption",
            failedFieldNames: state.failedFieldNames)
    }

    private let attachmentMapper = AttachmentMapper()

    private static let logger = Logger(subsystem: "com.vaultpass", category: "CipherMapper")

    private nonisolated(unsafe) static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    // MARK: - Public API

    /// Maps a single `RawCipher` to a `VaultItem` and returns the effective cipher key.
    ///
    /// The returned tuple is used by:
    /// - **Callers that only need the item** (`SyncRepositoryImpl`, `VaultRepositoryImpl.update`,
    ///   `VaultRepositoryImpl.create`): destructure and discard the `cipherKey` value.
    /// - **`SyncRepositoryImpl`**: collect all `cipherKey` values and populate `VaultKeyCache`.
    ///
    /// **Effective cipher key derivation** (Bitwarden Security Whitepaper §4):
    /// - If `raw.key` is non-nil (cipher has a per-item symmetric key), decrypt it with the
    ///   vault key and return the 64-byte plaintext as the effective key.
    /// - If `raw.key` is nil, the cipher uses the vault-level key directly — return
    ///   `keys.encryptionKey + keys.macKey` (64 bytes).
    ///
    /// - Parameters:
    ///   - raw:      The encrypted wire-format cipher from the sync response.
    ///   - vaultKeys: The personal vault symmetric key pair (used for personal ciphers).
    ///   - orgKeys:  Snapshot of `OrgKeyCache` keyed by organization ID. Pass `[:]` when
    ///               no org key support is available (personal-only vault).
    /// - Returns: A tuple of the decrypted `VaultItem` and its 64-byte effective cipher key.
    /// - Throws: `CipherMapperError.organisationCipherSkipped` when the cipher's org key is absent from `orgKeys`.
    /// - Throws: `CipherMapperError.unsupportedCipherType` for unknown type integers.
    /// - Throws: `EncStringError` or `CipherMapperError.fieldDecryptionFailed` on decryption failure.
    func map(raw: RawCipher, vaultKeys: CryptoKeys, orgKeys: [String: CryptoKeys] = [:]) throws -> (item: VaultItem, cipherKey: Data) {
        try CipherMapper(diagnostics: Diagnostics()).mapProjection(raw: raw, vaultKeys: vaultKeys, orgKeys: orgKeys)
    }

    private func mapProjection(raw: RawCipher, vaultKeys: CryptoKeys, orgKeys: [String: CryptoKeys]) throws -> (item: VaultItem, cipherKey: Data) {
        guard (1...5).contains(raw.type) else { throw CipherMapperError.unsupportedCipherType(raw.type) }

        // Select the key to use for this cipher.
        // Org ciphers use the org's symmetric key; personal ciphers use the vault key.
        let activeKeys: CryptoKeys
        if let orgId = raw.organizationId {
            guard let orgKey = orgKeys[orgId] else {
                // Org key not available (org sync not yet complete, or org key unwrap failed).
                // Skip this cipher rather than showing garbled content.
                throw CipherMapperError.organisationCipherSkipped
            }
            activeKeys = orgKey
        } else {
            activeKeys = vaultKeys
        }

        let fallbackDate = Date(timeIntervalSince1970: 0)
        let creationDate  = raw.creationDate.flatMap(Self.parseDate) ?? fallbackDate
        let revisionDate  = raw.revisionDate.flatMap(Self.parseDate) ?? fallbackDate

        // Effective cipher key: per-item key if present, otherwise the active (vault or org) key.
        // Reference: Bitwarden Security Whitepaper §4 — "Cipher Key Wrapping".
        // Must be resolved BEFORE attachment mapping so that attachment filenames are
        // decrypted with the correct key — ciphers that have a per-item key use it for
        // their attachments too (active key would cause MAC verification failures).
        let cipherKey: Data
        do { cipherKey = try resolveCipherKey(raw.key, wrappingKeys: activeKeys) }
        catch { throw CipherMapperError.cipherKeyUnwrapFailed }

        // Build CryptoKeys from the resolved 64-byte cipher key (first 32 bytes = enc, last 32 = mac).
        let effectiveKeys = CryptoKeys(
            encryptionKey: cipherKey.prefix(32),
            macKey:        cipherKey.suffix(32)
        )

        let name   = try decryptRequired(raw.name, field: "name", keys: effectiveKeys)
        let notes  = try raw.notes.map { try decryptRequired($0, field: "notes", keys: effectiveKeys) }
        let fields = try mapFields(raw.fields ?? [], keys: effectiveKeys)

        var content: ItemContent = try mapContent(
            type:   raw.type,
            raw:    raw,
            notes:  notes,
            fields: fields,
            keys:   effectiveKeys
        )



        // Map attachments using the cipher's effective key, not the raw vault key.
        // Attachment filenames are encrypted under the same key as the cipher's fields.
        let attachments: [Attachment] = (raw.attachments ?? []).compactMap { dto in
            do {
                if !dto.key.isEmpty {
                    do { _ = try EncString(string: dto.key).decrypt(keys: effectiveKeys) }
                    catch { diagnostics?.record("attachment.key"); return nil }
                }
                return try attachmentMapper.map(dto, cipherKey: effectiveKeys)
            } catch {
                diagnostics?.record("attachment.fileName")
                return nil
            }
        }

        content.updateContext = CipherUpdateContext(state: PreservedCipher(raw, failedFieldNames: diagnostics?.names ?? []))
        let item = VaultItem(
            id:             raw.id,
            name:           name,
            isFavorite:     raw.favorite,
            isDeleted:      raw.deletedDate != nil,
            creationDate:   creationDate,
            revisionDate:   revisionDate,
            content:        content,
            reprompt:       raw.reprompt ?? 0,
            attachments:    attachments,
            folderId:       raw.folderId,
            organizationId: raw.organizationId,
            collectionIds:  raw.collectionIds,
            access:         ItemAccess(edit: CipherDecryptionFailure.blocksEditing(diagnostics?.names ?? []) ? false : raw.edit, viewPassword: raw.viewPassword,
                                       delete: raw.permission("delete"), restore: raw.permission("restore")),
            // Unparseable dates count as archived (now) rather than silently un-archiving an item
            // the server says is archived; the next sync replaces the value.
            archivedDate:   raw.archivedDate.map { Self.parseDate($0) ?? Date() }
        )
        return (item: item, cipherKey: cipherKey)
    }

    /// Backward-compatible overload — passes empty orgKeys (personal vault, no org support).
    func map(raw: RawCipher, keys: CryptoKeys) throws -> (item: VaultItem, cipherKey: Data) {
        try map(raw: raw, vaultKeys: keys, orgKeys: [:])
    }

    /// Bitwarden Security Whitepaper §4, “Sharing”: a cipher with its own key only
    /// needs that key rewrapped. Legacy ciphers require every EncString (including
    /// passkey private material, checksums, history and attachment keys) to be rekeyed.
    /// Attachments with independent file keys keep their blobs; legacy blobs encrypted
    /// directly with the personal key must be removed or re-uploaded before sharing.
    /// Work from preserved wire state, not the intentionally reduced editor model.
    func share(item: VaultItem, personalKeys: CryptoKeys, organizationKeys: CryptoKeys,
               organizationId: String, collectionIds: [String]) throws -> RawCipher {
        if let state = item.content.updateContext?.state as? PreservedCipher, !state.failedFieldNames.isEmpty { throw CipherMapperError.partiallyDecryptedReadOnly }
        guard var original = (item.content.updateContext?.state as? PreservedCipher)?.raw,
              original.id == item.id else { throw CipherMapperError.preservedCipherMismatch }
        let data = try resolveCipherKey(original.key, wrappingKeys: personalKeys)
        let effectiveKeys = CryptoKeys(encryptionKey: data.prefix(32), macKey: data.suffix(32))
        // Folder moves and favorites can change after the preserved copy was taken.
        original.folderId = item.folderId
        original.favorite = item.isFavorite
        original.attachments = try item.attachments.map {
            AttachmentDTO(id: $0.id, fileName: try encryptString($0.fileName, keys: effectiveKeys), key: $0.encryptedKey, size: String($0.size), sizeName: $0.sizeName, url: $0.url)
        }
        return try share(raw: original, personalKeys: personalKeys, organizationKeys: organizationKeys,
                         organizationId: organizationId, collectionIds: collectionIds)
    }

    func share(raw: RawCipher, personalKeys: CryptoKeys, organizationKeys: CryptoKeys,
               organizationId: String, collectionIds: [String]) throws -> RawCipher {
        guard !collectionIds.isEmpty else { throw SharingError.collectionRequired }
        guard raw.organizationId == nil else { throw SharingError.personalItemRequired }
        if raw.key == nil {
            let count = (raw.attachments ?? []).filter { $0.key.isEmpty }.count
            guard count == 0 else { throw SharingError.legacyAttachmentsRequireReupload(count) }
        }
        // Codable preserves every supported wire field, including RawFido2Credential.
        // The explicit field allowlist prevents re-encrypting plain metadata or IDs.
        guard var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(raw)) as? [String: Any] else {
            throw CipherMapperError.preservedCipherMismatch
        }
        if let wrapped = raw.key {
            var key = try resolveCipherKey(wrapped, wrappingKeys: personalKeys)
            defer { key.wipe() }
            object["key"] = try EncString.encrypt(data: key, keys: organizationKeys).toString()
        } else {
            func rekey(_ object: inout [String: Any], fields: [String]) throws {
                for field in fields {
                    guard let value = object[field] as? String else { continue }
                    var plaintext = try EncString(string: value).decrypt(keys: personalKeys)
                    defer { plaintext.wipe() }
                    object[field] = try EncString.encrypt(data: plaintext, keys: organizationKeys).toString()
                }
            }
            func rekeyArray(_ parent: inout [String: Any], name: String, fields: [String]) throws {
                guard var values = parent[name] as? [[String: Any]] else { return }
                for index in values.indices { try rekey(&values[index], fields: fields) }
                parent[name] = values
            }
            try rekey(&object, fields: ["name", "notes"])
            try rekeyArray(&object, name: "fields", fields: ["name", "value"])
            try rekeyArray(&object, name: "passwordHistory", fields: ["password"])
            do { try rekeyArray(&object, name: "attachments", fields: ["fileName", "key"]) }
            catch { throw SharingError.legacyAttachmentsRequireReupload(raw.attachments?.count ?? 0) }
            for section in ["card", "identity", "sshKey"] {
                if var values = object[section] as? [String: Any] {
                    try rekey(&values, fields: Array(values.keys))
                    object[section] = values
                }
            }
            if var login = object["login"] as? [String: Any] {
                try rekey(&login, fields: ["username", "password", "totp"])
                try rekeyArray(&login, name: "uris", fields: ["uri", "uriChecksum"])
                try rekeyArray(&login, name: "fido2Credentials",
                               fields: ["credentialId", "keyType", "keyAlgorithm", "keyCurve",
                                        "keyValue", "rpId", "userHandle", "userName", "counter",
                                        "rpName", "userDisplayName", "discoverable"])
                object["login"] = login
            }
        }
        object["organizationId"] = organizationId
        object["collectionIds"] = collectionIds
        // Personal folder associations are not shared with the organization.
        object.removeValue(forKey: "folderId")
        return try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject: object))
    }

    // MARK: - Private: Content dispatch

    private func mapContent(
        type:   Int,
        raw:    RawCipher,
        notes:  String?,
        fields: [CustomField],
        keys:   CryptoKeys
    ) throws -> ItemContent {
        // Type integers match the Bitwarden server CipherType enum:
        // 1=Login, 2=SecureNote, 3=Card, 4=Identity, 5=SSHKey.
        // Reference: github.com/bitwarden/server CipherType.cs; vaultwarden CipherType enum.
        switch type {
        case 1: return try mapLogin(raw.login,       notes: notes, fields: fields, keys: keys,
                                    history: raw.passwordHistory ?? [])
        case 2: return mapSecureNote(                notes: notes, fields: fields)
        case 3: return try mapCard(raw.card,         notes: notes, fields: fields, keys: keys)
        case 4: return try mapIdentity(raw.identity, notes: notes, fields: fields, keys: keys)
        case 5: return try mapSSHKey(raw.sshKey,     notes: notes, fields: fields, keys: keys)
        default:
            throw CipherMapperError.unsupportedCipherType(type)
        }
    }

    // MARK: - Login

    private func mapLogin(
        _ data: RawLoginData?,
        notes:  String?,
        fields: [CustomField],
        keys:   CryptoKeys,
        history: [RawPasswordHistory]
    ) throws -> ItemContent {
        let login = data ?? RawLoginData(username: nil, password: nil, uris: [], totp: nil)
        // Validate every encrypted passkey field, including metadata not displayed in the summary.
        for credential in login.fido2Credentials ?? [] {
            let encrypted: [(String, String?)] = [
                ("credentialId", credential.credentialId), ("keyType", credential.keyType),
                ("keyAlgorithm", credential.keyAlgorithm), ("keyCurve", credential.keyCurve),
                ("keyValue", credential.keyValue), ("rpId", credential.rpId),
                ("userHandle", credential.userHandle), ("userName", credential.userName),
                ("counter", credential.counter), ("rpName", credential.rpName),
                ("userDisplayName", credential.userDisplayName), ("discoverable", credential.discoverable)]
            for (field, value) in encrypted {
                if let value { _ = try decryptRequired(value, field: "passkey." + field, keys: keys) }
            }
        }
        let uris: [LoginURI] = try (login.uris ?? []).enumerated().compactMap { index, rawURI in
            guard let encUri = rawURI.uri else { return nil }
            let uriStr = try decryptRequired(encUri, field: "uri", keys: keys)
            guard !uriStr.isEmpty else { return nil }
            let match  = rawURI.match.flatMap { URIMatchType(rawValue: $0) }
            return LoginURI(uri: uriStr, matchType: match, sourceIndex: index)
        }
        var content = LoginContent(
            username:     try login.username.map { try decryptRequired($0, field: "username", keys: keys) },
            password:     try login.password.map { try decryptRequired($0, field: "password", keys: keys) },
            uris:         uris,
            totp:         try login.totp.map { try decryptRequired($0, field: "totp", keys: keys) },
            notes:        notes,
            customFields: fields,
            passkeys: (login.fido2Credentials ?? []).compactMap { credential in
                do {
                    return try PasskeySummary(
                        rpId: credential.rpId.map { try decryptRequired($0, field: "passkey.rpId", keys: keys) },
                        userName: credential.userName.map { try decryptRequired($0, field: "passkey.userName", keys: keys) },
                        creationDate: credential.creationDate.flatMap(Self.parseDate),
                        credentialId: try? PasskeyCredentialMapper().credentialID(from: credential, keys: keys),
                        userHandle: credential.userHandle.flatMap {
                            guard let text = try? decryptRequired($0, field: "passkey.userHandle", keys: keys) else { return nil }
                            return PasskeyCredentialMapper.decodeBase64URL(text)
                        }
                    )
                } catch {
                    Self.logger.error("Skipping malformed passkey summary")
                    return nil
                }
            }
        )
        content.passwordHistory = mapPasswordHistory(history, keys: keys)
        return .login(content)
    }

    /// Decrypts the kept history for display, newest first. One unreadable entry is skipped,
    /// never the whole item; the encrypted originals stay in the preserved cipher for saving.
    private func mapPasswordHistory(_ history: [RawPasswordHistory], keys: CryptoKeys) -> [PasswordHistoryEntry] {
        history.compactMap { entry -> PasswordHistoryEntry? in
            guard let encrypted = entry.password,
                  let password = try? decryptRequired(encrypted, field: "Password history", keys: keys), !password.isEmpty else {
                Self.logger.error("Skipping unreadable password history entry")
                return nil
            }
            let date = entry.lastUsedDate.flatMap(Self.parseDate) ?? Date(timeIntervalSince1970: 0)
            return PasswordHistoryEntry(password: password, lastUsedDate: date)
        }
        .sorted { $0.lastUsedDate > $1.lastUsedDate }
    }

    // MARK: - Secure Note

    private func mapSecureNote(notes: String?, fields: [CustomField]) -> ItemContent {
        .secureNote(SecureNoteContent(notes: notes, customFields: fields))
    }

    // MARK: - Card

    private func mapCard(
        _ data: RawCardData?,
        notes:  String?,
        fields: [CustomField],
        keys:   CryptoKeys
    ) throws -> ItemContent {
        let card = data ?? RawCardData(cardholderName: nil, brand: nil, number: nil,
                                      expMonth: nil, expYear: nil, code: nil)
        return .card(CardContent(
            cardholderName: try card.cardholderName.map { try decryptRequired($0, field: "cardholderName", keys: keys) },
            brand:          try card.brand.map          { try decryptRequired($0, field: "brand",          keys: keys) },
            number:         try card.number.map         { try decryptRequired($0, field: "number",         keys: keys) },
            expMonth:       try card.expMonth.map       { try decryptRequired($0, field: "expMonth",       keys: keys) },
            expYear:        try card.expYear.map        { try decryptRequired($0, field: "expYear",        keys: keys) },
            code:           try card.code.map           { try decryptRequired($0, field: "code",           keys: keys) },
            notes:          notes,
            customFields:   fields
        ))
    }

    // MARK: - Identity

    private func mapIdentity(
        _ data: RawIdentityData?,
        notes:  String?,
        fields: [CustomField],
        keys:   CryptoKeys
    ) throws -> ItemContent {
        let id = data ?? RawIdentityData(
            title: nil, firstName: nil, middleName: nil, lastName: nil,
            address1: nil, address2: nil, address3: nil, city: nil, state: nil,
            postalCode: nil, country: nil, company: nil, email: nil, phone: nil,
            ssn: nil, username: nil, passportNumber: nil, licenseNumber: nil
        )
        func dec(_ s: String?, field: String) throws -> String? {
            try s.map { try decryptRequired($0, field: field, keys: keys) }
        }
        return .identity(IdentityContent(
            title:          try dec(id.title,           field: "title"),
            firstName:      try dec(id.firstName,       field: "firstName"),
            middleName:     try dec(id.middleName,      field: "middleName"),
            lastName:       try dec(id.lastName,        field: "lastName"),
            address1:       try dec(id.address1,        field: "address1"),
            address2:       try dec(id.address2,        field: "address2"),
            address3:       try dec(id.address3,        field: "address3"),
            city:           try dec(id.city,            field: "city"),
            state:          try dec(id.state,           field: "state"),
            postalCode:     try dec(id.postalCode,      field: "postalCode"),
            country:        try dec(id.country,         field: "country"),
            company:        try dec(id.company,         field: "company"),
            email:          Self.identityEmail(try dec(id.email, field: "email")),
            phone:          try dec(id.phone,           field: "phone"),
            ssn:            try dec(id.ssn,             field: "ssn"),
            username:       try dec(id.username,        field: "username"),
            passportNumber: try dec(id.passportNumber,  field: "passportNumber"),
            licenseNumber:  try dec(id.licenseNumber,   field: "licenseNumber"),
            notes:          notes,
            customFields:   fields
        ))
    }

    // MARK: - SSH Key

    private func mapSSHKey(
        _ data: RawSSHKeyData?,
        notes:  String?,
        fields: [CustomField],
        keys:   CryptoKeys
    ) throws -> ItemContent {
        let ssh = data ?? RawSSHKeyData(privateKey: nil, publicKey: nil, keyFingerprint: nil)
        return .sshKey(SSHKeyContent(
            privateKey:     try ssh.privateKey.map  { try decryptRequired($0, field: "privateKey",  keys: keys) },
            publicKey:      try ssh.publicKey.map   { try decryptRequired($0, field: "publicKey",   keys: keys) },
            keyFingerprint: try ssh.keyFingerprint.map { try decryptRequired($0, field: "keyFingerprint", keys: keys) },
            notes:          notes,
            customFields:   fields
        ))
    }

    // MARK: - Custom Fields

    private func mapFields(_ rawFields: [RawField], keys: CryptoKeys) throws -> [CustomField] {
        try rawFields.enumerated().compactMap { index, raw in
            // name is required for CustomField; skip fields with no name
            guard let rawName = raw.name else { return nil }
            let name     = try decryptRequired(rawName, field: "Custom field \(index + 1) name", keys: keys)
            let value    = try raw.value.map { try decryptRequired($0, field: "Custom field \(index + 1) value", keys: keys) }
            let type     = CustomFieldType(rawValue: raw.type) ?? .text
            let linkedId = raw.linkedId.flatMap { LinkedFieldId(rawValue: $0) }
            return CustomField(name: name, value: value, type: type, linkedId: linkedId)
        }
    }

    // MARK: - Reverse mapper (domain → wire)

    /// Converts a mutable `DraftVaultItem` into an encrypted `RawCipher` ready for
    /// `PUT /ciphers/{id}`.
    ///
    /// - Security goal: ensures that no vault secret (password, card number, private key, etc.)
    ///   ever leaves the device in plaintext. Editable fields are encrypted before serialisation;
    ///   server-owned EncStrings (including passkey private keys) retain their original bytes.
    ///
    /// - Algorithm: EncString type-2 — AES-256-CBC + HMAC-SHA256 (Encrypt-then-MAC).
    ///   Spec reference: Bitwarden Security Whitepaper §4 (https://bitwarden.com/images/resources/security-white-paper-download.pdf).
    ///   Standard reference: AES-CBC per NIST SP 800-38A; HMAC-SHA256 per RFC 2104.
    ///   Each edited field gets a cryptographically random 16-byte IV via `SecRandomCopyBytes`
    ///   (Security.framework). Reusing IVs across fields would break CBC confidentiality;
    ///   the fresh-IV-per-field approach matches the Bitwarden client reference implementation.
    ///
    /// - Deviations from the Bitwarden reference: none. The EncString type-2 format and
    ///   key material (AES key + MAC key from `CryptoKeys`) are identical to what the
    ///   official web vault uses when editing an item.
    ///
    /// - What is NOT done:
    ///   • `id`, `type`, `favorite` are plain JSON values (not EncStrings) — sent as-is.
    ///   • Organization/collection IDs are forwarded as plain values. The caller supplies
    ///     the vault or organization wrapping key; moving an existing cipher between keys is rejected.
    ///   • `deletedDate`, `creationDate`, `revisionDate` are sent as `nil` — the server is
    ///     authoritative for these timestamps and ignores client-provided values on PUT.
    ///   • Biometric re-authentication before re-encryption is not performed here; it is
    ///     the caller's responsibility (see `VaultRepositoryImpl.update` TODO).
    ///
    /// - Parameter draft: The edited item to re-encrypt.
    /// - Parameter wrappingKeys: The vault or organization key used to unwrap the original item key.
    /// - Returns: A `RawCipher` with all sensitive string fields encrypted as EncStrings.
    /// - Throws: `EncStringError` if IV generation or AES/HMAC computation fails.
    func toRawCipher(_ draft: DraftVaultItem, encryptedWith wrappingKeys: CryptoKeys) throws -> RawCipher {
        if let state = draft.updateContext?.state as? PreservedCipher, state.hasUnreadableFields {
            throw CipherMapperError.partiallyDecryptedReadOnly
        }
        let original = (draft.updateContext?.state as? PreservedCipher)?.raw
        if let original {
            guard original.id == draft.id, original.organizationId == draft.organizationId else {
                throw CipherMapperError.preservedCipherMismatch
            }
        }
        // Retain the wrapped item key and encrypt edits under that same effective key.
        // Replacing it would make the preserved passkeys/history/attachment keys unreadable.
        let keyData = try resolveCipherKey(original?.key, wrappingKeys: wrappingKeys)
        let keys = CryptoKeys(encryptionKey: keyData.prefix(32), macKey: keyData.suffix(32))
        let encName  = try reencrypt(draft.name, original: original?.name, keys: keys) ?? encryptString(draft.name, keys: keys)
        let notes: String? = {
            switch draft.content {
            case .login(let c):      return c.notes
            case .secureNote(let c): return c.notes
            case .card(let c):       return c.notes
            case .identity(let c):   return c.notes
            case .sshKey(let c):     return c.notes
            }
        }()
        let encNotes = try reencrypt(notes, original: original?.notes, keys: keys)
        var encFields = try toRawFields(customFieldsOf(draft.content), keys: keys)
        if let originals = original?.fields {
            let drafts = customFieldsOf(draft.content)
            // Draft indices refer to the named projection, including layout metadata.
            let namedOriginals = originals.filter { $0.name != nil }
            for index in drafts.indices {
                let field = drafts[index]
                guard let source = field.sourceIndex, namedOriginals.indices.contains(source) else { continue }
                let raw = namedOriginals[source]
                let oldName = try raw.name.map { try decryptRequired($0, field: "field.name", keys: keys) }
                let oldValue = try raw.value.map { try decryptRequired($0, field: "field.value", keys: keys) }
                if oldName == field.name && oldValue == field.canonicalValue
                    && (CustomFieldType(rawValue: raw.type) ?? .text) == field.type
                    && raw.linkedId.flatMap({ LinkedFieldId(rawValue: $0) }) == field.linkedId {
                    encFields[index] = raw
                } else {
                    encFields[index].unknown = raw.unknown
                }
            }
            // Unnamed records have no editable projection and must survive unchanged.
            for (index, raw) in originals.enumerated() where raw.name == nil {
                encFields.insert(raw, at: min(index, encFields.count))
            }
        }
        // Password History (Bitwarden semantics, `PasswordHistoryRule`): retired values are
        // encrypted under the item's key and sent with this update, at cipher level.
        var history = original?.passwordHistory ?? []
        if let original {
            let encryptedOldPassword = original.login?.password
            let oldPassword = try encryptedOldPassword.map { try decryptRequired($0, field: "password", keys: keys) }
            let newPassword: String?
            let isLogin: Bool
            if case .login(let login) = draft.content { (newPassword, isLogin) = (login.password, true) } else { (newPassword, isLogin) = (nil, false) }
            var oldFields: [PasswordHistoryRule.Field] = []
            for field in original.fields ?? [] where field.type == CustomFieldType.hidden.rawValue {
                guard let encryptedName = field.name, let encryptedValue = field.value else { continue }
                oldFields.append(PasswordHistoryRule.Field(
                    name: try decryptRequired(encryptedName, field: "field.name", keys: keys),
                    value: try decryptRequired(encryptedValue, field: "field.value", keys: keys), isHidden: true))
            }
            let newFields = customFieldsOf(draft.content).map {
                PasswordHistoryRule.Field(name: $0.name, value: $0.value, isHidden: $0.type == .hidden)
            }
            let retired = PasswordHistoryRule.retired(oldPassword: oldPassword, newPassword: newPassword, isLogin: isLogin,
                                                      oldFields: oldFields, newFields: newFields)
            let stamp = Self.iso8601.string(from: Date())
            let added = try retired.map { entry -> RawPasswordHistory in
                // The old password keeps its stored EncString, byte for byte.
                if entry.kind == .password, let encryptedOldPassword {
                    return RawPasswordHistory(password: encryptedOldPassword, lastUsedDate: stamp)
                }
                return RawPasswordHistory(password: try encryptString(entry.value, keys: keys), lastUsedDate: stamp)
            }
            // Untouched when nothing retires: a longer history from another client stays as it is.
            if !added.isEmpty { history = PasswordHistoryRule.prepend(added, to: history) }
        }

        var (type, loginData, cardData, identityData, secureNoteData, sshKeyData) =
            try encryptContent(draft.content, keys: keys, original: original)
        if let imported = draft.updateContext?.state as? ImportedPasskeys, original == nil, loginData != nil {
            // A new item from Credential Exchange: encrypt the received keys under the same
            // effective key as every other field (Bitwarden cipher format §4).
            loginData?.fido2Credentials = try imported.credentials.map {
                try PasskeyCredentialMapper().encrypt($0, keys: keys)
            }
        }

        return RawCipher(
            id:             draft.id,
            organizationId: draft.organizationId,
            folderId:       draft.folderId,
            type:           type,
            name:           encName,
            notes:          encNotes,
            favorite:       draft.isFavorite,
            // A merge can raise it; an unchanged value keeps the server's own nil or 0.
            reprompt:       original.map { $0.reprompt ?? 0 } == draft.reprompt ? original?.reprompt : draft.reprompt,
            deletedDate:    nil,
            creationDate:   nil,
            revisionDate:   original?.revisionDate,
            login:          loginData,
            card:           cardData,
            identity:       identityData,
            secureNote:     secureNoteData,
            sshKey:         sshKeyData,
            // An explicit empty array written by another client stays an empty array.
            fields:         encFields.isEmpty ? (original?.fields?.isEmpty == true ? [] : nil) : encFields,
            key:            original?.key,
            collectionIds:  draft.collectionIds,
            attachments:    original?.attachments,
            passwordHistory: history.isEmpty ? (original?.passwordHistory?.isEmpty == true ? [] : nil) : history,
            unknown:        original?.unknown ?? [:]
        )
    }

    /// Returns the stored EncString when the plaintext is unchanged, so a save leaves fields the
    /// user did not touch byte-for-byte as another client wrote them; otherwise encrypts anew
    /// with a fresh IV. An empty string and a missing value count as the same plaintext only
    /// when `emptyIsMissing` (VaultPass's model drops empty usernames and passwords).
    private func reencrypt(_ value: String?, original: String?, keys: CryptoKeys,
                           emptyIsMissing: Bool = false) throws -> String? {
        func normalized(_ text: String?) -> String? { emptyIsMissing && text?.isEmpty == true ? nil : text }
        let wanted = normalized(value)
        if let original, let old = try? decryptRequired(original, field: "unchanged", keys: keys),
           normalized(old) == wanted {
            return original
        }
        return try wanted.map { try encryptString($0, keys: keys) }
    }

    /// Only unwrap the cipher's symmetric key; passkey private key EncStrings remain opaque.
    private func resolveCipherKey(_ wrapped: String?, wrappingKeys: CryptoKeys) throws -> Data {
        guard let wrapped else { return wrappingKeys.encryptionKey + wrappingKeys.macKey }
        do {
            let key = try EncString(string: wrapped).decrypt(keys: wrappingKeys)
            guard key.count == 64 else { throw CipherMapperError.fieldDecryptionFailed("key") }
            return key
        } catch {
            Self.logger.error("Cipher key decryption failed")
            throw CipherMapperError.fieldDecryptionFailed("key")
        }
    }

    private static func parseDate(_ value: String) -> Date? {
        if let date = iso8601.date(from: value) { return date }
        return ISO8601DateFormatter().date(from: value)
    }

    // MARK: - Private: Reverse content dispatch

    private func encryptContent(
        _ content: DraftItemContent,
        keys: CryptoKeys,
        original: RawCipher?
    ) throws -> (
        type: Int,
        login: RawLoginData?,
        card: RawCardData?,
        identity: RawIdentityData?,
        secureNote: RawSecureNoteData?,
        sshKey: RawSSHKeyData?
    ) {
        // Type integers: 1=Login, 2=SecureNote, 3=Card, 4=Identity, 5=SSHKey.
        // Must match the forward mapper (mapContent) and the Bitwarden server CipherType enum.
        switch content {
        case .login(let c):
            return (1, try toRawLogin(c, keys: keys, original: original?.login), nil, nil, nil, nil)
        case .secureNote:
            return (2, nil, nil, nil, original?.secureNote ?? RawSecureNoteData(type: 0), nil)
        case .card(let c):
            return (3, nil, try toRawCard(c, keys: keys, original: original?.card), nil, nil, nil)
        case .identity(let c):
            return (4, nil, nil, try toRawIdentity(c, keys: keys, original: original?.identity), nil, nil)
        case .sshKey(let c):
            return (5, nil, nil, nil, nil, try toRawSSHKey(c, keys: keys, original: original?.sshKey))
        }
    }

    // MARK: - Private: Login reverse map

    private func toRawLogin(_ c: DraftLoginContent, keys: CryptoKeys, original: RawLoginData?) throws -> RawLoginData {
        var rawURIs: [RawURI] = try c.uris.filter { !$0.uri.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map { uri in
            let trimmedURI = uri.uri.trimmingCharacters(in: .whitespacesAndNewlines)
            let source = uri.sourceIndex.flatMap { index in
                original?.uris.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            }
            if let source, let encryptedURI = source.uri,
               try decryptRequired(encryptedURI, field: "uri", keys: keys) == trimmedURI {
                // Reuse ciphertext/checksum together. Array indices survive draft reorder/delete.
                let originalMatch = source.match
                let match = originalMatch.flatMap(URIMatchType.init(rawValue:)) == uri.matchType
                    ? originalMatch : uri.matchType?.rawValue
                return RawURI(uri: encryptedURI, match: match, uriChecksum: source.uriChecksum,
                              unknown: source.unknown)
            }
            // A checksum for an old URI must never be attached to an edited/new URI. Fields
            // VaultPass does not model stay with the row the user edited.
            let originalMatch = source?.match
            let match = originalMatch.flatMap(URIMatchType.init(rawValue:)) == uri.matchType && source != nil
                ? originalMatch : uri.matchType?.rawValue
            return RawURI(uri: try encryptString(trimmedURI, keys: keys), match: match,
                          unknown: source?.unknown ?? [:])
        }
        // Entries without a URI are invisible in VaultPass but may carry another client's data.
        for (index, entry) in (original?.uris ?? []).enumerated() where entry.uri == nil {
            rawURIs.insert(entry, at: min(index, rawURIs.count))
        }
        let oldPassword = try original?.password.map { try decryptRequired($0, field: "password", keys: keys) }
        let passwordChanged = (oldPassword ?? "") != (c.password ?? "")
        return RawLoginData(
            username: try reencrypt(c.username, original: original?.username, keys: keys, emptyIsMissing: true),
            password: try reencrypt(c.password, original: original?.password, keys: keys, emptyIsMissing: true),
            uris: rawURIs.isEmpty && original?.uris == nil ? nil : rawURIs,
            totp: try reencrypt(c.totp, original: original?.totp, keys: keys, emptyIsMissing: true),
            fido2Credentials: original?.fido2Credentials,
            passwordRevisionDate: passwordChanged ? Self.iso8601.string(from: Date()) : original?.passwordRevisionDate,
            autofillOnPageLoad: original?.autofillOnPageLoad,
            unknown: original?.unknown ?? [:]
        )
    }

    // MARK: - Private: Card reverse map

    private func toRawCard(_ c: DraftCardContent, keys: CryptoKeys, original: RawCardData?) throws -> RawCardData {
        RawCardData(
            cardholderName: try reencrypt(c.cardholderName, original: original?.cardholderName, keys: keys),
            brand:          try reencrypt(c.brand,          original: original?.brand,          keys: keys),
            number:         try reencrypt(c.number,         original: original?.number,         keys: keys),
            expMonth:       try reencrypt(c.expMonth,       original: original?.expMonth,       keys: keys),
            expYear:        try reencrypt(c.expYear,        original: original?.expYear,        keys: keys),
            code:           try reencrypt(c.code,           original: original?.code,           keys: keys),
            unknown:        original?.unknown ?? [:]
        )
    }

    // MARK: - Private: Identity reverse map

    private func toRawIdentity(_ c: DraftIdentityContent, keys: CryptoKeys, original o: RawIdentityData?) throws -> RawIdentityData {
        func enc(_ value: String?, _ old: String?) throws -> String? { try reencrypt(value, original: old, keys: keys) }
        return RawIdentityData(
            title:          try enc(c.title, o?.title),
            firstName:      try enc(c.firstName, o?.firstName),
            middleName:     try enc(c.middleName, o?.middleName),
            lastName:       try enc(c.lastName, o?.lastName),
            address1:       try enc(c.address1, o?.address1),
            address2:       try enc(c.address2, o?.address2),
            address3:       try enc(c.address3, o?.address3),
            city:           try enc(c.city, o?.city),
            state:          try enc(c.state, o?.state),
            postalCode:     try enc(c.postalCode, o?.postalCode),
            country:        try enc(c.country, o?.country),
            company:        try enc(c.company, o?.company),
            email:          try enc(c.email, o?.email),
            phone:          try enc(c.phone, o?.phone),
            ssn:            try enc(c.ssn, o?.ssn),
            username:       try enc(c.username, o?.username),
            passportNumber: try enc(c.passportNumber, o?.passportNumber),
            licenseNumber:  try enc(c.licenseNumber, o?.licenseNumber),
            unknown:        o?.unknown ?? [:]
        )
    }

    // MARK: - Private: SSH Key reverse map

    private func toRawSSHKey(_ c: DraftSSHKeyContent, keys: CryptoKeys, original: RawSSHKeyData?) throws -> RawSSHKeyData {
        let fingerprint: String?
        let oldPublic = try original?.publicKey.map { try decryptRequired($0, field: "publicKey", keys: keys) }
        if let original, oldPublic == c.publicKey {
            fingerprint = original.keyFingerprint
        } else if let publicKey = c.publicKey, !publicKey.isEmpty {
            fingerprint = try encryptString(VaultPassCryptoServiceImpl.openSSHKeyFingerprint(publicKey), keys: keys)
        } else {
            fingerprint = nil
        }
        return RawSSHKeyData(
            privateKey: try reencrypt(c.privateKey, original: original?.privateKey, keys: keys),
            publicKey: try reencrypt(c.publicKey, original: original?.publicKey, keys: keys),
            keyFingerprint: fingerprint,
            unknown: original?.unknown ?? [:])
    }

    // MARK: - Private: Custom fields reverse map

    private func toRawFields(_ fields: [DraftCustomField], keys: CryptoKeys) throws -> [RawField] {
        try fields.map { f in
            RawField(
                type:     f.type.rawValue,
                name:     try encryptString(f.name, keys: keys),
                value:    try f.canonicalValue.map { try encryptString($0, keys: keys) },
                linkedId: f.linkedId?.rawValue
            )
        }
    }

    // MARK: - Private: Custom field extractor

    private func customFieldsOf(_ content: DraftItemContent) -> [DraftCustomField] {
        switch content {
        case .login(let c):      return c.customFields
        case .secureNote(let c): return c.customFields
        case .card(let c):       return c.customFields
        case .identity(let c):   return c.customFields
        case .sshKey(let c):     return c.customFields
        }
    }

    // MARK: - Encrypt helper

    /// Encrypts a plaintext string as a Type-2 EncString and returns its wire representation.
    private func encryptString(_ plaintext: String, keys: CryptoKeys) throws -> String {
        guard let data = plaintext.data(using: .utf8) else {
            throw CipherMapperError.fieldDecryptionFailed("utf8-encode")
        }
        return try EncString.encrypt(data: data, keys: keys).toString()
    }

    // MARK: - Decrypt helpers

    /// Decrypts an EncString field that is expected to be present.
    private func decryptRequired(_ encStr: String, field: String, keys: CryptoKeys) throws -> String {
        do {
            let enc  = try EncString(string: encStr)
            let data = try enc.decrypt(keys: keys)
            guard let str = String(data: data, encoding: .utf8) else {
                throw CipherMapperError.fieldDecryptionFailed(field)
            }
            return str
        } catch {
            if field == "name" { throw CipherMapperError.nameUndecryptable }
            if let diagnostics {
                diagnostics.record(field)
                return ""
            }
            throw error
        }
    }
}

// MARK: - Passkey persistence bridge

nonisolated extension CipherMapper {
    /// Goal: unwrap the effective item key before reading passkey metadata (Bitwarden
    /// Security Whitepaper §4). Private keys remain encrypted until assertion signing.
    /// wrappingKeys must be the owning vault/organization keys, as for normal edits.
    func passkeyCredentials(in context: CipherUpdateContext, wrappingKeys: CryptoKeys) throws -> [any PasskeyCredential] {
        let (raw, keys) = try passkeyState(context, wrappingKeys: wrappingKeys)
        return (raw.login?.fido2Credentials ?? []).compactMap {
            do { return try PasskeyCredentialMapper().credential(from: $0, keys: keys) }
            catch {
                Self.logger.error("Skipping malformed passkey credential")
                return nil
            }
        }
    }

    /// Goal: append an encrypted passkey without changing any preserved wire field;
    /// Bitwarden cipher format §4, WebAuthn L3 §6.3.2. Attach the returned context to
    /// the login content before making a DraftVaultItem; normal create/update uses it.
    func addingPasskey(_ credential: any PasskeyCredential, to context: CipherUpdateContext,
                       wrappingKeys: CryptoKeys) throws -> CipherUpdateContext {
        let (raw, keys) = try passkeyState(context, wrappingKeys: wrappingKeys)
        let existing = try passkeyCredentials(in: context, wrappingKeys: wrappingKeys)
        guard !existing.contains(where: { $0.credentialId == credential.credentialId }) else {
            throw PasskeyError.excludedCredential
        }
        let encrypted = try PasskeyCredentialMapper().encrypt(credential, keys: keys)
        return replacingPasskeys(in: raw, with: (raw.login?.fido2Credentials ?? []) + [encrypted])
    }

    /// Goal: persist a successful assertion counter without decrypting/re-encrypting
    /// keyValue, WebAuthn L3 §6.1.1. Caller serializes this with assertion generation.
    func updatingPasskeyCounter(credentialId: Data, counter: UInt32, in context: CipherUpdateContext,
                                wrappingKeys: CryptoKeys) throws -> CipherUpdateContext {
        let (raw, keys) = try passkeyState(context, wrappingKeys: wrappingKeys)
        let mapper = PasskeyCredentialMapper()
        var credentials = raw.login?.fido2Credentials ?? []
        guard let index = credentials.firstIndex(where: {
            (try? mapper.credentialID(from: $0, keys: keys)) == credentialId
        }) else { throw PasskeyError.credentialNotAllowed }
        let stored = try mapper.credential(from: credentials[index], keys: keys)
        guard (stored.counter == 0 && counter == 0) || (stored.counter < UInt32.max && counter == stored.counter + 1) else {
            throw PasskeyError.invalidRequest
        }
        credentials[index] = try mapper.replacingCounter(in: credentials[index], with: counter, keys: keys)
        return replacingPasskeys(in: raw, with: credentials)
    }

    /// Remove only the selected encrypted entry (Bitwarden cipher format §4).
    /// Unreadable siblings are retained verbatim; their keys are never re-encrypted.
    func removingPasskey(credentialId: Data, from context: CipherUpdateContext,
                         wrappingKeys: CryptoKeys) throws -> CipherUpdateContext {
        let (raw, keys) = try passkeyState(context, wrappingKeys: wrappingKeys)
        let mapper = PasskeyCredentialMapper()
        var credentials = raw.login?.fido2Credentials ?? []
        let matches = credentials.indices.filter {
            (try? mapper.credentialID(from: credentials[$0], keys: keys)) == credentialId
        }
        guard matches.count == 1, let index = matches.first else { throw PasskeyError.credentialNotAllowed }
        credentials.remove(at: index)
        return replacingPasskeys(in: raw, with: credentials)
    }

    /// Goal: honor per-item key wrapping rather than encrypt with the wrong key;
    /// Bitwarden Security Whitepaper §4. Reject non-login/missing preservation state.
    private func passkeyState(_ context: CipherUpdateContext, wrappingKeys: CryptoKeys) throws -> (RawCipher, CryptoKeys) {
        guard let state = context.state as? PreservedCipher, state.raw.type == 1, state.raw.login != nil else {
            throw PasskeyError.invalidStoredCredential
        }
        var key = try resolveCipherKey(state.raw.key, wrappingKeys: wrappingKeys)
        defer { key.wipe() }
        return (state.raw, CryptoKeys(encryptionKey: key.prefix(32), macKey: key.suffix(32)))
    }

    private func replacingPasskeys(in raw: RawCipher, with credentials: [RawFido2Credential]) -> CipherUpdateContext {
        var login = raw.login
        login?.fido2Credentials = credentials
        let updated = RawCipher(id: raw.id, organizationId: raw.organizationId, folderId: raw.folderId,
            type: raw.type, name: raw.name, notes: raw.notes, favorite: raw.favorite, reprompt: raw.reprompt,
            deletedDate: raw.deletedDate, creationDate: raw.creationDate, revisionDate: raw.revisionDate,
            login: login, card: raw.card, identity: raw.identity, secureNote: raw.secureNote, sshKey: raw.sshKey,
            fields: raw.fields, key: raw.key, collectionIds: raw.collectionIds, attachments: raw.attachments,
            passwordHistory: raw.passwordHistory, unknown: raw.unknown)
        return CipherUpdateContext(state: PreservedCipher(updated))
    }
}

extension CipherMapper {
    /// Rebase an outbox operation against authenticated server ciphertext. Credential
    /// IDs make retry after a lost PUT response idempotent; counters never decrease.
    /// WebAuthn L3 §6.1.1; all unrelated encrypted fields remain server-owned.
    func reapplyingPendingPasskey(_ record: PendingPasskeyChange, target: RawCipher,
                                 fresh: RawCipher, keys: CryptoKeys, resolvedCipherID: String? = nil) throws -> RawCipher? {
        guard record.kind != .passwordAdded, target.id == record.cipherId, fresh.id == (resolvedCipherID ?? record.cipherId),
              target.organizationId == fresh.organizationId else { throw PendingPasskeyChangeError.invalidPayload }
        let original = CipherUpdateContext(state: PreservedCipher(target))
        let current = CipherUpdateContext(state: PreservedCipher(fresh))
        guard let desired = try passkeyCredentials(in: original, wrappingKeys: keys)
            .first(where: { $0.credentialId == record.credentialID }) else { throw PendingPasskeyChangeError.invalidPayload }
        let existing = try passkeyCredentials(in: current, wrappingKeys: keys)
            .first { $0.credentialId == record.credentialID }
        let updated: CipherUpdateContext
        switch record.kind {
        case .passwordAdded:
            throw PendingPasskeyChangeError.invalidPayload
        case .passkeyAdded:
            if existing != nil { return nil }
            updated = try addingPasskey(desired, to: current, wrappingKeys: keys)
        case .counterUpdated:
            guard let existing else { throw PasskeyError.credentialNotAllowed }
            guard desired.counter > existing.counter else { return nil }
            // A durable outbox may contain multiple increments since the server
            // snapshot. Rebase monotonically rather than requiring exactly +1.
            let (raw, effective) = try passkeyState(current, wrappingKeys: keys)
            let mapper = PasskeyCredentialMapper()
            var credentials = raw.login?.fido2Credentials ?? []
            guard let index = credentials.firstIndex(where: {
                (try? mapper.credentialID(from: $0, keys: effective)) == record.credentialID
            }) else { throw PasskeyError.credentialNotAllowed }
            credentials[index] = try mapper.replacingCounter(in: credentials[index], with: desired.counter, keys: effective)
            updated = replacingPasskeys(in: raw, with: credentials)
        }
        guard let state = updated.state as? PreservedCipher else { throw PendingPasskeyChangeError.invalidPayload }
        return state.raw
    }
}

// Preserve legacy attachments without wrapped keys so sharing can reject them explicitly.
// An empty key is an unavailable-key sentinel, never cryptographic key material.
extension AttachmentDTO {
    nonisolated init(from decoder: Decoder) throws {
        enum Field: String, CodingKey { case id, fileName, key, size, sizeName, url }
        let values = try decoder.container(keyedBy: Field.self)
        self.init(id: try values.decode(String.self, forKey: .id),
                  fileName: try values.decode(String.self, forKey: .fileName),
                  key: try values.decodeIfPresent(String.self, forKey: .key) ?? "",
                  size: try values.decode(String.self, forKey: .size),
                  sizeName: try values.decode(String.self, forKey: .sizeName),
                  url: try values.decodeIfPresent(String.self, forKey: .url))
    }
}

extension CipherMapper {
    func containsPasskey(_ id: Data, in cipher: RawCipher, wrappingKeys: CryptoKeys) throws -> Bool {
        guard cipher.type == 1, !(cipher.login?.fido2Credentials?.isEmpty ?? true) else { return false }
        let (_, effective) = try passkeyState(CipherUpdateContext(state: PreservedCipher(cipher)), wrappingKeys: wrappingKeys)
        for credential in cipher.login?.fido2Credentials ?? [] {
            if try PasskeyCredentialMapper().credentialID(from: credential, keys: effective) == id { return true }
        }
        return false
    }

    /// Fix: an older 1Password import stored identity emails as `{"email_address":…,"provider":null}`,
    /// which the list, the detail pane and AutoFill showed or filled as JSON. Only that exact shape
    /// is read as its address; the next save stores the plain address.
    nonisolated static func identityEmail(_ stored: String?) -> String? {
        guard let stored else { return nil }
        let normalized = LegacyCustomFieldNormalizer.normalize(stored)
        return normalized.kind == .email ? normalized.value : stored
    }

}
