import Foundation

/// Extension sessions are independent from the application's unlocked vault.
enum CredentialSessionPolicy {
    static let timeout: TimeInterval = 60
}

/// Which logins an extension unlock decrypts for its list. The provider only ever shows logins
/// matching the request, so with 5,000 items only the URIs are decrypted for every login and
/// everything else (name, username, passkeys, one-time-code key) only for the candidates.
nonisolated struct CredentialListScope: Sendable, Equatable {
    /// Request addresses; a login is a candidate when one of its URIs matches one of them.
    var services: [String] = []
    /// Logins holding a passkey for this relying party are candidates too.
    var passkeyRelyingParty: String? = nil
    /// Decrypt one-time-code keys (only the code picker needs them).
    var oneTimeCodes = false
    /// Every login: required for passkey registration, whose exclusion list must be complete.
    var includesAll = false
    /// Also lists the other logins with only their name, username and addresses, so the picker's
    /// search finds a login saved without this site or app. Their passwords are decrypted only
    /// when the user picks one and confirms; the code picker validates seeds without retaining them in the list.
    var listsOthers = false
    /// Also keeps the vault's cards and identities, still encrypted, for `formItems()` (Safari's
    /// in-field menu on iPhone and iPad). Nothing of them is decrypted by the listing.
    var formItems = false

    static let all = CredentialListScope(includesAll: true)
}

/// The picker accesses only an offline unlock use case, never a network repository.
protocol CredentialVault {
    func unlock(password: Data, scope: CredentialListScope) async throws -> [VaultItem]
    func unlockWithBiometrics(scope: CredentialListScope) async throws -> [VaultItem]
    /// Opens the vault with the app's grant (`SilentAutoFill`), without a prompt, when the user
    /// allowed every one of `kinds`. Throws otherwise, and while VaultPass is locked.
    func unlockWithoutVerification(kinds: Set<SilentAutoFill.Kind>, scope: CredentialListScope) async throws -> [VaultItem]
    var hasPartialVault: Bool { get }
    /// The local account ID of the unlocked vault, for vault-context ranking; nil when locked.
    var unlockedAccountID: String? { get }
    func credential(record: String) async throws -> LoginContent
    /// The cards and identities kept by a listing with `formItems`, decrypted now and whole:
    /// callers use them for one answer and keep nothing.
    func formItems() async throws -> [VaultItem]
    /// Rechecks the unlocked session (account, revocation, expiry) without decrypting
    /// any item, so one damaged record cannot lock out every other one. Locks on failure.
    func validate() async throws
    func lock() async
}

extension CredentialVault {
    var unlockedAccountID: String? { nil }
    /// The app's search history, shared with AutoFill while unlocked and opted in; nil otherwise.
    var history: (any ActivityHistoryRepository)? { nil }
    func unlock(password: Data) async throws -> [VaultItem] { try await unlock(password: password, scope: .all) }
    func unlockWithBiometrics() async throws -> [VaultItem] { try await unlockWithBiometrics(scope: .all) }
    func unlockWithoutVerification(kinds: Set<SilentAutoFill.Kind>) async throws -> [VaultItem] {
        try await unlockWithoutVerification(kinds: kinds, scope: .all)
    }
    /// Fixtures never hold a grant: they always ask.
    func unlockWithoutVerification(kinds: Set<SilentAutoFill.Kind>, scope: CredentialListScope) async throws -> [VaultItem] {
        throw CredentialVaultVerificationRequired()
    }
}

/// `unlockWithoutVerification` found no grant for the request; the caller asks instead.
nonisolated struct CredentialVaultVerificationRequired: Error, Equatable {}

extension LoginURI {
    /// Use only with an application identifier supplied by the operating system.
    nonisolated func matches(applicationIdentifier: String) -> Bool {
        guard matchType != .never, LoginLink.classify(uri) == .mobileApp,
              let separator = uri.range(of: "://"), !applicationIdentifier.isEmpty else { return false }
        return String(uri[separator.upperBound...]) == applicationIdentifier
    }

