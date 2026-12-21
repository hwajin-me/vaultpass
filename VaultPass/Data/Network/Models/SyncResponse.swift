import Foundation

// MARK: - SyncResponse

/// Top-level response from the Bitwarden `/api/sync` endpoint.
///
/// Contains the encrypted user profile (including the `encUserKey` needed to unlock
/// the vault) and the list of encrypted ciphers.
///
/// Reference: Bitwarden Server API `/api/sync` response schema.
nonisolated struct SyncResponse: Decodable {
    /// Original wire bytes retained for ciphertext-only offline persistence.
    var encryptedPayload: Data? = nil
    /// Server revision when supplied; older servers may omit it.
    var serverRevisionDate: Date? {
        guard let encryptedPayload,
              let json = try? JSONSerialization.jsonObject(with: encryptedPayload) as? [String: Any],
              let profile = (json["profile"] ?? json["Profile"]) as? [String: Any],
              let revision = (profile["revisionDate"] ?? profile["RevisionDate"]) as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: revision) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: revision)
    }
    let profile: RawProfile
    let ciphers: [RawCipher]
    /// Decoded with a default of `[]` so that Vaultwarden instances that omit the key
    /// (or future API variants) don't cause the entire sync decode to throw.
    let folders: [RawFolder]
    /// Organizations the user belongs to, sourced from `profile.organizations`.
    /// In both Vaultwarden and the official Bitwarden server, org membership is nested
    /// inside the Profile object — not a separate top-level key.
    let organizations: [RawOrganization]
    /// Collections across all organizations. Defaults to `[]` when absent.
    let collections: [RawCollection]
    /// Policies of the user's organizations (enabled and disabled). Defaults to `[]` when
    /// absent: older Vaultwarden versions omit the key.
    let policies: [RawPolicy]
    /// The account's equivalent domains (`excludeDomains=false`). Nil when the server omits
    /// them or sends something unreadable: base-domain matching then uses no equivalents.
    let domains: RawDomains?

    init(profile: RawProfile, ciphers: [RawCipher], folders: [RawFolder] = [],
         organizations: [RawOrganization] = [], collections: [RawCollection] = [],
         policies: [RawPolicy] = [], domains: RawDomains? = nil) {
        self.profile = profile
        self.ciphers = ciphers
        self.folders = folders
        self.organizations = organizations
        self.collections = collections
        self.policies = policies
        self.domains = domains
    }

    /// `JSONDecoder.userInfo` flag for the AutoFill extension; see `init(from:)`.
    static let credentialsOnlyKey = CodingUserInfoKey(rawValue: "vaultpass.syncCredentialsOnly")!

    init(from decoder: Decoder) throws {
        // Vaultwarden API uses camelCase; some versions / the official Bitwarden server
        // use PascalCase. Try camelCase first, fall back to PascalCase for each key.
        let container = try decoder.container(keyedBy: FlexKeys.self)
        profile = try (try? container.decode(RawProfile.self,  forKey: FlexKeys("profile")))
               ?? container.decode(RawProfile.self,  forKey: FlexKeys("Profile"))
        ciphers = try (try? container.decode([RawCipher].self, forKey: FlexKeys("ciphers")))
               ?? container.decode([RawCipher].self, forKey: FlexKeys("Ciphers"))
        // AutoFill reads only the profile, ciphers and domains: the rest stays undecoded there,
        // so a large vault's folders, collections and policies never take extension memory.
        let credentialsOnly = decoder.userInfo[Self.credentialsOnlyKey] as? Bool == true
        guard !credentialsOnly else {
            folders = []
            organizations = profile.organizations
            collections = []
            policies = []
            domains = (try? container.decode(RawDomains.self, forKey: FlexKeys("domains")))
                   ?? (try? container.decode(RawDomains.self, forKey: FlexKeys("Domains")))
            return
        }
        folders = (try? container.decode([RawFolder].self, forKey: FlexKeys("folders")))
               ?? (try? container.decode([RawFolder].self, forKey: FlexKeys("Folders")))
               ?? []
        // Organizations are nested inside the Profile object in both Vaultwarden and the
        // official Bitwarden server — there is no top-level `organizations` key.
        organizations = profile.organizations
        collections = (try? container.decode([RawCollection].self, forKey: FlexKeys("collections")))
               ?? (try? container.decode([RawCollection].self, forKey: FlexKeys("Collections")))
               ?? []
        // One unreadable policy must not drop the others (or the sync): each is decoded alone.
        policies = ((try? container.decode([LossyPolicy].self, forKey: FlexKeys("policies")))
               ?? (try? container.decode([LossyPolicy].self, forKey: FlexKeys("Policies")))
               ?? []).compactMap(\.policy)
        // Lenient like the policies: unreadable domains must not fail the sync.
        domains = (try? container.decode(RawDomains.self, forKey: FlexKeys("domains")))
               ?? (try? container.decode(RawDomains.self, forKey: FlexKeys("Domains")))
    }

    /// Decodes one policy, or nil when it is malformed, so a bad entry is skipped.
    private struct LossyPolicy: Decodable {
        let policy: RawPolicy?
        init(from decoder: Decoder) throws {
            policy = try? RawPolicy(from: decoder)
        }
    }

    /// Ad-hoc `CodingKey` that accepts any string key, used to try multiple casing variants.
    private struct FlexKeys: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
}

