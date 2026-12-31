#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import AuthenticationServices
import Foundation
import os
import Security

/// Decrypted passkey material for export only. The vault repository implements it; the
/// service asks only for the items being exported, at the moment of export.
nonisolated protocol CredentialExchangePasskeySource: Sendable {
    func exportablePasskeys(itemIds: [String]) async throws -> [String: [ExportablePasskey]]
}

@MainActor
final class CredentialExchangeServiceImpl: CredentialExchangeService {
    private let vault: any VaultRepository
    private let passkeys: (any CredentialExchangePasskeySource)?
    private let logger = Logger(subsystem: "com.vaultpass", category: "CredentialExchange")

    /// `passkeys` defaults to the vault itself when it can supply passkey material, so the
    /// existing composition root needs no change; without it passkeys are counted as skipped.
    init(vault: any VaultRepository, passkeys: (any CredentialExchangePasskeySource)? = nil) {
        self.vault = vault
        self.passkeys = passkeys ?? (vault as? any CredentialExchangePasskeySource)
    }

    /// Source-neutral: whichever app offered the transfer (Apple Passwords today, 1Password or
    /// any other Credential Exchange exporter later), macOS hands VaultPass the same CXF data.
    func receive(token: UUID) async throws -> CredentialImportBatch {
        do {
            let received = try await ASCredentialImportManager().importCredentials(token: token)
            try Task.checkCancellation()
            let batch = try Self.prepare(received)
            logger.info("Credential import prepared for review")
            return batch
        } catch is CancellationError {
            throw CredentialExchangeError.cancelled
        } catch let error as ASAuthorizationError where error.code == .canceled {
            throw CredentialExchangeError.cancelled
        } catch let error as CredentialExchangeError {
            throw error
        } catch {
            logger.error("System credential import failed")
            throw CredentialExchangeError.unavailable
        }
    }

    /// Received CXF data → batch, with the sender named, the limit enforced and repeated
    /// passkeys removed. Separate from `receive` so it can be tested with synthetic data.
    nonisolated static func prepare(_ received: ASExportedCredentialData) throws -> CredentialImportBatch {
        let total = received.accounts.reduce(0) { $0 + $1.items.count }
        guard total <= CredentialExchangeLimits.maximumImportItems else {
            throw CredentialExchangeError.limitExceeded(CredentialExchangeLimits.maximumImportItems)
        }
        var batch = CredentialImportBatch(drafts: [], pending: [])
        let name = String(received.exporterDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { !$0.isNewline }.prefix(64))
        batch.source = CredentialExchangeSource(kind: .systemExchange, displayName: name.isEmpty ? "another app" : name,
                                                identifier: String(received.exporterRelyingPartyIdentifier.prefix(256)))
        for account in received.accounts {
            let mapped = try CredentialExchangeMapper.importAccount(account, exporter: batch.source.identifier)
            batch.drafts += mapped.drafts
            batch.pending += mapped.pending
            batch.notConverted.merge(mapped.notConverted, uniquingKeysWith: +)
            batch.origins.merge(mapped.origins) { first, _ in first }
        }
        CredentialImportReview.removeRepeatedPasskeys(&batch)
        return batch
    }

