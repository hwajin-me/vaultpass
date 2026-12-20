import Foundation

// MARK: - DraftLoginURI

/// Mutable mirror of `LoginURI` used exclusively within the edit flow.
///
/// Why mutable mirror instead of mutating `LoginURI` directly: `LoginURI` is a value type with
/// `let` fields, which prevents accidental mutation in read-only views. By introducing a separate
/// `DraftLoginURI` we confine mutability to the edit sheet and keep the read path immutable.
nonisolated struct DraftLoginURI: Equatable, Identifiable {
    let id = UUID()
    var uri: String
    var matchType: URIMatchType?
    let sourceIndex: Int?

    init(uri: String = "", matchType: URIMatchType? = nil) {
        self.uri = uri
        self.matchType = matchType
        self.sourceIndex = nil
    }

    init(_ source: LoginURI) {
        self.uri = source.uri
        self.matchType = source.matchType
        self.sourceIndex = source.sourceIndex
    }

    // Exclude `id` from equality — two drafts with the same content are equal regardless of identity.
    static func == (lhs: DraftLoginURI, rhs: DraftLoginURI) -> Bool {
        lhs.uri == rhs.uri && lhs.matchType == rhs.matchType
    }
}

// MARK: - DraftCustomField

/// Mutable mirror of `CustomField` used exclusively within the edit flow.
///
/// Names and values are editable; existing types and linked IDs are preserved.
nonisolated struct DraftCustomField: Equatable {
    /// Index in the original named-field projection; stable across edits and moves.
    let sourceIndex: Int?
    var name: String
    var value: String?
    /// Bitwarden wire type; rich semantics are stored in sections metadata.
    var type: CustomFieldType
    var kind: CustomFieldKind? = nil
    var choices: [String] = []
    var country: String? = nil
    /// Non-nil only when `type == .linked`.
    let linkedId: LinkedFieldId?
    /// Importer JSON that the editor shows as plain text. Saving writes the stored form back
    /// unless the value was edited, so an unrelated change never rewrites this field.
    private let legacy: (stored: String, shown: String, kind: CustomFieldKind?)?

    static func == (a: Self, b: Self) -> Bool {
        a.name == b.name && a.value == b.value && a.type == b.type && a.kind == b.kind
            && a.choices == b.choices && a.country == b.country && a.linkedId == b.linkedId
    }

    /// Preserve wire provenance and editor semantics when metadata helpers rebuild fields.
    static func rebuilding(_ values: [CustomField], preserving originals: [Self]) -> [Self] {
        var used = Set<Int>()
        return values.enumerated().map { position, value in
            let match: Int?
            if originals.indices.contains(position), !used.contains(position), originals[position].name == value.name {
                match = position
            } else {
                match = originals.indices.first { !used.contains($0) && originals[$0].name == value.name }
            }
            guard let index = match else { return Self(value) }
            used.insert(index)
            if originals[index].customField == value { return originals[index] }
            var result = originals[index]
            result.name = value.name
            result.value = value.value
            result.type = value.type
            return result
        }
    }

    /// The stored form of an untouched legacy value; nil once the value, kind or type was edited.
    var untouchedLegacyValue: String? {
        guard let legacy, type == .text, value == legacy.shown, kind == legacy.kind else { return nil }
        return legacy.stored
    }

    /// Applies the kind saved in the sections metadata. JSON fields show stored text
    /// verbatim, so an importer-shaped value (`{"date":0}`) must not stay normalized under one.
    mutating func applySavedKind(_ saved: CustomFieldKind?) {
        if saved == .json, let legacy, value == legacy.shown { value = legacy.stored }
        kind = saved ?? kind
    }

    init(name: String, type: CustomFieldType) {
        self.sourceIndex = nil
        self.legacy = nil
        self.name = name
        self.value = type == .boolean ? "false" : nil
        self.type = type
        self.linkedId = nil
    }

    init(_ source: CustomField) {
        self.init(source, sourceIndex: nil)
    }

    init(_ source: CustomField, sourceIndex: Int?) {
        self.sourceIndex = sourceIndex
        self.name = source.name
        if source.type == .text, let stored = source.value,
           case let normalized = LegacyCustomFieldNormalizer.normalize(stored), normalized.kind != nil {
            self.value = normalized.value
            self.kind = normalized.kind
            self.legacy = (stored, normalized.value, normalized.kind)
        } else {
            self.value = source.value
            self.kind = nil
            self.legacy = nil
        }
        self.type = source.type
        self.linkedId = source.linkedId
    }
}