    /// Match parsed hosts rather than suffixes, preventing example.com.evil.test
    /// from receiving example.com credentials.
    nonisolated func matches(service: String, suffixes: PublicSuffixList = .shared,
                             equivalentDomains: EquivalentDomains = URIMatchEnvironment.shared.equivalentDomains,
                             patterns: URIPatternMatcher = .shared) -> Bool {
        match(service: service, suffixes: suffixes, equivalentDomains: equivalentDomains, patterns: patterns) != nil
    }

    /// How this saved URI matches a requested service, or nil when it does not.
    ///
    /// - Security goal: credentials reach only the site they were saved for, under the URI's
    ///   own rule. "Base domain" (Bitwarden's default, `.domain` or no rule) compares the
    ///   registrable domain from the Public Suffix List, so `a.example.co.kr` matches
    ///   `b.example.co.kr` but never `other.co.kr`, and `alice.github.io` never `bob.github.io`.
    ///   When the list is unavailable, or the host is an IP address or a single label, base
    ///   domain falls back to the exact host. Base domain also matches the account's
    ///   equivalent domains (`EquivalentDomains`), ranked as a sibling. `.host` needs the same
    ///   host and port; `.exact` and `.startsWith` compare the whole URL; `.regularExpression`
    ///   searches the requested web address with a bounded pattern (`URIPatternMatcher`),
    ///   ranked as a sibling; `.never` never matches.
    /// - A saved `https://` URI never matches an `http://` page, and ports must agree.
    nonisolated func match(service: String, suffixes: PublicSuffixList = .shared,
                           equivalentDomains: EquivalentDomains = URIMatchEnvironment.shared.equivalentDomains,
                           patterns: URIPatternMatcher = .shared) -> LoginURIMatch? {
        guard matchType != .never else { return nil }
        // A pattern is not an address: it must not go through the address checks below.
        if matchType == .regularExpression { return patternMatch(service: service, patterns: patterns) }
        let kind = LoginLink.classify(uri)
        guard kind != .rejected else { return nil }
        if kind == .deepLink {
            // Server addresses (ssh, smb, vnc…) are launch links only: never AutoFill or Safari.
            guard !LoginLink.isNetworkAddress(uri) else { return nil }
            // An app link identifies the app by scheme and host; its path is only a destination.
            guard LoginLink.classify(service) == .deepLink,
                  let saved = URLComponents(string: uri), let requested = URLComponents(string: service),
                  saved.scheme?.lowercased() == requested.scheme?.lowercased(),
                  (saved.host ?? "").lowercased() == (requested.host ?? "").lowercased() else { return nil }
            return LoginURIMatch(closeness: .exactHost, distance: 0, savedHost: saved.host?.lowercased())
        }
        if kind == .mobileApp {
            return LoginLink.classify(service) == kind && AutoFillApp.matches(saved: uri, requested: service)
                ? LoginURIMatch(closeness: .exactHost, distance: 0, savedHost: nil) : nil
        }
        guard LoginLink.classify(service) == .web else { return nil }
        func normalized(_ value: String) -> URL? {
            guard var parts = URLComponents(string: LoginLink.webAddress(value)) else { return nil }
            parts.scheme = parts.scheme?.lowercased()
            parts.host = parts.host?.lowercased()
            // Path slashes are significant for exact and starts-with rules (`/admin/` must not
            // match `/administrator`); only an empty path equals "/".
            if parts.path.isEmpty { parts.path = "/" }
            return parts.url
        }
        guard let saved = normalized(uri), let requested = normalized(service),
              let savedRaw = saved.host, let requestedRaw = requested.host,
              let savedHost = PublicSuffixList.canonicalHost(savedRaw),
              let requestedHost = PublicSuffixList.canonicalHost(requestedRaw),
              saved.user == nil, requested.user == nil else { return nil }
        let explicitHTTPS = uri.lowercased().hasPrefix("https://")
        if explicitHTTPS && requested.scheme != "https" { return nil }
        func port(_ url: URL) -> Int? { url.port ?? (url.scheme == "https" ? 443 : url.scheme == "http" ? 80 : nil) }
        let sameHost = LoginURIMatch(closeness: .exactHost, distance: 0, savedHost: savedHost)
        // Without a port in either address, the scheme's default port does not tell them apart:
        // a login saved as http:// (common after imports) matches the site's https:// page, as
        // in Bitwarden. The reverse stays refused above (a saved https:// never fills http://).
        func savedPort(_ saved: URL) -> Int? {
            if let explicit = saved.port { return explicit }
            if !LoginLink.hasSchemePrefix(uri) { return requested.scheme == "http" ? 80 : 443 }
            if requested.port == nil { return port(requested) }
            return port(saved)
        }

        switch matchType ?? .domain {
        case .host:
            let savedPort = savedPort(saved)
            return savedHost == requestedHost && savedPort == port(requested) ? sameHost : nil
        case .domain:
            let savedPort = savedPort(saved)
            guard savedPort == port(requested) else { return nil }
            if savedHost == requestedHost { return sameHost }
            // Never across a public suffix: both hosts must have the same registrable domain.
            guard let base = suffixes.registrableDomain(for: savedHost),
                  base == suffixes.registrableDomain(for: requestedHost) else {
                return equivalentMatch(savedHost: savedHost, requestedHost: requestedHost,
                                       suffixes: suffixes, domains: equivalentDomains)
            }
            // "www." names the same site as its parent for closeness (not for the base-domain check above).
            let savedSite = savedHost.hasPrefix("www.") && savedHost.dropFirst(4).contains(".") ? String(savedHost.dropFirst(4)) : savedHost
            if savedSite == requestedHost || "www." + requestedHost == savedHost { return sameHost }
            let savedLabels = savedSite.split(separator: ".").count
            let requestedLabels = requestedHost.split(separator: ".").count
            if requestedHost.hasSuffix("." + savedSite) {
                return LoginURIMatch(closeness: .parent, distance: requestedLabels - savedLabels, savedHost: savedHost)
            }
            let baseLabels = base.split(separator: ".").count
            return LoginURIMatch(closeness: .sibling,
                                 distance: (savedLabels - baseLabels) + (requestedLabels - baseLabels), savedHost: savedHost)
        case .exact: return saved.absoluteString == requested.absoluteString ? sameHost : nil
        case .startsWith:
            // Bitwarden "starts with": after the origin checks, the whole normalized URL
            // (path, query and fragment) must begin with the saved one.
            return saved.scheme == requested.scheme && port(saved) == port(requested)
                && savedHost == requestedHost && requested.absoluteString.hasPrefix(saved.absoluteString) ? sameHost : nil
        case .regularExpression, .never: return nil // Handled before the address checks.
        }
    }

