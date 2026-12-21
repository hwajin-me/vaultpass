import Foundation

/// How a saved website relates to the page asking for a login.
nonisolated struct LoginURIMatch: Equatable, Hashable, Sendable {
    nonisolated enum Closeness: Int, Comparable, Sendable {
        /// Another subdomain of the same base domain (`mail.example.com` for `shop.example.com`).
        /// Offered, never chosen or filled without the user picking it.
        case sibling = 0
        /// The saved host is a parent of the requested one (`example.com` for `shop.example.com`).
        case parent = 1
        /// Same host (or, for exact/starts-with rules and app links, the rule matched as written).
        case exactHost = 2

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let closeness: Closeness
    /// Labels between the saved and requested host: 0 for the same host, 1 for a direct parent.
    let distance: Int
    /// The saved host, in canonical (lower-case Unicode) form; nil for app identifiers.
    let savedHost: String?
}

/// Orders the logins offered for one request. Pure: no storage, no isolation.
///
/// Default order (`LoginOrder.bestMatch`): user priority (highest first) → closeness (same
/// host; saved parent host, nearest first; sibling subdomain) → favorite → most recently
/// used → name. The other `LoginOrder` settings move their key right after priority. In every
/// order a sibling-subdomain login still needs an explicit choice (`isAutoSelectable`).
nonisolated enum LoginMatchRanking {
    /// Default name of the optional custom field holding a whole number; higher is preferred.
    static let defaultPriorityFieldName = FieldIntegrationSettings.Feature.priority.defaultName
    static let priorityRange = -99...99

    nonisolated struct Reason: Equatable, Sendable {
        /// The user's priority for this item; 0 when not set.
        let priority: Int
        /// Nil when the item was included for another reason (a passkey or the chosen record).
        let match: LoginURIMatch?
        let isFavorite: Bool
        let lastUsed: Date?
        /// The requested host, canonical, for deciding whether to show `savedHost`.
        let requestedHost: String?
        /// Found by a search, but not saved for this site or app.
        var isUnmatched = false

        /// A login a search found that is not saved for the request.
        static let unmatched = Reason(priority: 0, match: nil, isFavorite: false, lastUsed: nil, requestedHost: nil,
                                      isUnmatched: true)

        /// False for a sibling subdomain or an unmatched login: show it, but never pick or fill
        /// it automatically.
        var isAutoSelectable: Bool { !isUnmatched && (match.map { $0.closeness != .sibling } ?? true) }

        /// The saved host to show next to the login, when it is not the page's own host.
        var displayedSavedHost: String? {
            guard let host = match?.savedHost, host != requestedHost else { return nil }
            return host
        }
    }

    nonisolated struct Ranked: Identifiable, Sendable {
        let item: VaultItem
        let reason: Reason
        var id: String { item.id }
    }

    /// The user's priority for an item, read from the first field among `fieldNames` holding
    /// a whole number. Values are clamped to `priorityRange`.
    static func priority(of item: VaultItem, fieldNames: [String] = [defaultPriorityFieldName]) -> Int {
        priorityField(in: item.metadataFields, fieldNames: fieldNames)?.priority ?? 0
    }

    /// The field `priority(of:)` reads and its clamped value, so a view that presents the
    /// priority itself can leave exactly that field out of the custom field list.
    static func priorityField(in fields: [CustomField],
                              fieldNames: [String] = [defaultPriorityFieldName]) -> (index: Int, priority: Int)? {
        for name in fieldNames {
            guard let index = fields.firstIndex(where: { $0.name == name && $0.type == .text }),
                  let value = fields[index].value.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) else { continue }
            return (index, min(max(value, priorityRange.lowerBound), priorityRange.upperBound))
        }
        return nil
    }

    /// The closest URI of a login for any of the requested services, or nil if none matches.
    static func bestMatch(for item: VaultItem, services: [String],
                          suffixes: PublicSuffixList = .shared) -> LoginURIMatch? {
        guard case .login(let login) = item.content else { return nil }
        var best: LoginURIMatch?
        for uri in login.uris {
            for service in services {
                guard let match = uri.match(service: service, suffixes: suffixes) else { continue }
                if best.map({ isCloser(match, than: $0) }) ?? true { best = match }
            }
        }
        return best
    }

    /// Ranks `items` for a request. Items with no matching URI are kept (the caller decided
    /// they belong, e.g. by passkey) and placed after matched ones of equal priority.
    static func rank(_ items: [VaultItem], services: [String], order: LoginOrder = .bestMatch,
                     lastUsed: [String: Date] = [:],
                     priorityFieldNames: [String] = [defaultPriorityFieldName],
                     suffixes: PublicSuffixList = .shared,
                     listingMatches: [String: LoginURIMatch] = [:]) -> [Ranked] {
        let requestedHost = services.lazy.compactMap { host(of: $0) }.first
        return items.map { item in
            Ranked(item: item, reason: Reason(priority: priority(of: item, fieldNames: priorityFieldNames),
                                              match: listingMatches[item.id] ?? bestMatch(for: item, services: services, suffixes: suffixes),
                                              isFavorite: item.isFavorite, lastUsed: lastUsed[item.id],
                                              requestedHost: requestedHost))
        }
        .sorted { precedes($0, $1, order: order) }
    }

    /// `ASCredentialIdentity.rank` for an item: priority first, then favorite (except in name
    /// order, where favorites are not preferred). The system compares ranks only between
    /// identities of the same service, so closeness and recent use are left to the picker,
    /// which sees the actual page.
    static func identityRank(for item: VaultItem, order: LoginOrder = .bestMatch,
                             priorityFieldNames: [String] = [defaultPriorityFieldName]) -> Int {
        let favorite = order != .name && item.isFavorite ? 1 : 0
        return priority(of: item, fieldNames: priorityFieldNames) * 2 + favorite
    }

    private nonisolated enum Key { case closeness, favorite, recent, name }

    static func precedes(_ lhs: Ranked, _ rhs: Ranked, order: LoginOrder = .bestMatch) -> Bool {
        if lhs.reason.priority != rhs.reason.priority { return lhs.reason.priority > rhs.reason.priority }
        let keys: [Key]
        switch order {
        case .bestMatch: keys = [.closeness, .favorite, .recent, .name]
        case .favoritesFirst: keys = [.favorite, .closeness, .recent, .name]
        case .recentlyUsed: keys = [.recent, .closeness, .favorite, .name]
        case .name: keys = [.name, .closeness, .favorite, .recent]
        }
        for key in keys {
            if let result = compare(lhs, rhs, by: key) { return result }
        }
        return lhs.item.id < rhs.item.id
    }

    /// True/false when `key` decides the order, nil on a tie.
    private static func compare(_ lhs: Ranked, _ rhs: Ranked, by key: Key) -> Bool? {
        let a = lhs.reason, b = rhs.reason
        switch key {
        case .closeness:
            switch (a.match, b.match) {
            case let (x?, y?) where x.closeness != y.closeness || x.distance != y.distance: return isCloser(x, than: y)
            case (.some, .none): return true
            case (.none, .some): return false
            default: return nil
            }
        case .favorite:
            return a.isFavorite != b.isFavorite ? a.isFavorite : nil
        case .recent:
            switch (a.lastUsed, b.lastUsed) {
            case let (x?, y?) where x != y: return x > y
            case (.some, .none): return true
            case (.none, .some): return false
            default: return nil
            }
        case .name:
            let names = lhs.item.name.localizedStandardCompare(rhs.item.name)
            return names == .orderedSame ? nil : names == .orderedAscending
        }
    }

    private static func isCloser(_ lhs: LoginURIMatch, than rhs: LoginURIMatch) -> Bool {
        if lhs.closeness != rhs.closeness { return lhs.closeness > rhs.closeness }
        return lhs.distance < rhs.distance
    }

    private static func host(of service: String) -> String? {
        guard let host = URLComponents(string: service.contains("://") ? service : "https://" + service)?.host else { return nil }
        return PublicSuffixList.canonicalHost(host)
    }
}
