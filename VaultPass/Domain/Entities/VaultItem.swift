import Foundation

/// A fully-decrypted vault entry. Produced by `CipherMapper` from a `RawCipher`.
/// Value type — safe to pass across layers without defensive copying.
nonisolated struct VaultItem: Identifiable, Equatable, Hashable {
    let id: String
    let folderId: String?
    let name: String
    let isFavorite: Bool
    let isDeleted: Bool
    let creationDate: Date
    let revisionDate: Date
    let content: ItemContent
    /// Master-password re-prompt setting mirrored from the Bitwarden wire format.
    /// 0 = disabled (default), 1 = require master password before revealing fields.
    /// Stored here so `CipherMapper.toRawCipher` can round-trip it unchanged on PUT,
    /// preventing silent loss of re-prompt protection during edits.
    let reprompt: Int
    /// File attachments belonging to this vault item.
    /// Empty (`[]`) when the server returns no attachments or an explicit `null`.
    let attachments: [Attachment]
    /// Non-nil when this item belongs to a Bitwarden organization.
    /// Nil for personal vault items.
    let organizationId: String?
    /// The collections this item is assigned to within its organization.
    /// Empty (`[]`) for personal items and org items not assigned to any collection.
    let collectionIds: [String]
    /// Permissions the server computed for this user. Unrestricted for personal items and
    /// for servers that do not send them; see `canEdit(in:)` and `canViewPassword(in:)`.
    let access: ItemAccess
    /// When the item was archived (Bitwarden `archivedDate`); nil when it is not archived.
    /// Archived items keep everything but leave All Items, search, Watchtower, Quick Access and
    /// AutoFill until unarchived, like 1Password's Archive. Trash wins: an item with both
    /// `isDeleted` and an archive date is listed only in Trash.
    let archivedDate: Date?

    /// Custom memberwise init with `reprompt` defaulted to 0, `attachments` defaulted to `[]`,
    /// `organizationId` defaulted to nil, and `collectionIds` defaulted to `[]` so existing
    /// call sites that pre-date these fields do not need to be updated.
    init(
        id: String, name: String, isFavorite: Bool, isDeleted: Bool,
        creationDate: Date, revisionDate: Date, content: ItemContent,
        reprompt: Int = 0,
        attachments: [Attachment] = [],
        folderId: String? = nil,
        organizationId: String? = nil,
        collectionIds: [String] = [],
        access: ItemAccess = .unrestricted,
        archivedDate: Date? = nil
    ) {
        self.id = id
        self.folderId = folderId
        self.name = name
        self.isFavorite = isFavorite
        self.isDeleted = isDeleted
        self.creationDate = creationDate
        self.revisionDate = revisionDate
        self.content = content
        self.reprompt = reprompt
        self.attachments = attachments
        self.organizationId = organizationId
        self.collectionIds = collectionIds
        self.access = access
        self.archivedDate = archivedDate
    }

    var isArchived: Bool { archivedDate != nil }

    /// Neither in Trash nor archived: the items AutoFill, Watchtower and Quick Access may offer.
    var isInActiveVault: Bool { !isDeleted && !isArchived }

    /// Copies the item with local metadata changes. Every other field, including the
    /// opaque update context and permissions, is carried over unchanged.
    func with(isDeleted: Bool? = nil, isFavorite: Bool? = nil, folderId: String?? = nil,
              attachments: [Attachment]? = nil, collectionIds: [String]? = nil,
              archivedDate: Date?? = nil) -> VaultItem {
        VaultItem(id: id, name: name, isFavorite: isFavorite ?? self.isFavorite,
                  isDeleted: isDeleted ?? self.isDeleted, creationDate: creationDate,
                  revisionDate: revisionDate, content: content, reprompt: reprompt,
                  attachments: attachments ?? self.attachments, folderId: folderId ?? self.folderId,
                  organizationId: organizationId, collectionIds: collectionIds ?? self.collectionIds,
                  access: access, archivedDate: archivedDate ?? self.archivedDate)
    }
}

