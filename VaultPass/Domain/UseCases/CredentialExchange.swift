import Foundation

nonisolated struct PendingCredentialImport: Identifiable {
    let id = UUID()
    let title: String
    let reason: String
}

/// Where received credentials came from. The name is what the sending app reported about
/// itself; it is shown to the user and never trusted for anything else.
nonisolated struct CredentialExchangeSource: Equatable, Sendable {
    nonisolated enum Kind: Equatable, Sendable { case systemExchange, onePasswordFile }
    let kind: Kind
    /// For example "Passwords" or "1Password".
    let displayName: String
    /// The exporter's relying-party identifier (CXF `exporterRelyingPartyIdentifier`), or a
    /// fixed name for files. Part of the repeat-transfer key, never shown.
    let identifier: String

    static let onePasswordFile = CredentialExchangeSource(kind: .onePasswordFile,
        displayName: "1Password export file", identifier: "1password-1pux")
    static let unknownApp = CredentialExchangeSource(kind: .systemExchange,
        displayName: "another app", identifier: "")
}

/// What VaultPass learned about one received item besides its content.
nonisolated struct CredentialImportOrigin: Equatable, Sendable {
    /// SHA-256 (hex) over the sending app, account and item IDs. The same source item gives
    /// the same key on every transfer, which is how a repeat transfer is recognised.
    var sourceKey: String?
    /// The folder the item had in the source (CXF collection or 1Password vault), "/"-nested.
    var folderPath: String?
    /// Source tags. Added as a "Tags" text field or used as the folder, as the user chooses.
    var tags: [String] = []
    /// Archived in the source. VaultPass has no archive, so these start unselected.
    var isArchived = false
    /// Passkeys that came with the item and passed validation.
    var passkeyCount = 0
    /// The item's ID in the source, which links from other items use.
    var sourceItemID: String?
    /// The source item this one signs in with, linked once both are in the vault.
    var signInSourceID: String?
    /// Source items this one refers to; they become Related Items.
    var relatedSourceIDs: [String] = []
    /// Attached files, uploaded after the item itself was created.
    var missingAttachments = 0
    var attachments: [CredentialImportAttachment] = []
    /// The picture the user gave the item in the source app.
    var icon: CredentialImportAttachment?
    /// Legacy pre-split key for single-draft CXF items, checked only when `sourceKey` has no match
    /// and the linked vault item agrees in kind/identity.
    var legacySourceKey: String? = nil
}

/// A file attached in the source. Its bytes stay inside the import file, held in memory, until
/// they are uploaded; nothing is written to disk.
nonisolated struct CredentialImportAttachment: Equatable, Sendable {
    /// Unique within one import file.
    let id: String
    let fileName: String
    let size: Int
    let load: @Sendable () throws -> Data

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.fileName == rhs.fileName && lhs.size == rhs.size
    }

    /// Metadata is not proof of equality. The upload step verifies candidate bytes.
    static func missing(_ files: [Self], from stored: [Attachment], verified: [String: String] = [:]) -> [Self] {
        let available = Dictionary(stored.filter { !$0.isUploadIncomplete }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var used = Set<String>()
        return files.filter { file in
            guard let id = verified[file.id], let candidate = available[id],
                  file.isCandidate(candidate), used.insert(id).inserted else { return true }
            return false
        }
    }

    func isCandidate(_ stored: Attachment) -> Bool {
        !stored.isUploadIncomplete && stored.fileName == fileName && stored.size == Self.encryptedSize(size)
    }

    /// `Attachment.size` is the encrypted size: type byte, 16-byte IV, 32-byte MAC and AES-CBC blocks
    /// with PKCS#7 padding (Bitwarden's attachment format).
    static func encryptedSize(_ size: Int) -> Int { 1 + 16 + 32 + (size / 16 + 1) * 16 }
}

nonisolated struct CredentialImportBatch {
    var drafts: [DraftVaultItem]
    var pending: [PendingCredentialImport]
    /// Received data VaultPass kept in a weaker form (for example as a concealed field), by category.
    var notConverted: [String: Int] = [:]
    var source: CredentialExchangeSource = .unknownApp
    /// Keyed by draft ID.
    var origins: [String: CredentialImportOrigin] = [:]
    /// Passkeys the source holds but could not hand over with a usable private key. They are
    /// never created; the user is told to move them another way.
    var passkeysNeedingTransfer = 0
    /// Files attached in the source that were not imported.
    var attachmentsNotImported = 0
}

