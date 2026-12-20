import Foundation

/// A non-secret place where a search term was found. Its `displayName` may be shown to the
/// user ("Matched in Notes"); a concealed field is never reported by name.
nonisolated enum VaultSearchField: Hashable, Sendable {
    case name
    case username
    case email
    case websiteHost
    case website
    case notes
    /// A visible custom field, by its user-visible label (template label or field name).
    case customField(String)
    case cardholderName
    case cardBrand
    case cardNumberEnding
    case cardExpiry
    case phone
    /// Any other identity field, by its label ("Address", "Company", …).
    case identity(String)
    case sshFingerprint
    case sshComment
    case passkeySite
    case passkeyUser
    case folder
    case collection
    case organization
    case attachment
    case itemType
    case label
    case signInWith
    case created
    case modified

    var displayName: String {
        switch self {
        case .name: "Name"
        case .username: "Username"
        case .email: "Email"
        case .websiteHost, .website: "Website"
        case .notes: "Notes"
        case .customField(let label), .identity(let label): label
        case .cardholderName: "Cardholder Name"
        case .cardBrand: "Brand"
        case .cardNumberEnding: "Card Number"
        case .cardExpiry: "Expiration"
        case .phone: "Phone"
        case .sshFingerprint: "Fingerprint"
        case .sshComment: "Public Key Comment"
        case .passkeySite, .passkeyUser: "Passkey"
        case .folder: "Folder"
        case .collection: "Collection"
        case .organization: "Organization"
        case .attachment: "Attachments"
        case .itemType: "Item Type"
        case .label: "Labels"
        case .signInWith: "Sign in with"
        case .created: "Date Created"
        case .modified: "Date Modified"
        }
    }

    /// Ranking tier when matched anywhere but the start of the name (tier 0):
    /// 1 word start, 2 name infix, 3 username, email or host, 4 other fields, 5 concealed.
    var tier: Int {
        switch self {
        case .name: 2
        case .username, .email, .websiteHost: 3
        default: 4
        }
    }

    /// Fields searched by `user:`.
    var isUser: Bool {
        switch self {
        case .username, .email, .passkeyUser: true
        default: false
        }
    }

    /// Fields searched by `url:`.
    var isWebsite: Bool {
        switch self {
        case .websiteHost, .website: true
        default: false
        }
    }
}

/// Why an item is in the results, for a "Matched in …" line under the row.
nonisolated struct VaultSearchMatch: Equatable, Sendable {
    /// The non-secret field of the weakest-matching term; nil when only a hidden field matched.
    let field: VaultSearchField?
    /// True when a term matched only in a password, hidden field or other concealed value.
    /// The value and the field's name are never reported.
    let inHiddenField: Bool

    /// Nil when everything matched in the item name, which needs no explanation.
    var summary: String? {
        if inHiddenField { return "Matched in a hidden field" }
        guard let field, field != .name else { return nil }
        return "Matched in \(field.displayName)"
    }
}

/// Ranked results: `items` in display order, `matches` keyed by item ID.
nonisolated struct VaultSearchResults: Equatable, Sendable {
    let items: [VaultItem]
    let matches: [String: VaultSearchMatch]

    init(items: [VaultItem], matches: [String: VaultSearchMatch] = [:]) {
        self.items = items
        self.matches = matches
    }

    static let empty = VaultSearchResults(items: [])
}

/// Owned by a single vault actor. No persisted search terms, concealed matches or global state.
/// A small array bounds both negative lookups and the cost of comparing parsed queries.
nonisolated struct VaultSearchCache: Sendable {
    private nonisolated struct Entry: Sendable {
        let query: VaultSearchQuery
        let scope: SidebarSelection
        let results: VaultSearchResults
        var pending: [String: VaultItem] = [:]
    }
    private var entries: [Entry] = []
    private var rowCount = 0
    private(set) var generation: UInt64 = 0
    var count: Int { entries.count }

    /// Discard affected hits immediately. Recheck potential new hits only if this query
    /// is used again. A burst of writes to one item occupies a single pending slot.
    mutating func changed(_ changes: [(id: String, item: VaultItem?)], index: VaultSearchIndex) {
        guard !changes.isEmpty else { return }
        generation &+= 1
        guard !entries.isEmpty else { return }
        guard changes.count <= 32, !changes.contains(where: { index.isSignInTarget($0.id) }) else {
            removeAll()
            return
        }
        for i in entries.indices.reversed() {
            if changes.contains(where: { entries[i].results.matches[$0.id] != nil }) {
                rowCount -= entries.remove(at: i).results.items.count
                continue
            }
            for change in changes { entries[i].pending[change.id] = change.item }
            if entries[i].pending.count > 32 { rowCount -= entries.remove(at: i).results.items.count }
        }
    }

    mutating func lookup(_ query: VaultSearchQuery, in scope: SidebarSelection,
                         index: VaultSearchIndex? = nil) -> VaultSearchResults? {
        guard let position = entries.lastIndex(where: { $0.scope == scope && $0.query == query }) else { return nil }
        if !entries[position].pending.isEmpty {
            let candidates = Array(entries[position].pending.values)
            guard let index, (try? index.search(query, in: candidates).items.isEmpty) == true else {
                rowCount -= entries.remove(at: position).results.items.count
                return nil
            }
            entries[position].pending.removeAll()
        }
        if position != entries.count - 1 {
            let entry = entries.remove(at: position)
            entries.append(entry)
        }
        return entries.last?.results
    }

    mutating func insert(_ results: VaultSearchResults, for query: VaultSearchQuery,
                         in scope: SidebarSelection, generation: UInt64) {
        let size = results.items.count
        guard self.generation == generation, !query.isEmpty, size <= 12_000,
              query.filters.count <= 32, query.terms.count <= 32,
              query.terms.allSatisfy({ $0.text.bytes.count <= 256 }),
              query.filters.allSatisfy({ filter in
                  switch filter {
                  case .type(let n), .folder(let n), .url(let n), .user(let n), .tag(let n): n.bytes.count <= 256
                  case .has, .flag: true
                  }
              }), lookup(query, in: scope) == nil else { return }
        while entries.count >= 8 || rowCount + size > 12_000 {
            rowCount -= entries.removeFirst().results.items.count
        }
        entries.append(Entry(query: query, scope: scope, results: results))
        rowCount += size
    }

    mutating func removeAll() {
        generation &+= 1
        entries.removeAll()
        rowCount = 0
    }
}