    /// Bitwarden equivalent domains for the "Base domain" rule: the saved and requested base
    /// domains (the exact hosts when the Public Suffix List has no answer) share a group.
    private nonisolated func equivalentMatch(savedHost: String, requestedHost: String, suffixes: PublicSuffixList,
                                             domains: EquivalentDomains) -> LoginURIMatch? {
        guard !domains.isEmpty else { return nil }
        let savedBase = suffixes.registrableDomain(for: savedHost) ?? savedHost
        let requestedBase = suffixes.registrableDomain(for: requestedHost) ?? requestedHost
        guard domains.areEquivalent(savedBase, requestedBase) else { return nil }
        let labels = savedHost.split(separator: ".").count + requestedHost.split(separator: ".").count
        return LoginURIMatch(closeness: .sibling, distance: LoginURIMatch.equivalentDomainDistance + labels,
                             savedHost: savedHost)
    }

    /// The "Regular expression" rule: the saved pattern is searched in the requested web
    /// address, normalized like the other rules (lower-case scheme and host, "/" for no path).
    /// App links and identifiers are never searched; an address with user info never matches.
    private nonisolated func patternMatch(service: String, patterns: URIPatternMatcher) -> LoginURIMatch? {
        guard LoginLink.classify(service) == .web,
              var parts = URLComponents(string: LoginLink.webAddress(service)),
              parts.user == nil, parts.password == nil,
              let host = parts.host, !host.isEmpty else { return nil }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = host.lowercased()
        if parts.path.isEmpty { parts.path = "/" }
        guard let address = parts.url?.absoluteString, patterns.matches(pattern: uri, in: address) else { return nil }
        return LoginURIMatch(closeness: .sibling, distance: LoginURIMatch.patternDistance, savedHost: nil)
    }
}