// MARK: - RawDomains

/// Wire-format `domains` of the sync response (Bitwarden `DomainsResponseModel`):
///
///     "domains": {
///       "equivalentDomains": [["example.com", "example.net"]],
///       "globalEquivalentDomains": [{ "type": 2, "domains": ["…"], "excluded": false }]
///     }
///
/// `equivalentDomains` are the user's own groups; `globalEquivalentDomains` are the server's,
/// with `excluded` set for the ones the user turned off. Both keys may be missing or null.
/// Each group is decoded alone, so one malformed group never drops the others.
nonisolated struct RawDomains: Decodable, Equatable {
    let equivalentDomains: [[String]]
    let globalEquivalentDomains: [RawGlobalEquivalentDomains]

    init(equivalentDomains: [[String]] = [], globalEquivalentDomains: [RawGlobalEquivalentDomains] = []) {
        self.equivalentDomains = equivalentDomains
        self.globalEquivalentDomains = globalEquivalentDomains
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DomainKeys.self)
        func lossy<T: Decodable>(_ type: T.Type, _ camel: String, _ pascal: String) -> [T] {
            let list = (try? container.decode([Lossy<T>].self, forKey: DomainKeys(camel)))
                    ?? (try? container.decode([Lossy<T>].self, forKey: DomainKeys(pascal)))
            return list?.compactMap(\.value) ?? []
        }
        equivalentDomains = lossy([String].self, "equivalentDomains", "EquivalentDomains")
        globalEquivalentDomains = lossy(RawGlobalEquivalentDomains.self, "globalEquivalentDomains", "GlobalEquivalentDomains")
    }

    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    fileprivate struct DomainKeys: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
}

/// One server-defined group (Bitwarden `GlobalDomains`). `excluded` is the user's choice.
nonisolated struct RawGlobalEquivalentDomains: Decodable, Equatable {
    let type: Int?
    let domains: [String]
    let excluded: Bool

    init(type: Int? = nil, domains: [String], excluded: Bool = false) {
        self.type = type
        self.domains = domains
        self.excluded = excluded
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: RawDomains.DomainKeys.self)
        func value<T: Decodable>(_ type: T.Type, _ camel: String, _ pascal: String) -> T? {
            (try? container.decode(T.self, forKey: .init(camel))) ?? (try? container.decode(T.self, forKey: .init(pascal)))
        }
        guard let domains = value([String].self, "domains", "Domains") else {
            throw DecodingError.keyNotFound(RawDomains.DomainKeys("domains"),
                                           .init(codingPath: decoder.codingPath, debugDescription: "No domains"))
        }
        self.type = value(Int.self, "type", "Type")
        self.domains = domains
        // A missing flag reads as "on", as in the Bitwarden clients.
        self.excluded = value(Bool.self, "excluded", "Excluded") ?? false
    }
}

// MARK: - RawOrganization

