import Foundation
import AuthenticationServices
import LocalAuthentication
import Security
import os

/// Reads only authenticated ciphertext from the shared cache. There is deliberately
/// no API client or token read in this object. Bitwarden type-2 HMAC verification
/// authenticates the user-key unwrap before any password is exposed (§4 whitepaper).
@MainActor
final class OfflineCredentialVault: CredentialVault {
    private let keychain: any KeychainService
    private let biometric: any BiometricKeychainService
    private let cache: EncryptedVaultCache
    private let crypto: any VaultPassCryptoService
    private let worker = OfflineCredentialDecryptor()
    /// `grantKinds`: opened with the app's grant (`unlockWithoutVerification`), which is then
    /// rechecked on every use; nil after a password or biometric unlock.
    private var session: (account: String, revocation: Data, expires: Date, grantKinds: Set<SilentAutoFill.Kind>?)?
    private var attempt = UUID()
    private var credentialWriteAttempt: UUID?
    private(set) var hasPartialVault = false
    /// The local account ID of the unlocked vault, while unlocked; nil otherwise.
    var unlockedAccountID: String? { session?.account }
    /// The app's encrypted activity history (`CloudHistoryRepository`), so AutoFill shows and
    /// adds to the same recent searches. Opened only when the user turned on "Sync encrypted
    /// activity history" in the app (the App Group mirrors that choice), with its own copy of this
    /// unlock's keys; closed, and the copy dropped, on lock.
    private(set) var history: (any ActivityHistoryRepository)?
    private var historyCrypto: VaultPassCryptoServiceImpl?

    init(keychain: any KeychainService = KeychainServiceImpl(),
         biometric: any BiometricKeychainService = BiometricKeychainServiceImpl(),
         cache: EncryptedVaultCache = EncryptedVaultCache(),
         crypto: any VaultPassCryptoService = VaultPassCryptoServiceImpl(),
         sharesHistory: Bool = false) {
        self.keychain = keychain; self.biometric = biometric
        self.cache = cache; self.crypto = crypto
        self.sharesHistory = sharesHistory
    }
    /// Only the AutoFill extension holds the app's iCloud key-value entitlement; Safari's does not.
    private let sharesHistory: Bool

    private func accountID() throws -> String {
        // The extension process outlives requests, so cached account state can predate
        // a sign-in, sign-out or account switch made in the app.
        keychain.reloadSession()
        let data: Data
        do { data = try keychain.read(key: KeychainKey.activeUserId) }
        catch KeychainError.itemNotFound { throw OfflineCredentialError.noVaultOnDevice }
        guard let id = String(data: data, encoding: .utf8), !id.isEmpty else {
            throw OfflineCredentialError.noVaultOnDevice
        }
        return id
    }
    /// The whole vault's JSON, decoded off the main actor: the picker stays responsive while
    /// a large vault parses after Face ID.
    @concurrent private nonisolated static func decode(_ payload: Data) async throws -> SyncResponse {
        let decoder = JSONDecoder()
        decoder.userInfo[SyncResponse.credentialsOnlyKey] = true
        return try decoder.decode(SyncResponse.self, from: payload)
    }

    private func snapshot(_ id: String) async throws -> SyncResponse {
        guard let snapshot = try await cache.read(accountID: id) else { throw OfflineCredentialError.noVaultOnDevice }
        let response = try await Self.decode(snapshot.payload)
        // `id` is the local account ID, which may carry a server digest; the snapshot has the server's UUID.
        guard response.profile.id == KeychainKey.serverUserID(ofLocalID: id) else { throw OfflineCredentialError.unavailable }
        return response
    }

    func unlock(password: Data, scope: CredentialListScope) async throws -> [VaultItem] {
        await lock()
        let nonce = attempt
        let id = try accountID()
        let revocation = try await cache.revocationGeneration()
        let response = try await snapshot(id)
        let kdf = try JSONDecoder().decode(KdfParams.self, from: keychain.read(key: KeychainKey.user(id, "kdfParams")))
        var master = try await crypto.makeMasterKey(password: password, email: response.profile.email.lowercased(), kdf: kdf)
        defer { master.wipe() }
        var stretched = try await crypto.stretchKey(masterKey: master)
        defer {
            stretched.encryptionKey.wipe()
            stretched.macKey.wipe()
        }
        var keys = try await crypto.decryptSymmetricKey(encUserKey: response.profile.key, stretchedKeys: stretched)
        defer {
            keys.encryptionKey.wipe()
            keys.macKey.wipe()
        }
        return try await decrypt(response, accountID: id, keys: keys, nonce: nonce, revocation: revocation, scope: scope)
    }

    /// Security.framework enforces the existing biometryCurrentSet gate. The shared
    /// entitlement grants access, never bypasses biometric policy or stores a new key.
    func unlockWithBiometrics(scope: CredentialListScope) async throws -> [VaultItem] {
        await lock()
        let nonce = attempt
        let id = try accountID()
        let revocation = try await cache.revocationGeneration()
        var bytes = try await biometric.readBiometric(key: KeychainKey.biometricVaultKey(id))
        defer { bytes.wipe() }
        guard bytes.count == 64 else { throw OfflineCredentialError.unavailable }
        var keys = CryptoKeys(encryptionKey: Data(bytes.prefix(32)), macKey: Data(bytes.suffix(32)))
        defer {
            keys.encryptionKey.wipe()
            keys.macKey.wipe()
        }
        return try await decrypt(snapshot(id), accountID: id, keys: keys, nonce: nonce, revocation: revocation, scope: scope)
    }