nonisolated struct CredentialIdentityRecord: Hashable, Sendable {
    let service: String
    let username: String
    let recordIdentifier: String
    var credentialId: Data? = nil
    var userHandle: Data? = nil
    var oneTimeCode: Bool = false
    /// `ASCredentialIdentity.rank`: larger is listed first among identities of one service.
    /// (Password and one-time-code identities are always origin URLs; see CredentialIdentitySync.)
    var rank: Int = 0
}

nonisolated protocol CredentialIdentityStore: Sendable {
    func replace(_ identities: [CredentialIdentityRecord]) async throws
}

/// QuickType identities contain a sanitized origin, not the original request URI.
/// Apps that ask for a login. Since iOS and macOS 26.2 the system names the app by its App ID
/// (`TEAMID.bundle.id`); saved app links use Bitwarden's `iosapp://<bundle ID>`.
nonisolated enum AutoFillApp {
    static let scheme = "iosapp://"

    /// The service string the matching code compares: the App ID as an app link.
    static func service(appID: String) -> String { scheme + appID }

    /// The scheme (`iosapp` or `androidapp`) and identifier of an app link, nil for anything else.
    private static func parts(of value: String) -> (scheme: String, id: String)? {
        guard let separator = value.range(of: "://") else { return nil }
        let scheme = value[..<separator.lowerBound].lowercased(), id = String(value[separator.upperBound...])
        guard ["iosapp", "androidapp"].contains(scheme), !id.isEmpty else { return nil }
        return (scheme, id)
    }

    /// The bundle ID without the 10-character Team ID an App ID starts with.
    static func bundleID(of appID: String) -> String {
        let parts = appID.split(separator: ".", maxSplits: 1)
        guard parts.count == 2, parts[0].count == 10,
              parts[0].allSatisfy({ $0.isUppercase || $0.isNumber }) else { return appID }
        return String(parts[1])
    }

    /// A saved link matches the same kind of app with the same ID. An Apple App ID also matches
    /// the bundle ID inside it (a link saved by Bitwarden or typed by hand rarely has the Team
    /// ID). Case-insensitive, like bundle IDs.
    static func matches(saved: String, requested: String) -> Bool {
        guard let saved = parts(of: saved), let requested = parts(of: requested), saved.scheme == requested.scheme else {
            return false
        }
        let have = saved.id.lowercased(), want = requested.id.lowercased()
        return have == want || (saved.scheme == "iosapp" && have == bundleID(of: requested.id).lowercased())
    }

    /// A bundle ID as typed in the editor: reverse-DNS letters, digits, hyphens and dots, at
    /// least two parts. An App ID with its Team ID is accepted too.
    static func isValid(_ id: String) -> Bool {
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        return id.count <= 255 && parts.count >= 2 && parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }
}

nonisolated enum CredentialSelectionPolicy {
    static func matches(record: String, requestedRecord: String?, uris: [LoginURI], services: [String]) -> Bool {
        // QuickType identities carry a sanitized origin, so path-scoped rules
        // (exact/startsWith) intentionally fail here and fall back to the picker,
        // which receives the full request URL.
        // A QuickType fill without a request origin has nothing to bind to; refuse it.
        if let requestedRecord, record != requestedRecord || services.isEmpty { return false }
        return services.isEmpty || uris.contains { uri in services.contains { uri.matches(service: $0) } }
    }
}

