import Foundation

// MARK: - OrgRole

/// The user's membership role within a Bitwarden organization.
/// Derived from the `type` integer in `RawOrganization`.
///
/// Bitwarden API integers: 0=Owner, 1=Admin, 2=User, 3=Manager, 4=Custom.
///
/// The role alone does not decide collection management: see `Organization.canEdit(_:)`.
nonisolated enum OrgRole: Int, Equatable, Hashable {
    case owner   = 0
    case admin   = 1
    case user    = 2
    case manager = 3
    case custom  = 4
}

// MARK: - Collection policy

/// The organization-wide collection rules sync reports for this member
/// (Bitwarden `ProfileOrganizationResponseModel`: `permissions.createNewCollections`,
/// `permissions.editAnyCollection`, `permissions.deleteAnyCollection`,
/// `limitCollectionCreation`, `limitCollectionDeletion`).
///
/// Every default is the restrictive one: a server that leaves a flag out grants nothing
/// beyond what the role and the per-collection `manage` flag already grant. The server
/// enforces all of this again; the client only avoids offering what would be refused.
nonisolated struct OrgCollectionPolicy: Equatable, Hashable, Sendable {
    /// Custom-role grant: may create collections even when creation is limited.
    var createNewCollections = false
    /// Custom-role grant: may rename (and reassign) every collection in the organization.
    var editAnyCollection = false
    /// Custom-role grant: may delete every collection in the organization.
    var deleteAnyCollection = false
    /// Only owners, admins and members with `createNewCollections` may create collections.
    var limitCollectionCreation = true
    /// Members who manage a collection may not delete it; only owners, admins and members
    /// with `deleteAnyCollection` may.
    var limitCollectionDeletion = true

    static let restrictive = OrgCollectionPolicy()
}

// MARK: - Organization

/// A Bitwarden organization the user belongs to.
/// Produced by `SyncRepositoryImpl` from `RawOrganization`.
/// Value type — safe to pass across layers without defensive copying.
///
/// Collection permissions follow Bitwarden's client rules (`Organization.canEditAnyCollection`,
/// `CollectionView.canEdit` / `canDelete` in bitwarden/clients): owners and admins manage every
/// collection; managers, users and custom members manage a collection only where it is
/// assigned to them with `manage`, unless a custom grant covers the whole organization.
/// A manager role is no longer an organization-wide grant (Bitwarden flexible collections).
nonisolated struct Organization: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let role: OrgRole
    var collectionPolicy: OrgCollectionPolicy = .restrictive

    /// Owner or admin: Bitwarden's `Organization.isAdmin`.
    var isAdmin: Bool { role == .owner || role == .admin }

    var canEditAnyCollection: Bool { isAdmin || collectionPolicy.editAnyCollection }
    var canDeleteAnyCollection: Bool { isAdmin || collectionPolicy.deleteAnyCollection }

    /// Whether "New Collection" may be offered in this organization.
    var canCreateCollections: Bool {
        !collectionPolicy.limitCollectionCreation || isAdmin || collectionPolicy.createNewCollections
    }

    /// Whether `collection` may be renamed. A collection of another organization never may.
    func canEdit(_ collection: OrgCollection) -> Bool {
        collection.organizationId == id && (canEditAnyCollection || collection.manage)
    }

    /// Whether `collection` may be deleted. Managing a collection is enough only while the
    /// organization does not limit deletion to admins.
    func canDelete(_ collection: OrgCollection) -> Bool {
        guard collection.organizationId == id else { return false }
        let mayDeleteManaged = !collectionPolicy.limitCollectionDeletion || isAdmin
        return canDeleteAnyCollection || (mayDeleteManaged && collection.manage)
    }
}

/// These operations require the server's onboarding or owner confirmation flow.
enum OrganizationWebAction {
    case create
    case edit(Organization)
    case delete(Organization)

    func url(_ base: URL?) -> URL? {
        guard let base, var parts = URLComponents(url: base, resolvingAgainstBaseURL: false),
              ["https", "http"].contains(parts.scheme?.lowercased()), parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil else { return nil }
        parts.query = nil
        switch self {
        case .create:
            parts.fragment = "/create-organization"
        case .edit(let org), .delete(let org):
            guard org.role == .owner, UUID(uuidString: org.id) != nil else { return nil }
            parts.fragment = "/organizations/\(org.id)/settings/account"
        }
        return parts.url
    }
}