// MARK: - Draft content types

/// Mutable mirror of `LoginContent` used exclusively within the edit flow.
///
/// See `DraftVaultItem` for the rationale behind the mutable mirror pattern.
nonisolated struct DraftLoginContent: Equatable {
    let passkeys: [PasskeySummary]
    var username: String?
    var password: String?
    var uris: [DraftLoginURI]
    /// Editable TOTP seed; editor masks and validates it before saving.
    var totp: String?
    var notes: String?
    /// Custom field values are editable; adding/removing/reordering is out of scope.
    var customFields: [DraftCustomField]

    init(_ source: LoginContent) {
        self.passkeys = source.passkeys
        self.username = source.username
        self.password = source.password
        self.uris = source.uris.map(DraftLoginURI.init)
        self.totp = source.totp
        self.notes = source.notes
        self.customFields = CustomFieldSectionDraft(source.customFields.enumerated().map { DraftCustomField($0.element, sourceIndex: $0.offset) }).entries.map(\.field)
    }
}

/// Mutable mirror of `CardContent` used exclusively within the edit flow.
///
/// See `DraftVaultItem` for the rationale behind the mutable mirror pattern.
nonisolated struct DraftCardContent: Equatable {
    var cardholderName: String?
    var brand: String?
    var number: String?
    var expMonth: String?
    var expYear: String?
    var code: String?
    var notes: String?
    var customFields: [DraftCustomField]

    init(_ source: CardContent) {
        self.cardholderName = source.cardholderName
        self.brand = source.brand
        self.number = source.number
        self.expMonth = source.expMonth
        self.expYear = source.expYear
        self.code = source.code
        self.notes = source.notes
        self.customFields = CustomFieldSectionDraft(source.customFields.enumerated().map { DraftCustomField($0.element, sourceIndex: $0.offset) }).entries.map(\.field)
    }
}

/// Mutable mirror of `IdentityContent` used exclusively within the edit flow.
///
/// See `DraftVaultItem` for the rationale behind the mutable mirror pattern.
nonisolated struct DraftIdentityContent: Equatable {
    var title: String?
    var firstName: String?
    var middleName: String?
    var lastName: String?
    var address1: String?
    var address2: String?
    var address3: String?
    var city: String?
    var state: String?
    var postalCode: String?
    var country: String?
    var company: String?
    var email: String?
    var phone: String?
    var ssn: String?
    var username: String?
    var passportNumber: String?
    var licenseNumber: String?
    var notes: String?
    var customFields: [DraftCustomField]

    init(_ source: IdentityContent) {
        self.title = source.title
        self.firstName = source.firstName
        self.middleName = source.middleName
        self.lastName = source.lastName
        self.address1 = source.address1
        self.address2 = source.address2
        self.address3 = source.address3
        self.city = source.city
        self.state = source.state
        self.postalCode = source.postalCode
        self.country = source.country
        self.company = source.company
        self.email = source.email
        self.phone = source.phone
        self.ssn = source.ssn
        self.username = source.username
        self.passportNumber = source.passportNumber
        self.licenseNumber = source.licenseNumber
        self.notes = source.notes
        self.customFields = CustomFieldSectionDraft(source.customFields.enumerated().map { DraftCustomField($0.element, sourceIndex: $0.offset) }).entries.map(\.field)
    }
}