    func send(items: [VaultItem], expectedGeneration generation: UInt64) async throws -> CredentialExportSummary {
        try Task.checkCancellation()
        guard generation == (await vault.sessionGeneration) else { throw VaultError.vaultLocked }
        guard !(await vault.isReadOnly()) else { throw VaultAccessError.readOnly }
        let folders = try await vault.folders()
        let collections = try await vault.collections()
        let withPasskeys = items.compactMap { item -> String? in
            guard case .login(let login) = item.content, !login.passkeys.isEmpty else { return nil }
            return item.id
        }
        // Private keys are decrypted only now, only for the selected items, and only in memory.
        let material = withPasskeys.isEmpty ? [:] : (try await passkeys?.exportablePasskeys(itemIds: withPasskeys) ?? [:])
        guard generation == (await vault.sessionGeneration) else { throw VaultError.vaultLocked }
        // Converting thousands of items is pure work on value types: keep it off the main actor.
        let mapped = try await Task.detached(priority: .userInitiated) {
            try CredentialExchangeMapper.exportItems(items, folders: folders, collections: collections, passkeys: material)
        }.value
        try Task.checkCancellation()
        guard !mapped.account.items.isEmpty else { throw CredentialExchangeError.noSelection }
        #if canImport(AppKit)
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        #else
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        #endif
        guard let anchor = window else { throw CredentialExchangeError.unavailable }
        do {
            let manager = ASCredentialExportManager(presentationAnchor: anchor)
            let options = try await manager.requestExport(for: "us.myong.vaultpass.credential-provider")
            try Task.checkCancellation()
            guard generation == (await vault.sessionGeneration) else { throw VaultError.vaultLocked }
            guard !(await vault.isReadOnly()) else { throw VaultAccessError.readOnly }
            do {
                try await manager.exportCredentials(.init(accounts: [mapped.account], formatVersion: options.formatVersion,
                    exporterRelyingPartyIdentifier: "us.myong.vaultpass", exporterDisplayName: "VaultPass", timestamp: Date()))
            } catch let error as ASAuthorizationError where error.code == .canceled {
                throw CredentialExchangeError.cancelled
            } catch {
                // The hand-over began: the receiver may hold some or all of it. Never retry
                // automatically; the history records the result as unknown.
                logger.error("System credential export ended without confirmation")
                throw CredentialExchangeError.resultUnknown
            }
            logger.info("Credentials handed to the system exporter")
            return .init(exportedItems: mapped.account.items.count, skippedAttachments: mapped.skippedAttachments,
                         skippedItems: mapped.skippedItems, skippedPasskeys: mapped.skippedPasskeys,
                skippedURLs: mapped.skippedURLs, skippedTOTPs: mapped.skippedTOTPs,
                skippedFolders: mapped.skippedFolders, skippedCollections: mapped.skippedCollections,
                skippedURLMatchRules: mapped.skippedURLMatchRules, notExported: mapped.notExported,
                exportedItemIDs: mapped.exportedItemIDs)
        } catch is CancellationError {
            throw CredentialExchangeError.cancelled
        } catch let error as ASAuthorizationError where error.code == .canceled {
            throw CredentialExchangeError.cancelled
        } catch let error as VaultError { throw error
        } catch let error as VaultAccessError { throw error
        } catch let error as CredentialExchangeError { throw error
        } catch {
            logger.error("System credential export failed")
            throw CredentialExchangeError.unavailable
        }
    }
}

@MainActor
struct ImportCredentialsUseCaseImpl: ImportCredentialsUseCase {
    let service: any CredentialExchangeService
    let vault: any VaultRepository

    func execute(token: UUID) async throws -> CredentialImportPreview {
        try Task.checkCancellation()
        guard !(await vault.isReadOnly()) else { throw VaultAccessError.readOnly }
        let generation = await vault.sessionGeneration
        let batch = try await service.receive(token: token)
        try Task.checkCancellation()
        guard generation == (await vault.sessionGeneration) else { throw VaultError.vaultLocked }
        guard !(await vault.isReadOnly()) else { throw VaultAccessError.readOnly }
        return try await CredentialImportReview.preview(batch, vault: vault, generation: generation)
    }
}

