import CryptoKit
import Foundation
import os.log

// MARK: - SyncRepositoryImpl

/// Concrete implementation of `SyncRepository`.
///
/// Fetches the encrypted vault from the Bitwarden server, decrypts ciphers, folders,
/// organizations, and collections, then populates the in-memory `VaultRepository`.
///
/// **Org cipher support**: when the sync profile contains a `privateKey` EncString and at
/// least one organization, the RSA private key is decrypted with the vault symmetric key,
/// used to unwrap each org's symmetric key via RSA-OAEP-SHA1 (`Security.framework`), and
/// the unwrapped keys are stored in `OrgKeyCache` for the duration of the session.
/// Org ciphers are then decrypted using the org key rather than the personal vault key.
///
/// Individual cipher decryption failures are non-fatal — they are counted and logged
/// but the remaining ciphers are still stored.
///
/// Concurrent calls: the second caller receives `SyncError.syncInProgress`.
actor SyncRepositoryImpl: SyncRepository, ImportSyncBarrier {

    // MARK: - Dependencies

    private let apiClient:       any VaultPassAPIClientProtocol
    private let crypto:          any VaultPassCryptoService
    private let vaultRepository: any VaultRepository
    private let vaultKeyCache:   VaultKeyCache
    private let orgKeyCache:     OrgKeyCache

    private let logger = Logger(subsystem: "com.vaultpass", category: "SyncRepository")

    // MARK: - State

    private var isSyncing = false
    private var importOwner: (id: UUID, generation: UInt64)?
    private var needsSyncAfterImport = false

    // The same actor admits full sync and import. Never wait on the import from a
    // sync callback: the import itself can be awaiting that callback.
    func beginImportWrites(_ token: UUID, generation: UInt64) async throws {
        guard generation == (await vaultRepository.sessionGeneration) else { throw VaultError.vaultLocked }
        try Task.checkCancellation()
        // A cancelled transfer may still be unwinding after a vault switch.
        if let owner = importOwner, owner.generation != generation { importOwner = nil }
        guard !isSyncing, importOwner == nil else { throw SyncError.syncInProgress }
        importOwner = (token, generation)
        needsSyncAfterImport = false
    }

    func endImportWrites(_ token: UUID) async {
        guard let owner = importOwner, owner.id == token else { return }
        importOwner = nil
        guard needsSyncAfterImport else { return }
        needsSyncAfterImport = false
        Task {
            guard owner.generation == (await vaultRepository.sessionGeneration), !isSyncing else { return }
            _ = try? await self.sync(progress: { _ in })
        }
    }
    private var refreshTask: Task<SyncResult, Error>?
    private var refreshID: UUID?
    private let credentialIdentities: CredentialIdentitySync?
    private let offlineCache: EncryptedVaultCache?
    private let accountIDProvider: (@MainActor @Sendable () throws -> String?)?
    private let serverURLProvider: (@MainActor @Sendable () -> URL?)?
    private let accessState: VaultAccessState?
    private let organizationKeyPins: OrganizationKeyPins?
    private var onOrganizationKeysChanged: (@MainActor @Sendable ([OrganizationKeyChange]) -> Void)?
    /// Receives the profile's avatar color after an online sync (account switcher).
    private var onProfileSynced: (@MainActor @Sendable (_ accountID: String, _ avatarColor: String?) -> Void)?
    /// Organizations whose key differs from its pin, with the digest of the key the user
    /// was asked about. Writes into them stay blocked until `trustOrganizationKeys`.
    private var untrustedOrganizations: [String: Data] = [:]
    private var untrustedAccount: String?
    /// Item → organization for this account's organization items, so item-scoped writes
    /// (attachments, delete, restore, collections) can be blocked too.
    private var organizationOfCipher: [String: String] = [:]
    /// Digests only (no plaintext): what the last successful sync decrypted, with what.
    private var decryptionMemo: DecryptionMemo?
    private var lastSnapshotWrite: SnapshotWriteKey?

    // MARK: - Init

    init(
        apiClient:       any VaultPassAPIClientProtocol,
        crypto:          any VaultPassCryptoService,
        vaultRepository: any VaultRepository,
        vaultKeyCache:   VaultKeyCache,
        orgKeyCache:     OrgKeyCache = OrgKeyCache(),
        offlineCache: EncryptedVaultCache? = nil,
        accountIDProvider: (@MainActor @Sendable () throws -> String?)? = nil,
        accessState: VaultAccessState? = nil,
        serverURLProvider: (@MainActor @Sendable () -> URL?)? = nil,
        credentialIdentities: CredentialIdentitySync? = nil,
        organizationKeyPins: OrganizationKeyPins? = nil
    ) {
        self.apiClient       = apiClient
        self.crypto          = crypto
        self.vaultRepository = vaultRepository
        self.vaultKeyCache   = vaultKeyCache
        self.orgKeyCache     = orgKeyCache
        self.offlineCache = offlineCache
        self.accountIDProvider = accountIDProvider
        self.serverURLProvider = serverURLProvider
        self.accessState = accessState
        self.credentialIdentities = credentialIdentities
        self.organizationKeyPins = organizationKeyPins
    }

    func setOnProfileSynced(_ handler: (@MainActor @Sendable (_ accountID: String, _ avatarColor: String?) -> Void)?) {
        onProfileSynced = handler
    }

    /// Called on the main actor with organizations whose key changed since it was pinned.
    func setOnOrganizationKeysChanged(_ handler: (@MainActor @Sendable ([OrganizationKeyChange]) -> Void)?) {
        onOrganizationKeysChanged = handler
    }

    private static func isConnectionFailure(_ error: URLError) -> Bool {
        [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
         .cannotConnectToHost, .dnsLookupFailed, .timedOut].contains(error.code)
    }

    private func requireCurrentSession(cryptoGeneration: UInt64, vaultGeneration: UInt64) async throws {
        try Task.checkCancellation()
        guard await crypto.sessionGeneration == cryptoGeneration,
              await vaultRepository.sessionGeneration == vaultGeneration else {
            throw SyncError.sessionChanged
        }
    }

    private struct BoundSnapshot: Codable {
        let accountID: String
        let server: String
        let payload: Data
    }

    private func normalizedServer() async -> String? {
        guard let url = await serverURLProvider?(),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) { parts.port = nil }
        parts.query = nil
        parts.fragment = nil
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.string
    }

    private func verifiedSnapshot() async throws -> EncryptedVaultSnapshot? {
        guard let offlineCache, let accountID = try await accountIDProvider?(),
              let snapshot = try await offlineCache.read(accountID: accountID) else { return nil }
        let keys = try await crypto.currentKeys()
        // Unbound legacy snapshots require one online unlock to create a bound envelope.
        guard let envelope = snapshot.authenticatedEnvelope else { return nil }
        guard let server = await normalizedServer() else { return nil }
        let clear = try EncString(string: envelope).decrypt(keys: keys)
        let bound = try JSONDecoder().decode(BoundSnapshot.self, from: clear)
        guard bound.accountID == accountID, bound.server == server,
              bound.payload == snapshot.payload else { return nil }
        return snapshot
    }

    func restoreSnapshot() async throws -> SyncResult? {
        guard !isSyncing, importOwner == nil else { return nil }
        let cryptoGeneration = await crypto.sessionGeneration
        let vaultGeneration = await vaultRepository.sessionGeneration
        guard let snapshot = try await verifiedSnapshot() else { return nil }
        try await requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)
        return try await sync(progress: { _ in }, drainPending: false, snapshot: snapshot)
    }

    // MARK: - SyncRepository

    func sync(progress: @Sendable @escaping (String) -> Void) async throws -> SyncResult {
        if let previous = refreshTask {
            previous.cancel()
            _ = await previous.result
        }
        let cryptoGeneration = await crypto.sessionGeneration
        let vaultGeneration = await vaultRepository.sessionGeneration
        let id = UUID()
        let refreshing = await accessState?.mode == .refreshing
        let operation = Task {
            // An edit during the sync makes it start over (twice at most); a third clash is left
            // to the next sync rather than looping while the user keeps editing.
            var attempt = 0
            while true {
                do { return try await self.sync(progress: progress, drainPending: true) }
                catch SyncError.localChangesDuringSync where attempt < 2 {
                    attempt += 1
                    self.logger.info("Vault changed during sync; starting over")
                }
            }
        }
        if refreshing { refreshTask = operation; refreshID = id }
        defer {
            if refreshID == id { refreshTask = nil; refreshID = nil }
        }
        do { return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: { operation.cancel() } }
        catch SyncError.syncInProgress { throw SyncError.syncInProgress }
        // Not a failure to reach the server: the vault stays online.
        catch SyncError.localChangesDuringSync { throw SyncError.localChangesDuringSync }
        catch {
            // Cancellation is owned by lock/sign-out or the newer sync.
            if error is CancellationError { throw error }
            try await requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)
            await accessState?.setMode(.offlineReadOnly)
            throw error
        }
    }

    private func sync(progress: @Sendable @escaping (String) -> Void, drainPending: Bool, snapshot: EncryptedVaultSnapshot? = nil, nested: Bool = false) async throws -> SyncResult {
        let identityGeneration = await credentialIdentities?.currentGeneration()
        if let owner = importOwner {
            let current = await vaultRepository.sessionGeneration
            if importOwner?.id == owner.id, current != owner.generation {
                importOwner = nil
                needsSyncAfterImport = false
            }
            if importOwner != nil {
                needsSyncAfterImport = true
                throw SyncError.syncInProgress
            }
        }
        guard nested || !isSyncing else {
            logger.info("sync() called while already in progress")
            throw SyncError.syncInProgress
        }
        isSyncing = true
        defer { if !nested { isSyncing = false } }

        // Phase 1: Fetch encrypted vault from server.
        progress("Syncing vault…")
        logger.info("Starting vault sync")

        // Read before the download: an edit saved on this device while the sync runs must not
        // be undone by installing the older download (`populate` compares it).
        let localMutations = await vaultRepository.localMutationCount
        let syncResponse: SyncResponse
        var cachedRevision: Date?
        let cryptoGeneration = await crypto.sessionGeneration
        let vaultGeneration = await vaultRepository.sessionGeneration
        let keyGeneration = await vaultKeyCache.generation
        let orgGeneration = await orgKeyCache.generation
        let cacheGeneration = await offlineCache?.generation
        let accountID = try await accountIDProvider?()
        do {
            if let snapshot {
                syncResponse = try JSONDecoder().decode(SyncResponse.self, from: snapshot.payload)
                cachedRevision = snapshot.revisionDate
            } else {
            // The API client refreshes an expired access token and repeats the request once.
            let response = try await apiClient.fetchSync()
            // The local ID may carry a server digest (`AccountRegistry.localID`); the response has the server's UUID.
            if let accountID, response.profile.id != KeychainKey.serverUserID(ofLocalID: accountID) {
                throw SyncError.sessionChanged
            }
            syncResponse = response
            }
        } catch let error as URLError where Self.isConnectionFailure(error) {
            // A populated vault may hold edits made since the snapshot was written; keep it
            // and only switch to read-only. Callers show the offline state, not an error.
            try await requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)
            if !(try await vaultRepository.allItems()).isEmpty {
                await accessState?.setMode(.offlineReadOnly)
                throw SyncError.networkUnavailable
            }
            guard let offlineCache, let accountID,
                  let snapshot = try await verifiedSnapshot() else {
                throw SyncError.networkUnavailable
            }
            syncResponse = try JSONDecoder().decode(SyncResponse.self, from: snapshot.payload)
            guard syncResponse.profile.id == KeychainKey.serverUserID(ofLocalID: accountID) else {
                throw SyncError.sessionChanged
            }
            cachedRevision = snapshot.revisionDate
            progress("Offline — read-only vault")
        } catch APIError.httpError(statusCode: 401, body: _) {
            throw SyncError.networkUnavailable
        } catch {
            try await requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)
            await accessState?.setMode(.offlineReadOnly)
            throw error
        }

        let totalCiphers = syncResponse.ciphers.count
        logger.info("Fetched \(totalCiphers) cipher(s)")

        if DebugConfig.isEnabled {
            // Log counts by cipher type to help diagnose sync issues (e.g. unexpected
            // type integers from a non-standard server). Values are type ints only —
            // no cipher names, URLs, or other vault content is logged.
            let typeCounts = syncResponse.ciphers.reduce(into: [Int: Int]()) { acc, c in
                acc[c.type, default: 0] += 1
            }
            let orgCount = syncResponse.ciphers.filter { $0.organizationId != nil }.count
            let typeNames = [1: "login", 2: "identity", 3: "note", 4: "card", 5: "sshKey"]
            let breakdown = typeCounts
                .sorted(by: { $0.key < $1.key })
                .map { "\(typeNames[$0.key] ?? "type\($0.key)")=\($0.value)" }
                .joined(separator: " ")
            logger.debug("[debug] cipher breakdown: \(breakdown, privacy: .public) org(skipped)=\(orgCount, privacy: .public)")
        }

        // Phase 2: Decrypt personal ciphers via the crypto service.
        progress("Decrypting \(totalCiphers) item(s)…")

        // Reuse items whose ciphertext and keys are unchanged since the last sync; a
        // 5,000-item vault otherwise decrypts every field of every item on each sync.
        // The user key changes only through unlock, which bumps the crypto session
        // generation; comparing that generation covers a key change.
        let cipherDigests = Self.digests(of: syncResponse.ciphers)
        let reuseBase = await makeReuseBase(accountID: accountID, cryptoGeneration: cryptoGeneration,
                                            vaultGeneration: vaultGeneration, keyGeneration: keyGeneration)
        var reusedItems: [VaultItem] = []
        var reusedKeys: [String: Data] = [:]
        var reusedFailures: [CipherDecryptionFailure] = []
        var personalToDecrypt: [RawCipher] = []
        for cipher in syncResponse.ciphers where cipher.organizationId == nil {
            if let reuseBase, let reused = await reusedItem(cipher, digests: cipherDigests, base: reuseBase, orgKeyDigests: [:]) {
                reusedItems.append(reused.item)
                if let failure = CipherMapper.partialFailure(raw: cipher, item: reused.item) { reusedFailures.append(failure) }
                if let key = reused.key { reusedKeys[cipher.id] = key }
            } else {
                personalToDecrypt.append(cipher)
            }
        }
        // An edit made during the download would only be refused at `populate`: refuse it now,
        // before decrypting the whole vault, so the restart costs a download, not a decrypt too.
        guard await vaultRepository.localMutationCount == localMutations else { throw SyncError.localChangesDuringSync }
        var (items, failedCount, cipherKeyMap, decryptionFailures) = try await crypto.decryptList(ciphers: personalToDecrypt)
        decryptionFailures.append(contentsOf: reusedFailures)
        logger.info("Decrypted \(items.count) cipher(s); reused \(reusedItems.count, privacy: .public); \(failedCount) failure(s)")
        // A fresh decryption always wins over a reused copy of the same item.
        let decryptedIDs = Set(items.map(\.id))
        items.append(contentsOf: reusedItems.filter { !decryptedIDs.contains($0.id) })
        cipherKeyMap.merge(reusedKeys) { decrypted, _ in decrypted }
        var orgKeyDigests: [String: Data] = [:]
        if DebugConfig.isEnabled && failedCount > 0 {
            logger.debug("[debug] \(failedCount, privacy: .public) cipher(s) failed to decrypt — check VaultPassCryptoService logs for per-cipher errors")
        }

        // Phase 2b: Decrypt folder names.
        let (folders, folderFailedCount) = try await crypto.decryptFolders(folders: syncResponse.folders)
        logger.info("Decrypted \(folders.count, privacy: .public) folder(s); \(folderFailedCount, privacy: .public) failure(s)")
        if folderFailedCount > 0 {
            logger.error("decryptFolders: \(folderFailedCount, privacy: .public) folder(s) failed to decrypt")
        }

        // Phase 2c: Unwrap org keys and decrypt collection names.
        //
        // Only performed when the sync response contains organizations AND the profile
        // has a privateKey field (i.e. the user has org membership). Vaultwarden instances
        // without org support will have an empty `organizations` array and skip this block.
        //
        // Security: the decrypted RSA private key bytes are zeroed immediately after use.
        // Reference: Bitwarden Security Whitepaper §4 — "Organization Key Wrapping".
        var organizations: [Organization] = []
        var collections: [OrgCollection] = []
        var orgKeysSnapshot: [String: CryptoKeys] = [:]
        var orgCipherFailedCount = syncResponse.ciphers.filter { $0.organizationId != nil }.count

        if !syncResponse.organizations.isEmpty,
           let encPrivateKey = syncResponse.profile.privateKey {
            do {
                let vaultKeys = try await crypto.currentKeys()

                // Decrypt the user's RSA private key (PKCS#8 DER) from the sync profile.
                var rsaPrivateKeyBytes = try await crypto.decryptRSAPrivateKey(
                    encPrivateKey: encPrivateKey,
                    vaultKeys: vaultKeys
                )
                defer {
                    // Zero the private key bytes immediately after use (Constitution §III).
                    rsaPrivateKeyBytes.wipe()
                }

                // Unwrap each org key into OrgKeyCache.
                // Failure for a single org is logged and skipped; other orgs proceed.
                for rawOrg in syncResponse.organizations {
                    do {
                        let orgKeys = try await crypto.unwrapOrgKey(
                            encOrgKey: rawOrg.key,
                            rsaPrivateKey: rsaPrivateKeyBytes
                        )
                        orgKeysSnapshot[rawOrg.id] = orgKeys
                        orgKeyDigests[rawOrg.id] = Self.digest(of: orgKeys)
                    } catch {
                        logger.fault("Failed to unwrap org key for org \(rawOrg.id.prefix(8), privacy: .public)… — org ciphers will be skipped: \(error, privacy: .public)")
                    }
                }

                await checkOrganizationKeyPins(orgKeysSnapshot, digests: orgKeyDigests,
                                               organizations: syncResponse.organizations,
                                               ciphers: syncResponse.ciphers, accountID: accountID)

                // Build domain Organization entities.
                organizations = syncResponse.organizations.compactMap { (raw: RawOrganization) in
                    guard let role = OrgRole(rawValue: raw.type) else {
                        logger.error("Unknown org role type \(raw.type, privacy: .public) for org \(raw.id.prefix(8), privacy: .public)")
                        return nil
                    }
                    // Collection rights come from these organization flags together with each
                    // collection's own `manage` flag, not from the role alone.
                    let org = Organization(id: raw.id, name: raw.name, role: role,
                                           collectionPolicy: OrgCollectionPolicy(raw))
                    logger.info("Org \(raw.name, privacy: .private): type=\(raw.type, privacy: .public) role=\(String(describing: role), privacy: .public) editsAny=\(org.canEditAnyCollection, privacy: .public) creates=\(org.canCreateCollections, privacy: .public)")
                    return org
                }

                // Decrypt collection names using the respective org key.
                collections = syncResponse.collections.compactMap { raw in
                    guard let orgKey = orgKeysSnapshot[raw.organizationId] else {
                        logger.error("No org key for collection \(raw.id.prefix(8), privacy: .public) (org \(raw.organizationId.prefix(8), privacy: .public))")
                        return nil
                    }
                    do {
                        let encName = try EncString(string: raw.name)
                        let nameData = try encName.decrypt(keys: orgKey)
                        guard let name = String(data: nameData, encoding: .utf8) else {
                            logger.error("Collection name not valid UTF-8 for collection \(raw.id.prefix(8), privacy: .public)")
                            return nil
                        }
                        return OrgCollection(raw, name: name)
                    } catch {
                        logger.error("Failed to decrypt collection name for \(raw.id.prefix(8), privacy: .public): \(error, privacy: .public)")
                        return nil
                    }
                }

                // Decrypt org ciphers using the unwrapped org keys.
                // Personal ciphers were already decrypted by `decryptList` above; org ciphers
                // were skipped there because org keys were not yet available at that point.
                // We do a second pass here, using the same CipherMapper with the org key snapshot.
                let orgMapper = CipherMapper()
                orgCipherFailedCount = 0
                for (index, cipher) in syncResponse.ciphers.enumerated() {
                    guard cipher.organizationId != nil else { continue }
                    if let reuseBase, let reused = await reusedItem(cipher, digests: cipherDigests, base: reuseBase, orgKeyDigests: orgKeyDigests) {
                        items.append(reused.item)
                        if let failure = CipherMapper.partialFailure(raw: cipher, item: reused.item) { decryptionFailures.append(failure) }
                        if let key = reused.key { cipherKeyMap[cipher.id] = key }
                        continue
                    }
                    do {
                        let (item, cipherKey) = try orgMapper.map(
                            raw: cipher, vaultKeys: vaultKeys, orgKeys: orgKeysSnapshot
                        )
                        items.append(item)
                        if let failure = CipherMapper.partialFailure(raw: cipher, item: item) { decryptionFailures.append(failure) }
                        cipherKeyMap[cipher.id] = cipherKey
                    } catch CipherMapperError.organisationCipherSkipped {
                        // Org key not in snapshot — org key unwrap failed for this org.
                        orgCipherFailedCount += 1
                        decryptionFailures.append(CipherMapper.failure(raw: cipher, error: CipherMapperError.organisationCipherSkipped))
                        if DebugConfig.isEnabled {
                            logger.debug("[debug] org cipher[\(index, privacy: .public)] skipped — org key unavailable")
                        }
                    } catch {
                        let failure = CipherMapper.failure(raw: cipher, error: error)
                        decryptionFailures.append(failure)
                        if !failure.reason.hasPrefix("unsupportedCipherType(") { orgCipherFailedCount += 1 }
                    }
                }

                logger.info("Org sync: \(organizations.count) org(s), \(collections.count) collection(s), \(orgCipherFailedCount, privacy: .public) org cipher(s) skipped")
            } catch {
                logger.error("Org key sync failed — org ciphers unavailable this session: \(error, privacy: .public)")
                throw SyncError.organizationKeySetupFailed
            }
        }

        for failure in decryptionFailures where failure.isOrganization {
            logger.error("Cipher \(failure.cipherID, privacy: .private) type=\(failure.cipherType, privacy: .public) organization=\(failure.isOrganization, privacy: .public) reason=\(failure.reason, privacy: .public) fields=\(failure.failedFieldNames.joined(separator: ", "), privacy: .public)")
        }
        failedCount += orgCipherFailedCount
        // Publish only after every decryption has completed in the original session.
        try await requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)

        // Phase 3: Populate the in-memory vault store.
        progress("Updating vault…")
        if let accountIDProvider, try await accountIDProvider() != accountID {
            throw SyncError.sessionChanged
        }
        // Detect writes made during decryption before touching the offline snapshot or keys.
        guard await vaultRepository.localMutationCount == localMutations else { throw SyncError.localChangesDuringSync }
        let syncedAt = cachedRevision ?? Date()
        if cachedRevision == nil {
            if let offlineCache, let accountID {
                guard let payload = syncResponse.encryptedPayload else { throw SyncError.decryptionFailed }
                let server = await normalizedServer()
                let serverRevision = syncResponse.serverRevisionDate
                let writeKey = SnapshotWriteKey(
                    accountID: accountID, server: server, serverRevision: serverRevision,
                    payloadDigest: Data(SHA256.hash(data: payload)), cryptoGeneration: cryptoGeneration,
                    cacheGeneration: cacheGeneration)
                // An unchanged vault would otherwise re-encrypt and rewrite the whole snapshot.
                // The cache generation changes on wipe, so a wiped file is always written again.
                if writeKey == lastSnapshotWrite {
                    logger.debug("Offline snapshot unchanged; not rewritten")
                } else {
                    var envelope: String?
                    if let server {
                        let bound = BoundSnapshot(accountID: accountID, server: server, payload: payload)
                        envelope = try EncString.encrypt(data: JSONEncoder().encode(bound), keys: await crypto.currentKeys()).toString()
                    }
                    lastSnapshotWrite = nil
                    try await offlineCache.write(EncryptedVaultSnapshot(
                        authenticatedEnvelope: envelope,
                        accountID: accountID, revisionDate: serverRevision ?? syncedAt, payload: payload),
                        expectedGeneration: cacheGeneration)
                    lastSnapshotWrite = writeKey
                }
            }
        }
        try await requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)
        try await orgKeyCache.publish(keys: orgKeysSnapshot, expectedGeneration: orgGeneration)
        try await requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)
        try await vaultKeyCache.publish(keys: cipherKeyMap, expectedGeneration: keyGeneration)
        try await requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)
        let modeBeforeRefresh = await accessState?.mode
        if cachedRevision != nil { await accessState?.setMode(.refreshing) }
        do {
            try await vaultRepository.populate(
                items:         items,
                folders:       folders,
                organizations: organizations,
                collections:   collections,
                syncedAt:      syncedAt,
                expectedGeneration: vaultGeneration,
                expectedMutations: localMutations
            )
        } catch SyncError.localChangesDuringSync {
            // Nothing was written: leave the mode as it was, or the vault stays "refreshing"
            // (read-only) until some later sync succeeds.
            if cachedRevision != nil, let modeBeforeRefresh { await accessState?.setMode(modeBeforeRefresh) }
            throw SyncError.localChangesDuringSync
        }
        // Same session check as the items: policies belong to this account's vault state.
        try await vaultRepository.replaceOrganizationPolicies(PolicyMapper.map(syncResponse.policies),
                                                              expectedGeneration: vaultGeneration)
        try await vaultRepository.replaceEquivalentDomains(EquivalentDomainsMapper.map(syncResponse.domains),
                                                           expectedGeneration: vaultGeneration)

        try await requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)
        // Reported under the local account ID: the profile's ID is the server's UUID, which two
        // accounts on different servers can share.
        if cachedRevision == nil, let onProfileSynced, let profileID = accountID {
            let color = syncResponse.profile.avatarColor
            await MainActor.run { onProfileSynced(profileID, color) }
        }
        await rememberDecryption(items: items, digests: cipherDigests, accountID: accountID,
                                 cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration,
                                 orgKeyDigests: orgKeyDigests)
        // A lock during the calls above must not leave the locked vault marked online.
        try await requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)
        await accessState?.setMode(cachedRevision == nil ? .online : (snapshot == nil ? .offlineReadOnly : .refreshing))
        if let identityGeneration {
            // A local edit may have landed since populate(). Read the current projection
            // through the same ordered refresh path as the add/edit/delete hook.
            await credentialIdentities?.vaultItemsChanged(expectedGeneration: identityGeneration) { [vaultRepository] in
                try await vaultRepository.itemsSnapshot().items
            }
        }
        try await requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)
        // Launch/unlock already syncs through this repository. Drain only online,
        // after organization keys are available, and refresh the published snapshot.
        var passkeyDrain = PendingPasskeyDrainResult()
        if drainPending, cachedRevision == nil, let offlineCache, accountID != nil {
            let consumer = PendingPasskeyChangeConsumer(queue: await offlineCache.pendingPasskeyQueue())
            do {
                passkeyDrain = try await consumer.drain(api: apiClient, keys: try await crypto.currentKeys(), orgKeys: orgKeysSnapshot, accountID: accountID, initialCiphers: syncResponse.ciphers) {
                    try await self.requireCurrentSession(cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration)
                }
            } catch {
                // Session and key invalidation must abort; queue I/O and contention retry later.
                if error is SyncError || error is VaultPassCryptoServiceError { throw error }
                if case PendingPasskeyChangeError.revoked = error { throw error }
                if case VaultError.vaultLocked = error { throw error }
                logger.error("Pending passkey queue could not be drained")
                passkeyDrain.retryPending = true
            }
            if !passkeyDrain.issues.isEmpty || passkeyDrain.retryPending {
                logger.error("Pending passkey changes require attention")
            }
            if passkeyDrain.drainedCount > 0 {
                var refreshed = try await sync(progress: progress, drainPending: false, nested: true)
                refreshed.pendingPasskeyRetry = refreshed.pendingPasskeyRetry || passkeyDrain.retryPending
                for issue in passkeyDrain.issues where !refreshed.pendingPasskeyIssues.contains(where: { $0.id == issue.id }) {
                    refreshed.pendingPasskeyIssues.append(issue)
                }
                return refreshed
            }
        }
        return SyncResult(
            decryptionFailures: decryptionFailures,
            accessMode: cachedRevision == nil ? .online : (snapshot == nil ? .offlineReadOnly : .refreshing),
            pendingPasskeyIssues: passkeyDrain.issues,
            pendingPasskeyRetry: passkeyDrain.retryPending,
            syncedAt:              syncedAt,
            totalCiphers:          totalCiphers,
            failedDecryptionCount: failedCount
        )
    }
    // MARK: - Organization key pins

    /// Pins organization keys on first use and blocks writes into organizations whose key
    /// changed (see `OrganizationKeyPins` and SECURITY.md). Fails closed: if the pins
    /// cannot be read or written, every organization counts as changed.
    private func checkOrganizationKeyPins(_ keys: [String: CryptoKeys], digests: [String: Data],
                                          organizations: [RawOrganization], ciphers: [RawCipher],
                                          accountID: String?) async {
        guard let organizationKeyPins, let accountID else { return }
        if untrustedAccount != accountID { untrustedOrganizations = [:]; untrustedAccount = accountID }
        organizationOfCipher = ciphers.reduce(into: [:]) { result, cipher in
            if let organizationID = cipher.organizationId { result[cipher.id] = organizationID }
        }
        let changed: Set<String>
        do {
            changed = try organizationKeyPins.changedOrganizations(keys, account: accountID)
        } catch {
            logger.error("Organization key pins unavailable; organization writes blocked: \(error.localizedDescription, privacy: .public)")
            changed = Set(keys.keys)
        }
        let previouslyAsked = untrustedOrganizations
        untrustedOrganizations = changed.reduce(into: [:]) { result, id in result[id] = digests[id] ?? Data() }
        await publishUntrusted()
        // Ask again only for a key the user has not been asked about yet.
        let newlyChanged = untrustedOrganizations.filter { previouslyAsked[$0.key] != $0.value }.keys
        guard !newlyChanged.isEmpty else { return }
        logger.error("Organization key changed for \(newlyChanged.count, privacy: .public) organization(s); writes blocked")
        let names = Dictionary(organizations.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let report = newlyChanged.sorted().map { OrganizationKeyChange(id: $0, name: names[$0] ?? "") }
        if let onOrganizationKeysChanged {
            await MainActor.run { onOrganizationKeysChanged(report) }
        }
    }

    private func publishUntrusted() async {
        let organizations = Set(untrustedOrganizations.keys)
        let ciphers = Set(organizationOfCipher.filter { organizations.contains($0.value) }.keys)
        await apiClient.setUntrustedOrganizations(organizations, cipherIDs: ciphers)
    }

    /// Accepts a confirmed key rotation. Only keys the user was asked about are trusted:
    /// if a later sync brought yet another key, that one stays blocked.
    func trustOrganizationKeys(_ ids: Set<String>) async throws {
        guard let organizationKeyPins, let accountID = try await accountIDProvider?(),
              accountID == untrustedAccount else { return }
        let current = await orgKeyCache.snapshot().filter { entry in
            ids.contains(entry.key) && untrustedOrganizations[entry.key] == Self.digest(of: entry.value)
        }
        guard !current.isEmpty else { return }
        try organizationKeyPins.trust(current, account: accountID)
        for id in current.keys { untrustedOrganizations[id] = nil }
        await publishUntrusted()
        logger.info("Organization key rotation confirmed for \(current.count, privacy: .public) organization(s)")
    }

    // MARK: - Decryption reuse

    private struct CipherFingerprint: Equatable {
        let digest: Data
        let revision: Date
    }

    /// Everything a decrypted item depended on, as digests. Any difference means decrypt again.
    private struct DecryptionMemo {
        let accountID: String?
        let cryptoGeneration: UInt64
        let vaultGeneration: UInt64
        let keyGeneration: UInt64
        let orgKeyDigests: [String: Data]
        let ciphers: [String: CipherFingerprint]
    }

    private struct ReuseBase {
        let memo: DecryptionMemo
        let previous: [String: VaultItem]
    }

    private struct SnapshotWriteKey: Equatable {
        let accountID: String
        let server: String?
        let serverRevision: Date?
        let payloadDigest: Data
        let cryptoGeneration: UInt64
        let cacheGeneration: UInt64?
    }

    /// SHA-256 of an organization key, used only for in-memory equality checks; the key itself is not kept.
    private static func digest(of keys: CryptoKeys) -> Data {
        var hash = SHA256()
        hash.update(data: keys.encryptionKey)
        hash.update(data: keys.macKey)
        return Data(hash.finalize())
    }

    /// Digest of everything the server sent for each cipher: ciphertext, key, revision,
    /// folder, collections, attachments and permissions. `RawCipher`'s encoder leaves out
    /// the response-only fields (`edit`, `viewPassword`, `permissions`, ...), so they are
    /// hashed separately. A duplicated ID gets no digest (never reused), nor does a cipher
    /// that fails to encode.
    ///
    /// Every cipher is hashed on every sync, changed or not: an equal revision date cannot
    /// skip it, because a collection or permission change (`edit`, `viewPassword`) arrives
    /// on an otherwise untouched cipher, and SyncReuseTests holds a folder change
    /// to the same rule. `CanonicalDigest` keeps that full comparison cheap.
    static func digests(of ciphers: [RawCipher]) -> [String: Data] {
        var digest = CanonicalDigest()
        var result: [String: Data] = [:]
        result.reserveCapacity(ciphers.count)
        var duplicates: Set<String> = []
        for cipher in ciphers {
            let responseOnly = cipher.unknown.filter { RawCipher.responseOnlyKeys.contains($0.key) }
            do {
                try digest.append(cipher)
                try digest.append(responseOnly)
            } catch {
                // Without a digest the cipher is simply decrypted again; the type alone is
                // logged because the error may describe cipher contents.
                digest.reset()
                digestLogger.error("Cipher fingerprint failed; decrypting it again: \(String(describing: type(of: error)), privacy: .public)")
                duplicates.insert(cipher.id)
                continue
            }
            if result.updateValue(digest.finalize(), forKey: cipher.id) != nil {
                duplicates.insert(cipher.id)
            }
        }
        for id in duplicates { result[id] = nil }
        return result
    }

    nonisolated private static let digestLogger = Logger(subsystem: "com.vaultpass", category: "SyncRepository")

    private func makeReuseBase(accountID: String?, cryptoGeneration: UInt64, vaultGeneration: UInt64,
                               keyGeneration: UInt64) async -> ReuseBase? {
        guard let memo = decryptionMemo,
              memo.accountID == accountID, memo.cryptoGeneration == cryptoGeneration,
              memo.vaultGeneration == vaultGeneration, memo.keyGeneration == keyGeneration else {
            decryptionMemo = nil
            return nil
        }
        do {
            var previous: [String: VaultItem] = [:]
            for item in try await vaultRepository.allItems() { previous[item.id] = item }
            for item in try await vaultRepository.items(for: .trash) { previous[item.id] = item }
            for item in try await vaultRepository.items(for: .archive) { previous[item.id] = item }
            return ReuseBase(memo: memo, previous: previous)
        } catch {
            logger.error("Previous items unavailable; decrypting all: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func reusedItem(_ cipher: RawCipher, digests: [String: Data], base: ReuseBase,
                            orgKeyDigests: [String: Data]) async -> (item: VaultItem, key: Data?)? {
        guard let digest = digests[cipher.id], let known = base.memo.ciphers[cipher.id],
              known.digest == digest, let item = base.previous[cipher.id],
              item.revisionDate == known.revision,
              // Favorite, folder, Trash and Archive change locally without a new revision. If another
              // device then undoes the change, the server's copy equals the remembered one while the
              // local item still has the old edit.
              item.isFavorite == cipher.favorite, item.folderId == cipher.folderId,
              item.isDeleted == (cipher.deletedDate != nil), item.isArchived == (cipher.archivedDate != nil) else { return nil }
        if let organizationID = cipher.organizationId {
            // Organization items always carry an effective key in the key cache.
            guard let current = orgKeyDigests[organizationID],
                  base.memo.orgKeyDigests[organizationID] == current,
                  let key = await vaultKeyCache.key(for: cipher.id) else { return nil }
            return (item, key)
        }
        guard cipher.key != nil else { return (item, nil) }
        guard let key = await vaultKeyCache.key(for: cipher.id) else { return nil }
        return (item, key)
    }

    private func rememberDecryption(items: [VaultItem], digests: [String: Data], accountID: String?,
                                    cryptoGeneration: UInt64, vaultGeneration: UInt64,
                                    orgKeyDigests: [String: Data]) async {
        var ciphers: [String: CipherFingerprint] = [:]
        for item in items {
            guard let digest = digests[item.id] else { continue }
            ciphers[item.id] = CipherFingerprint(digest: digest, revision: item.revisionDate)
        }
        decryptionMemo = DecryptionMemo(
            accountID: accountID, cryptoGeneration: cryptoGeneration, vaultGeneration: vaultGeneration,
            keyGeneration: await vaultKeyCache.generation,
            orgKeyDigests: orgKeyDigests, ciphers: ciphers)
    }

    func retryPasswordSave(_ id: UUID) async throws {
        guard let offlineCache, let accountID = try await accountIDProvider?() else { throw VaultError.vaultLocked }
        try await offlineCache.pendingPasskeyQueue().retryPassword(id, accountID: accountID)
    }

    func discardPendingPasskeyChange(_ id: UUID) async throws {
        guard let offlineCache else { throw CocoaError(.featureUnsupported) }
        let account = try await accountIDProvider?()
        try await offlineCache.pendingPasskeyQueue().discard(id, accountID: account)
    }

}

/// An organization whose key no longer matches its pin. `name` is the organization's
/// plaintext name from the server, shown in the confirmation prompt.
nonisolated struct OrganizationKeyChange: Sendable, Equatable, Identifiable {
    let id: String
    let name: String
}

// MARK: - Canonical digest

/// SHA-256 over a canonical, type-tagged binary form of `Encodable` values: the cipher
/// fingerprint behind decryption reuse.
///
/// Why not `JSONEncoder` with `.sortedKeys`: on every sync it built a JSON tree per cipher,
/// escaped every ciphertext string and sorted keys with Foundation's string comparison, even
/// when nothing had changed. This walks the same `Encodable` conformance (so a field added to
/// `RawCipher` is covered without touching this code) but only copies bytes.
///
/// Canonical form: every value starts with a tag byte; strings carry their UTF-8 length,
/// containers their element count, so concatenated values cannot be confused ("ab" vs "a","b").
/// Object keys are written in sorted order, because `[String: JSONValue]` (unknown fields)
/// iterates in an order that differs between equal dictionaries. Doubles are hashed by bit
/// pattern, so values JSON would print the same (0.0 and -0.0) may differ: that only costs a
/// decryption, never a stale reuse.
///
/// The digest is compared within one process only (`DecryptionMemo` is never persisted), so
/// it need not be stable across app versions; SHA-256 keeps a server from making two
/// different ciphers collide, which `Hasher` (64-bit, seeded per launch) would not.
nonisolated struct CanonicalDigest {
    private var bytes: [UInt8] = []

    init() { bytes.reserveCapacity(2048) }

    /// Appends one complete value. Values are self-delimiting, so appending several hashes
    /// their sequence unambiguously.
    mutating func append<T: Encodable>(_ value: T) throws {
        let node = CanonicalNode()
        try value.encode(to: CanonicalEncoder(node: node))
        node.write(into: &bytes)
    }

    /// The digest of everything appended; empties the buffer (keeping its capacity) for reuse.
    mutating func finalize() -> Data {
        defer { bytes.removeAll(keepingCapacity: true) }
        return Data(SHA256.hash(data: bytes))
    }

    /// Drops what was appended, e.g. the first half of a value pair whose second half failed.
    mutating func reset() { bytes.removeAll(keepingCapacity: true) }
}

/// One encoded value. Scalars are stored inline in their container; only nested containers
/// and values encoded through a generic `encode<T>` get a node of their own.
private nonisolated final class CanonicalNode {
    enum Scalar {
        case null, bool(Bool), int(Int64), uint(UInt64), double(Double), string(String)
        case node(CanonicalNode)
    }
    enum Kind { case empty, single(Scalar), array, object }

    var kind: Kind = .empty
    var items: [Scalar] = []
    var fields: [String: Scalar] = [:]

    private enum Tag {
        static let empty: UInt8 = 0, null: UInt8 = 1, falseValue: UInt8 = 2, trueValue: UInt8 = 3
        static let int: UInt8 = 4, uint: UInt8 = 5, double: UInt8 = 6, string: UInt8 = 7
        static let array: UInt8 = 8, object: UInt8 = 9
    }

    /// A second keyed container on the same encoder (as `RawCipher` opens for its unknown
    /// fields) adds to the same object, like `JSONEncoder`.
    func becomeObject() { if case .object = kind { return }; kind = .object; fields = [:] }
    func becomeArray() { if case .array = kind { return }; kind = .array; items = [] }

    /// Encodes `value` and returns it as a scalar when it was one (a `String` reached through
    /// a generic call), so no node stays behind for it.
    static func scalar<T: Encodable>(_ value: T) throws -> Scalar {
        let child = CanonicalNode()
        try value.encode(to: CanonicalEncoder(node: child))
        if case .single(let scalar) = child.kind { return scalar }
        return .node(child)
    }

    func write(into out: inout [UInt8]) {
        switch kind {
        case .empty:
            out.append(Tag.empty)
        case .single(let scalar):
            Self.write(scalar, into: &out)
        case .array:
            out.append(Tag.array)
            Self.write(UInt64(items.count), into: &out)
            for item in items { Self.write(item, into: &out) }
        case .object:
            out.append(Tag.object)
            Self.write(UInt64(fields.count), into: &out)
            for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
                Self.write(key, into: &out)
                Self.write(value, into: &out)
            }
        }
    }

    private static func write(_ scalar: Scalar, into out: inout [UInt8]) {
        switch scalar {
        case .null: out.append(Tag.null)
        case .bool(let value): out.append(value ? Tag.trueValue : Tag.falseValue)
        case .int(let value): out.append(Tag.int); write(UInt64(bitPattern: value), into: &out)
        case .uint(let value): out.append(Tag.uint); write(value, into: &out)
        case .double(let value): out.append(Tag.double); write(value.bitPattern, into: &out)
        case .string(let value): out.append(Tag.string); write(value, into: &out)
        case .node(let node): node.write(into: &out)
        }
    }

    private static func write(_ string: String, into out: inout [UInt8]) {
        write(UInt64(string.utf8.count), into: &out)
        out.append(contentsOf: string.utf8)
    }

    private static func write(_ value: UInt64, into out: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
    }
}

/// `codingPath` stays empty: it only labels errors, and tracking it would allocate a path per
/// field for a digest that never reports one.
private nonisolated struct CanonicalEncoder: Encoder {
    let node: CanonicalNode
    var codingPath: [any CodingKey] { [] }
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        node.becomeObject()
        return KeyedEncodingContainer(CanonicalKeyedContainer<Key>(node: node))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        node.becomeArray()
        return CanonicalUnkeyedContainer(node: node)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        CanonicalSingleContainer(node: node)
    }
}