/// Mutable mirror of `SecureNoteContent` used exclusively within the edit flow.
///
/// See `DraftVaultItem` for the rationale behind the mutable mirror pattern.
nonisolated struct DraftSecureNoteContent: Equatable {
    var notes: String?
    var customFields: [DraftCustomField]

    init(_ source: SecureNoteContent) {
        self.notes = source.notes
        self.customFields = CustomFieldSectionDraft(source.customFields.enumerated().map { DraftCustomField($0.element, sourceIndex: $0.offset) }).entries.map(\.field)
    }
}

/// Mutable mirror of `SSHKeyContent` used exclusively within the edit flow.
///
/// `keyFingerprint` is excluded because it is auto-derived from the private key and is
/// not sent to the API — showing it as editable would be misleading.
nonisolated struct DraftSSHKeyContent: Equatable {
    var privateKey: String?
    var publicKey: String?
    /// Read-only display value. Auto-derived from `privateKey`; never sent to the API.
    let keyFingerprint: String?
    var notes: String?
    var customFields: [DraftCustomField]

    init(_ source: SSHKeyContent) {
        self.privateKey = source.privateKey
        self.publicKey = source.publicKey
        self.keyFingerprint = source.keyFingerprint
        self.notes = source.notes
        self.customFields = CustomFieldSectionDraft(source.customFields.enumerated().map { DraftCustomField($0.element, sourceIndex: $0.offset) }).entries.map(\.field)
    }
}

// MARK: - DraftItemContent

/// Mutable discriminated union mirroring `ItemContent`, used exclusively within the edit flow.
///
/// Mirrors `ItemContent` case-for-case so `ItemEditView` can switch on content type and
/// project a `Binding<DraftLoginContent>` (etc.) for the per-type edit form without casting.
/// The enum is mutable by carrying mutable associated values (`var` structs), which allows
/// SwiftUI to propagate changes back through `@Binding` chains to the ViewModel's `draft`.
///
/// See `DraftVaultItem` for the rationale behind the mutable mirror pattern.
nonisolated enum DraftItemContent: Equatable {
    case login(DraftLoginContent)
    case secureNote(DraftSecureNoteContent)
    case card(DraftCardContent)
    case identity(DraftIdentityContent)
    case sshKey(DraftSSHKeyContent)
}

// MARK: - DraftVaultItem

