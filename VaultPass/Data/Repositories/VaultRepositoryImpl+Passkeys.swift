import Foundation
import CryptoKit
import os.log



extension VaultRepositoryImpl: PasskeyRemovalRepository {
    /// Uses the effective item/organization key (Bitwarden whitepaper §4). Normal
    /// update enforces write access; no private key is decrypted to remove an entry.
    func removePasskey(itemId: String, credentialId: Data) async throws {
        let generation = sessionGeneration
        let lease = try await acquireItem(itemId, generation: generation)
        defer { releaseItem(lease) }
        try await accessState?.requireWritable()
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        let item = try await itemDetail(id: itemId)
        guard let context = item.content.updateContext else { throw PasskeyError.invalidStoredCredential }
        let vaultKeys = try await crypto.currentKeys()
        let organizations = await orgKeyCache.snapshot()
        let keys: CryptoKeys
        if let org = item.organizationId {
            guard let value = organizations[org] else { throw VaultError.organizationKeyUnavailable(org) }
            keys = value
        } else { keys = vaultKeys }
        var content = item.content
        content.updateContext = try await mapper.removingPasskey(credentialId: credentialId, from: context, wrappingKeys: keys)
        let draftItem = VaultItem(id: item.id, name: item.name, isFavorite: item.isFavorite, isDeleted: item.isDeleted,
            creationDate: item.creationDate, revisionDate: item.revisionDate, content: content, reprompt: item.reprompt,
            attachments: item.attachments, folderId: item.folderId, organizationId: item.organizationId, collectionIds: item.collectionIds)
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        _ = try await updateHoldingLease(DraftVaultItem(draftItem), generation: generation)
    }
}

struct RemovePasskeyUseCaseImpl: RemovePasskeyUseCase {
    let repository: any PasskeyRemovalRepository
    func execute(itemId: String, credentialId: Data) async throws {
        try await repository.removePasskey(itemId: itemId, credentialId: credentialId)
    }
}

extension VaultRepositoryImpl: CredentialImportPasskeyMerging {
    /// Adds passkeys received through Credential Exchange to an existing login.
    ///
    /// - Security goal: received private keys leave their CryptoKit handles only to be
    ///   encrypted with the item's effective key (Bitwarden Security Whitepaper §4) by
    ///   `CipherMapper.addingPasskey`; every other wire field, unknown fields and the item's
    ///   existing passkeys are kept as stored.
    /// - Runs under the item's write lease, so it cannot interleave with another save of the
    ///   same item, and re-checks the session after every await.
    /// - A credential ID already on the item is skipped (a re-import is not an error).
    /// - A revision conflict stores the newer server copy; the passkeys are then added to that
    ///   copy once more. A second conflict is reported.
    /// - Intentionally NOT done: no key material reaches the item history; it records only
    ///   that a passkey (site and user name) was added.
    func mergeImportedPasskeys(from draft: DraftVaultItem, into itemID: String) async throws -> VaultItem {
        let generation = sessionGeneration
        let lease = try await acquireItem(itemID, generation: generation)
        defer { releaseItem(lease) }
        try await accessState?.requireWritable()
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        guard let imported = (draft.updateContext?.state as? ImportedPasskeys)?.credentials, !imported.isEmpty else {
            guard let item = items.first(where: { $0.id == itemID }) else { throw VaultError.itemNotFound(itemID) }
            return item
        }
        do {
            return try await mergePasskeysHoldingLease(imported, into: itemID, generation: generation)
        } catch VaultError.revisionConflict {
            guard generation == sessionGeneration else { throw VaultError.vaultLocked }
            return try await mergePasskeysHoldingLease(imported, into: itemID, generation: generation)
        }
    }