/// Wire-format model for a Bitwarden organization returned in the sync response.
///
/// `key` is the organization's symmetric key (64 bytes), RSA-OAEP-SHA1 encrypted with
/// the user's RSA-2048 public key. Unwrapped at sync time into `OrgKeyCache`.
/// Reference: Bitwarden Security Whitepaper §4 — "Organization Key Wrapping".
///
/// Custom decoding handles both camelCase (Bitwarden server / Vaultwarden) and PascalCase
/// variants — the Bitwarden API uses ASP.NET camelCase serialisation, but some server
/// forks or versions emit PascalCase for org objects.
nonisolated struct RawOrganization: Codable, Equatable {
    let id:   String
    let name: String
    /// RSA-encrypted organization symmetric key (EncString, Type-4).
    let key:  String
    /// Membership role integer: 0=Owner, 1=Admin, 2=User, 3=Manager, 4=Custom.
    let type: Int
    /// Custom-role grants (`permissions` object). Nil when absent: nothing is granted.
    var permissions: RawOrgPermissions? = nil
    /// Organization settings that narrow who may create or delete collections. Nil when the
    /// server does not send them; `OrgCollectionPolicy` then assumes the limit is on.
    var limitCollectionCreation: Bool? = nil
    var limitCollectionDeletion: Bool? = nil

    init(id: String, name: String, key: String, type: Int, permissions: RawOrgPermissions? = nil,
         limitCollectionCreation: Bool? = nil, limitCollectionDeletion: Bool? = nil) {
        self.id   = id
        self.name = name
        self.key  = key
        self.type = type
        self.permissions = permissions
        self.limitCollectionCreation = limitCollectionCreation
        self.limitCollectionDeletion = limitCollectionDeletion
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: FlexOrgKeys.self)
        id   = try (try? c.decode(String.self, forKey: .id))   ?? c.decode(String.self, forKey: .idUpper)
        name = try (try? c.decode(String.self, forKey: .name)) ?? c.decode(String.self, forKey: .nameUpper)
        key  = try (try? c.decode(String.self, forKey: .key))  ?? c.decode(String.self, forKey: .keyUpper)
        type = try (try? c.decode(Int.self,    forKey: .type)) ?? c.decode(Int.self,    forKey: .typeUpper)
        // Optional and lenient: an unreadable flag must not drop the whole organization
        // (and with it every shared item); it only falls back to the restrictive default.
        permissions = (try? c.decode(RawOrgPermissions.self, forKey: .permissions))
                   ?? (try? c.decode(RawOrgPermissions.self, forKey: .permissionsUpper))
        // Older servers send one combined setting for creation and deletion.
        let combined = (try? c.decode(Bool.self, forKey: .limitCollectionCreationDeletion))
                    ?? (try? c.decode(Bool.self, forKey: .limitCollectionCreationDeletionUpper))
        limitCollectionCreation = (try? c.decode(Bool.self, forKey: .limitCollectionCreation))
                               ?? (try? c.decode(Bool.self, forKey: .limitCollectionCreationUpper)) ?? combined
        limitCollectionDeletion = (try? c.decode(Bool.self, forKey: .limitCollectionDeletion))
                               ?? (try? c.decode(Bool.self, forKey: .limitCollectionDeletionUpper)) ?? combined
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: FlexOrgKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(key, forKey: .key)
        try c.encode(type, forKey: .type)
        try c.encodeIfPresent(permissions, forKey: .permissions)
        try c.encodeIfPresent(limitCollectionCreation, forKey: .limitCollectionCreation)
        try c.encodeIfPresent(limitCollectionDeletion, forKey: .limitCollectionDeletion)
    }

    private enum FlexOrgKeys: String, CodingKey {
        case id = "id",   idUpper   = "Id"
        case name = "name", nameUpper = "Name"
        case key  = "key",  keyUpper  = "Key"
        case type = "type", typeUpper = "Type"
        case permissions = "permissions", permissionsUpper = "Permissions"
        case limitCollectionCreation = "limitCollectionCreation"
        case limitCollectionCreationUpper = "LimitCollectionCreation"
        case limitCollectionDeletion = "limitCollectionDeletion"
        case limitCollectionDeletionUpper = "LimitCollectionDeletion"
        case limitCollectionCreationDeletion = "limitCollectionCreationDeletion"
        case limitCollectionCreationDeletionUpper = "LimitCollectionCreationDeletion"
    }
}