/// Mutable mirror of `VaultItem` used exclusively within the edit flow.
///
/// Why a mutable mirror instead of mutating `VaultItem`:
/// `VaultItem` has `let` fields to prevent accidental mutation anywhere in the app. Widening
/// mutation to `var` would require `@State` copies in every read-only detail view and remove
/// the safety guarantee that domain entities are never modified outside the write path.
/// `DraftVaultItem` confines that mutability to the edit sheet where it is intentional.
///
/// Lifecycle:
/// 1. Created via `DraftVaultItem.init(_ item: VaultItem)` when the edit sheet opens.
/// 2. Mutated as the user edits fields in the `ItemEditViewModel`.
/// 3. Passed to `EditVaultItemUseCase.execute(draft:)` on save.
/// 4. Cleared from memory when the sheet is dismissed (Constitution §III plaintext minimisation).
nonisolated struct DraftVaultItem: Equatable {
    let updateContext: CipherUpdateContext?
    /// Immutable — item identity cannot change during an edit.
    let id: String
    var folderId: String?
    var name: String
    var isFavorite: Bool
    /// Deletion state is not editable in v1.
    let isDeleted: Bool
    /// Dates are server-managed; not editable.
    let creationDate: Date
    let revisionDate: Date
    var content: DraftItemContent
    /// Re-prompt setting from `VaultItem.reprompt` — carried through so PUT round-trips it.
    /// Not user-editable in v1; only a merge raises it, to keep a protected source protected.
    var reprompt: Int
    /// Non-nil when this draft is being created/edited within a Bitwarden organization.
    var organizationId: String?
    /// The collections this item is assigned to within its organization.
    /// Empty for personal items and org items not yet assigned to a collection.
    var collectionIds: [String]

    /// Creates a blank draft for a new item of the given type.
    static func blank(type: ItemType) -> DraftVaultItem {
        let now = Date()
        let content: DraftItemContent = switch type {
        case .login:      .login(DraftLoginContent(LoginContent(username: nil, password: nil, uris: [LoginURI(uri: "", matchType: nil)], totp: nil, notes: nil, customFields: [])))
        case .card:       .card(DraftCardContent(CardContent(cardholderName: nil, brand: nil, number: nil, expMonth: nil, expYear: nil, code: nil, notes: nil, customFields: [])))
        case .identity:   .identity(DraftIdentityContent(IdentityContent(title: nil, firstName: nil, middleName: nil, lastName: nil, address1: nil, address2: nil, address3: nil, city: nil, state: nil, postalCode: nil, country: nil, company: nil, email: nil, phone: nil, ssn: nil, username: nil, passportNumber: nil, licenseNumber: nil, notes: nil, customFields: [])))
        case .secureNote: .secureNote(DraftSecureNoteContent(SecureNoteContent(notes: nil, customFields: [])))
        case .sshKey:     .sshKey(DraftSSHKeyContent(SSHKeyContent(privateKey: nil, publicKey: nil, keyFingerprint: nil, notes: nil, customFields: [])))
        }
        return DraftVaultItem(
            id: UUID().uuidString,
            folderId: nil,
            name: "",
            isFavorite: false,
            isDeleted: false,
            creationDate: now,
            revisionDate: now,
            content: content,
            reprompt: 0
        )
    }

    /// Memberwise initialiser for programmatic construction (blank drafts, tests).
    init(id: String, folderId: String? = nil, name: String, isFavorite: Bool, isDeleted: Bool,
         creationDate: Date, revisionDate: Date, content: DraftItemContent, reprompt: Int,
         organizationId: String? = nil, collectionIds: [String] = [],
         updateContext: CipherUpdateContext? = nil) {
        self.updateContext = updateContext
        self.id = id
        self.folderId = folderId
        self.name = name
        self.isFavorite = isFavorite
        self.isDeleted = isDeleted
        self.creationDate = creationDate
        self.revisionDate = revisionDate
        self.content = content
        self.reprompt = reprompt
        self.organizationId = organizationId
        self.collectionIds = collectionIds
    }

    /// Converts an immutable `VaultItem` into a mutable draft ready for editing.
    init(_ item: VaultItem) {
        self.updateContext = item.content.updateContext
        self.id = item.id
        self.folderId = item.folderId
        self.name = item.name
        self.isFavorite = item.isFavorite
        self.isDeleted = item.isDeleted
        self.creationDate = item.creationDate
        self.revisionDate = item.revisionDate
        self.reprompt = item.reprompt
        self.organizationId = item.organizationId
        self.collectionIds = item.collectionIds
        self.content = {
            switch item.content {
            case .login(let c):      return .login(DraftLoginContent(c))
            case .secureNote(let c): return .secureNote(DraftSecureNoteContent(c))
            case .card(let c):       return .card(DraftCardContent(c))
            case .identity(let c):   return .identity(DraftIdentityContent(c))
            case .sshKey(let c):     return .sshKey(DraftSSHKeyContent(c))
            }
        }()
    }
}

// MARK: - VaultItem ← DraftVaultItem