/// Review step shared by every import route: duplicates, repeated passkeys and merge targets.
/// Lives in Data because received passkeys are opaque `ImportedPasskeys` handles.
nonisolated enum CredentialImportReview {
    /// Marks duplicates against the vault (excluding trash) and within the batch, drops passkeys
    /// whose credential ID the vault already holds (a second copy of one credential confuses
    /// every authenticator), and finds an existing login each passkey-bearing item could join.
    @concurrent
    static func preview(_ batch: CredentialImportBatch, vault: any VaultRepository,
                        generation: UInt64) async throws -> CredentialImportPreview {
        // Archived items still belong to the vault. Exclude trash from every matching index.
        let existing = try await vault.itemsIncludingArchived().filter { !$0.isDeleted }
        let collections = try await vault.collections()
        guard generation == (await vault.sessionGeneration) else { throw VaultError.vaultLocked }
        var existingAccounts = Set<CredentialImportIdentity.Key>()
        var existingIdentities = Set<CredentialImportIdentity.Key>()
        var existingSignatures = Set<CredentialImportIdentity.Signature>()
        // Unverified file contents must not suppress an import by filename.
        var activeStoredPasskeys = Set<CredentialImportIdentity.Key>()
        var passkeyHolders: [CredentialImportIdentity.Key: Set<String>] = [:]
        var logins: [CredentialImportIdentity.Key: [VaultItem]] = [:]
        var targets = OverwriteTargets()
        for item in existing {
            try Task.checkCancellation()
            let keys = CredentialImportIdentity.duplicateKeys(item)
            existingIdentities.formUnion(keys)
            existingAccounts.formUnion(CredentialImportIdentity.comparisonKeys(item.content))
            for key in keys where key.host.hasPrefix("passkey:") {
                activeStoredPasskeys.insert(key)
                passkeyHolders[key, default: []].insert(item.id)
            }
            existingSignatures.insert(CredentialImportIdentity.signature(name: item.name, content: item.content))
            targets.add(item, collections: collections)
            guard !item.isDeleted, item.canEdit(in: collections), item.content.updateContext != nil,
                  case .login(let login) = item.content else { continue }
            for key in CredentialImportIdentity.keys(urls: login.uris.map(\.uri), username: login.username) {
                logins[key, default: []].append(item)
            }
        }
        var accounts = existingAccounts
        var identities = existingIdentities
        var signatures = existingSignatures
        var pending = batch.pending
        var origins = batch.origins
        var entries: [CredentialImportEntry] = []
        entries.reserveCapacity(batch.drafts.count)
        for original in batch.drafts {
            try Task.checkCancellation()
            var draft = original
            var origin = origins[draft.id] ?? CredentialImportOrigin()
            var replacements: [String: DraftVaultItem] = [:]
            let originalItem = VaultItem(original)
            let originalKeys = CredentialImportIdentity.duplicateKeys(originalItem)
            let originalSignature = CredentialImportIdentity.signature(name: originalItem.name, content: originalItem.content)
            // Only active vault passkeys are stripped: a trashed item's passkey must not block re-import.
            let removed = stripPasskeys(&draft) { activeStoredPasskeys.contains(passkeyKey($0)) }
            if removed > 0 {
                let holders = passkeyKeys(original).reduce(into: Set<String>()) { $0.formUnion(passkeyHolders[$1] ?? []) }
                for holder in holders {
                    var replacement = original
                    // Kept even when another item holds it too: that one may be replaced as well.
                    _ = stripPasskeys(&replacement) { passkeyHolders[passkeyKey($0)]?.contains(holder) == false }
                    replacements[holder] = replacement
                }
                origin.passkeyCount -= removed
                pending.append(.init(title: draft.name, reason: "\(removed) passkey(s) already in your vault; not imported again"))
            }
            origins[draft.id] = origin
            let item = VaultItem(draft)
            let comparable = origin.attachments.isEmpty && origin.missingAttachments == 0 && origin.icon == nil
            let account = CredentialImportIdentity.comparisonKeys(originalItem.content)
            let similar = !account.isDisjoint(with: accounts) && originalKeys.isDisjoint(with: identities)
            accounts.formUnion(account)
            let matchesExisting = !account.isDisjoint(with: existingAccounts) || !originalKeys.isDisjoint(with: existingIdentities) || (comparable && existingSignatures.contains(originalSignature))
            let duplicate = similar || !originalKeys.isDisjoint(with: identities) || (comparable && signatures.contains(originalSignature))
            signatures.insert(originalSignature)
            identities.formUnion(originalKeys)
            var entry = CredentialImportEntry(draft: draft, isDuplicate: duplicate,
                                              isInBatchDuplicate: duplicate && !matchesExisting, origin: origin)
            entry.similarAccount = similar
            entry.overwriteTargets = targets.matching(originalItem)
            if duplicate {
                let candidate = entry.overwriteTargets.first.flatMap { targets.byID[$0.itemID] }
                entry.requiresExplicitTarget = similar || entry.overwriteTargets.count != 1 || candidate.map {
                    !matchesExisting || (originalKeys.isDisjoint(with: CredentialImportIdentity.duplicateKeys($0))
                        && !(comparable && originalSignature == CredentialImportIdentity.signature(name: $0.name, content: $0.content)))
                } ?? true
            }
            entry.replacementDrafts = replacements
            if origin.passkeyCount > 0, case .login(let login) = item.content {
                let normalizedName = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                var seen = Set<String>()
                let candidates = CredentialImportIdentity.keys(urls: login.uris.map(\.uri), username: login.username)
                    .flatMap { logins[$0] ?? [] }
                    .filter { seen.insert($0.id).inserted }
                    .sorted { a, b in
                        let aSame = a.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedName
                        let bSame = b.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedName
                        if aSame != bSame { return aSame }
                        return a.revisionDate == b.revisionDate ? a.id < b.id : a.revisionDate > b.revisionDate
                    }
                entry.mergeTarget = candidates.first.map { CredentialImportTarget(itemID: $0.id, name: $0.name) }
            }
            entries.append(entry)
        }
        return CredentialImportPreview(entries: entries, pending: pending, notConverted: batch.notConverted,
            source: batch.source, passkeysNeedingTransfer: batch.passkeysNeedingTransfer,
            attachmentsNotImported: batch.attachmentsNotImported)
    }

    /// Finds the existing items a received one may overwrite.
    private struct OverwriteTargets {
        private struct Name: Hashable { let kind: ItemType; let name: String }
        private static let maximum = 10
        private var logins: [CredentialImportIdentity.Key: [VaultItem]] = [:]
        private var cards: [String: [VaultItem]] = [:]
        private var names: [Name: [VaultItem]] = [:]

        /// Left out: items the user may not edit, items whose secrets a collection hides (the user
        /// could not see what they replace), items in the Trash, and partly unreadable ones, whose
        /// unreadable values an update could lose.
        var byID: [String: VaultItem] = [:]
        mutating func add(_ item: VaultItem, collections: [OrgCollection]) {
            guard !item.isDeleted, item.canEdit(in: collections), item.canViewPassword(in: collections),
                  item.content.updateContext != nil, !item.hasUnreadableFields else { return }
            byID[item.id] = item
            switch item.content {
            case .login(let login):
                for key in CredentialImportIdentity.keys(item.content) { logins[key, default: []].append(item) }
                if login.uris.isEmpty { names[Self.name(item), default: []].append(item) }
            case .card(let card):
                if let number = CredentialImportIdentity.cardDigits(card.number) { cards[number, default: []].append(item) }
                names[Self.name(item), default: []].append(item)
            case .identity, .secureNote, .sshKey: names[Self.name(item), default: []].append(item)
            }
        }

        func matching(_ item: VaultItem) -> [CredentialImportTarget] {
            var found: [VaultItem]
            var itemUsername: String?
            switch item.content {
            case .login(let login):
                itemUsername = login.username
                found = CredentialImportIdentity.keys(item.content).flatMap { logins[$0] ?? [] }
                if login.uris.isEmpty { found += names[Self.name(item)] ?? [] }
            case .card(let card):
                found = (CredentialImportIdentity.cardDigits(card.number).flatMap { cards[$0] } ?? []) + (names[Self.name(item)] ?? [])
            case .identity, .secureNote, .sshKey: found = names[Self.name(item)] ?? []
            }
            var seen = Set<String>()
            found = found.filter { seen.insert($0.id).inserted }
            func sameName(_ other: VaultItem) -> Bool { Self.name(other) == Self.name(item) }
            let keys = CredentialImportIdentity.keys(item.content)
            func sameCard(_ other: VaultItem) -> Bool {
                guard case .card = item.content else { return false }
                return !keys.isDisjoint(with: CredentialImportIdentity.keys(other.content))
            }
            func sameUsername(_ other: VaultItem) -> Bool {
                guard let itemUsername, case .login(let otherLogin) = other.content else { return false }
                return otherLogin.username == itemUsername
            }
            found.sort { a, b in
                if sameCard(a) != sameCard(b) { return sameCard(a) }
                if sameUsername(a) != sameUsername(b) { return sameUsername(a) }
                if sameName(a) != sameName(b) { return sameName(a) }
                return a.revisionDate == b.revisionDate ? a.id < b.id : a.revisionDate > b.revisionDate
            }
            return found.prefix(Self.maximum).map { target in
                let detail: String? = switch target.content {
                case .login(let login): login.username
                case .card(let card):
                    ([CredentialImportIdentity.cardDigits(card.number).map { "ending in " + $0.suffix(4) }]
                        + [[card.expMonth, card.expYear].compactMap { $0 }.joined(separator: "/")])
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
                case .identity, .secureNote, .sshKey: nil
                }
                return CredentialImportTarget(itemID: target.id, name: target.name, detail: detail,
                                              reviewedRevision: target.revisionDate)
            }
        }

        private static func name(_ item: VaultItem) -> Name {
            Name(kind: CredentialImportApplier.kind(item.content), name: item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }

    /// Within one transfer, a credential ID for the same relying party is kept once.
    nonisolated static func removeRepeatedPasskeys(_ batch: inout CredentialImportBatch) {
        var seen = Set<CredentialImportIdentity.Key>()
        for index in batch.drafts.indices {
            var draft = batch.drafts[index]
            let removed = stripPasskeys(&draft) { !seen.insert(passkeyKey($0)).inserted }
            guard removed > 0 else { continue }
            batch.drafts[index] = draft
            batch.origins[draft.id]?.passkeyCount -= removed
            batch.pending.append(.init(title: draft.name, reason: "\(removed) passkey(s) repeated in this transfer; imported once"))
        }
    }

    nonisolated private static func passkeyKey(_ credential: CryptoKitPasskeyCredential) -> CredentialImportIdentity.Key {
        // Same form as `CredentialImportIdentity.keys` uses for stored passkeys.
        .init(host: "passkey:" + credential.rpId.lowercased(), username: credential.credentialId.base64EncodedString())
    }

    nonisolated private static func passkeyKeys(_ draft: DraftVaultItem) -> [CredentialImportIdentity.Key] {
        (draft.updateContext?.state as? ImportedPasskeys)?.credentials.map(passkeyKey) ?? []
    }

    /// Removes received passkeys matching `drop` from a draft, keeping its summaries in step.
    nonisolated static func stripPasskeys(_ draft: inout DraftVaultItem,
                                          drop: (CryptoKitPasskeyCredential) -> Bool) -> Int {
        guard let imported = draft.updateContext?.state as? ImportedPasskeys else { return 0 }
        let kept = imported.credentials.filter { !drop($0) }
        let removed = imported.credentials.count - kept.count
        guard removed > 0 else { return 0 }
        let item = VaultItem(draft)
        guard case .login(let login) = item.content else { return 0 }
        let ids = Set(kept.map { PasskeyIdentity(rpId: $0.rpId, credentialId: $0.credentialId) })
        var content = ItemContent.login(LoginContent(username: login.username, password: login.password, uris: login.uris,
            totp: login.totp, notes: login.notes, customFields: login.customFields,
            passkeys: login.passkeys.filter { PasskeyIdentity($0).map(ids.contains) == true }))
        content.updateContext = kept.isEmpty ? nil : CipherUpdateContext(state: ImportedPasskeys(kept))
        draft = DraftVaultItem(VaultItem(id: item.id, name: item.name, isFavorite: item.isFavorite, isDeleted: item.isDeleted,
            creationDate: item.creationDate, revisionDate: item.revisionDate, content: content,
            reprompt: item.reprompt, attachments: item.attachments, folderId: item.folderId,
            organizationId: item.organizationId, collectionIds: item.collectionIds,
            access: item.access, archivedDate: item.archivedDate))
        return removed
    }
}

@MainActor
struct ExportCredentialsUseCaseImpl: ExportCredentialsUseCase {
    let service: any CredentialExchangeService
    let vault: any VaultRepository

    /// Security goal: an export hands every secret of the selected items to another app, so
    /// items protected by master-password re-prompt (Bitwarden `reprompt = 1`) go only after the
    /// user re-entered it for this export, and items whose passwords an organization hides are
    /// never sent (the mapper leaves them out and counts them).
    func execute(itemIDs: Set<String>, repromptVerified: Bool) async throws -> CredentialExportSummary {
        guard !(await vault.isReadOnly()) else { throw VaultAccessError.readOnly }
        guard !itemIDs.isEmpty else { throw CredentialExchangeError.noSelection }
        guard itemIDs.count <= CredentialExchangeLimits.maximumExportItems else {
            throw CredentialExchangeError.limitExceeded(CredentialExchangeLimits.maximumExportItems)
        }
        let generation = await vault.sessionGeneration
        var items: [VaultItem] = []
        items.reserveCapacity(itemIDs.count)
        // Archived items can be chosen for export too.
        let indexed = Dictionary((try await vault.itemsIncludingArchived()).map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        for id in itemIDs.sorted() {
            guard let item = indexed[id] else { throw VaultError.itemNotFound(id) }
            items.append(item)
        }
        guard repromptVerified || !items.contains(where: { $0.reprompt != 0 }) else {
            throw CredentialExchangeError.reauthenticationRequired
        }
        if let refusal = PolicyEvaluator.exportRefusal(organizationIds: items.map(\.organizationId),
                                                       policies: try await vault.effectivePolicies()) {
            throw VaultError.policyForbids(refusal)
        }
        try Task.checkCancellation()
        return try await service.send(items: items, expectedGeneration: generation)
    }
}

/// A local preflight of what Credential Exchange needs, using only public APIs on this app's
/// own bundle. Passing it does not prove macOS will offer VaultPass; failing it explains why not.
/// Same checks as password-bridge's preflight, minus decoding the provisioning profile, which
/// would need a subprocess the sandbox does not allow.
nonisolated enum CredentialExchangeAvailability {
    static let extensionIdentifier = "us.myong.vaultpass.credential-provider"
    private static let capability = "com.apple.developer.authentication-services.autofill-credential-provider"

    /// Nil when every check passes; otherwise one sentence for the user.
    static func problem(bundle: Bundle = .main) -> String? {
        guard (bundle.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String])?
            .contains("ASCredentialExchangeActivity") == true else {
            return "This build of VaultPass does not register for credential transfers."
        }
        guard let plugins = bundle.builtInPlugInsURL,
              let provider = (try? FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil))?
                .compactMap(Bundle.init(url:)).first(where: { $0.bundleIdentifier == extensionIdentifier }),
              let attributes = (provider.object(forInfoDictionaryKey: "NSExtension") as? [String: Any])?["NSExtensionAttributes"] as? [String: Any],
              let capabilities = attributes["ASCredentialProviderExtensionCapabilities"] as? [String: Any],
              capabilities["SupportsCredentialExchange"] as? Bool == true,
              (capabilities["SupportedCredentialExchangeVersions"] as? [String])?.contains("1.0") == true else {
            return "VaultPass AutoFill, which handles credential transfers, is missing from this build."
        }
        guard hasCapability() else {
            return "This build is not signed with the AutoFill Credential Provider capability, so macOS will not offer VaultPass for transfers."
        }
        return nil
    }

    /// Reads this process's own entitlements (Security framework, public API).
    private static func hasCapability() -> Bool {
        #if os(macOS)
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode else { return false }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let values = (information as? [String: Any])?[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else { return false }
        return values[capability] as? Bool == true
        #else
        // iOS has no SecCode API; without the capability the system refuses the request itself.
        return true
        #endif
    }
}

extension APIError: ImportTransportFailure {
    var importFailure: ImportConnection? {
        switch self {
        case .decodingFailed, .responseTooLarge, .httpError(500...599, _), .httpError(408, _): .unknown
        case .httpError(429, _): .refused
        default: nil
        }
    }
}