    private func mergePasskeysHoldingLease(_ imported: [CryptoKitPasskeyCredential], into itemID: String,
                                           generation: UInt64) async throws -> VaultItem {
        guard let item = items.first(where: { $0.id == itemID }) else { throw VaultError.itemNotFound(itemID) }
        guard item.canEdit(in: collectionStore) else { throw VaultError.readOnlyItem }
        guard case .login = item.content, var context = item.content.updateContext else {
            throw PasskeyError.invalidStoredCredential
        }
        let vaultKeys = try await currentVaultKeys()
        let orgKeys = await orgKeyCache.snapshot()
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        let keys = try encryptionKeys(for: item.organizationId, vaultKeys: vaultKeys, orgKeys: orgKeys)
        var present = Set(try mapper.passkeyCredentials(in: context, wrappingKeys: keys).map {
            PasskeyIdentity(rpId: $0.rpId, credentialId: $0.credentialId)
        })
        var added = 0
        for credential in imported {
            let id = PasskeyIdentity(rpId: credential.rpId, credentialId: credential.credentialId)
            guard present.insert(id).inserted else { continue }
            // The mapper refuses same-ID collisions within one cipher. Surface that refusal
            // instead of reporting a different site's passkey as already imported.
            context = try mapper.addingPasskey(credential, to: context, wrappingKeys: keys)
            added += 1
        }
        guard added > 0 else { return item }
        var content = item.content
        content.updateContext = context
        let merged = VaultItem(id: item.id, name: item.name, isFavorite: item.isFavorite, isDeleted: item.isDeleted,
            creationDate: item.creationDate, revisionDate: item.revisionDate, content: content, reprompt: item.reprompt,
            attachments: item.attachments, folderId: item.folderId, organizationId: item.organizationId,
            collectionIds: item.collectionIds, access: item.access)
        let saved = try await updateHoldingLease(DraftVaultItem(merged), generation: generation)
        logger.info("Imported passkeys added to an existing item: \(added, privacy: .public)")
        return saved
    }

    nonisolated func draft(_ draft: DraftVaultItem, excludingPasskeys ids: Set<PasskeyIdentity>) -> DraftVaultItem {
        guard !ids.isEmpty else { return draft }
        var copy = draft
        _ = CredentialImportReview.stripPasskeys(&copy) {
            ids.contains(PasskeyIdentity(rpId: $0.rpId, credentialId: $0.credentialId))
        }
        return copy
    }
}

extension VaultRepositoryImpl: CredentialExchangePasskeySource {
    /// Security goal: decrypt passkey private keys only for an export the user approved, only
    /// for the items selected, and hand them over in memory (CXF `Passkey.key`, PKCS#8 DER).
    /// Keys are unwrapped with the item's effective key (Bitwarden Security Whitepaper §4).
    /// Unreadable credentials are left out; the caller counts them as skipped. Items whose
    /// passwords an organization hides are never decrypted here.
    func exportablePasskeys(itemIds: [String]) async throws -> [String: [ExportablePasskey]] {
        let generation = sessionGeneration
        let vaultKeys = try await currentVaultKeys()
        let orgKeys = await orgKeyCache.snapshot()
        guard generation == sessionGeneration else { throw VaultError.vaultLocked }
        var result: [String: [ExportablePasskey]] = [:]
        for id in itemIds {
            guard let item = items.first(where: { $0.id == id }), item.canViewPassword(in: collectionStore),
                  let context = item.content.updateContext, context.state is PreservedCipher,
                  let wrapping = try? encryptionKeys(for: item.organizationId, vaultKeys: vaultKeys, orgKeys: orgKeys),
                  let credentials = try? mapper.passkeyCredentials(in: context, wrappingKeys: wrapping) else { continue }
            result[id] = credentials.compactMap { credential in
                guard let stored = credential as? CryptoKitPasskeyCredential,
                      let der = try? stored.withPrivateKey({ $0.derRepresentation }) else { return nil }
                return ExportablePasskey(credentialID: stored.credentialId, rpId: stored.rpId, userName: stored.userName,
                                         userDisplayName: stored.userDisplayName, userHandle: stored.userHandle, pkcs8: der)
            }
        }
        return result
    }
}