extension VaultItem {
    /// Reconstructs an immutable `VaultItem` from a saved draft.
    ///
    /// Only called after a successful `PUT /ciphers/{id}` response has been decoded into a
    /// server-confirmed `VaultItem` via `CipherMapper`. This path is provided for any
    /// post-save local patching if needed; normally the API response is used directly.
    nonisolated init(_ draft: DraftVaultItem) {
        self.id = draft.id
        self.folderId = draft.folderId
        self.name = draft.name
        self.isFavorite = draft.isFavorite
        self.isDeleted = draft.isDeleted
        self.creationDate = draft.creationDate
        self.revisionDate = draft.revisionDate
        self.reprompt = draft.reprompt
        self.organizationId = draft.organizationId
        self.collectionIds = draft.collectionIds
        // Permissions come from the server copy, never from an edit draft.
        self.access = .unrestricted
        // Archive state, like permissions, is server-owned: the PUT response carries it.
        self.archivedDate = nil
        // Drafts do not carry attachment state — attachments are managed via
        // AttachmentRepository and written back through the server response, not through
        // the edit draft. Preserve an empty list here; the actual attachments come from
        // the fresh VaultItem returned by PUT /ciphers/{id}.
        self.attachments = []
        var content: ItemContent = {
            switch draft.content {
            case .login(let c):
                return .login(LoginContent(
                    username: c.username.flatMap { $0.isEmpty ? nil : $0 },
                    password: c.password.flatMap { $0.isEmpty ? nil : $0 },
                    uris: c.uris.filter { !$0.uri.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map { LoginURI(uri: $0.uri, matchType: $0.matchType, sourceIndex: $0.sourceIndex) },
                    totp: c.totp,
                    notes: c.notes,
                    customFields: CustomFieldSectionDraft(c.customFields).fields().map {
                        CustomField(name: $0.name, value: $0.canonicalValue, type: $0.type, linkedId: $0.linkedId)
                    },
                    passkeys: c.passkeys
                ))
            case .secureNote(let c):
                return .secureNote(SecureNoteContent(
                    notes: c.notes,
                    customFields: CustomFieldSectionDraft(c.customFields).fields().map {
                        CustomField(name: $0.name, value: $0.canonicalValue, type: $0.type, linkedId: $0.linkedId)
                    }
                ))
            case .card(let c):
                return .card(CardContent(
                    cardholderName: c.cardholderName,
                    brand: c.brand,
                    number: c.number,
                    expMonth: c.expMonth,
                    expYear: c.expYear,
                    code: c.code,
                    notes: c.notes,
                    customFields: CustomFieldSectionDraft(c.customFields).fields().map {
                        CustomField(name: $0.name, value: $0.canonicalValue, type: $0.type, linkedId: $0.linkedId)
                    }
                ))
            case .identity(let c):
                return .identity(IdentityContent(
                    title: c.title,
                    firstName: c.firstName,
                    middleName: c.middleName,
                    lastName: c.lastName,
                    address1: c.address1,
                    address2: c.address2,
                    address3: c.address3,
                    city: c.city,
                    state: c.state,
                    postalCode: c.postalCode,
                    country: c.country,
                    company: c.company,
                    email: c.email,
                    phone: c.phone,
                    ssn: c.ssn,
                    username: c.username.flatMap { $0.isEmpty ? nil : $0 },
                    passportNumber: c.passportNumber,
                    licenseNumber: c.licenseNumber,
                    notes: c.notes,
                    customFields: CustomFieldSectionDraft(c.customFields).fields().map {
                        CustomField(name: $0.name, value: $0.canonicalValue, type: $0.type, linkedId: $0.linkedId)
                    }
                ))
            case .sshKey(let c):
                return .sshKey(SSHKeyContent(
                    privateKey: c.privateKey,
                    publicKey: c.publicKey,
                    keyFingerprint: c.keyFingerprint,
                    notes: c.notes,
                    customFields: CustomFieldSectionDraft(c.customFields).fields().map {
                        CustomField(name: $0.name, value: $0.canonicalValue, type: $0.type, linkedId: $0.linkedId)
                    }
                ))
            }
        }()
        content.updateContext = draft.updateContext
        self.content = content
    }
}
