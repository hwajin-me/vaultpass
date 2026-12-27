import Foundation

/// The app's per-session lookup for Safari requests, built once per vault state (off the main
/// actor, inside `SafariFillSession`) instead of scanning and URI-matching every item on every
/// request. It holds no item content: positions, site keys and flags only. Items are read
/// from the vault's own array (the one the fingerprint was taken from) for each request.
///
/// Logins are keyed by the registrable domain of each web URI (the exact host when the Public
/// Suffix List has no answer). `LoginURI.match` only ever matches a web page whose host is the
/// saved host or shares its registrable domain, so the key gives a superset of the matches;
/// the full eligibility check still runs on that small set. A page also looks up the keys of
/// its site's equivalent domains (`EquivalentDomains`), and every login with a regular
/// expression URI, which no site key can describe. App links, mobile-app identifiers and
/// "never" rules cannot match a web page and are not indexed.
///
/// Parsing addresses is the expensive part, so a new index takes over what the previous one
/// worked out for every item whose addresses, code and link are unchanged.
nonisolated struct SafariItemIndex: Sendable {
    /// What one item contributes, with the hash of everything it was derived from.
    nonisolated struct Entry: Sendable {
        let signature: Int
        let sites: [String]
        let hasCode: Bool
        let isLinked: Bool
        /// Has a regular-expression URI, which may match any page.
        let hasPattern: Bool
    }

    let fingerprint: Int
    let positions: [String: Int]
    let logins: [String: [Int]]
    let cards: [Int]
    let identities: [Int]
    /// Logins whose one-time-code seed parses; read when the index is built, never per row.
    let withCode: Set<Int>
    /// Logins with a regular-expression URI, in vault order: candidates for every page.
    let patternLogins: [Int]
    /// The account's equivalent domains when the index was built; part of `SafariFillSession`'s
    /// index settings, so a change rebuilds the index and drops cached listings.
    let equivalentDomains: EquivalentDomains
    /// Items with a "Sign in with" link; their chains are read from the vault when listed.
    let linked: Set<String>
    let entries: [String: Entry]
    /// Items whose addresses had to be parsed for this index (all of them without `previous`).
    let parsedCount: Int

    init(items: [VaultItem], fingerprint: Int, previous: SafariItemIndex? = nil, suffixes: PublicSuffixList = .shared,
         equivalentDomains: EquivalentDomains = URIMatchEnvironment.shared.equivalentDomains) {
        self.fingerprint = fingerprint
        self.equivalentDomains = equivalentDomains
        var patternLogins: [Int] = []
        var positions: [String: Int] = [:]
        var logins: [String: [Int]] = [:]
        var cards: [Int] = []
        var identities: [Int] = []
        var withCode: Set<Int> = []
        var linked: Set<String> = []
        var entries: [String: Entry] = [:]
        var siteOfHost: [String: String] = [:]
        var parsedCount = 0
        positions.reserveCapacity(items.count)
        entries.reserveCapacity(items.count)
        for (index, item) in items.enumerated() where item.isInActiveVault {
            guard positions[item.id] == nil else { continue }
            positions[item.id] = index
            let signature = Self.signature(item)
            let entry: Entry
            if let known = previous?.entries[item.id], known.signature == signature {
                entry = known
            } else {
                entry = Self.entry(item, signature: signature, siteOfHost: &siteOfHost, suffixes: suffixes)
                parsedCount += 1
            }
            entries[item.id] = entry
            switch item.content {
            case .login:
                for site in entry.sites { logins[site, default: []].append(index) }
                if entry.hasPattern { patternLogins.append(index) }
                if entry.hasCode { withCode.insert(index) }
            case .card: cards.append(index)
            case .identity: identities.append(index)
            default: break
            }
            if entry.isLinked { linked.insert(item.id) }
        }
        self.positions = positions; self.logins = logins; self.cards = cards
        self.identities = identities; self.withCode = withCode; self.linked = linked
        self.entries = entries; self.parsedCount = parsedCount; self.patternLogins = patternLogins
    }

    private static func entry(_ item: VaultItem, signature: Int, siteOfHost: inout [String: String],
                              suffixes: PublicSuffixList) -> Entry {
        var sites: [String] = []
        var hasCode = false
        var hasPattern = false
        if case .login(let login) = item.content {
            for uri in login.uris {
                if uri.matchType == .regularExpression { hasPattern = true }
                guard let host = webHost(uri) else { continue }
                let site: String
                if let known = siteOfHost[host] { site = known } else {
                    site = Self.site(host, suffixes: suffixes)
                    siteOfHost[host] = site
                }
                if !sites.contains(site) { sites.append(site) }
            }
            hasCode = SafariFillProjection.hasCode(login)
        }
        // Most items have no custom fields: skip parsing metadata for them.
        let isLinked = !item.metadataFields.isEmpty && item.itemMetadata.signInWith != nil
        return Entry(signature: signature, sites: sites, hasCode: hasCode, isLinked: isLinked, hasPattern: hasPattern)
    }

    /// Covers every input of `entry`, so an edit that leaves the revision date alone is seen too.
    private static func signature(_ item: VaultItem) -> Int {
        var hasher = Hasher()
        if case .login(let login) = item.content {
            for uri in login.uris { hasher.combine(uri.uri); hasher.combine(uri.matchType) }
            hasher.combine(login.hasUsableOneTimeCode)
        }
        for field in item.metadataFields { hasher.combine(field.name); hasher.combine(field.value) }
        return hasher.finalize()
    }

    /// The repository revision covers edits that preserve the server timestamp. Without
    /// that counter compare complete values, since a cached listing also holds the items.
    static func fingerprint(_ items: [VaultItem], settings: [String] = [], revision: UInt64? = nil) -> Int {
        var hasher = Hasher()
        hasher.combine(settings)
        hasher.combine(revision)
        if revision == nil { hasher.combine(items) }
        return hasher.finalize()
    }

    /// The canonical host of a saved URI that can match web pages, or nil. May also answer for
    /// an address `LoginURI.match` refuses later; it never misses one that matches.
    static func webHost(_ uri: LoginURI) -> String? {
        guard uri.matchType != .never, uri.matchType != .regularExpression else { return nil }
        if let host = plainHost(uri.uri) { return host }
        guard LoginLink.classify(uri.uri) == .web,
              let parts = URLComponents(string: uri.uri.contains("://") ? uri.uri : "https://" + uri.uri),
              let raw = parts.host?.lowercased() else { return nil }
        return PublicSuffixList.canonicalHost(raw)
    }

    /// The host of an ordinary lower-case `http(s)://host[:port][/…]` address, without building
    /// a URL. Nil for anything else (user info, upper case, punycode, IPv6, trailing dot…),
    /// which the full parser then handles.
    static func plainHost(_ address: String) -> String? {
        let start: String.Index
        if address.hasPrefix("https://") { start = address.index(address.startIndex, offsetBy: 8) }
        else if address.hasPrefix("http://") { start = address.index(address.startIndex, offsetBy: 7) }
        else { return nil }
        let rest = address.utf8[start...]
        var end = rest.startIndex
        var hyphens = 0
        scan: while end != rest.endIndex {
            switch rest[end] {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."): hyphens = 0
            case UInt8(ascii: "-"):
                hyphens += 1
                if hyphens > 1 { return nil }   // Possibly an "xn--" label.
            case UInt8(ascii: "/"), UInt8(ascii: "?"), UInt8(ascii: "#"), UInt8(ascii: ":"): break scan
            default: return nil
            }
            end = rest.index(after: end)
        }
        guard end != rest.startIndex, rest.first != UInt8(ascii: "."), rest[rest.index(before: end)] != UInt8(ascii: ".") else { return nil }
        if end != rest.endIndex, rest[end] == UInt8(ascii: ":") {
            // Digits only up to the path: "host:word@other" is user info, not a port.
            var port = rest.index(after: end)
            while port != rest.endIndex, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(rest[port]) { port = rest.index(after: port) }
            guard port == rest.endIndex || [UInt8(ascii: "/"), UInt8(ascii: "?"), UInt8(ascii: "#")].contains(rest[port]) else { return nil }
        }
        return String(address[start..<end])
    }

    static func site(_ host: String, suffixes: PublicSuffixList = .shared) -> String {
        suffixes.registrableDomain(for: host) ?? host
    }

    /// The site key of a page origin, or nil when it names no host.
    static func site(ofOrigin origin: String, suffixes: PublicSuffixList = .shared) -> String? {
        guard let raw = URLComponents(string: origin)?.host?.lowercased(),
              let host = PublicSuffixList.canonicalHost(raw) else { return nil }
        return site(host, suffixes: suffixes)
    }

    /// Items worth the full eligibility check for this request, in vault order. `items` must
    /// be the array this index's fingerprint was taken from.
    func candidates(for request: SafariFillRequest, in items: [VaultItem], suffixes: PublicSuffixList = .shared) -> [VaultItem] {
        let positions: [Int]
        switch request.kind {
        case "login": return logins(forOrigin: request.origin, in: items, suffixes: suffixes)
        case "otp":
            positions = loginPositions(forOrigin: request.origin, suffixes: suffixes).filter(withCode.contains)
        case "card": positions = cards
        default: positions = identities
        }
        return positions.compactMap { $0 < items.count ? items[$0] : nil }
    }

    func logins(forOrigin origin: String, in items: [VaultItem], suffixes: PublicSuffixList = .shared) -> [VaultItem] {
        loginPositions(forOrigin: origin, suffixes: suffixes).compactMap { $0 < items.count ? items[$0] : nil }
    }

    /// The page's site, its equivalent domains' sites and every pattern login, in vault order.
    private func loginPositions(forOrigin origin: String, suffixes: PublicSuffixList) -> [Int] {
        guard let site = Self.site(ofOrigin: origin, suffixes: suffixes) else { return [] }
        let direct = logins[site] ?? []
        let equivalents = equivalentDomains.equivalents(of: site)
        guard !equivalents.isEmpty || !patternLogins.isEmpty else { return direct }
        var found = Set(direct)
        for domain in equivalents { found.formUnion(logins[Self.site(domain, suffixes: suffixes)] ?? []) }
        found.formUnion(patternLogins)
        return found.sorted()
    }

    func item(_ id: String?, in items: [VaultItem]) -> VaultItem? {
        guard let id, let position = positions[id], position < items.count, items[position].id == id else { return nil }
        return items[position]
    }
}