/// Everything that decides which logins the AutoFill picker lists, and in which order.
/// A value, so the picker can evaluate it off the main actor.
nonisolated struct CredentialPickerQuery: Sendable {
    var services: [String] = []
    var requestedRecord: String?
    var passkeyRP: String?
    var allowedPasskeys: [Data] = []
    var passwordsAllowed = false
    var oneTimeCodes = false
    var order: LoginOrder = .bestMatch
    var priorityFieldNames: [String] = [LoginMatchRanking.defaultPriorityFieldName]
    var lastUsed: [String: Date] = [:]
    var search = ""
    /// The vault's search index, built once per unlocked list (`CredentialPickerModel`), so the
    /// picker finds what the app's search field finds. An empty index still searches, folding
    /// each login as it goes.
    var searchIndex = VaultSearchIndex()
    /// The work/personal context for the page (`VaultContextResolver`) and the account the
    /// items came from. Nil for either leaves the order exactly as before.
    var vaultContext: VaultContext?
    var accountID: String?

    func matchesPasskey(_ item: VaultItem) -> Bool {
        guard let passkeyRP, case .login(let login) = item.content else { return false }
        return login.passkeys.contains { key in
            PasskeyRPID.matches(key.rpId, passkeyRP)
                && key.credentialId.map { allowedPasskeys.isEmpty || allowedPasskeys.contains($0) } == true
        }
    }

    /// Passkeys for the relying party first, then `LoginMatchRanking`. Nothing is preselected,
    /// so a sibling-subdomain login is only ever filled when the user picks it.
    /// Stops early with an empty list when the surrounding task is cancelled.
    /// Whether `item` is saved for this request. A search also lists the other logins; filling
    /// one of those needs the user's confirmation (`CredentialPickerModel.credential`).
    func isSaved(_ item: VaultItem) -> Bool {
        guard case .login(let login) = item.content else { return false }
        return CredentialSelectionPolicy.matches(record: item.id, requestedRecord: requestedRecord,
                                                 uris: login.uris, services: services)
    }

    /// A search looks through every login, not only the ones saved for this site or app:
    /// the login may have been saved without one. Not for a QuickType record (bound to one
    /// login) or for passkey-only requests.
    var searchesAllLogins: Bool {
        !VaultSearchQuery(search).isEmpty && requestedRecord == nil && (passkeyRP == nil || passwordsAllowed)
    }

    func ranked(_ items: [VaultItem]) -> [LoginMatchRanking.Ranked] {
        var passkeyIDs: Set<String> = []
        var eligible: [VaultItem] = []
        var others: [VaultItem] = []
        // Search hits in the app's order (best match first); nil when there is no search.
        let hits = searchHits(in: items)
        let searchAll = searchesAllLogins
        for item in items {
            if Task.isCancelled { return [] }
            guard case .login(let login) = item.content, hits.map({ $0[item.id] != nil }) ?? true,
                  !oneTimeCodes || login.hasUsableOneTimeCode else { continue }
            // An iOS text insertion request has no verified destination.
            if oneTimeCodes && services.isEmpty && requestedRecord == nil {
                others.append(item)
                continue
            }
            if matchesPasskey(item) {
                passkeyIDs.insert(item.id)
            } else {
                guard passkeyRP == nil || passwordsAllowed else { continue }
                guard CredentialSelectionPolicy.matches(record: item.id, requestedRecord: requestedRecord,
                                                        uris: login.uris, services: services) else {
                    if searchAll { others.append(item) }
                    continue
                }
            }
            eligible.append(item)
        }
        if Task.isCancelled { return [] }
        // The context's logins first (or only), each group in the usual order; passkeys for the
        // relying party still lead, as the request asks for them.
        let ordered = VaultContextRanking.ranking(
            LoginMatchRanking.rank(eligible, services: services, order: order, lastUsed: lastUsed,
                                   priorityFieldNames: priorityFieldNames),
            context: vaultContext, accountID: accountID)
        let elsewhere = others.sorted { lhs, rhs in
            let left = hits?[lhs.id] ?? .max, right = hits?[rhs.id] ?? .max
            return left != right ? left < right : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
            .map { LoginMatchRanking.Ranked(item: $0, reason: LoginMatchRanking.Reason.unmatched) }
        return ordered.filter { passkeyIDs.contains($0.id) } + ordered.filter { !passkeyIDs.contains($0.id) } + elsewhere
    }

    /// Each search hit's rank, from the same `VaultSearchIndex` as the app's search field.
    /// Nil without a search.
    private func searchHits(in items: [VaultItem]) -> [String: Int]? {
        let parsed = VaultSearchQuery(search)
        guard !parsed.isEmpty else { return nil }
        let logins = items.filter { if case .login = $0.content { true } else { false } }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        do {
            let found = try searchIndex.search(parsed, in: logins).items
            return Dictionary(found.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        } catch {
            return [:]  // Cancelled: a newer search replaces this one, and `ranked` returns nothing.
        }
    }
}

/// URI semantics shared by the editor, launcher and offline AutoFill extension.
nonisolated enum LoginLink: Equatable {
    case web, deepLink, mobileApp, rejected

    /// Server and screen-sharing addresses the owner wants to launch from an item. They are
    /// stored as deep links, open only after a confirmation that shows the full address, and
    /// are never used for AutoFill or Safari matching (`matches(service:)` refuses them).
    static let networkSchemes: Set<String> = ["ssh", "sftp", "vnc", "smb", "afp", "ftp", "telnet"]

    static func isNetworkAddress(_ value: String) -> Bool {
        guard let colon = value.firstIndex(of: ":") else { return false }
        return networkSchemes.contains(value[..<colon].lowercased())
    }

    /// A scheme in the path or query belongs to the value, not to the outer address.
    static func hasSchemePrefix(_ value: String) -> Bool {
        guard let colon = value.firstIndex(where: { ":/?#".contains($0) }), value[colon] == ":" else { return false }
        return value[colon...].hasPrefix("://")
    }

    static func webAddress(_ value: String) -> String {
        hasSchemePrefix(value) ? value : "https://" + value
    }

    static func webURL(_ value: String) -> URL? {
        guard classify(value) == .web else { return nil }
        return URL(string: webAddress(value))
    }

    static func classify(_ value: String) -> LoginLink {
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace || $0.isNewline }) else { return .rejected }
        let scheme: String
        if let colon = value.prefix(while: { !"/?#".contains($0) }).firstIndex(of: ":") {
            let candidate = String(value[..<colon])
            // Script, local-file and system handlers stay refused. (ssh, sftp, vnc, smb, afp, ftp
            // and telnet are allowed as deep links; see `networkSchemes`.)
            if ["nfs", "cifs", "applescript", "shortcuts", "x-apple.systempreferences", "file", "blob", "about", "livescript", "mocha", "jar", "view-source", "javascript", "data", "vbscript", "otpauth"].contains(candidate.lowercased()) { return .rejected }
            let afterColon = value[value.index(after: colon)...]
            // tel:1234 is a contact action, not a host named "tel" on port 1234.
            if ["tel", "sms", "mailto"].contains(candidate.lowercased()) { return .deepLink }
            if ["http", "https"].contains(candidate.lowercased()), !afterColon.hasPrefix("//") { return .rejected }
            if !afterColon.hasPrefix("//"),
               candidate.contains(".") || candidate.lowercased() == "localhost" || afterColon.first?.isNumber == true {
                guard let url = URL(string: "https://" + value), url.host?.isEmpty == false,
                      url.user == nil, url.password == nil, let port = url.port, (1...65535).contains(port) else { return .rejected }
                return .web
            }
            guard candidate.range(of: "^[A-Za-z][A-Za-z0-9+.-]*$", options: .regularExpression) != nil else { return .rejected }
            scheme = candidate.lowercased()
        } else {
            // Imported app identifiers may look like a single-label web host.
            guard UUID(uuidString: value) == nil,
                  let url = URL(string: "https://" + value), url.host?.isEmpty == false,
                  url.user == nil, url.password == nil else { return .rejected }
            return .web
        }
        guard URL(string: value) != nil else { return .rejected }
        switch scheme {
        case "androidapp", "iosapp": return .mobileApp
        case "http", "https":
            guard let url = URL(string: value), url.host?.isEmpty == false, url.user == nil, url.password == nil,
                  url.port.map({ (1...65535).contains($0) }) ?? true else { return .rejected }
            return .web
        default: return .deepLink
        }
    }
}