/// An existing login with the same site and username as a received item with passkeys.
nonisolated struct CredentialImportTarget: Equatable, Sendable {
    let itemID: String
    let name: String
    /// Tells targets with the same name apart: a username, or a card's last digits and expiry.
    var detail: String?
    /// The item's revision when the review was built; see `CredentialTransferLink.reviewedRevision`.
    var reviewedRevision: Date?
}

nonisolated struct CredentialImportEntry: Identifiable {
    var draft: DraftVaultItem
    let isDuplicate: Bool
    var isInBatchDuplicate = false
    /// Preview candidates may match only by label. Never bulk-edit those.
    var requiresExplicitTarget = false
    var similarAccount = false
    // A completed body is never submitted again, even after a partial replacement.
    struct Continuation: Equatable, Sendable {
        let itemID: String
        let revision: Date
        let existingFiles: Set<String>
        let body: CredentialImportIdentity.Signature
        let organizationID: String?
        let collections: Set<String>
        let reprompt: Int
        let files: Bool
        let icon: Bool
        let archive: Bool
        let sourceKey: String?
    }
    var continuation: Continuation?
    struct VerifiedFiles {
        let revision: Date
        let matches: [String: String]
    }
    var verifiedFiles: [String: VerifiedFiles] = [:]

    func verifiedMatches(for item: VaultItem) -> [String: String] {
        guard let record = verifiedFiles[item.id], record.revision == item.revisionDate else { return [:] }
        return record.matches
    }
    var origin = CredentialImportOrigin()
    /// Received passkeys may be added to this login instead of creating a new item.
    var mergeTarget: CredentialImportTarget?
    /// Existing items this one may overwrite, best match first: a login for the same site and
    /// username, a card with the same number, any other item of the same kind and name.
    var overwriteTargets: [CredentialImportTarget] = []
    /// By existing item ID: the draft for replacing that item. It keeps the passkeys that `draft`
    /// lacks because that item already holds them; they would otherwise be deleted with it.
    var replacementDrafts: [String: DraftVaultItem] = [:]
    /// The same source item was received before; see `CredentialTransferPlanner.links`.
    var prior: CredentialTransferLink?

    /// Selected for creation without the user's choice: new items, and items of an earlier import
    /// that were deleted here. Link checks use it too, so an item they link is known to be coming.
    var isCreatedByDefault: Bool {
        guard !isDuplicate else { return false }
        guard let prior else { return !origin.isArchived }
        return prior.state == .missing
    }
    var id: String { draft.id }
}

nonisolated struct CredentialImportPreview {
    var entries: [CredentialImportEntry]
    var pending: [PendingCredentialImport]
    var notConverted: [String: Int] = [:]
    var source: CredentialExchangeSource = .unknownApp
    var passkeysNeedingTransfer = 0
    var attachmentsNotImported = 0

    /// One sentence naming each category kept in a weaker form; nil when everything converted.
    var notConvertedDescription: String? {
        guard !notConverted.isEmpty else { return nil }
        let parts = notConverted.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }
        return "Kept as concealed fields, not as their own kind: " + parts.joined(separator: ", ") + "."
    }

    /// Distinct source folder paths, sorted.
    var sourceFolders: [String] { Array(Set(entries.compactMap(\.origin.folderPath))).sorted() }
    var attachmentCount: Int { entries.reduce(0) { $0 + $1.origin.attachments.count } }
    var hasTags: Bool { entries.contains { !$0.origin.tags.isEmpty } }
}

/// Bounds for one transfer. A larger transfer is refused before anything is read into the
/// vault, so the user never ends up with an unknown part of it imported.
nonisolated enum CredentialExchangeLimits {
    static let maximumImportItems = 10_000
    /// One macOS approval covers one export request.
    static let maximumExportItems = 5_000
}

