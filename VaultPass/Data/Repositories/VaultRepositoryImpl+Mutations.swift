import Foundation
import CryptoKit
import os.log

extension VaultRepositoryImpl {
    // MARK: - Update (write path — called by EditVaultItemUseCaseImpl)

    /// Re-encrypts `draft`, calls `PUT /api/ciphers/{id}`, splices the server-confirmed
    /// item into the in-memory cache, and returns it.
    ///
    /// - Security goal: the vault's symmetric keys are used to re-encrypt every sensitive
    ///   field before the request leaves the device. The re-encryption boundary is the call
    ///   to `CipherMapper.toRawCipher` — after that point only EncString ciphertext exists
    ///   in the `RawCipher` struct. Plaintext is never serialised into the JSON body.
    ///   Algorithm: EncString type-2 (AES-256-CBC + HMAC-SHA256); see `CipherMapper.toRawCipher`
    ///   for the full algorithm reference and security notes.
    ///
    /// - Data flow (re-encryption boundary):
    ///   1. Obtain current symmetric keys from `VaultPassCryptoService` — throws immediately
    ///      if the vault is locked, preventing writes from a locked state.
    ///   2. `CipherMapper.toRawCipher` encrypts every sensitive field with the vault key.
    ///      No plaintext value crosses this call boundary in the outbound direction.
    ///   3. The encrypted `RawCipher` is sent via `PUT /api/ciphers/{id}`.
    ///   4. The server response is decoded and re-mapped to a `VaultItem` — we use the
    ///      *response* (not the draft) so the server's revision date and any server-side
    ///      normalisation are captured correctly.
    ///   5. The in-memory cache is patched in-place so the UI reflects the latest state
    ///      without triggering a full re-sync.
    ///
    /// - What is NOT done:
    ///   • Biometric re-authentication is not required before writing (see TODO below).
    ///   • Offline writes are not queued; a network failure surfaces as a thrown error
    ///     and leaves the local cache unchanged (see TODO below).
    ///
    /// - Concurrency: saves of one item run one at a time. A save based on a copy that has
    ///   since changed only in metadata (our attachment, favorite or folder change, or our own
    ///   identical save) is rebased on the newer revision; a content change made elsewhere is
    ///   reported as `VaultError.revisionConflict` and the newer copy is stored locally.
    ///
    /// - Throws: `VaultError.vaultLocked` if the vault is locked (translated from `VaultPassCryptoServiceError`).
    /// - Throws: `VaultError.readOnlyItem` when every collection holding the item is read-only.
    /// - Throws: `APIError` on network or HTTP failure.
    /// - Throws: `CipherMapperError` if the reverse mapper or response mapper fails.
    func update(_ submitted: DraftVaultItem) async throws -> VaultItem {
        let generation = sessionGeneration
        let lease = try await acquireItem(submitted.id, generation: generation)
        defer { releaseItem(lease) }
        return try await updateHoldingLease(submitted, generation: generation)
    }

