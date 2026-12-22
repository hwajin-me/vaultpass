import Foundation

/// A "sign in with" account kept in custom fields, as 1Password exports it: a section named
/// "sign in with" holding the provider ("Sign-in provider: Google") and, often, the account.
///
/// The detail view shows each one as a single row in the Credentials card, next to the username
/// and password, instead of a separate custom field section. The fields themselves are never
/// changed, so other clients and the editor still see them unchanged.
nonisolated struct SignInWithFields: Equatable, Sendable {
    let provider: String
    let account: String?
    /// Positions in the item's custom fields; the custom field list hides these.
    let fieldIndices: [Int]

    /// The section name 1Password uses, compared case-insensitively as the last path component.
    static let sectionName = "sign in with"

    /// Every "sign in with" account in the fields, in field order.
    static func entries(in fields: [CustomField]) -> [SignInWithFields] {
        var result: [SignInWithFields] = []
        var provider: (name: String, index: Int)?
        var account: (value: String, index: Int)?
        func flush() {
            if let provider {
                result.append(SignInWithFields(provider: provider.name, account: account?.value,
                                               fieldIndices: ([provider.index] + (account.map { [$0.index] } ?? [])).sorted()))
            }
            provider = nil; account = nil
        }
        for (index, field) in fields.enumerated() {
            // Only plain text: a hidden field stays masked and gated in the custom field list.
            guard field.type == .text, let label = label(of: field.name) else { continue }
            let value = field.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            switch role(of: label) {
            case .provider:
                flush()
                if !value.isEmpty { provider = (value, index) }
            case .account:
                guard provider != nil, account == nil, !value.isEmpty else { continue }
                account = (value, index)
            case .other:
                continue
            }
        }
        flush()
        return result
    }

    /// The fields that the Credentials card shows already.
    static func fieldIndices(in fields: [CustomField]) -> Set<Int> {
        Set(entries(in: fields).flatMap(\.fieldIndices))
    }

    /// The fields the editor's Sign in with control stands for: each recognised provider and
    /// account (`entries`), plus an account field of any type (1Password's hidden "Sign-in
    /// account reference") once the item has a provider. Other fields of the section (notes,
    /// a hidden provider) are not included: they stay ordinary custom fields, never removed
    /// by the control.
    static func managedIndices(in fields: [CustomField]) -> Set<Int> {
        var managed = fieldIndices(in: fields)
        guard !managed.isEmpty else { return [] }
        for (index, field) in fields.enumerated() {
            if let label = label(of: field.name), role(of: label) == .account { managed.insert(index) }
        }
        return managed
    }

    /// A domain for the provider's logo, for well-known providers only (the value is free text).
    static func providerDomain(_ provider: String) -> String? {
        let words = provider.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        return knownDomains.first { words.contains($0.key) }?.value
    }

    /// The logins a provider named in text can stand for, best first by name: logins of the
    /// provider's site, or named after the provider when its site is not known.
    ///
    /// - Parameters:
    ///   - account: The account stored with the provider. Only logins with this username are
    ///     returned, because opening another account of the same provider would mislead.
    ///   - likelyAccount: A hint (the item's own username), used only to narrow several logins.
    static func logins(provider: String, account: String?, likelyAccount: String? = nil, excluding itemID: String,
                       in items: some Sequence<VaultItem>) -> [VaultItem] {
        let domain = providerDomain(provider)
        let name = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        func username(_ item: VaultItem) -> String {
            guard case .login(let login) = item.content else { return "" }
            return (login.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let candidates = items.filter { item in
            guard item.id != itemID, !item.isDeleted, case .login(let login) = item.content,
                  // A login that itself only signs in with the provider holds no credentials for it.
                  login.password?.isEmpty == false || !login.passkeys.isEmpty else { return false }
            if item.name.caseInsensitiveCompare(name) == .orderedSame { return true }
            guard let domain else { return false }
            return login.uris.contains { uri in
                // The cheap check first: this runs over the whole vault.
                guard uri.uri.range(of: domain, options: .caseInsensitive) != nil,
                      let host = URLComponents(string: uri.uri.contains("://") ? uri.uri : "https://" + uri.uri)?.host?.lowercased()
                else { return false }
                return host == domain || host.hasSuffix("." + domain)
            }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        func matching(_ account: String?) -> [VaultItem]? {
            guard let account = account?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !account.isEmpty else { return nil }
            return candidates.filter { username($0) == account }
        }
        if let exact = matching(account) { return exact }
        if let likely = matching(likelyAccount), !likely.isEmpty { return likely }
        return candidates
    }

    // MARK: - Private

    private enum Role { case provider, account, other }

    /// Ordered so that the first matching word wins deterministically.
    private static let knownDomains: KeyValuePairs<String, String> = [
        "google": "google.com", "apple": "apple.com", "microsoft": "microsoft.com",
        "github": "github.com", "facebook": "facebook.com", "kakao": "kakao.com",
        "naver": "naver.com", "line": "line.me", "twitter": "x.com", "x": "x.com",
        "amazon": "amazon.com", "slack": "slack.com", "gitlab": "gitlab.com",
        "linkedin": "linkedin.com", "discord": "discord.com", "okta": "okta.com",
        "yahoo": "yahoo.com", "dropbox": "dropbox.com", "steam": "steampowered.com",
        "atlassian": "atlassian.com", "bitbucket": "bitbucket.org", "paypal": "paypal.com",
    ]

    /// The field's own label when it sits directly in a "sign in with" section; nil otherwise.
    private static func label(of name: String) -> String? {
        guard let last = name.range(of: " · ", options: .backwards) else { return nil }
        let section = name[..<last.lowerBound]
        let sectionLabel = section.range(of: " · ", options: .backwards).map { section[$0.upperBound...] } ?? section
        guard sectionLabel.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(sectionName) == .orderedSame else { return nil }
        return String(name[last.upperBound...])
    }

    private static func role(of label: String) -> Role {
        let lower = label.lowercased()
        if lower.contains("provider") || lower == "service" { return .provider }
        if lower == "id" || ["account", "user", "email", "e-mail", "login"].contains(where: { lower.contains($0) }) { return .account }
        return .other
    }
}