nonisolated struct CredentialExportSummary {
    let exportedItems: Int
    let skippedAttachments: Int
    let skippedItems: Int
    let skippedPasskeys: Int
    var skippedURLs: Int = 0
    var skippedTOTPs: Int = 0
    var skippedFolders: Int = 0
    var skippedCollections: Int = 0
    var skippedURLMatchRules: Int = 0
    /// Further categories that did not map, by name (for example "SSH keys exported as text").
    var notExported: [String: Int] = [:]
    /// VaultPass IDs of the items that were handed over, for the transfer history.
    var exportedItemIDs: Set<String> = []

    /// Names every category that was left out, with its count, and only those.
    var lossDescription: String {
        var parts: [(String, Int)] = [
            ("attachments", skippedAttachments), ("items that could not be converted", skippedItems),
            ("passkeys", skippedPasskeys), ("website addresses", skippedURLs),
            ("verification code seeds", skippedTOTPs), ("folders", skippedFolders),
            ("collections", skippedCollections), ("URL match rules", skippedURLMatchRules)]
        parts += notExported.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        let named = parts.filter { $0.1 > 0 }.map { "\($0.1) \($0.0)" }
        let loss = named.isEmpty ? "Nothing was left out." : "Not exported: " + named.joined(separator: ", ") + "."
        return loss + " Receiver storage is not verified."
    }
}

/// AuthenticationServices remains at the Data boundary. Tokens are supplied by the signed provider.
@MainActor
protocol CredentialExchangeService {
    func receive(token: UUID) async throws -> CredentialImportBatch
    func send(items: [VaultItem], expectedGeneration: UInt64) async throws -> CredentialExportSummary
}

@MainActor
protocol ImportCredentialsUseCase {
    func execute(token: UUID) async throws -> CredentialImportPreview
}

@MainActor
protocol ExportCredentialsUseCase {
    /// `repromptVerified` is true only after the user re-entered the master password for this
    /// export; items with master-password re-prompt are refused otherwise.
    func execute(itemIDs: Set<String>, repromptVerified: Bool) async throws -> CredentialExportSummary
}

extension ExportCredentialsUseCase {
    func execute(itemIDs: Set<String>) async throws -> CredentialExportSummary {
        try await execute(itemIDs: itemIDs, repromptVerified: false)
    }
}

/// Reads a 1Password export (.1pux) chosen by the user, in memory only.
@MainActor
protocol ImportOnePasswordFileUseCase {
    func execute(fileURL: URL) async throws -> CredentialImportPreview
    /// Moves the unencrypted export file to the Trash, where the user can still restore it.
    func moveToTrash(fileURL: URL) async throws
}

/// Identifies a WebAuthn passkey uniquely by relying party (lowercased) and credential ID.
nonisolated struct PasskeyIdentity: Hashable, Sendable {
    let rpId: String
    let credentialId: Data

    init(rpId: String, credentialId: Data) {
        self.rpId = rpId.lowercased()
        self.credentialId = credentialId
    }

    init?(_ summary: PasskeySummary) {
        guard let site = summary.rpId, !site.isEmpty, let id = summary.credentialId, !id.isEmpty else { return nil }
        self.init(rpId: site, credentialId: id)
    }
}

/// Adds received passkeys to an existing login. Implemented by the vault repository, which
/// holds the item keys; the received keys travel in the draft's opaque update context.
nonisolated protocol CredentialImportPasskeyMerging: Sendable {
    func mergeImportedPasskeys(from draft: DraftVaultItem, into itemID: String) async throws -> VaultItem
    func draft(_ draft: DraftVaultItem, excludingPasskeys ids: Set<PasskeyIdentity>) -> DraftVaultItem
}

nonisolated extension CredentialImportPasskeyMerging {
    func draft(_ draft: DraftVaultItem, excludingPasskeys ids: Set<PasskeyIdentity>) -> DraftVaultItem { draft }
}