/// Server-computed permissions for an organization item (Bitwarden `edit`, `viewPassword`,
/// `permissions.delete`, `permissions.restore`). Nil means the server did not say.
nonisolated struct ItemAccess: Equatable, Hashable, Sendable {
    var edit: Bool? = nil
    var viewPassword: Bool? = nil
    var delete: Bool? = nil
    var restore: Bool? = nil

    static let unrestricted = ItemAccess()
}

nonisolated extension VaultItem {
    // Each rule takes either a `CollectionIndex` (callers that check many items build it once)
    // or the plain array (single checks). The array forms search linearly, which is cheaper
    // than building an index for one item's one or two collection IDs.

    /// Bitwarden semantics: access is the most permissive of the collections that grant it.
    /// The server's own flag wins; without it an item is read-only only when every one of its
    /// collections is known and read-only. Unknown membership defers to the server.
    func canEdit(in collections: CollectionIndex) -> Bool { !isCertificate && canEdit { collections[$0] } }
    func canEdit(in collections: [OrgCollection]) -> Bool { !isCertificate && canEdit(Self.lookup(collections)) }

    /// Whether passwords, hidden fields, TOTP seeds and passkey details may be shown or copied.
    /// The value stays in memory either way: saving and AutoFill still need it.
    func canViewPassword(in collections: CollectionIndex) -> Bool { canViewPassword { collections[$0] } }
    func canViewPassword(in collections: [OrgCollection]) -> Bool { canViewPassword(Self.lookup(collections)) }

    func canDelete(in collections: CollectionIndex) -> Bool { canDelete { collections[$0] } }
    func canDelete(in collections: [OrgCollection]) -> Bool { canDelete(Self.lookup(collections)) }

    func canRestore(in collections: CollectionIndex) -> Bool { canRestore { collections[$0] } }
    func canRestore(in collections: [OrgCollection]) -> Bool { canRestore(Self.lookup(collections)) }

    /// Whether QuickType, the AutoFill extension and Safari may offer this item.
    ///
    /// Always true, as in Bitwarden's own clients: a collection's "hide passwords" setting means
    /// members may *use* a login without *seeing* its password (the common family/team case),
    /// so filling stays allowed while the app hides, and refuses to copy, the secret.
    /// Intentionally NOT done: treating a fill as "showing" the password. A page can read a
    /// filled value, but blocking fills would make such shared logins unusable; the server-side
    /// permission is the real boundary. Kept as one function so the policy can be tightened in
    /// one place (it would then need the item's collections again).
    var offersAutoFill: Bool { true }

    private typealias Lookup = (String) -> OrgCollection?

    private static func lookup(_ collections: [OrgCollection]) -> Lookup {
        { id in collections.first { $0.id == id } }
    }

    private func canEdit(_ find: Lookup) -> Bool {
        guard organizationId != nil else { return true }
        if let edit = access.edit { return edit }
        return !restricted(by: find, \.readOnly)
    }

    private func canViewPassword(_ find: Lookup) -> Bool {
        guard organizationId != nil else { return true }
        if let view = access.viewPassword { return view }
        return !restricted(by: find, \.hidePasswords)
    }

    private func canDelete(_ find: Lookup) -> Bool {
        guard organizationId != nil else { return true }
        return access.delete ?? canEdit(find)
    }

    private func canRestore(_ find: Lookup) -> Bool {
        guard organizationId != nil else { return true }
        return access.restore ?? canEdit(find)
    }

    private func restricted(by find: Lookup, _ flag: KeyPath<OrgCollection, Bool>) -> Bool {
        guard !collectionIds.isEmpty else { return false }
        let known = collectionIds.compactMap(find)
        return known.count == collectionIds.count && known.allSatisfy { $0[keyPath: flag] }
    }
}

/// Data-owned immutable state. The domain deliberately exposes no wire fields or key material.
nonisolated protocol CipherPreservedState: AnyObject, Sendable {
    /// Some displayed fields failed to decrypt and read as empty in the domain item.
    var hasUnreadableFields: Bool { get }
}

