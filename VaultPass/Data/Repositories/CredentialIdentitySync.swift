import AuthenticationServices
import Foundation
import os

/// Only service, username and opaque cipher ID cross into the system index.
/// Operations are serialized even across callback suspension; a lock invalidates
/// earlier sync generations before enqueueing the final empty replacement.
actor CredentialIdentitySync {
    private let store: any CredentialIdentityStore
    private var generation: UInt64 = 0
    /// Reads can finish out of order while this actor is suspended on the vault.
    private var refreshSequence: UInt64 = 0
    private var pending: Task<Bool, Never>?
    private var needsRetry = false
    /// Current AutoFill order and Login Priority field names, read at each rebuild.
    private let currentOrder: @Sendable () -> LoginOrder
    private let currentPriorityFieldNames: @Sendable () -> [String]
    /// What the index was last built with, so a settings change rebuilds only when needed.
    private var indexedOrder: LoginOrder?
    private var indexedPriorityFieldNames: [String]?

    init(store: any CredentialIdentityStore = SystemCredentialIdentityStore(),
         order: @escaping @Sendable () -> LoginOrder = { SharedPreferences.loginOrder() },
         priorityFieldNames: @escaping @Sendable () -> [String] = { FieldIntegrations.current.readNames(.priority) }) {
        self.store = store
        self.currentOrder = order
        self.currentPriorityFieldNames = priorityFieldNames
    }

    /// Settings hook: call after the AutoFill order or the Login Priority field name changed
    /// (`FieldIntegrations.didChangeNotification`, `SharedPreferences.publish`). Rebuilds the
    /// index from the vault's current items when the ranks could differ; otherwise a no-op.
    func preferencesChanged(items snapshot: @Sendable () async throws -> [VaultItem]) async {
        guard indexedOrder != nil, needsRetry || currentOrder() != indexedOrder || currentPriorityFieldNames() != indexedPriorityFieldNames
        else { return }
        await vaultItemsChanged(snapshot)
    }
    func currentGeneration() -> UInt64 { generation }
    func replace(items: [VaultItem], expectedGeneration: UInt64) async {
        guard generation == expectedGeneration else { return }
        let names = currentPriorityFieldNames()
        let order = currentOrder()
        indexedOrder = order
        indexedPriorityFieldNames = names
        let records = items.flatMap { item -> [CredentialIdentityRecord] in
            // Archived items are kept but never suggested (also filtered by `allItems()`).
            guard item.isInActiveVault, item.reprompt == 0, item.offersAutoFill,
                  case .login(let login) = item.content else { return [] }
            let rank = LoginMatchRanking.identityRank(for: item, order: order, priorityFieldNames: names)
            let username = login.username ?? ""
            let passkeys: [CredentialIdentityRecord] = login.passkeys.compactMap { passkey in
                guard let rpId = passkey.rpId, !rpId.isEmpty,
                      let credentialId = passkey.credentialId, !credentialId.isEmpty,
                      let userHandle = passkey.userHandle, !userHandle.isEmpty else { return nil }
                // Passkeys stay bound to their relying party ID; no domain widening.
                return .init(service: rpId, username: passkey.userName ?? username, recordIdentifier: item.id,
                             credentialId: credentialId, userHandle: userHandle, rank: rank)
            }
            let passwords: [CredentialIdentityRecord] = login.uris.compactMap { uri in
                guard uri.matchType != .never, uri.matchType != .regularExpression,
                      var origin = URLComponents(string: uri.uri.contains("://") ? uri.uri : "https://" + uri.uri),
                      ["https", "http"].contains(origin.scheme?.lowercased() ?? ""),
                      origin.host?.isEmpty == false, origin.user == nil, origin.password == nil else { return nil }
                // Query strings and fragments may themselves contain bearer secrets.
                // The system index only needs the origin, never those URI components.
                origin.path = ""; origin.query = nil; origin.fragment = nil
                // Always the saved origin (scheme, host, port), never a scheme-free `.domain`
                // identity. A QuickType request carries only the chosen identity, not the page
                // (ASCredentialRequest has no page URL), so the provider can check the request
                // only against what was indexed. Subdomain logins are offered by the picker,
                // which does receive the page address.
                guard let service = origin.string else { return nil }
                return .init(service: service, username: username, recordIdentifier: item.id, rank: rank)
            }
            let codes = login.totp.flatMap { try? TOTPSeedParser.parse($0) } == nil ? [] : passwords.map { password in
                CredentialIdentityRecord(service: password.service, username: username, recordIdentifier: item.id, oneTimeCode: true,
                                         rank: rank)
            }
            return passwords + passkeys + codes
        }
        let sequence = refreshSequence
        let indexed = await enqueue(Array(Set(records)))
        guard generation == expectedGeneration, sequence == refreshSequence else { return }
        needsRetry = !indexed
    }
    /// Hook for `VaultRepositoryImpl.setOnItemsChanged`: after an add, edit, delete,
    /// restore or passkey removal, re-index from the repository's current items so a
    /// deleted login stops appearing in QuickType immediately rather than at the next sync.
    /// The generation is captured first, so a lock or sign-out during the read wins.
    func vaultItemsChanged(expectedGeneration: UInt64? = nil, _ snapshot: @Sendable () async throws -> [VaultItem]) async {
        if let expectedGeneration, expectedGeneration != generation { return }
        let expected = generation
        refreshSequence &+= 1
        let sequence = refreshSequence
        let items: [VaultItem]
        do { items = try await snapshot() }
        catch {
            // A locked vault has already cleared the index through `clear()`.
            Logger(subsystem: "com.vaultpass", category: "AutoFill").info("Credential index refresh skipped: vault unavailable")
            return
        }
        guard sequence == refreshSequence else { return }
        await replace(items: items, expectedGeneration: expected)
    }

    func clear() async {
        generation &+= 1
        indexedOrder = nil
        indexedPriorityFieldNames = nil
        needsRetry = false
        _ = await enqueue([])
    }

    private func enqueue(_ records: [CredentialIdentityRecord]) async -> Bool {
        let previous = pending
        let store = store
        let next = Task {
            _ = await previous?.value
            do {
                try await store.replace(records)
                return true
            } catch {
                Logger(subsystem: "com.vaultpass", category: "AutoFill").error("Credential index update failed")
                return false
            }
        }
        pending = next
        return await next.value
    }
}