@MainActor
protocol LoginLinkOpening {
    /// Returns an inline explanation when the link cannot be opened.
    func open(_ value: String) -> String?
}

/// A relying party ID as a site sends it and as an importer stored it. WebAuthn RP IDs are
/// lowercase domains (WebAuthn L3 §5.1.2), but passkeys imported from other managers can carry
/// another case, surrounding spaces, a scheme or a trailing dot or slash: an exact comparison
/// hid them from the picker.
nonisolated enum PasskeyRPID {
    static func normalized(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        while text.hasSuffix("/") || text.hasSuffix(".") { text.removeLast() }
        return text
    }

    static func matches(_ stored: String?, _ requested: String?) -> Bool {
        guard let stored, let requested else { return false }
        let wanted = normalized(requested)
        return !wanted.isEmpty && normalized(stored) == wanted
    }
}

/// Where a login's passkey is created. A passkey is made by the website, on any site that
/// offers one; VaultPass only has to be the system's AutoFill provider to be asked to save it.
/// So no list of passkey sites decides the offer: every login without a passkey that has a
/// website gets it.
nonisolated enum PasskeySetupOffer {
    /// The website to create the passkey on, or nil when the login gets no offer.
    static func website(for login: LoginContent) -> String? {
        guard login.passkeys.isEmpty else { return nil }
        // https only: the site is where the user signs in and enrols the passkey.
        return login.uris.lazy.map(\.uri).first { uri in
            guard LoginLink.classify(uri) == .web else { return false }
            let scheme = uri.range(of: "://").map { uri[..<$0.lowerBound].lowercased() }
            guard let host = host(of: uri), !host.isEmpty, UUID(uuidString: host) == nil else { return false }
            return scheme == nil || scheme == "https"
        }
    }

    /// The host the button names, so the user sees where it goes before trusting the page.
    static func host(of website: String) -> String? {
        URL(string: LoginLink.webAddress(website))?.host
    }
}