/// The collection grants of a custom role (Bitwarden `Permissions`). Other grants in the
/// object (users, policies, reports) are not used by VaultPass and are not decoded.
nonisolated struct RawOrgPermissions: Codable, Equatable {
    var createNewCollections = false
    var editAnyCollection = false
    var deleteAnyCollection = false

    init(createNewCollections: Bool = false, editAnyCollection: Bool = false, deleteAnyCollection: Bool = false) {
        self.createNewCollections = createNewCollections
        self.editAnyCollection = editAnyCollection
        self.deleteAnyCollection = deleteAnyCollection
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        func flag(_ key: Keys, _ upper: Keys) -> Bool {
            (try? c.decode(Bool.self, forKey: key)) ?? (try? c.decode(Bool.self, forKey: upper)) ?? false
        }
        createNewCollections = flag(.createNewCollections, .createNewCollectionsUpper)
        editAnyCollection = flag(.editAnyCollection, .editAnyCollectionUpper)
        deleteAnyCollection = flag(.deleteAnyCollection, .deleteAnyCollectionUpper)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(createNewCollections, forKey: .createNewCollections)
        try c.encode(editAnyCollection, forKey: .editAnyCollection)
        try c.encode(deleteAnyCollection, forKey: .deleteAnyCollection)
    }

    private enum Keys: String, CodingKey {
        case createNewCollections = "createNewCollections", createNewCollectionsUpper = "CreateNewCollections"
        case editAnyCollection = "editAnyCollection", editAnyCollectionUpper = "EditAnyCollection"
        case deleteAnyCollection = "deleteAnyCollection", deleteAnyCollectionUpper = "DeleteAnyCollection"
    }
}

nonisolated extension OrgCollectionPolicy {
    /// The one place sync turns an organization's wire flags into its collection policy.
    /// A missing limit counts as on: deny by default.
    init(_ raw: RawOrganization) {
        self.init(createNewCollections: raw.permissions?.createNewCollections ?? false,
                  editAnyCollection: raw.permissions?.editAnyCollection ?? false,
                  deleteAnyCollection: raw.permissions?.deleteAnyCollection ?? false,
                  limitCollectionCreation: raw.limitCollectionCreation ?? true,
                  limitCollectionDeletion: raw.limitCollectionDeletion ?? true)
    }
}

// MARK: - RawCollection

/// Wire-format model for a Bitwarden collection returned in the sync response.
///
/// `name` is an EncString encrypted with the organization's symmetric key.
/// Decrypted at sync time using the unwrapped org key from `OrgKeyCache`.
///
/// Custom decoding handles both camelCase and PascalCase field names.
nonisolated struct RawCollection: Codable, Equatable {
    let id:             String
    let organizationId: String
    let name:           String  // EncString, encrypted with org key
    /// The user may read items in this collection but not change them (Bitwarden
    /// `CollectionDetailsResponseModel.ReadOnly`). Absent on older servers: false.
    var readOnly:       Bool = false
    /// Passwords of items reached only through this collection stay hidden
    /// (`CollectionDetailsResponseModel.HidePasswords`). Absent on older servers: false.
    var hidePasswords:  Bool = false
    /// The user manages this collection (`CollectionDetailsResponseModel.Manage`).
    /// Absent on older servers: false.
    var manage:         Bool = false

    init(id: String, organizationId: String, name: String, readOnly: Bool = false, hidePasswords: Bool = false,
         manage: Bool = false) {
        self.id             = id
        self.organizationId = organizationId
        self.name           = name
        self.readOnly       = readOnly
        self.hidePasswords  = hidePasswords
        self.manage         = manage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: FlexCollKeys.self)
        id             = try (try? c.decode(String.self, forKey: .id))             ?? c.decode(String.self, forKey: .idUpper)
        organizationId = try (try? c.decode(String.self, forKey: .organizationId)) ?? c.decode(String.self, forKey: .organizationIdUpper)
        name           = try (try? c.decode(String.self, forKey: .name))           ?? c.decode(String.self, forKey: .nameUpper)
        readOnly       = (try? c.decode(Bool.self, forKey: .readOnly))
                      ?? (try? c.decode(Bool.self, forKey: .readOnlyUpper)) ?? false
        hidePasswords  = (try? c.decode(Bool.self, forKey: .hidePasswords))
                      ?? (try? c.decode(Bool.self, forKey: .hidePasswordsUpper)) ?? false
        manage         = (try? c.decode(Bool.self, forKey: .manage))
                      ?? (try? c.decode(Bool.self, forKey: .manageUpper)) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: FlexCollKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(organizationId, forKey: .organizationId)
        try c.encode(name, forKey: .name)
        try c.encode(readOnly, forKey: .readOnly)
        try c.encode(hidePasswords, forKey: .hidePasswords)
        try c.encode(manage, forKey: .manage)
    }

    private enum FlexCollKeys: String, CodingKey {
        case id             = "id",             idUpper             = "Id"
        case organizationId = "organizationId", organizationIdUpper = "OrganizationId"
        case name           = "name",           nameUpper           = "Name"
        case readOnly       = "readOnly",       readOnlyUpper       = "ReadOnly"
        case hidePasswords  = "hidePasswords",  hidePasswordsUpper  = "HidePasswords"
        case manage         = "manage",         manageUpper         = "Manage"
    }
}