/// Host matching deliberately ignores scheme, path, default ports and a leading www.
/// Usernames remain case-sensitive: lowercasing them could mark different accounts as duplicates.
nonisolated enum CredentialImportIdentity {
    struct Key: Hashable {
        let host: String
        let username: String
    }

    static func keys(urls: [String], username: String?) -> Set<Key> {
        Set(urls.compactMap { raw in
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty,
                  let host = URLComponents(string: LoginLink.webAddress(value))?.host,
                  !host.isEmpty else { return nil }
            var normalized = host.lowercased()
            if normalized.hasSuffix(".") { normalized.removeLast() }
            if normalized.hasPrefix("www.") { normalized.removeFirst(4) }
            return Key(host: normalized, username: username ?? "")
        })
    }

    /// Shared by review and the final check after a sync. Host-only matches remain
    /// available for manual comparison, not automatic account identification.
    static func duplicateKeys(_ item: VaultItem) -> Set<Key> {
        guard case .login(let login) = item.content else { return keys(item.content) }
        var result = Set(keys(item.content).filter { $0.host.hasPrefix("passkey:") })
        guard let user = login.username, !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return result }
        if login.uris.isEmpty {
            let title = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !title.isEmpty { result.insert(Key(host: "urlless:" + title, username: user)) }
        }
        for uri in login.uris {
            let raw = uri.uri.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parts = URLComponents(string: LoginLink.webAddress(raw)),
                  let host = keys(urls: [raw], username: user).first?.host else { continue }
            let path = parts.percentEncodedPath == "/" ? "" : parts.percentEncodedPath
            let standard = (parts.scheme?.lowercased() == "https" && parts.port == 443)
                || (parts.scheme?.lowercased() == "http" && parts.port == 80)
            let port = standard ? "" : parts.port.map { ":" + String($0) } ?? ""
            let query = parts.percentEncodedQuery.map { "?" + $0 } ?? ""
            result.insert(Key(host: "site:" + host + port + path + query, username: user))
        }
        return result
    }

    static func comparisonKeys(_ content: ItemContent) -> Set<Key> {
        guard case .login(let login) = content, let user = login.username,
              !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return keys(urls: login.uris.map(\.uri), username: user)
    }

    /// The digits of a card number, nil when there are too few to identify a card.
    static func cardDigits(_ number: String?) -> String? {
        let digits = (number ?? "").filter(\.isNumber)
        return digits.count >= 12 ? digits : nil
    }

    static func keys(_ content: ItemContent) -> Set<Key> {
        // A card is the same card under another name or with a new expiry date.
        if case .card(let card) = content { return Set(cardDigits(card.number).map { [Key(host: "card:" + $0, username: "")] } ?? []) }
        guard case .login(let login) = content else { return [] }
        var result = keys(urls: login.uris.map(\.uri), username: login.username)
        // A passkey is the same credential wherever it is stored: same relying party and ID.
        for passkey in login.passkeys {
            guard let id = passkey.credentialId else { continue }
            result.insert(Key(host: "passkey:" + (passkey.rpId ?? "").lowercased(), username: id.base64EncodedString()))
        }
        return result
    }

    /// Plaintext signature for items that have no website identity (notes, cards, identities,
    /// SSH keys): the same title and the same values. Positions and opaque state are ignored.
    struct Signature: Hashable, Sendable {
        let name: String
        let content: ItemContent
    }

    /// Whether the source links an item differently from the stored one.
    /// - Parameters:
    ///   - imported: VaultPass IDs by source ID, from earlier imports.
    ///   - new: source IDs that this import creates, which the stored item cannot link yet.
    static func linksChanged(_ origin: CredentialImportOrigin, itemID: String, signIn: String?, related: Set<String>,
                             imported: [String: String], new: Set<String>) -> Bool {
        if let source = origin.signInSourceID {
            if new.contains(source) { return true }
            if let target = imported[source], target != itemID, target != signIn { return true }
        } else if signIn != nil {
            return true   // The source no longer links it.
        }
        return origin.relatedSourceIDs.contains { source in
            if new.contains(source) { return true }
            guard let target = imported[source] else { return false }
            return target != itemID && !related.contains(target)
        }
    }

    /// Canonical comparison key for a TOTP seed so raw Base32 and equivalent `otpauth://` URIs match.
    static func normalizedTOTP(_ seed: String?) -> String? {
        guard let trimmed = seed?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        guard let cfg = try? TOTPSeedParser.parse(trimmed) else { return trimmed }
        return "\(cfg.secret.base64EncodedString()):\(cfg.algorithm):\(cfg.digits):\(cfg.period):\(cfg.encoding)"
    }

    static func signature(name: String, content: ItemContent) -> Signature {
        var normalized = content
        normalized.updateContext = nil
        if case .login(let login) = normalized {
            normalized = .login(LoginContent(username: login.username, password: login.password,
                uris: login.uris.map { LoginURI(uri: $0.uri, matchType: $0.matchType) }, totp: normalizedTOTP(login.totp),
                notes: login.notes, customFields: login.customFields,
                passkeys: login.passkeys.map { PasskeySummary(rpId: $0.rpId, userName: $0.userName, creationDate: nil,
                                                              credentialId: $0.credentialId, userHandle: $0.userHandle) },
                hasUsableOneTimeCode: login.hasUsableOneTimeCode))
        }
        return Signature(name: name, content: normalized)
    }
}