/// The system side of setting up a passkey, injected by the App layer.
@MainActor
protocol PasskeySetupOpening {
    /// True when the system lists VaultPass as an AutoFill provider (so it is offered to save
    /// a new passkey).
    func isProviderEnabled() async -> Bool
    /// Opens the system setting that turns VaultPass on as a provider.
    func openProviderSettings() async
}

/// Serializes teardown with the next unlock so delayed cleanup cannot revoke a
/// newly established session. Owned by the main-actor picker, never persisted.
@MainActor
final class CredentialLockBarrier {
    private var pending: Task<Void, Never>?

    func schedule(_ lock: @escaping @MainActor () async -> Void) {
        let previous = pending
        pending = Task {
            await previous?.value
            await lock()
        }
    }

    func wait() async { await pending?.value }
}

/// When AutoFill fills a time-based one-time code. Most sites allow one step of clock drift,
/// but a code that changes while the page submits it can still be refused, and the user then
/// sees a failed sign-in with no reason.
nonisolated enum OneTimeCodeFillPolicy {
    /// A code with fewer seconds left waits for the next one (RFC 6238 §5.2 time steps).
    static let minimumSecondsRemaining = 3

    /// Seconds to wait before generating the code again; nil to fill it now. Periods under
    /// 10 seconds never wait, as most of their codes would be refused.
    static func wait(before code: TOTPCode) -> Int? {
        guard code.period >= 10, code.secondsRemaining < minimumSecondsRemaining else { return nil }
        return code.secondsRemaining
    }
}

/// Which AutoFill searches become recent searches (synced, encrypted, to the user's devices).
nonisolated enum RecentSearchPolicy {
    /// A pasted password or token is not a search worth keeping: a single word of 16 or more
    /// characters mixing letters with digits or symbols is skipped, as is anything over 256.
    static func isRememberable(_ term: String) -> Bool {
        guard !term.isEmpty, term.count <= 256 else { return false }
        // A card or account number (12 or more digits, spaces and dashes allowed) is a secret,
        // not a search to keep.
        let digits = term.filter(\.isNumber)
        if digits.count >= 12, term.allSatisfy({ $0.isNumber || $0 == " " || $0 == "-" }) { return false }
        guard term.count >= 16, !term.contains(where: \.isWhitespace) else { return true }
        let classes = [term.contains(where: \.isLetter), term.contains(where: \.isNumber),
                       term.contains { !$0.isLetter && !$0.isNumber }].filter { $0 }.count
        // Long single words of plain letters ("authentication"), addresses and hosts stay.
        if term.contains("://") || (term.contains(".") && !term.contains { "!@#$%^&*()_+=[]{}|;:'\",<>?`~".contains($0) }) {
            return true
        }
        return classes < 2
    }
}