    /// "Fill without verification" (`SilentAutoFill`): opens the cached vault with the key the
    /// app granted while it is unlocked, without any prompt.
    ///
    /// Security goal: none is added; the user gives up the prompt on purpose, per kind. What
    /// still holds: the grant exists only while VaultPass is unlocked (`SilentAutoFillGrant`),
    /// names the kinds the user allowed, and is bound to the revocation generation the app had
    /// when it wrote it, so a grant left behind by a failed delete stops working at the next lock.
    /// The snapshot is still authenticated (HMAC) by `decrypt`, exactly as after a prompt.
    func unlockWithoutVerification(kinds: Set<SilentAutoFill.Kind>, scope: CredentialListScope) async throws -> [VaultItem] {
        await lock()
        let nonce = attempt
        let id = try accountID()
        let revocation = try await cache.revocationGeneration()
        guard var grant = currentGrant(accountID: id) else { throw CredentialVaultVerificationRequired() }
        defer { grant.key.wipe() }
        guard !kinds.isEmpty, kinds.isSubset(of: grant.kinds), grant.generation == revocation, grant.isCurrent() else {
            throw CredentialVaultVerificationRequired()
        }
        var keys = CryptoKeys(encryptionKey: Data(grant.key.prefix(32)), macKey: Data(grant.key.suffix(32)))
        defer {
            keys.encryptionKey.wipe()
            keys.macKey.wipe()
        }
        let items = try await decrypt(snapshot(id), accountID: id, keys: keys, nonce: nonce, revocation: revocation,
                                      scope: scope, grantKinds: kinds)
        // Never longer than the grant: an iOS app suspended past its lock timeout counts as locked.
        let end = Date().addingTimeInterval(grant.remaining())
        if let current = session?.expires, end < current { session?.expires = end }
        return items
    }