    /// The body of `update`, for callers that already hold the item's lease.
    func updateHoldingLease(_ submitted: DraftVaultItem, generation: UInt64) async throws -> VaultItem {
        let id = submitted.id
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        try await accessState?.requireWritable()
        if staleMutationIds.contains(id) { await refreshMutation(id: id) }
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        guard !staleMutationIds.contains(id) else { throw VaultError.revisionConflict }
        guard !items.contains(where: { $0.id == id && $0.isCertificate }) else { throw VaultError.readOnlyItem }
        let target = rebaseTarget(for: submitted)
        let draft = target.map { rebased(submitted, onto: $0) } ?? submitted

        // Favorite and folder are per-user metadata (`PUT /ciphers/{id}/partial`): no revision,
        // no re-encryption, and allowed on read-only collection items.
        if let current = items.first(where: { $0.id == draft.id }), sameEditableContent(draft, current),
           draft.folderId != current.folderId || draft.isFavorite != current.isFavorite {
            try await apiClient.updateCipherPartial(id: draft.id, folderId: draft.folderId, favorite: draft.isFavorite)
            guard generation == sessionGeneration else { throw VaultError.vaultLocked }
            guard let index = items.firstIndex(where: { $0.id == draft.id }) else { throw VaultError.itemNotFound(draft.id) }
            items[index] = items[index].with(isFavorite: draft.isFavorite, folderId: .some(draft.folderId))
            let updated = items[index]
            itemsChanged([draft.id])
            await notifyChanged(generation)
            logger.info("Vault item metadata updated: \(draft.id, privacy: .public)")
            return updated
        }

        try requireEditable(draft.id)
        // TODO: Require biometric re-auth before encrypting and sending — deferred pending
        // SecureEnclave entitlement approval.
        let vaultKeys = try await currentVaultKeys()
        let orgKeysSnapshot = await orgKeyCache.snapshot()
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        let keys = try encryptionKeys(for: draft.organizationId, vaultKeys: vaultKeys, orgKeys: orgKeysSnapshot)

        var sent = draft
        let updatedRaw: RawCipher
        do {
            // TODO: Queue encrypted rawCipher for offline persistence (deferred — requires WAL).
            updatedRaw = try await apiClient.updateCipher(id: draft.id, cipher: mapper.toRawCipher(draft, encryptedWith: keys))
        } catch VaultError.revisionConflict {
            guard generation == sessionGeneration else { throw VaultError.vaultLocked }
            // Someone wrote after our base. Retry once only if that write left the encrypted
            // content alone (attachment, favorite, folder); a real edit elsewhere still conflicts.
            guard let fresh = await serverCopyIfMetadataOnly(for: draft, generation: generation,
                                                            vaultKeys: vaultKeys, orgKeys: orgKeysSnapshot) else {
                throw VaultError.revisionConflict
            }
            sent = rebased(draft, onto: fresh)
            updatedRaw = try await apiClient.updateCipher(id: draft.id, cipher: mapper.toRawCipher(sent, encryptedWith: keys))
        }
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }

        // The write committed. Until the confirmed copy is stored, the local revision is unknown.
        staleMutationIds.insert(draft.id)
        let (mapped, effectiveKey) = try mapper.map(raw: updatedRaw, vaultKeys: vaultKeys, orgKeys: orgKeysSnapshot)
        try await publishKey(effectiveKey, for: mapped.id, generation: generation)
        // PUT /api/ciphers/{id} returns the pre-update collection state.
        var updatedItem = draft.organizationId != nil ? mapped.with(collectionIds: draft.collectionIds) : mapped
        storeLocal(updatedItem)
        rememberSuccessor(from: sent.updateContext, to: updatedItem)
        staleMutationIds.remove(draft.id)
        itemsChanged([draft.id, updatedItem.id])