nonisolated extension CipherPreservedState {
    var hasUnreadableFields: Bool { false }
}

nonisolated extension VaultItem {
    /// An empty field of this item may be a value that did not decrypt, so the item must not
    /// be copied as if it were complete.
    var hasUnreadableFields: Bool { content.updateContext?.state.hasUnreadableFields ?? false }
}

/// An opaque lifetime-bound handle, rather than a global cache or decrypted private key.
nonisolated struct CipherUpdateContext: Hashable, Sendable {
    let state: any CipherPreservedState

    static func == (lhs: Self, rhs: Self) -> Bool {
        ObjectIdentifier(lhs.state) == ObjectIdentifier(rhs.state)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(state))
    }
}

// MARK: - Item content discriminator

/// Discriminated union of all five Bitwarden vault item types.
nonisolated enum ItemContent: Equatable, Hashable {
    case login(LoginContent)
    case secureNote(SecureNoteContent)
    case card(CardContent)
    case identity(IdentityContent)
    case sshKey(SSHKeyContent)
}

// MARK: - Login

nonisolated struct LoginContent: Equatable, Hashable {
    /// Kept with content so attachment/trash/collection projections retain edit state.
    var updateContext: CipherUpdateContext? = nil
    let username: String?
    let password: String?
    let uris: [LoginURI]
    /// Stored TOTP seed. Present on some items. The raw seed is never displayed or copied; only the
    /// generated one-time code derived from it is shown (see `GenerateTOTPCodeUseCase`).
    let totp: String?
    let notes: String?
    let customFields: [CustomField]
    let hasUsableOneTimeCode: Bool
    let passkeys: [PasskeySummary]
    /// Previous passwords (and changed hidden fields, as "name: value"), newest first.
    /// Display only: saving keeps the server's encrypted history, never this copy.
    /// Subject to `canViewPassword(in:)` like the password itself.
    var passwordHistory: [PasswordHistoryEntry] = []

    init(username: String?, password: String?, uris: [LoginURI], totp: String?,
         notes: String?, customFields: [CustomField], passkeys: [PasskeySummary] = [], hasUsableOneTimeCode: Bool? = nil) {
        self.username = username.flatMap { $0.isEmpty ? nil : $0 }
        self.password = password.flatMap { $0.isEmpty ? nil : $0 }
        self.uris = uris
        self.totp = totp
        self.notes = notes
        self.customFields = customFields
        self.hasUsableOneTimeCode = hasUsableOneTimeCode ?? (totp.flatMap { try? TOTPSeedParser.parse($0) } != nil)
        self.passkeys = passkeys
    }
}

nonisolated struct PasswordHistoryEntry: Equatable, Hashable, Sendable {
    let password: String
    let lastUsedDate: Date
}

nonisolated struct PasskeySummary: Equatable, Hashable {
    let rpId: String?
    let userName: String?
    let creationDate: Date?
    var credentialId: Data? = nil
    var userHandle: Data? = nil
}

nonisolated struct LoginURI: Equatable, Hashable {
    let uri: String
    let matchType: URIMatchType?
    /// Original array position; identifies the encrypted checksum through reorder/delete edits.
    let sourceIndex: Int?

    init(uri: String, matchType: URIMatchType?, sourceIndex: Int? = nil) {
        self.uri = uri
        self.matchType = matchType
        self.sourceIndex = sourceIndex
    }
}

/// URI-matching strategy used when auto-filling (stored per URI, not used in v1 display).
nonisolated enum URIMatchType: Int, Equatable, Hashable {
    case domain = 0
    case host = 1
    case startsWith = 2
    case exact = 3
    case regularExpression = 4
    case never = 5
}

// MARK: - Card

nonisolated struct CardContent: Equatable, Hashable {
    /// Kept with content so attachment/trash/collection projections retain edit state.
    var updateContext: CipherUpdateContext? = nil
    let cardholderName: String?
    let brand: String?
    let number: String?
    let expMonth: String?
    let expYear: String?
    let code: String?
    let notes: String?
    let customFields: [CustomField]
}

// MARK: - Identity