private nonisolated struct CanonicalKeyedContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let node: CanonicalNode
    var codingPath: [any CodingKey] { [] }

    private func set(_ scalar: CanonicalNode.Scalar, _ key: Key) { node.fields[key.stringValue] = scalar }

    mutating func encodeNil(forKey key: Key) throws { set(.null, key) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { set(.bool(value), key) }
    mutating func encode(_ value: String, forKey key: Key) throws { set(.string(value), key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { set(.double(value), key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { set(.double(Double(value)), key) }
    mutating func encode(_ value: Int, forKey key: Key) throws { set(.int(Int64(value)), key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { set(.int(Int64(value)), key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { set(.int(Int64(value)), key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { set(.int(Int64(value)), key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { set(.int(value), key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { set(.uint(UInt64(value)), key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { set(.uint(UInt64(value)), key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { set(.uint(UInt64(value)), key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { set(.uint(UInt64(value)), key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { set(.uint(value), key) }
    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws { set(try CanonicalNode.scalar(value), key) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type,
                                                        forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        CanonicalEncoder(node: child(key)).container(keyedBy: keyType)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        CanonicalEncoder(node: child(key)).unkeyedContainer()
    }

    mutating func superEncoder() -> any Encoder { CanonicalEncoder(node: child(name: "super")) }
    mutating func superEncoder(forKey key: Key) -> any Encoder { CanonicalEncoder(node: child(key)) }

    private func child(_ key: Key) -> CanonicalNode { child(name: key.stringValue) }
    private func child(name: String) -> CanonicalNode {
        let child = CanonicalNode()
        node.fields[name] = .node(child)
        return child
    }
}

private nonisolated struct CanonicalUnkeyedContainer: UnkeyedEncodingContainer {
    let node: CanonicalNode
    var codingPath: [any CodingKey] { [] }
    var count: Int { node.items.count }

    private func add(_ scalar: CanonicalNode.Scalar) { node.items.append(scalar) }

    mutating func encodeNil() throws { add(.null) }
    mutating func encode(_ value: Bool) throws { add(.bool(value)) }
    mutating func encode(_ value: String) throws { add(.string(value)) }
    mutating func encode(_ value: Double) throws { add(.double(value)) }
    mutating func encode(_ value: Float) throws { add(.double(Double(value))) }
    mutating func encode(_ value: Int) throws { add(.int(Int64(value))) }
    mutating func encode(_ value: Int8) throws { add(.int(Int64(value))) }
    mutating func encode(_ value: Int16) throws { add(.int(Int64(value))) }
    mutating func encode(_ value: Int32) throws { add(.int(Int64(value))) }
    mutating func encode(_ value: Int64) throws { add(.int(value)) }
    mutating func encode(_ value: UInt) throws { add(.uint(UInt64(value))) }
    mutating func encode(_ value: UInt8) throws { add(.uint(UInt64(value))) }
    mutating func encode(_ value: UInt16) throws { add(.uint(UInt64(value))) }
    mutating func encode(_ value: UInt32) throws { add(.uint(UInt64(value))) }
    mutating func encode(_ value: UInt64) throws { add(.uint(value)) }
    mutating func encode<T: Encodable>(_ value: T) throws { add(try CanonicalNode.scalar(value)) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        CanonicalEncoder(node: child()).container(keyedBy: keyType)
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
        CanonicalEncoder(node: child()).unkeyedContainer()
    }

    mutating func superEncoder() -> any Encoder { CanonicalEncoder(node: child()) }

    private func child() -> CanonicalNode {
        let child = CanonicalNode()
        node.items.append(.node(child))
        return child
    }
}

private nonisolated struct CanonicalSingleContainer: SingleValueEncodingContainer {
    let node: CanonicalNode
    var codingPath: [any CodingKey] { [] }

    private func set(_ scalar: CanonicalNode.Scalar) { node.kind = .single(scalar) }

    mutating func encodeNil() throws { set(.null) }
    mutating func encode(_ value: Bool) throws { set(.bool(value)) }
    mutating func encode(_ value: String) throws { set(.string(value)) }
    mutating func encode(_ value: Double) throws { set(.double(value)) }
    mutating func encode(_ value: Float) throws { set(.double(Double(value))) }
    mutating func encode(_ value: Int) throws { set(.int(Int64(value))) }
    mutating func encode(_ value: Int8) throws { set(.int(Int64(value))) }
    mutating func encode(_ value: Int16) throws { set(.int(Int64(value))) }
    mutating func encode(_ value: Int32) throws { set(.int(Int64(value))) }
    mutating func encode(_ value: Int64) throws { set(.int(value)) }
    mutating func encode(_ value: UInt) throws { set(.uint(UInt64(value))) }
    mutating func encode(_ value: UInt8) throws { set(.uint(UInt64(value))) }
    mutating func encode(_ value: UInt16) throws { set(.uint(UInt64(value))) }
    mutating func encode(_ value: UInt32) throws { set(.uint(UInt64(value))) }
    mutating func encode(_ value: UInt64) throws { set(.uint(value)) }
    mutating func encode<T: Encodable>(_ value: T) throws { set(try CanonicalNode.scalar(value)) }
}