nonisolated struct SystemCredentialIdentityStore: CredentialIdentityStore {
    func replace(_ identities: [CredentialIdentityRecord]) async throws {
        let store = ASCredentialIdentityStore.shared
        if identities.isEmpty {
            try await store.removeAllCredentialIdentities()
            return
        }
        let state = await store.state()
        guard state.isEnabled else { return }
        let records: [any ASCredentialIdentity] = identities.map { record in
            let service = ASCredentialServiceIdentifier(identifier: record.service, type: .URL)
            if record.oneTimeCode {
                let identity = ASOneTimeCodeCredentialIdentity(serviceIdentifier: service, label: record.username,
                                                               recordIdentifier: record.recordIdentifier)
                identity.rank = record.rank
                return identity
            }
            if let credentialId = record.credentialId, let userHandle = record.userHandle {
                let identity = ASPasskeyCredentialIdentity(relyingPartyIdentifier: record.service, userName: record.username,
                    credentialID: credentialId, userHandle: userHandle, recordIdentifier: record.recordIdentifier)
                identity.rank = record.rank
                return identity
            }
            let identity = ASPasswordCredentialIdentity(serviceIdentifier: service, user: record.username,
                                                        recordIdentifier: record.recordIdentifier)
            identity.rank = record.rank
            return identity
        }
        try await store.replaceCredentialIdentities(records)
    }
}