nonisolated extension OrgCollection {
    /// The one place sync turns a wire collection into a domain collection, so permission
    /// flags cannot be dropped by a caller that only copies the decrypted name.
    init(_ raw: RawCollection, name: String) {
        self.init(id: raw.id, organizationId: raw.organizationId, name: name,
                  readOnly: raw.readOnly, hidePasswords: raw.hidePasswords, manage: raw.manage)
    }
}

// MARK: - RawProfile

/// The authenticated user's profile data included in the sync response.
///
/// The `privateKey` and the `key` (encUserKey) are both EncStrings that
/// must be decrypted using the user's stretched master key before the vault can
/// be unlocked.
nonisolated struct RawProfile: Codable {
    let id:                  String
    let email:               String
    let name:                String?
    /// The user's symmetric vault key, encrypted under the stretched master key.
    /// EncString (Type-2: AES-256-CBC + HMAC-SHA256).
    let key:                 String
    /// The user's RSA-2048 private key, encrypted under the vault symmetric key.
    /// EncString (Type-2 or Type-4).
    /// Vaultwarden returns this as `"privateKey"` (camelCase) in the sync profile;
    /// the official Bitwarden server uses `"PrivateKey"` (PascalCase). Both are handled.
    let privateKey:          String?
    /// Organizations the user belongs to.
    ///
    /// In both Vaultwarden and the official Bitwarden server the org membership list
    /// is nested **inside** the Profile object — there is no separate top-level
    /// `organizations` key in the sync response. Defaults to `[]` when absent.
    let organizations:       [RawOrganization]
    /// The account's avatar color chosen in the web vault (`#rrggbb`); nil when unset or
    /// not a plain hex color. Shown behind the initials in the account switcher.
    let avatarColor:         String?
    // Note: KDF params are NOT included in the Vaultwarden sync profile response.
    // They are obtained from the preLogin endpoint and stored in the Keychain at login time.

    /// Custom decoding to handle both Bitwarden server (PascalCase) and Vaultwarden (camelCase)
    /// field naming within the Profile object.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: FlexProfileKeys.self)
        id         = try (try? c.decode(String.self,  forKey: .id))  ?? c.decode(String.self,  forKey: .idUpper)
        email      = try (try? c.decode(String.self,  forKey: .email)) ?? c.decode(String.self, forKey: .emailUpper)
        name       = try? (try? c.decode(String.self, forKey: .name)) ?? c.decode(String.self, forKey: .nameUpper)
        key        = try (try? c.decode(String.self,  forKey: .key))  ?? c.decode(String.self,  forKey: .keyUpper)
        privateKey = (try? c.decode(String.self, forKey: .privateKey))
                  ?? (try? c.decode(String.self, forKey: .privateKeyUpper))
        organizations = (try? c.decode([RawOrganization].self, forKey: .organizations))
                     ?? (try? c.decode([RawOrganization].self, forKey: .organizationsUpper))
                     ?? []
        let color = (try? c.decode(String.self, forKey: .avatarColor))
                 ?? (try? c.decode(String.self, forKey: .avatarColorUpper))
        // Only `#rrggbb`: the value is server-supplied and is shown in the UI.
        // (Inline rather than `AccountRegistry.isHexColor`: the extensions compile this file too.)
        avatarColor = color.flatMap { value in
            value.count == 7 && value.first == "#" && value.dropFirst().allSatisfy(\.isHexDigit) ? value.lowercased() : nil
        }
    }

    init(id: String, email: String, name: String?, key: String, privateKey: String?,
         organizations: [RawOrganization] = [], avatarColor: String? = nil) {
        self.avatarColor   = avatarColor
        self.id            = id
        self.email         = email
        self.name          = name
        self.key           = key
        self.privateKey    = privateKey
        self.organizations = organizations
    }

    private enum FlexProfileKeys: String, CodingKey {
        case id = "id", idUpper = "Id"
        case email = "email", emailUpper = "Email"
        case name = "name", nameUpper = "Name"
        case key = "key", keyUpper = "Key"
        case privateKey = "privateKey", privateKeyUpper = "PrivateKey"
        case organizations = "organizations", organizationsUpper = "Organizations"
        case avatarColor = "avatarColor", avatarColorUpper = "AvatarColor"
    }
}