        if draft.organizationId != nil {
            do {
                try await apiClient.updateCipherCollections(id: draft.id, collectionIds: draft.collectionIds)
            } catch {
                guard generation == sessionGeneration else { throw VaultError.vaultLocked }
                lastSyncedAt = nil
                logger.error("Item updated but collection update failed")
                await refreshMutation(id: draft.id)
                await notifyChanged(generation)
                throw SharingError.updatedButCollectionsFailed(draft.id)
            }
            guard generation == sessionGeneration else { throw VaultError.vaultLocked }
            // A collection change can move the revision; read it back for the next save.
            await refreshMutation(id: draft.id)
            guard generation == sessionGeneration else { throw VaultError.vaultLocked }
            if let current = items.first(where: { $0.id == draft.id }) { updatedItem = current }
        }
        await notifyChanged(generation)
        logger.info("Vault item updated: \(draft.id, privacy: .public)")
        return updatedItem
    }

    /// Fetches the server copy after a revision conflict and stores it locally. Returns it when
    /// it differs from the draft's base only in metadata; nil when another client changed the
    /// content (the caller reports the conflict) or the fetch failed.
    private func serverCopyIfMetadataOnly(for draft: DraftVaultItem, generation: UInt64,
                                          vaultKeys: CryptoKeys, orgKeys: [String: CryptoKeys]) async -> VaultItem? {
        do {
            let raw = try await apiClient.fetchCipher(id: draft.id)
            guard generation == sessionGeneration else { return nil }
            let (fresh, effectiveKey) = try mapper.map(raw: raw, vaultKeys: vaultKeys, orgKeys: orgKeys)
            try await publishKey(effectiveKey, for: fresh.id, generation: generation)
            let previous = items.first(where: { $0.id == draft.id })?.content.updateContext
            storeLocal(fresh, changedBy: .otherDevice)
            itemsChanged([draft.id, fresh.id])
            guard sameEncryptedContent(draft.updateContext, fresh.content.updateContext) else {
                // Show the other client's version; the open editor keeps its conflict state.
                await notifyChanged(generation)
                return nil
            }
            if sameEncryptedContent(previous, fresh.content.updateContext) {
                rememberSuccessor(from: previous, to: fresh)
            }
            return items.first(where: { $0.id == draft.id }) ?? fresh
        } catch {
            logger.error("Conflict refresh failed; sync required")
            return nil
        }
    }

    func shareItem(id: String, organizationId: String, collectionIds: [String]) async throws -> VaultItem {
        let generation = sessionGeneration
        let lease = try await acquireItem(id, generation: generation)
        defer { releaseItem(lease) }
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        if staleMutationIds.contains(id) { await refreshMutation(id: id) }
        guard !staleMutationIds.contains(id) else { throw VaultError.revisionConflict }
        guard !items.contains(where: { $0.id == id && $0.isCertificate }) else { throw VaultError.readOnlyItem }
        // Capture both epochs before reading any keys. Lock can run at every await.
        let keyGeneration = await vaultKeyCache.generation
        guard sessionGeneration == generation else { throw VaultError.vaultLocked }
        let cryptoGeneration = await crypto.sessionGeneration
        guard sessionGeneration == generation else { throw VaultError.vaultLocked }
        try await accessState?.requireWritable()
        try await validateShareSession(generation, keyGeneration: keyGeneration, cryptoGeneration: cryptoGeneration)
        guard !collectionIds.isEmpty,
              collectionIds.allSatisfy({ id in collectionStore.contains {
                  $0.id == id && $0.organizationId == organizationId
              } }) else { throw SharingError.collectionRequired }
        // Any member may share into a collection they can edit (Bitwarden `ShareAsync`);
        // managing collections is not required.
        try requireWritableCollections(collectionIds)
        guard let item = items.first(where: { $0.id == id }) else { throw VaultError.itemNotFound(id) }
        guard item.organizationId == nil else { throw SharingError.personalItemRequired }
        let personalKeys = try await crypto.currentKeys()
        try await validateShareSession(generation, keyGeneration: keyGeneration, cryptoGeneration: cryptoGeneration)
        let orgKeys = await orgKeyCache.snapshot()
        try await validateShareSession(generation, keyGeneration: keyGeneration, cryptoGeneration: cryptoGeneration)
        guard let orgKey = orgKeys[organizationId] else {
            throw VaultError.organizationKeyUnavailable(organizationId)
        }
        let cipher = try mapper.share(item: item, personalKeys: personalKeys, organizationKeys: orgKey,
                                      organizationId: organizationId, collectionIds: collectionIds)
        // No suspension between the last validation and dispatch.
        guard sessionGeneration == generation else { throw VaultError.vaultLocked }
        let response = try await apiClient.shareCipher(id: id, cipher: cipher, collectionIds: collectionIds)
        do {
            try await validateShareSession(generation, keyGeneration: keyGeneration, cryptoGeneration: cryptoGeneration)
            guard response.id == id, response.organizationId == organizationId else {
                throw SharingError.sharedButRefreshNeeded(id)
            }
            let (updated, effectiveKey) = try mapper.map(raw: response, vaultKeys: personalKeys, orgKeys: orgKeys)
            guard sessionGeneration == generation else { throw VaultError.vaultLocked }
            try await vaultKeyCache.replaceKey(effectiveKey, for: id, expectedGeneration: keyGeneration)
            try await validateShareSession(generation, keyGeneration: keyGeneration, cryptoGeneration: cryptoGeneration)
            guard let current = items.firstIndex(where: { $0.id == id }) else { throw VaultError.itemNotFound(id) }
            items[current] = updated.collectionIds.isEmpty ? updated.with(collectionIds: collectionIds) : updated
            // The personal copy is gone; an editor opened on it must not be rebased.
            ownSuccessors = ownSuccessors.filter { $0.value.id != id }
            itemsChanged([id])
            await notifyChanged(generation)
            logger.info("Personal cipher shared to organization")
            return items[current]
        } catch {
            // The remote mutation succeeded. Never retain a personal cipher or its old
            // attachment key. A new session's state must not be invalidated by this one.
            if sessionGeneration == generation {
                staleMutationIds.insert(id)
                items.removeAll { $0.id == id }
                ownSuccessors = ownSuccessors.filter { $0.value.id != id }
                lastSyncedAt = nil
                itemsChanged([id])
                await vaultKeyCache.removeKey(for: id, expectedGeneration: keyGeneration)
                await notifyChanged(generation)
            }
            throw SharingError.sharedButRefreshNeeded(id)
        }
    }

    private func validateShareSession(_ generation: UInt64, keyGeneration: UInt64, cryptoGeneration: UInt64) async throws {
        guard sessionGeneration == generation else { throw VaultError.vaultLocked }
        let currentCryptoGeneration = await crypto.sessionGeneration
        guard sessionGeneration == generation, currentCryptoGeneration == cryptoGeneration else {
            throw VaultError.vaultLocked
        }
        let currentKeyGeneration = await vaultKeyCache.generation
        guard sessionGeneration == generation, currentKeyGeneration == keyGeneration else {
            throw VaultError.vaultLocked
        }
    }

    // MARK: - Create (write path)

    func create(_ draft: DraftVaultItem) async throws -> VaultItem {
        let generation = sessionGeneration
        let lease = try await acquireItem(draft.id, generation: generation)
        defer { releaseItem(lease) }
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        if let createdId = createdDraftIds[draft.id] {
            // The same draft again (double click, or a retry after a lost response).
            if let existing = items.first(where: { $0.id == createdId }) { return existing }
            throw VaultError.itemNotFound(createdId)
        }
        try await accessState?.requireWritable()
        // One gate for every way an item is created (editor, imports, Safari, Apple sync,
        // duplicates): with "Remove individual vault" in force nothing new goes personal.
        if let refusal = PolicyEvaluator.creationRefusal(organizationId: draft.organizationId,
                                                         policies: currentEffectivePolicies) {
            throw VaultError.policyForbids(refusal)
        }
        if draft.organizationId != nil { try requireWritableCollections(draft.collectionIds) }
        let vaultKeys = try await currentVaultKeys()
        let orgKeysSnapshot = await orgKeyCache.snapshot()
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        let keys = try encryptionKeys(for: draft.organizationId, vaultKeys: vaultKeys, orgKeys: orgKeysSnapshot)
        let rawCipher = try mapper.toRawCipher(draft, encryptedWith: keys)

        let createdRaw: RawCipher
        if draft.organizationId != nil {
            createdRaw = try await apiClient.createOrgCipher(cipher: rawCipher)
        } else {
            createdRaw = try await apiClient.createCipher(cipher: rawCipher)
        }
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        createdDraftIds[draft.id] = createdRaw.id

        let createdItem: VaultItem
        do {
            let (mapped, effectiveKey) = try mapper.map(raw: createdRaw, vaultKeys: vaultKeys, orgKeys: orgKeysSnapshot)
            // Publish the effective organization/item key immediately: an attachment added
            // before the next sync must use it.
            try await publishKey(effectiveKey, for: mapped.id, generation: generation)
            createdItem = draft.organizationId != nil && mapped.collectionIds.isEmpty
                ? mapped.with(collectionIds: draft.collectionIds) : mapped
        } catch VaultError.vaultLocked {
            throw VaultError.vaultLocked
        } catch {
            // The item exists on the server; load it rather than let a retry create a copy.
            logger.error("Created item could not be read back; refreshing it")
            await refreshMutation(id: createdRaw.id)
            guard generation == sessionGeneration else { throw VaultError.vaultLocked }
            guard let loaded = items.first(where: { $0.id == createdRaw.id }) else { throw error }
            await notifyChanged(generation)
            return loaded
        }
        storeLocal(createdItem)
        itemsChanged([createdItem.id])
        await notifyChanged(generation)
        logger.info("Vault item created: \(createdItem.id, privacy: .public)")
        return createdItem
    }

    // MARK: - Delete / Restore / Empty Trash

    /// Soft-deletes the active item with `id` by calling `PUT /ciphers/{id}/delete`.
    ///
    /// - Security goal: no vault key material is needed — only the cipher ID is sent.
    ///   The access token (held by `VaultPassAPIClientImpl`) authorises the operation.
    /// - Bitwarden endpoint: `PUT /api/ciphers/{id}/delete` — moves the cipher to Trash.
    func deleteItem(id: String) async throws { try await softDelete(id: id, expectedRevision: nil) }

    func deleteItem(id: String, expectedRevision: Date) async throws {
        try await softDelete(id: id, expectedRevision: expectedRevision)
    }

    func tryBulkDelete(ids: [String], permanent: Bool) async throws -> Bool {
        let targets = Set(ids)
        guard targets.count > 1 else { return false }
        let generation = sessionGeneration
        // Every overlapping batch takes leases in the same order.
        let ordered = targets.sorted()
        var leases: [ItemLease] = []
        defer { for lease in leases { releaseItem(lease) } }
        for id in ordered {
            let lease = try await acquireItem(id, generation: generation)
            leases.append(lease)
        }
        try await accessState?.requireWritable()
        try Task.checkCancellation()
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        // Fall back to individual checks for a mixed batch (e.g. restored during confirmation).
        let candidates = items.filter { targets.contains($0.id) }
        guard candidates.count == targets.count,
              candidates.allSatisfy({ $0.isDeleted == permanent && $0.canDelete(in: collectionStore) })
        else { return false }
        guard try await apiClient.tryBulkDeleteCiphers(ids: ordered, permanent: permanent) else { return false }
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        if permanent {
            items.removeAll { targets.contains($0.id) }
            staleMutationIds.subtract(targets)
            ownSuccessors = ownSuccessors.filter { !targets.contains($0.value.id) }
            createdDraftIds = createdDraftIds.filter { !targets.contains($0.value) }
            recordHistory([], source: .thisMac, removedItemIDs: ordered)
        } else {
            for index in items.indices where targets.contains(items[index].id) {
                items[index] = items[index].with(isDeleted: true)
            }
            // Resolve new revisions on sync or the next edit, avoiding a GET per cipher.
            staleMutationIds.formUnion(targets)
        }
        itemsChanged(targets)
        if permanent {
            for id in ordered { await dropKey(for: id, generation: generation) }
        }
        await notifyChanged(generation)
        return true
    }

    private func softDelete(id: String, expectedRevision: Date?) async throws {
        let generation = sessionGeneration
        let lease = try await acquireItem(id, generation: generation)
        defer { releaseItem(lease) }
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        try await accessState?.requireWritable()
        guard let item = items.first(where: { $0.id == id }) else {
            // A caller that checks the revision needs to know what happened to the item.
            if expectedRevision != nil { throw VaultError.itemNotFound(id) }
            return
        }
        // Under the item's lease: no edit of this app can come between this check and the request.
        if let expectedRevision, item.revisionDate != expectedRevision { throw VaultError.revisionConflict }
        guard item.canDelete(in: collectionStore) else { throw VaultError.readOnlyItem }
        try await apiClient.softDeleteCipher(id: id)
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index] = items[index].with(isDeleted: true)
            itemsChanged([id])
        }
        await refreshMutation(id: id)
        await notifyChanged(generation)
        logger.info("Vault item soft-deleted: \(id, privacy: .public)")
    }

    /// Permanently deletes the trashed item with `id` by calling `DELETE /ciphers/{id}`.
    ///
    /// - Security goal: same as `deleteItem` — only the cipher ID is sent; no key material.
    /// - Bitwarden endpoint: `DELETE /api/ciphers/{id}` — permanently removes the cipher.
    func permanentDeleteItem(id: String) async throws { try await deleteForGood(id: id, expectedRevision: nil) }

    func permanentDeleteItem(id: String, expectedRevision: Date) async throws {
        try await deleteForGood(id: id, expectedRevision: expectedRevision)
    }

    private func deleteForGood(id: String, expectedRevision: Date?) async throws {
        let generation = sessionGeneration
        let lease = try await acquireItem(id, generation: generation)
        defer { releaseItem(lease) }
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        try await accessState?.requireWritable()
        guard let item = items.first(where: { $0.id == id }) else {
            // A caller that checks the revision needs to know what happened to the item.
            if expectedRevision != nil { throw VaultError.itemNotFound(id) }
            return
        }
        // Checked under the item's lease, so a restore (here or from a sync) that finished while
        // this call waited is seen: an active item is never deleted for good. The server would
        // accept it, as DELETE /ciphers/{id} also removes items outside Trash.
        guard item.isDeleted else { throw VaultError.notInTrash }
        // An import must have read the server copy back after moving it to Trash.
        // Never treat our optimistic local flag as proof that the contents match.
        if expectedRevision != nil, staleMutationIds.contains(id) { throw VaultError.revisionConflict }
        if let expectedRevision, item.revisionDate != expectedRevision { throw VaultError.revisionConflict }
        guard item.canDelete(in: collectionStore) else { throw VaultError.readOnlyItem }
        try await apiClient.permanentDeleteCipher(id: id)
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        items.removeAll { $0.id == id }
        staleMutationIds.remove(id)
        ownSuccessors = ownSuccessors.filter { $0.value.id != id }
        createdDraftIds = createdDraftIds.filter { $0.value != id }
        itemsChanged([id])
        await dropKey(for: id, generation: generation)
        recordHistory([], source: .thisMac, removedItemIDs: [id])
        await notifyChanged(generation)
        logger.info("Vault item permanently deleted: \(id, privacy: .public)")
    }

    /// Permanently deletes a cipher the last sync could not decrypt.
    ///
    /// - Security goal: lets the user remove a damaged item that no client can show, without
    ///   sending anything but its ID. The server still enforces delete permissions.
    /// - Intentionally not done: no Trash step. Trash would hide it again, as it cannot be read.
    ///   A readable item is refused so this can never skip Trash for one.
    func deleteUnreadableItem(id: String) async throws {
        let generation = sessionGeneration
        let lease = try await acquireItem(id, generation: generation)
        defer { releaseItem(lease) }
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        try await accessState?.requireWritable()
        guard !items.contains(where: { $0.id == id }) else { throw VaultError.readOnlyItem }
        try await apiClient.permanentDeleteCipher(id: id)
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        await dropKey(for: id, generation: generation)
        logger.info("Unreadable vault item permanently deleted: \(id, privacy: .public)")
    }

    /// Restores the trashed item with `id` by calling `PUT /api/ciphers/{id}/restore`.
    ///
    /// - Security goal: same as `deleteItem` — only the cipher ID is sent; no key material.
    func restoreItem(id: String) async throws {
        let generation = sessionGeneration
        let lease = try await acquireItem(id, generation: generation)
        defer { releaseItem(lease) }
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        try await accessState?.requireWritable()
        guard let item = items.first(where: { $0.id == id }) else { return }
        guard item.canRestore(in: collectionStore) else { throw VaultError.readOnlyItem }
        try await apiClient.restoreCipher(id: id)
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index] = items[index].with(isDeleted: false)
            itemsChanged([id])
        }
        await refreshMutation(id: id)
        await notifyChanged(generation)
        logger.info("Vault item restored: \(id, privacy: .public)")
    }

    // MARK: - Move to folder

    /// Folders are per-user metadata (`PUT /ciphers/{id}/partial`), so read-only items may move.
    func moveItemToFolder(itemId: String, folderId: String?) async throws {
        let generation = sessionGeneration
        let lease = try await acquireItem(itemId, generation: generation)
        defer { releaseItem(lease) }
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        try await accessState?.requireWritable()
        guard let snapshot = items.first(where: { $0.id == itemId }) else { return }
        guard !snapshot.isCertificate else { throw VaultError.readOnlyItem }
        try await apiClient.updateCipherPartial(id: itemId, folderId: folderId, favorite: snapshot.isFavorite)
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        if let index = items.firstIndex(where: { $0.id == itemId }) {
            items[index] = items[index].with(folderId: .some(folderId))
            itemsChanged([itemId])
        }
        await refreshMutation(id: itemId)
        await notifyChanged(generation)
        logger.info("Item moved to folder: \(itemId, privacy: .public)")
    }

    /// One request for the whole selection (`PUT /ciphers/move`). The ciphers' encrypted
    /// content is untouched, so an open editor rebases on the moved copy when it saves, and
    /// a revision the server may have advanced is recovered by the save's conflict retry.
    func moveItemsToFolder(itemIds: [String], folderId: String?) async throws {
        let generation = sessionGeneration
        let moved = Set(itemIds)
        guard !moved.isEmpty else { return }
        // Use the same lock order as bulk delete, including for overlapping batches.
        let ordered = moved.sorted()
        var leases: [ItemLease] = []
        defer { for lease in leases { releaseItem(lease) } }
        for id in ordered {
            leases.append(try await acquireItem(id, generation: generation))
        }
        try await accessState?.requireWritable()
        try Task.checkCancellation()
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        guard !items.contains(where: { moved.contains($0.id) && $0.isCertificate }) else { throw VaultError.readOnlyItem }
        try await apiClient.moveCiphersToFolder(ids: ordered, folderId: folderId)
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        for index in items.indices where moved.contains(items[index].id) {
            items[index] = items[index].with(folderId: .some(folderId))
        }
        itemsChanged(moved)
        await notifyChanged(generation)
        logger.info("Bulk move to folder: \(itemIds.count, privacy: .public) item(s)")
    }
}