nonisolated struct IdentityContent: Equatable, Hashable {
    /// Kept with content so attachment/trash/collection projections retain edit state.
    var updateContext: CipherUpdateContext? = nil
    let title: String?
    let firstName: String?
    let middleName: String?
    let lastName: String?
    let address1: String?
    let address2: String?
    let address3: String?
    let city: String?
    let state: String?
    let postalCode: String?
    let country: String?
    let company: String?
    let email: String?
    let phone: String?
    let ssn: String?
    let username: String?
    let passportNumber: String?
    let licenseNumber: String?
    let notes: String?
    let customFields: [CustomField]
}

// MARK: - Secure Note

nonisolated struct SecureNoteContent: Equatable, Hashable {
    /// Kept with content so attachment/trash/collection projections retain edit state.
    var updateContext: CipherUpdateContext? = nil
    let notes: String?
    let customFields: [CustomField]
}

// MARK: - SSH Key

nonisolated struct SSHKeyContent: Equatable, Hashable {
    /// Kept with content so attachment/trash/collection projections retain edit state.
    var updateContext: CipherUpdateContext? = nil
    let privateKey: String?
    let publicKey: String?
    let keyFingerprint: String?
    let notes: String?
    let customFields: [CustomField]
}

nonisolated extension VaultItem {
    /// True for a Login whose stored TOTP seed is not blank. This only says a seed *exists*;
    /// whether it can produce a code is decided by `TOTPSeedParser`.
    var hasTOTPSeed: Bool {
        guard case .login(let login) = content, let seed = login.totp else { return false }
        return !seed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

nonisolated extension ItemContent {
    var updateContext: CipherUpdateContext? {
        get {
            switch self {
            case .login(let c): c.updateContext
            case .card(let c): c.updateContext
            case .identity(let c): c.updateContext
            case .secureNote(let c): c.updateContext
            case .sshKey(let c): c.updateContext
            }
        }
        set {
            switch self {
            case .login(var c): c.updateContext = newValue; self = .login(c)
            case .card(var c): c.updateContext = newValue; self = .card(c)
            case .identity(var c): c.updateContext = newValue; self = .identity(c)
            case .secureNote(var c): c.updateContext = newValue; self = .secureNote(c)
            case .sshKey(var c): c.updateContext = newValue; self = .sshKey(c)
            }
        }
    }
}

nonisolated extension VaultItem {
    var isCertificate: Bool {
        guard case .secureNote(let note) = content else { return false }
        return CertificateFile.hasPayload(note.customFields) || note.customFields.contains {
            $0.name == "vaultpass:certificate.digest"
        }
    }
}

/// Preserve original bytes in individually encrypted hidden Secure Note fields.
/// Numbering is independent of field order and user-configurable template names.
nonisolated enum CertificateFile {
    static let limit = 32 * 1024
    static let partPrefix = "vaultpass:certificate.v1.part."
    static func hasPayload(_ fields: [CustomField]) -> Bool {
        fields.contains { $0.name.hasPrefix(partPrefix) }
    }

    static func chunks(_ data: Data) -> [CustomField] {
        stride(from: 0, to: data.count, by: 360).map { start in
            let bytes = data.dropFirst(start).prefix(360)
            return CustomField(name: partPrefix + String(start / 360), value: bytes.base64EncodedString(),
                               type: .hidden, linkedId: nil)
        }
    }

    static func decode(_ fields: [CustomField]) -> Data? {
        let parts = fields.filter { $0.name.hasPrefix(partPrefix) }
        guard !parts.isEmpty, parts.count <= (limit + 359) / 360 else { return nil }
        var data = Data()
        for index in parts.indices {
            let name = partPrefix + String(index)
            guard let part = parts.first(where: { $0.name == name }), part.type == .hidden,
                  let value = part.value, value.utf8.count <= 480,
                  let bytes = Data(base64Encoded: value), !bytes.isEmpty,
                  bytes.count == 360 || index == parts.count - 1 else { return nil }
            data.append(bytes)
        }
        return data.count <= limit ? data : nil
    }
}