    /// The app's grant for `accountID`, or nil when there is none or it is unreadable.
    private func currentGrant(accountID id: String) -> SilentAutoFillGrant? {
        var stored: Data
        do { stored = try keychain.read(key: KeychainKey.user(id, SilentAutoFillGrant.entry)) }
        catch KeychainError.itemNotFound { return nil }
        catch {
            Logger(subsystem: "com.vaultpass", category: "AutoFill").error("AutoFill grant unreadable: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
        defer { stored.wipe() }
        return SilentAutoFillGrant.decode(stored)
    }

    /// `accountID` is the local account ID (see `KeychainKey.serverUserID(ofLocalID:)`): the
    /// session and queued passkey changes are bound to it, not to the server's UUID, which
    /// two accounts on different servers can share.
    private func decrypt(_ response: SyncResponse, accountID id: String, keys: CryptoKeys, nonce: UUID, revocation: Data,
                         scope: CredentialListScope, grantKinds: Set<SilentAutoFill.Kind>? = nil) async throws -> [VaultItem] {
        do {
            // The listing below matches URIs, so this account's equivalent domains go first.
            URIMatchConfiguration.apply(EquivalentDomainsMapper.map(response.domains))
            let queue = await cache.pendingPasskeyQueue()
            let pending = try await queue.records().filter { $0.accountID == id }
            let result = try await worker.list(response, keys: keys, nonce: nonce, crypto: crypto, pending: pending, scope: scope)
            // The revocation read suspends: `nonce` is compared after it, so a lock that ran
            // meanwhile is noticed and no session starts after it.
            let currentRevocation = try await cache.revocationGeneration()
            guard nonce == attempt, !Task.isCancelled, try accountID() == id, currentRevocation == revocation else {
                throw OfflineCredentialError.unavailable
            }
            hasPartialVault = result.partial
            // Marked as opened with a grant from the start: no call meanwhile sees a prompted session.
            session = (id, revocation, Date().addingTimeInterval(CredentialSessionPolicy.timeout), grantKinds)
            await openHistory(accountID: id, email: response.profile.email, keys: keys, nonce: nonce)
            // A lock while the history opened must not hand out the items it just ended.
            guard nonce == attempt, !Task.isCancelled else { throw OfflineCredentialError.unavailable }
            return result.items
        } catch {
            // Only while this attempt still owns the session: a newer unlock's must survive it.
            if nonce == attempt { await lock() }
            throw error
        }
    }

    private func validateSession() async throws {
        guard let session, session.expires > Date(), try accountID() == session.account,
              try await cache.revocationGeneration() == session.revocation else {
            throw OfflineCredentialError.sessionExpired
        }
        // Turned off, locked or timed out in the app meanwhile: the session ends with the grant.
        if let kinds = session.grantKinds {
            guard var grant = currentGrant(accountID: session.account) else { throw OfflineCredentialError.sessionExpired }
            defer { grant.key.wipe() }
            guard kinds.isSubset(of: grant.kinds), grant.generation == session.revocation, grant.isCurrent() else {
                throw OfflineCredentialError.sessionExpired
            }
        }
    }

    func validate() async throws {
        do { try await validateSession() } catch { await lock(); throw error }
    }

    func formItems() async throws -> [VaultItem] {
        do {
            let nonce = attempt
            try await validateSession()
            let items = try await worker.formItems()
            try await validateSession()
            guard nonce == attempt, !Task.isCancelled else { throw OfflineCredentialError.unavailable }
            return items
        } catch {
            await lock()
            throw error
        }
    }

    /// Resolve only the visible row's artwork, without opening passwords or OTP keys.
    func pickerIcon(record: String) async -> (ItemMetadata.Icon?, [Attachment]) {
        let nonce = attempt
        guard let session, session.expires > Date() else { return (nil, []) }
        let result = await worker.pickerIcon(record: record, names: SharedPreferences.fieldIntegrations().readNames(.icon))
        guard nonce == attempt, !Task.isCancelled else { return (nil, []) }
        return result
    }

    func credential(record: String) async throws -> LoginContent {
        do {
            let nonce = attempt
            try await validateSession()
            let login = try await worker.credential(record: record)
            try await validateSession()
            guard nonce == attempt, !Task.isCancelled else { throw OfflineCredentialError.unavailable }
            return login
        } catch {
            await lock()
            throw error
        }
    }

    /// The unlocked session supplies user verification; recheck revocation before
    /// releasing WebAuthn Level 3 §6.3.2/§6.3.3 results to AuthenticationServices.
    func passkey(record: String?, rpId: String, hash: Data, allowed: [Data],
                 registration: (handle: Data, name: String, excluded: [Data])? = nil, userVerified: Bool = false) async throws -> OfflinePasskeyResult {
        // A skipped cipher may hold an excluded credential (WebAuthn §6.3.2 step 3), so an
        // incomplete listing cannot prove the exclusion list is clear: refuse to register.
        guard registration == nil || !hasPartialVault else { throw OfflineCredentialError.incompleteVault }
        // Writes always follow a prompt: a session opened with the app's grant only fills.
        guard registration == nil || session?.grantKinds == nil else { throw OfflineCredentialError.unavailable }
        guard credentialWriteAttempt != attempt else { throw OfflineCredentialError.unavailable }
        let nonce = attempt
        credentialWriteAttempt = nonce
        defer { if credentialWriteAttempt == nonce { credentialWriteAttempt = nil } }
        try await validatePublication(nonce)
        guard let session else { throw OfflineCredentialError.unavailable }
        let queue = await cache.pendingPasskeyQueue()
        let result = try await worker.passkey(nonce: nonce, record: record, rpId: rpId, hash: hash, allowed: allowed,
                                              registration: registration, queue: queue, generation: session.revocation,
                                              accountID: session.account, userVerified: userVerified, validatePublish: { [weak self] in
            guard let self else { throw OfflineCredentialError.unavailable }
            try await self.validatePublication(nonce)
        })
        try await validatePublication(nonce)
        return result
    }

    func savePassword(_ draft: DraftVaultItem) async throws {
        // Writes always follow a prompt: a session opened with the app's grant only fills.
        guard credentialWriteAttempt != attempt, let session, session.grantKinds == nil else { throw OfflineCredentialError.unavailable }
        let nonce = attempt
        credentialWriteAttempt = nonce
        defer { if credentialWriteAttempt == nonce { credentialWriteAttempt = nil } }
        try await validatePublication(nonce)
        let cipher = try await worker.passwordCipher(draft, nonce: nonce)
        let queue = await cache.pendingPasskeyQueue()
        try await queue.enqueue(cipher: cipher, credentialID: Data(cipher.id.utf8), kind: .passwordAdded,
                                expectedGeneration: session.revocation, isNewCipher: true,
                                accountID: session.account) { [weak self] in
            guard let self else { throw OfflineCredentialError.unavailable }
            try await self.validatePublication(nonce)
        }
    }

    private func validatePublication(_ nonce: UUID) async throws {
        try await validateSession()
        guard nonce == attempt, !Task.isCancelled else { throw OfflineCredentialError.unavailable }
    }

    private func openHistory(accountID id: String, email: String, keys: CryptoKeys, nonce: UUID) async {
        guard sharesHistory, let shared = SharedPreferences.store else { return }
        guard shared.object(forKey: CloudHistoryRepository.enabledKey) as? Bool ?? true else { return }
        let environment: ServerEnvironment
        do {
            environment = try JSONDecoder().decode(ServerEnvironment.self,
                                                   from: keychain.read(key: KeychainKey.user(id, "serverEnvironment")))
        } catch {
            Logger(subsystem: "com.vaultpass", category: "CredentialProvider")
                .error("Search history unavailable: server settings unreadable: \(String(describing: type(of: error)), privacy: .public)")
            return
        }
        let crypto = VaultPassCryptoServiceImpl()
        await crypto.unlockWith(keys: keys)
        // A lock during the suspension above must not be followed by an unlocked copy of the key.
        guard nonce == attempt else { await crypto.lockVault(); return }
        let repository = CloudHistoryRepository(store: UbiquitousSettingsStore(), defaults: shared, crypto: crypto)
        repository.open(Account(userId: id, email: email, name: nil, serverEnvironment: environment))
        self.history = repository
        historyCrypto = crypto
    }

    func lock() async {
        attempt = UUID()
        session = nil
        // Taken before the first suspension, so an unlock finishing meanwhile cannot slip a new
        // copy in that this call then forgets.
        let (closing, closingCrypto) = (history, historyCrypto)
        history = nil
        historyCrypto = nil
        closing?.close()
        await closingCrypto?.lockVault()
        hasPartialVault = false
        URIMatchConfiguration.reset()
        await worker.clear()
        await crypto.lockVault()
    }
}

/// Only this actor holds effective keys. Listings never decrypt passwords, notes,
/// TOTP, attachments, or custom fields. Swift strings cannot promise zeroization;
/// transient plaintext buffers are reset on exit and retained entry keys on clear.
/// Data copy-on-write and framework internals prevent guaranteed physical erasure.
private actor OfflineCredentialDecryptor {
    private var entries: [String: (cipher: RawCipher, keys: CryptoKeys, wrapping: CryptoKeys, login: LoginContent)] = [:]
    /// Cards and identities, still encrypted, with the key that wraps them (`CredentialListScope.formItems`).
    private var forms: [String: (cipher: RawCipher, wrapping: CryptoKeys)] = [:]
    private var vaultKeys: CryptoKeys?
    private var keyNonce: UUID?
    /// False after a scoped listing: `entries` then holds only candidates, which is not
    /// enough for a passkey registration's exclusion check.
    private var listedAll = false

    func clear() {
        keyNonce = nil
        listedAll = false
        if var keys = vaultKeys {
            vaultKeys = nil
            keys.encryptionKey.wipe()
            keys.macKey.wipe()
        }
        for id in Array(forms.keys) {
            if var form = forms.removeValue(forKey: id) {
                form.wrapping.encryptionKey.wipe()
                form.wrapping.macKey.wipe()
            }
        }
        for id in Array(entries.keys) {
            if var entry = entries.removeValue(forKey: id) {
                entry.keys.encryptionKey.wipe()
                entry.keys.macKey.wipe()
                entry.wrapping.encryptionKey.wipe()
                entry.wrapping.macKey.wipe()
            }
        }
    }

    /// The first text field named like the Login Priority setting, or nothing. Other field
    /// names are decrypted only to compare and are not kept; no other value is decrypted.
    /// An unreadable field is skipped: priority is a preference, not a reason to drop a login.
    /// Same precedence and validity as `LoginMatchRanking.priority`: names in configured
    /// order, the first text field per name, and only a field holding a whole number counts.
    private func priorityField(_ fields: [RawField], names: [String], keys: CryptoKeys) -> [CustomField] {
        guard !names.isEmpty else { return [] }
        var firstByName: [String: CustomField] = [:]
        for field in fields where field.type == 0 {
            guard let encryptedName = field.name, let name = try? text(encryptedName, keys: keys),
                  names.contains(name), firstByName[name] == nil else { continue }
            let value = field.value.flatMap { try? text($0, keys: keys) }
            firstByName[name] = CustomField(name: name, value: value, type: .text, linkedId: nil)
        }
        for name in names {
            guard let field = firstByName[name],
                  field.value.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) != nil else { continue }
            return [field]
        }
        return []
    }

    private func text(_ encrypted: String, keys: CryptoKeys) throws -> String {
        var bytes = try EncString(string: encrypted).decrypt(keys: keys)
        defer { bytes.wipe() }
        guard let value = String(data: bytes, encoding: .utf8) else { throw OfflineCredentialError.unavailable }
        return value
    }

    func passwordCipher(_ draft: DraftVaultItem, nonce: UUID) throws -> RawCipher {
        guard keyNonce == nonce, let vaultKeys, draft.updateContext == nil, draft.organizationId == nil,
              !draft.isDeleted, !draft.name.isEmpty, case .login(let login) = draft.content,
              login.passkeys.isEmpty, login.password?.isEmpty == false,
              login.uris.count == 1, !login.uris[0].uri.isEmpty else {
            throw OfflineCredentialError.unavailable
        }
        // Always allocate a new identity and copy only AutoFill fields.
        var fresh = DraftVaultItem.blank(type: .login)
        fresh.name = draft.name
        guard case .login(var content) = fresh.content else { throw OfflineCredentialError.unavailable }
        content.username = login.username
        content.password = login.password
        content.uris = login.uris
        fresh.content = .login(content)
        return try CipherMapper().toRawCipher(fresh, encryptedWith: vaultKeys)
    }

    func list(_ response: SyncResponse, keys: CryptoKeys, nonce: UUID, crypto: any VaultPassCryptoService, pending: [PendingPasskeyChange],
              scope: CredentialListScope = .all) async throws -> (items: [VaultItem], partial: Bool) {
        clear()
        vaultKeys = keys
        keyNonce = nonce
        listedAll = scope.includesAll
        var orgKeys: [String: CryptoKeys] = [:]
        defer {
            for id in Array(orgKeys.keys) {
                if var key = orgKeys.removeValue(forKey: id) {
                    key.encryptionKey.wipe()
                    key.macKey.wipe()
                }
            }
        }
        var partial = false
        if !response.organizations.isEmpty, let encrypted = response.profile.privateKey {
            do {
                var privateKey = try await crypto.decryptRSAPrivateKey(encPrivateKey: encrypted, vaultKeys: keys)
                defer { privateKey.wipe() }
                for org in response.organizations {
                    do { orgKeys[org.id] = try await crypto.unwrapOrgKey(encOrgKey: org.key, rsaPrivateKey: privateKey) }
                    catch {
                        partial = true
                        Logger(subsystem: "com.vaultpass", category: "AutoFill").error("Organization key unavailable: \(org.id, privacy: .private), error type: \(String(describing: type(of: error)), privacy: .public)")
                    }
                }
            } catch {
                partial = true
                for org in response.organizations {
                    Logger(subsystem: "com.vaultpass", category: "AutoFill").error("Organization private key unavailable: \(org.id, privacy: .private), error type: \(String(describing: type(of: error)), privacy: .public)")
                }
            }
        }
        var items: [VaultItem] = []
        // Outbox ciphertext is authoritative until acknowledged by server sync.
        var ciphers = response.ciphers
        for record in pending {
            let cipher = try JSONDecoder().decode(RawCipher.self, from: record.encryptedCipher)
            if record.kind == .passwordAdded {
                guard record.isNewCipher == true, cipher.id == record.cipherId,
                      !ciphers.contains(where: { $0.id == cipher.id || PendingPasskeyChange.matchesPassword(cipher, $0) }) else { continue }
                ciphers.append(cipher)
                continue
            }
            if let index = ciphers.firstIndex(where: { $0.id == cipher.id }) {
                let wrapping: CryptoKeys
                if let org = cipher.organizationId {
                    guard let orgKey = orgKeys[org] else { partial = true; continue }
                    wrapping = orgKey
                } else { wrapping = keys }
                if let merged = try await CipherMapper().reapplyingPendingPasskey(record, target: cipher, fresh: ciphers[index], keys: wrapping) {
                    ciphers[index] = merged
                }
            }
            else if record.isNewCipher == true { ciphers.append(cipher) }
        }
        if scope.formItems {
            // Kept encrypted; `formItems()` decrypts them when the in-field menu asks. Items that
            // ask for the master password again are never filled from Safari.
            for cipher in ciphers where [3, 4].contains(cipher.type) && cipher.deletedDate == nil && cipher.archivedDate == nil
                                        && (cipher.reprompt ?? 0) == 0 {
                if let org = cipher.organizationId {
                    guard let orgKey = orgKeys[org] else { partial = true; continue }
                    forms[cipher.id] = (cipher, orgKey)
                } else {
                    forms[cipher.id] = (cipher, keys)
                }
            }
        }
        // A skipped reprompt login may own an excluded credential: fail registration closed.
        if ciphers.contains(where: { $0.type == 1 && $0.deletedDate == nil && ($0.reprompt ?? 0) != 0 }) { partial = true }
        // Archived logins are never offered, but their passkeys may be excluded credentials:
        // registration fails closed when one exists, as for re-prompt logins.
        if ciphers.contains(where: { $0.type == 1 && $0.deletedDate == nil && $0.archivedDate != nil
                                     && !($0.login?.fido2Credentials ?? []).isEmpty }) { partial = true }
        // Only the Login Priority field (as configured in the app) is read, so ranking works in
        // the extension without other custom fields being decrypted into memory.
        let priorityNames = SharedPreferences.fieldIntegrations().readNames(.priority)
        for cipher in ciphers where cipher.type == 1 && cipher.deletedDate == nil && cipher.archivedDate == nil
                                    && (cipher.reprompt ?? 0) == 0 {
            do {
                var active = keys
                if let org = cipher.organizationId {
                    guard let orgKey = orgKeys[org] else { throw OfflineCredentialError.unavailable }
                    active = orgKey
                }
                var bytes = try cipher.key.map { try EncString(string: $0).decrypt(keys: active) } ?? (active.encryptionKey + active.macKey)
                defer { bytes.wipe() }
                guard bytes.count == 64, let rawLogin = cipher.login else { throw OfflineCredentialError.unavailable }
                let effective = CryptoKeys(encryptionKey: Data(bytes.prefix(32)), macKey: Data(bytes.suffix(32)))
                // This key is retained by entries for selected-password decryption.
                // Resetting a local Data copy would only zero a copy-on-write buffer.
                // URIs first: for a scoped request they decide whether anything else of this
                // login is decrypted at all.
                let uris = try (rawLogin.uris ?? []).compactMap { raw -> LoginURI? in
                    guard let uri = raw.uri else { return nil }
                    return LoginURI(uri: try text(uri, keys: effective), matchType: raw.match.flatMap(URIMatchType.init(rawValue:)))
                }
                if scope.oneTimeCodes && !scope.includesAll && rawLogin.totp == nil { continue }
                let hasPasskeys = !(rawLogin.fido2Credentials ?? []).isEmpty
                let uriMatch = scope.includesAll
                    || scope.services.contains { service in uris.contains { $0.matches(service: service) } }
                let candidate = uriMatch || (scope.passkeyRelyingParty != nil && hasPasskeys)
                guard candidate || scope.listsOthers else { continue }
                let username = try rawLogin.username.map { try text($0, keys: effective) }
                var summaries: [PasskeySummary] = []
                if hasPasskeys && (scope.includesAll || (candidate && scope.passkeyRelyingParty != nil)) {
                    let passkeys = try await CipherMapper().passkeyCredentials(in: CipherUpdateContext(state: PreservedCipher(cipher)), wrappingKeys: active)
                    if passkeys.count != (rawLogin.fido2Credentials ?? []).count { partial = true }
                    summaries = passkeys.map { PasskeySummary(rpId: $0.rpId, userName: username, creationDate: nil, credentialId: $0.credentialId, userHandle: $0.userHandle) }
                }
                guard uriMatch || summaries.contains(where: { PasskeyRPID.matches($0.rpId, scope.passkeyRelyingParty) }) || scope.listsOthers else { continue }
                let name = try text(cipher.name, keys: effective)
                var usableCode = false
                if scope.includesAll || scope.oneTimeCodes {
                    usableCode = try rawLogin.totp.map { try text($0, keys: effective) }.flatMap { try? TOTPSeedParser.parse($0) } != nil
                }
                let login = LoginContent(username: username, password: nil, uris: uris, totp: nil, notes: nil,
                                         customFields: priorityField(cipher.fields ?? [], names: priorityNames, keys: effective),
                                         passkeys: summaries, hasUsableOneTimeCode: usableCode)
                entries[cipher.id] = (cipher, effective, active, login)
                items.append(VaultItem(id: cipher.id, name: name, isFavorite: cipher.favorite, isDeleted: false,
                                       creationDate: .distantPast, revisionDate: .distantPast, content: .login(login)))
            } catch {
                partial = true
                Logger(subsystem: "com.vaultpass", category: "AutoFill").error("Skipping invalid cached cipher id: \(cipher.id, privacy: .private)")
            }
        }
        return (items, partial)
    }

    /// RP equality and durable counters are required by WebAuthn Level 3 §§6.1.1,
    /// 6.3.3. The actor serializes local signatures and updates its cached ciphertext.
    func passkey(nonce: UUID, record: String?, rpId: String, hash: Data, allowed: [Data],
                 registration: (handle: Data, name: String, excluded: [Data])?,
                 queue: PendingPasskeyChangeQueue, generation: Data, accountID: String, userVerified: Bool,
                 validatePublish: @escaping @Sendable () async throws -> Void) async throws -> OfflinePasskeyResult {
        guard keyNonce == nonce, !Task.isCancelled else { throw OfflineCredentialError.unavailable }
        let mapper = CipherMapper()
        let authenticator = PasskeyAuthenticatorImpl(userVerified: userVerified)
        var entry: (cipher: RawCipher, keys: CryptoKeys, wrapping: CryptoKeys, login: LoginContent)
        let isNew = record == nil
        // A registration's exclusion list must see every login, not only one request's candidates.
        if registration != nil, !listedAll { throw OfflineCredentialError.incompleteVault }
        if let record, let existing = entries[record] { entry = existing }
        else {
            guard registration != nil, let keys = vaultKeys else { throw OfflineCredentialError.unavailable }
            let name = try EncString.encrypt(data: Data(rpId.utf8), keys: keys).toString()
            let uri = try EncString.encrypt(data: Data(("https://" + rpId).utf8), keys: keys).toString()
            // The account name the site gave the passkey, so the new login shows who it signs in.
            let userName = registration?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var login: [String: Any] = ["uris": [["uri": uri]]]
            if !userName.isEmpty { login["username"] = try EncString.encrypt(data: Data(userName.utf8), keys: keys).toString() }
            let raw = try JSONDecoder().decode(RawCipher.self, from: JSONSerialization.data(withJSONObject:
                ["id": UUID().uuidString, "type": 1, "name": name, "favorite": false, "login": login]))
            entry = (raw, keys, keys, LoginContent(username: userName.isEmpty ? nil : userName, password: nil, uris: [],
                                                   totp: nil, notes: nil, customFields: []))
        }
        let context = CipherUpdateContext(state: PreservedCipher(entry.cipher))
        let credentials = try await mapper.passkeyCredentials(in: context, wrappingKeys: entry.wrapping)
        let updated: CipherUpdateContext
        let result: OfflinePasskeyResult
        let credentialID: Data
        let kind: PendingPasskeyChange.Kind
        if let registration {
            var all: [any PasskeyCredential] = []
            for existing in entries.values {
                all += try await mapper.passkeyCredentials(in: CipherUpdateContext(state: PreservedCipher(existing.cipher)), wrappingKeys: existing.wrapping)
            }
            let made = try authenticator.makeCredential(rpId: rpId, userHandle: registration.handle,
                userName: registration.name, userDisplayName: registration.name, clientDataHash: hash,
                excludeCredentials: registration.excluded, existingCredentials: all)
            updated = try await mapper.addingPasskey(made.credential, to: context, wrappingKeys: entry.wrapping)
            credentialID = made.credentialId
            kind = .passkeyAdded
            result = .registration(made)
        } else {
            guard let selected = credentials.first(where: { PasskeyRPID.matches($0.rpId, rpId) && (allowed.isEmpty || allowed.contains($0.credentialId)) }) else {
                throw PasskeyError.credentialNotAllowed
            }
            let cipher = entry.cipher
            let wrapping = entry.wrapping
            let assertion = try await PasskeyAssertionUseCase(authenticator: authenticator, enqueueCounter: { counter in
                let changed = try await mapper.updatingPasskeyCounter(credentialId: selected.credentialId, counter: counter,
                    in: CipherUpdateContext(state: PreservedCipher(cipher)), wrappingKeys: wrapping)
                guard let state = changed.state as? PreservedCipher else { throw PendingPasskeyChangeError.invalidPayload }
                try await queue.enqueue(cipher: state.raw, credentialID: selected.credentialId,
                    kind: .counterUpdated, expectedGeneration: generation, wrappingKeys: wrapping, accountID: accountID, validatePublish: validatePublish)
            }).execute(rpId: rpId, clientDataHash: hash, allowCredentials: allowed, credential: selected)
            if assertion.counter != 0 {
                updated = try await mapper.updatingPasskeyCounter(credentialId: selected.credentialId, counter: assertion.counter, in: context, wrappingKeys: wrapping)
                guard keyNonce == nonce, !Task.isCancelled else { throw OfflineCredentialError.unavailable }
                if let state = updated.state as? PreservedCipher { entry.cipher = state.raw; entries[entry.cipher.id] = entry }
            }
            return .assertion(assertion, selected.credentialId)
        }
        guard let state = updated.state as? PreservedCipher else { throw PendingPasskeyChangeError.invalidPayload }
        try await queue.enqueue(cipher: state.raw, credentialID: credentialID, kind: kind, expectedGeneration: generation, isNewCipher: isNew, accountID: accountID, validatePublish: validatePublish)
        guard keyNonce == nonce, !Task.isCancelled else { throw OfflineCredentialError.unavailable }
        entry.cipher = state.raw
        entries[entry.cipher.id] = entry
        let identity = ASPasskeyCredentialIdentity(relyingPartyIdentifier: rpId,
            userName: registration?.name ?? "", credentialID: credentialID,
            userHandle: registration?.handle ?? Data(), recordIdentifier: entry.cipher.id)
        await publishPasskeyIdentity(identity, validatePublish: validatePublish)
        return result
    }

    /// The app and this extension are separate processes: a sign-out or account switch in the
    /// app can clear the system index while this write is in flight. The session is checked
    /// before and after the write, and the identity is taken back out if the session ended,
    /// so a signed-out account's passkey never stays in QuickType. Failures are logged; the
    /// next app sync rebuilds the index either way.
    private func publishPasskeyIdentity(_ identity: ASPasskeyCredentialIdentity,
                                        validatePublish: @Sendable () async throws -> Void) async {
        let logger = Logger(subsystem: "com.vaultpass", category: "AutoFill")
        do {
            try await validatePublish()
            try await ASCredentialIdentityStore.shared.saveCredentialIdentities([identity])
        } catch {
            logger.error("Passkey index update skipped or failed; sync will retry")
            return
        }
        do {
            try await validatePublish()
        } catch {
            do { try await ASCredentialIdentityStore.shared.removeCredentialIdentities([identity]) }
            catch { logger.error("Passkey index entry of an ended session could not be removed") }
        }
    }

    /// Every kept card and identity, decrypted whole (`CipherMapper`). One that cannot be read is
    /// left out and logged by ID only: the others still fill.
    func formItems() -> [VaultItem] {
        let mapper = CipherMapper()
        return forms.values.compactMap { form in
            do {
                let org = form.cipher.organizationId.map { [$0: form.wrapping] } ?? [:]
                var mapped = try mapper.map(raw: form.cipher, vaultKeys: form.wrapping, orgKeys: org)
                mapped.cipherKey.wipe()
                return mapped.item
            } catch {
                Logger(subsystem: "com.vaultpass", category: "AutoFill").error("Skipping unreadable form item: \(form.cipher.id, privacy: .private)")
                return nil
            }
        }
    }

    func pickerIcon(record: String, names: [String]) -> (ItemMetadata.Icon?, [Attachment]) {
        guard let entry = entries[record] else { return (nil, []) }
        var values: [String: String] = [:]
        for field in entry.cipher.fields ?? [] where field.type == 0 {
            guard let key = field.name, let name = try? text(key, keys: entry.keys),
                  names.contains(name), values[name] == nil, let raw = field.value,
                  let value = try? text(raw, keys: entry.keys).trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { continue }
            values[name] = value
        }
        let icon = names.compactMap { values[$0] }.first.flatMap(ItemMetadata.parseIcon)
        let attachments = (entry.cipher.attachments ?? []).compactMap { try? AttachmentMapper().map($0, cipherKey: entry.keys) }
        return (icon, attachments)
    }

    func credential(record: String) throws -> LoginContent {
        guard let entry = entries[record] else { throw OfflineCredentialError.unavailable }
        return LoginContent(username: entry.login.username, password: try entry.cipher.login?.password.map { try text($0, keys: entry.keys) },
                            uris: entry.login.uris, totp: try entry.cipher.login?.totp.map { try text($0, keys: entry.keys) }, notes: nil, customFields: [])
    }
}

/// `unavailable`: no active account, cache or session. `incompleteVault`: some ciphers
/// could not be decrypted, so registration cannot honor an exclusion list.
/// The app's permission for AutoFill to open the vault without a prompt, kept in this device's
/// Keychain (`WhenUnlockedThisDeviceOnly`, the team's access group, no biometric gate) only while
/// VaultPass is unlocked and "Fill without verification" allows at least one kind.
///
/// `key` is the 64-byte vault key (`CryptoKeys.toData()`, encryption then MAC key). `generation`
/// is `EncryptedVaultCache.revocationGeneration()` when written: every lock writes a new one, so
/// the grant cannot outlive the session even if deleting it failed. `kinds` is the user's choice
/// at the time; the extensions read it from here, never from the shared App Group.
///
/// Every grant also has a short lifetime (`AuthRepositoryImpl.autoFillGrantLifetime`) that the
/// running app renews, so a crash, kill or quit without a lock ends it soon. The window is kept on
/// the monotonic clock of this boot (`SilentAutoFillClock`): setting the date back does not extend it.
nonisolated struct SilentAutoFillGrant: Codable, Sendable {
    static let entry = "autoFillWithoutVerification"

    let kinds: Set<SilentAutoFill.Kind>
    let generation: Data
    var key: Data
    /// `SilentAutoFillClock.boot` when written; nil where the system does not tell (never current).
    let boot: String?
    /// Monotonic seconds (`SilentAutoFillClock.now`) the grant is valid from and until.
    let validFrom: Double
    let validUntil: Double

    init(kinds: Set<SilentAutoFill.Kind>, generation: Data, key: Data, lifetime: TimeInterval,
         clock: SilentAutoFillClock = .system) {
        self.kinds = kinds; self.generation = generation; self.key = key
        boot = clock.boot()
        validFrom = clock.now()
        validUntil = validFrom + lifetime
    }

    func encoded() throws -> Data { try JSONEncoder().encode(self) }

    /// Within its window on this boot. A restart resets the monotonic clock: another boot, or a
    /// time before `validFrom`, is refused.
    /// Fails closed when the boot cannot be told: the monotonic clock alone could re-enter an
    /// old window after a restart.
    func isCurrent(clock: SilentAutoFillClock = .system) -> Bool {
        let now = clock.now()
        guard let boot, boot == clock.boot() else { return false }
        return now >= validFrom && now < validUntil
    }

    /// Seconds left, for capping a session opened with this grant.
    func remaining(clock: SilentAutoFillClock = .system) -> TimeInterval { max(0, validUntil - clock.now()) }

    /// Nil for anything that is not a usable grant: unreadable, no kinds, or not a 64-byte key.
    /// The caller then asks the user, so a damaged grant is logged, not surfaced.
    static func decode(_ data: Data) -> SilentAutoFillGrant? {
        guard data.count <= 4096 else { return nil }
        let grant: SilentAutoFillGrant
        do { grant = try JSONDecoder().decode(Self.self, from: data) } catch {
            Logger(subsystem: "com.vaultpass", category: "AutoFill")
                .error("AutoFill grant unreadable: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
        guard !grant.kinds.isEmpty, grant.key.count == 64 else { return nil }
        return grant
    }
}

/// Time for `SilentAutoFillGrant`, shared by the app and its extensions: seconds since boot
/// including sleep (`CLOCK_MONOTONIC`, system-wide on Darwin), and the boot's session UUID.
nonisolated struct SilentAutoFillClock: Sendable {
    let now: @Sendable () -> Double
    let boot: @Sendable () -> String?

    static let system = SilentAutoFillClock(
        now: { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 },
        boot: {
            var size = 0
            guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var buffer = [CChar](repeating: 0, count: size)
            guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
            return String(cString: buffer)
        })
}

nonisolated enum OfflineCredentialError: Error, Equatable { case unavailable, incompleteVault, noVaultOnDevice, sessionExpired }

/// A verification prompt belongs to the extension, independent of the app lock.
nonisolated enum AutoFillUnlockFailure {
    static func message(for error: Error, biometric: Bool) -> String? {
        let ns = error as NSError
        if error is CancellationError || (ns.domain == NSOSStatusErrorDomain && ns.code == Int(errSecUserCanceled)) {
            return nil
        }
        if let failure = error as? LAError {
            switch failure.code {
            case .userCancel, .appCancel, .systemCancel, .userFallback: return nil
            case .biometryLockout: return "Biometrics are locked out. Enter your master password to use AutoFill."
            case .biometryNotEnrolled, .biometryNotAvailable:
                return "Biometrics are unavailable. Use your master password."
            default: break
            }
        }
        switch error {
        case OfflineCredentialError.noVaultOnDevice, OfflineCredentialError.incompleteVault:
            return "AutoFill needs a local copy of your vault. Open VaultPass and sync, then try again."
        case OfflineCredentialError.sessionExpired:
            return "Your AutoFill session expired. Verify again to continue."
        case KeychainError.itemNotFound where biometric:
            return "AutoFill could not find the saved key. Use your master password or check biometric settings in VaultPass."
        default:
            return biometric ? "AutoFill couldn’t verify you. Try again or use your master password."
                : "AutoFill couldn’t open your vault. Check your master password and try again."
        }
    }
}

nonisolated enum OfflinePasskeyResult: Sendable {
    case registration(PasskeyRegistration)
    case assertion(PasskeyAssertion, Data)
}

/// Prepare a new login without selecting an existing item by domain or username.
/// Only the origin belongs in the vault. Page paths and queries may contain tokens.
enum AutoFillPasswordDraft {
    #if os(iOS) && compiler(>=6.2.3)
    @available(iOS 26.2, *)
    static func make(request: ASSavePasswordRequest) throws -> DraftVaultItem {
        try make(service: request.serviceIdentifier, credential: request.credential)
    }
    #endif

    static func make(service: ASCredentialServiceIdentifier, credential: ASPasswordCredential) throws -> DraftVaultItem {
        let value = service.identifier
        let address: String
        switch service.type {
        case .domain:
            guard value.rangeOfCharacter(from: CharacterSet(charactersIn: "/:@?#%")) == nil else {
                throw OfflineCredentialError.unavailable
            }
            address = "https://" + value
        case .URL:
            address = value
        default:
            // An app identifier is not a DNS name.
            throw OfflineCredentialError.unavailable
        }
        guard !credential.password.isEmpty, !value.contains("\\"),
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let components = URLComponents(string: address),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              let host = components.url?.host, !host.isEmpty,
              components.port.map({ (1...65535).contains($0) }) ?? true else {
            throw OfflineCredentialError.unavailable
        }
        var origin = URLComponents()
        origin.scheme = "https"
        origin.host = host.lowercased()
        origin.port = components.port
        guard let uri = origin.url?.absoluteString else { throw OfflineCredentialError.unavailable }
        var draft = DraftVaultItem.blank(type: .login)
        draft.name = host.lowercased()
        guard case .login(var login) = draft.content else { throw OfflineCredentialError.unavailable }
        login.username = credential.user
        login.password = credential.password
        login.uris = [DraftLoginURI(uri: uri, matchType: .host)]
        draft.content = .login(login)
        return draft
    }
}