// MARK: - RawPolicy

/// Wire-format organization policy from the sync response (`policies`).
///
/// `data` is a free-form JSON object whose keys depend on `type`; only the settings VaultPass
/// enforces are read, each leniently (a number may arrive as a string, a key may be
/// PascalCase), and a missing or null `data` reads as "no settings".
/// Reference: Bitwarden Server `PolicyResponseModel` and the policy data models in
/// src/Core/AdminConsole/Models/Data/Organizations/Policies.
nonisolated struct RawPolicy: Decodable, Equatable {
    let organizationId: String
    let type: Int
    let enabled: Bool
    let data: RawPolicyData

    init(organizationId: String, type: Int, enabled: Bool, data: RawPolicyData = RawPolicyData()) {
        self.organizationId = organizationId
        self.type = type
        self.enabled = enabled
        self.data = data
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        organizationId = try c.flexible(String.self, "organizationId")
        type = try c.flexible(Int.self, "type")
        enabled = try c.flexible(Bool.self, "enabled")
        data = (try? c.flexible(RawPolicyData.self, "data")) ?? RawPolicyData()
    }
}

/// The policy settings VaultPass reads. Absent keys stay nil.
nonisolated struct RawPolicyData: Decodable, Equatable {
    var defaultType: String?
    var minLength: Int?
    var useUpper: Bool?
    var useLower: Bool?
    var useNumbers: Bool?
    var useSpecial: Bool?
    var minNumbers: Int?
    var minSpecial: Int?
    var minNumberWords: Int?
    var capitalize: Bool?
    var includeNumber: Bool?
    var disableHideEmail: Bool?
    var minutes: Int?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        defaultType = c.lenientString("defaultType")
        minLength = c.lenientInt("minLength")
        useUpper = c.lenientBool("useUpper")
        useLower = c.lenientBool("useLower")
        useNumbers = c.lenientBool("useNumbers")
        useSpecial = c.lenientBool("useSpecial")
        minNumbers = c.lenientInt("minNumbers")
        minSpecial = c.lenientInt("minSpecial")
        minNumberWords = c.lenientInt("minNumberWords")
        capitalize = c.lenientBool("capitalize")
        includeNumber = c.lenientBool("includeNumber")
        disableHideEmail = c.lenientBool("disableHideEmail")
        minutes = c.lenientInt("minutes")
    }
}

/// Any string key, for camelCase / PascalCase fallbacks.
nonisolated private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

nonisolated private extension KeyedDecodingContainer where K == AnyKey {
    static func pascal(_ key: String) -> String { key.prefix(1).uppercased() + key.dropFirst() }

    /// camelCase first, then PascalCase; throws when neither decodes.
    func flexible<T: Decodable>(_ type: T.Type, _ key: String) throws -> T {
        if let value = try? decode(type, forKey: AnyKey(key)) { return value }
        return try decode(type, forKey: AnyKey(Self.pascal(key)))
    }

    func lenientInt(_ key: String) -> Int? {
        for name in [key, Self.pascal(key)] {
            if let value = try? decode(Int.self, forKey: AnyKey(name)) { return value }
            if let text = try? decode(String.self, forKey: AnyKey(name)),
               let value = Int(text.trimmingCharacters(in: .whitespaces)) { return value }
        }
        return nil
    }

    func lenientBool(_ key: String) -> Bool? {
        for name in [key, Self.pascal(key)] {
            if let value = try? decode(Bool.self, forKey: AnyKey(name)) { return value }
            if let text = try? decode(String.self, forKey: AnyKey(name)) {
                switch text.lowercased() {
                case "true": return true
                case "false": return false
                default: continue
                }
            }
        }
        return nil
    }

    func lenientString(_ key: String) -> String? {
        for name in [key, Self.pascal(key)] {
            if let value = try? decode(String.self, forKey: AnyKey(name)) { return value }
        }
        return nil
    }
}