nonisolated enum ImportConnection: Equatable {
    case notSent, unknown, refused

    static func failure(_ error: Error) -> Self? {
        if let transport = error as? any ImportTransportFailure { return transport.importFailure }
        if let sync = error as? SyncError {
            switch sync {
            case .networkUnavailable, .serverUnreachable: return .notSent
            default: return nil
            }
        }
        guard let url = error as? URLError else { return nil }
        switch url.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return .notSent
        case .networkConnectionLost, .timedOut, .badServerResponse, .cannotParseResponse: return .unknown
        default: return nil
        }
    }
}

nonisolated protocol ImportSyncBarrier: Sendable {
    func beginImportWrites(_ token: UUID, generation: UInt64) async throws
    func endImportWrites(_ token: UUID) async
}

nonisolated protocol ImportTransportFailure: Error {
    var importFailure: ImportConnection? { get }
}

@MainActor
protocol ImportCoordination: AnyObject {
    func beginImport(_ token: UUID) async throws
    func endImport(_ token: UUID)
    var peerImporting: Bool { get }
}

nonisolated enum CredentialExchangeError: Error, LocalizedError {
    case unavailable
    case cancelled
    case invalidData
    case noSelection
    /// macOS took the items but did not confirm the hand-over. They may have arrived.
    case resultUnknown
    case limitExceeded(Int)
    /// The signed-in server or account is not the one the user confirmed in the review.
    case destinationChanged
    case peerImport
    case unconfirmedSave
    case changedSincePreview
    case refreshFailed
    /// Selected items ask for the master password before their secrets leave VaultPass.
    case reauthenticationRequired

    var errorDescription: String? {
        switch self {
        case .unavailable:
            "Credential exchange is unavailable. Turn on VaultPass AutoFill in System Settings › General › AutoFill & Passwords, then try again."
        case .cancelled: "Credential exchange was cancelled."
        case .invalidData: "Some credentials could not be converted. Nothing was exported."
        case .noSelection: "Select at least one supported item."
        case .resultUnknown:
            "macOS did not confirm the transfer. The items may already be in the receiving app: check there before sending them again."
        case .reauthenticationRequired:
            "Some selected items ask for your master password. Enter it to send them, or deselect them."
        case .unconfirmedSave: "An earlier save may have succeeded. Check the vault and start a fresh import to compare that item."
        case .peerImport: "Another device is importing. Wait for it to finish, then review the remaining items."
        case .changedSincePreview: "Matching items appeared in the vault after this review. They were deselected. Start a fresh import to compare them."
        case .refreshFailed: "Could not refresh the vault before importing. Check the connection and try again. The review is still available."
        case .destinationChanged:
            "The signed-in account changed after the review. Nothing more was imported; start the transfer again."
        case .limitExceeded(let limit):
            "This transfer has more than \(limit.formatted()) items. Send them in smaller groups."
        }
    }
}

nonisolated enum OnePasswordImportError: Error, LocalizedError, Equatable {
    case unreadableFile
    case notOnePasswordExport
    case unsafeArchive
    case malformedData
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .unreadableFile: "The file could not be read. Choose it again."
        case .notOnePasswordExport: "This is not a 1Password export (.1pux) file."
        case .unsafeArchive: "The file was refused because its archive structure is unsafe or damaged. Nothing was imported."
        case .malformedData: "The 1Password data in this file could not be read. Nothing was imported."
        case .tooLarge: "The file is larger than VaultPass reads for an import. Export fewer vaults from 1Password and try again."
        }
    }
}

/// Single-use, memory-only capability; replacing it also replaces its deadline.
nonisolated struct PendingImportToken {
    private var value: (UUID, Date)?
    var hasToken: Bool { value != nil }
    mutating func store(_ token: UUID, now: Date) { value = (token, now.addingTimeInterval(300)) }
    mutating func take(now: Date) -> UUID? {
        defer { value = nil }
        guard let (token, deadline) = value, now < deadline else { return nil }
        return token
    }
}
