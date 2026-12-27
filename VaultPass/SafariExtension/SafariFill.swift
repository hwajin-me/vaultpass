import Foundation

/// Message from the Safari popup. Every field is an untrusted claim: the app re-validates
/// shape, origins and the one-use grant before any value leaves the vault.
nonisolated struct SafariFillRequest: Decodable {
    /// Rows one icons request may name; defined here so the request also validates on iOS.
    static let maxIconItems = 50
    let tabID: Int?
    let frameID: Int?
    let requestID: String?
    let version: Int
    let action: String
    let origin: String
    let topOrigin: String
    let kind: String
    let itemID: String?
    let confirmHTTP: Bool
    let confirmFrame: Bool
    /// Set by the popup only after its named per-fill confirmation for a passport,
    /// licence or Social Security number. Required for those fills.
    let confirmSensitive: Bool?
    /// "save": what the user typed into the chosen form, read only after their click.
    /// Never echoed back. "generate": the page's limits for a new password.
    let username: String?
    let password: String?
    /// Refers to a password the app generated earlier; the popup does not send it back.
    let saveToken: String?
    let rules: String?
    let minLength: Int?
    let maxLength: Int?
    /// The page is in a private window (Safari's own page property, sent by the extension).
    /// The session then records nothing: no last-used entry and no sign-in hint.
    let privateWindow: Bool?
    /// "fill" only: the popover accepts that an expired grant, or one listed for another frame
    /// of the tab, is renewed within this request after the item is matched to this target
    /// again. Without it such a grant is refused, as before.
    let renew: Bool?
    /// "copy" and "reveal" (the popover's row actions): which of the listed login's values.
    let field: String?
    /// "summaries" and "fill": the vault context the Safari window resolved
    /// (`SafariContextResolution`). A listing puts that context's logins first, or lists only
    /// them (`SafariContextOrder`); a fill is refused for a login that context now hides.
    let context: String?
    /// "save" only: the login comes from the extension's automatic capture of a submitted form
    /// (`SafariSubmissionWatcher`), not from the user's Save Login. The app then skips sites on
    /// the "never" list, repeats and unchanged logins, and offers "Never for This Site".
    let capture: Bool?
    /// "icons" only: the popover's rows to show icons for, each with its own listing grant
    /// (`requestIDs[i]` names `itemIDs[i]`), at most `SafariFillSession.maxIconItems`.
    let itemIDs: [String]?
    let requestIDs: [String]?

    /// The popover's row actions. `reveal` shows a password in the popover only; `copy` puts
    /// a value on the clipboard in the app. Neither reaches the page.
    static let rowFields: [String: Set<String>] = ["copy": ["username", "password", "code"], "reveal": ["password"]]

    /// Document fills. Each fills one national or document number, so each needs the popup's
    /// named per-fill confirmation; companions (expiry, issue date, licence serial) ride along.
    static let sensitiveKinds: Set<String> = ["passport-number", "license-number", "ssn",
                                              "kr-rrn", "jp-my-number", "jp-residence-card"]
    static let kinds: Set<String> = Set(["card", "identity", "login", "otp"]).union(sensitiveKinds)
    private static let keys: Set<String> = ["version", "action", "origin", "topOrigin", "kind", "itemID", "confirmHTTP",
                                            "confirmFrame", "confirmSensitive", "tabID", "frameID", "requestID",
                                            "username", "password", "saveToken", "rules", "minLength", "maxLength", "privateWindow", "renew", "field", "context", "capture",
                                            "itemIDs", "requestIDs"]

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 8192,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: keys) else { throw SafariFillError.invalid }
        let request = try JSONDecoder().decode(Self.self, from: data)
        guard request.version == 1, ["summaries", "fill", "openApp", "save", "generate", "passkeys",
                                       "count", "copy", "reveal", "icons"].contains(request.action),
              kinds.contains(request.kind),
              request.action != "fill" || request.itemID?.isEmpty == false,
              request.action != "fill" || !sensitiveKinds.contains(request.kind) || request.confirmSensitive == true,
              request.itemID?.utf8.count ?? 0 <= 256, request.requestID?.utf8.count ?? 0 <= 64,
              request.renew == nil || request.action == "fill",
              request.context == nil || (["summaries", "fill", "copy", "reveal", "icons"].contains(request.action) && request.context?.utf8.count ?? 0 <= 64),
              request.capture == nil || (request.action == "save" && request.saveToken == nil),
              (request.itemIDs == nil && request.requestIDs == nil) || request.action == "icons" else { throw SafariFillError.invalid }
        // The toolbar badge and the row actions concern logins only; a row action names the
        // listed row (item and grant) and one of the values that action allows.
        if ["count", "copy", "reveal"].contains(request.action), request.kind != "login" { throw SafariFillError.invalid }
        if let allowed = rowFields[request.action] {
            guard let field = request.field, allowed.contains(field), request.itemID?.isEmpty == false,
                  request.requestID?.isEmpty == false else { throw SafariFillError.invalid }
        } else if request.field != nil {
            throw SafariFillError.invalid
        }
        if request.action == "icons" {
            // Rows of one listing, by item and grant; nothing about a single row or a value.
            guard request.tabID != nil, let itemIDs = request.itemIDs, let requestIDs = request.requestIDs,
                  !itemIDs.isEmpty, itemIDs.count == requestIDs.count, itemIDs.count <= Self.maxIconItems,
                  itemIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 }),
                  requestIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 }),
                  request.itemID == nil, request.requestID == nil, request.confirmSensitive == nil,
                  request.renew == nil else { throw SafariFillError.invalid }
        }
        if request.action == "passkeys" {
            // Whether the top page's site has a passkey here: no item, grant or frame involved.
            guard request.kind == "login", request.frameID ?? 0 == 0, request.itemID == nil, request.requestID == nil,
                  request.confirmSensitive == nil else { throw SafariFillError.invalid }
        }
        if ["save", "generate"].contains(request.action) {
            // Saving and generating concern the top page's own login only.
            guard request.kind == "login", request.frameID ?? 0 == 0,
                  request.username.map(SafariSavePolicy.acceptsUsername) ?? true,
                  request.password.map(SafariSavePolicy.acceptsPassword) ?? true,
                  request.saveToken?.utf8.count ?? 0 <= 64, request.rules?.utf8.count ?? 0 <= 512,
                  (0...1024).contains(request.minLength ?? 0), (0...1024).contains(request.maxLength ?? 0) else { throw SafariFillError.invalid }
            if request.action == "save" {
                guard (request.password?.isEmpty == false) != (request.saveToken?.isEmpty == false) else { throw SafariFillError.invalid }
            }
        } else {
            guard request.username == nil, request.password == nil, request.saveToken == nil, request.rules == nil,
                  request.minLength == nil, request.maxLength == nil else { throw SafariFillError.invalid }
        }
        try request.validateOrigin()
        return request
    }
    private func httpAllowed(_ value: String) -> Bool {
        guard let url = URLComponents(string: value), url.scheme == "http" else { return true }
        // Saving what the user already typed is allowed; the save sheet warns about HTTP.
        if ["save", "generate"].contains(action) { return true }
        if ["login", "otp"].contains(kind) { return ["localhost", "127.0.0.1", "[::1]"].contains(url.host ?? "") }
        // Listing names items to the extension only, nothing reaches the page; the fill itself
        // still needs the user's HTTP confirmation.
        if action == "summaries" { return true }
        return confirmHTTP
    }
    func validateOrigin() throws {
        func canonical(_ value: String) -> Bool {
            guard let p = URLComponents(string: value), ["http", "https"].contains(p.scheme),
                  p.host?.isEmpty == false, p.user == nil, p.password == nil,
                  p.path.isEmpty, p.query == nil, p.fragment == nil else { return false }
            return p.url != nil && value.utf8.count <= 2048
        }
        // A confirmed cross-origin frame takes cards (payment frames) or, listed and filled
        // for the frame's own origin, a login (sign-in frames the user chose by name). Such
        // rows' icons are asked for with the same target, so their grants match. Saving and
        // generating stay on the top page (checked above for those actions).
        guard canonical(origin), canonical(topOrigin),
              origin == topOrigin || (["card", "login"].contains(kind) && confirmFrame && ["summaries", "fill", "icons"].contains(action)),
              httpAllowed(origin), httpAllowed(topOrigin) else { throw SafariFillError.origin }
    }
}

/// `unavailable`: no listener (VaultPass not running). `untrusted`: the peer's code signature
/// failed verification (ad-hoc, different team or missing Hardened Runtime). `noAnswer`: the
/// request was sent but no reply came, so the app may have carried it out; never send it again.

nonisolated enum SafariFillError: Error {
    case invalid, origin, unavailable, untrusted, noAnswer
    /// A fill renewed its expired grant, but the item no longer matches the page it is for.
    case noLongerListed
}

/// The app tells a running extension that the vault locked, unlocked or switched accounts, so
/// rows it remembers for an instant listing are dropped before anyone can see them. A Darwin
/// notification carries no data: any process may post it, and all it can cause is a wipe.
nonisolated enum SafariVaultSignal {
    static let name = "us.myong.vaultpass.safari.vaultChanged"
}

/// Popup row. Contains no secret: card numbers are reduced to the last four digits and
/// the cardholder name is never included.
nonisolated struct SafariFillSummary: Encodable, Equatable {
    let id: String
    let title: String
    var subtitle: String? = nil
    let last4: String?
    /// "Sign in with <provider> — <username>" for a login that uses another account.
    var signIn: String? = nil
    /// Offered after a login fill: the item can also produce a one-time code here.
    var otp: Bool = false
}

/// Which pages a passkey's relying party covers.
///
/// Security goal: a passkey is offered (or its sign-in started) only on pages of its own site,
/// never on a look-alike host or on another owner's site under a shared suffix such as
/// `github.io`. VaultPass only decides what to show; macOS and the CredentialProvider check the
/// relying party again when the page asks for an assertion.
///
/// Rule: WebAuthn Level 3 §5.1.3 (and §5.1.4) accept an RP ID that "is a registrable domain
/// suffix of or is equal to" the page's effective domain, defined in HTML §7.1.1 (origins,
/// "is a registrable domain suffix of or is equal to"):
/// - equal to the host: always;
/// - otherwise both must be domains (no IP address), the RP ID must end the host at a label
///   boundary, must not itself be a public suffix, and must not be a suffix of the host's
///   public suffix (`example.com` never covers `bucket.s3.example.com`).
/// Without the Public Suffix List nothing can be shown to be registrable, so only the exact
/// host matches (fails closed).
nonisolated enum PasskeyRelyingParty {
    static func matches(rpId: String, host: String, suffixes: PublicSuffixList = .shared) -> Bool {
        guard let party = PublicSuffixList.canonicalHost(rpId.lowercased()), !party.isEmpty,
              let page = PublicSuffixList.canonicalHost(host.lowercased()), !page.isEmpty else { return false }
        if party == page { return true }
        guard !PublicSuffixList.isIPAddress(party), !PublicSuffixList.isIPAddress(page),
              page.hasSuffix("." + party),
              suffixes.registrableDomain(for: party) != nil,
              let pageSuffix = suffixes.publicSuffix(for: page),
              pageSuffix != party, !pageSuffix.hasSuffix("." + party) else { return false }
        return true
    }
}

nonisolated enum SafariFillProjection {
    static func eligible(_ item: VaultItem, request: SafariFillRequest) -> Bool {
        eligible(item, kind: request.kind, origin: request.origin)
    }

    /// Whether `item` can fill a `kind` form (`SafariFillRequest.kinds`) on `origin`.
    static func eligible(_ item: VaultItem, kind: String, origin: String) -> Bool {
        guard item.reprompt == 0, item.isInActiveVault else { return false }
        switch item.content {
        case .card: return kind == "card"
        case .identity(let identity):
            switch kind {
            case "identity": return true
            // Listing an item that cannot supply the requested document would only fail at fill time.
            case _ where SafariFillRequest.sensitiveKinds.contains(kind):
                return documentNumber(item, identity: identity, kind: kind) != nil
            default: return false
            }
        case .login(let login):
            guard ["login", "otp"].contains(kind),
                  login.uris.contains(where: { $0.matches(service: origin) }) else { return false }
            return kind == "login" || hasCode(login)
        default: return false
        }
    }

    /// The one number a document fill is about, or nil when the item lacks it: such items are
    /// not listed. Template numbers are read only from the template that defines them.
    static func documentNumber(_ item: VaultItem, identity: IdentityContent, kind: String) -> String? {
        let template = item.template
        func templateValue(_ owners: [ItemTemplate], _ key: String) -> String? {
            guard let template, owners.contains(template) else { return nil }
            return template.value(key, in: item.metadataFields)
        }
        let value: String? = switch kind {
        case "passport-number": identity.passportNumber
        case "license-number": identity.licenseNumber
        case "ssn": identity.ssn
        case "kr-rrn": templateValue([.krResidentRegistrationCard, .krDriversLicense], "residentNumber")
        case "jp-my-number": templateValue([.jpMyNumberCard], "individualNumber")
        case "jp-residence-card": templateValue([.jpResidenceCard], "cardNumber")
        default: nil
        }
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if kind == "kr-rrn" {
            let digits = trimmed.filter { !$0.isWhitespace && $0 != "-" }
            guard [7, 13].contains(digits.count), digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return String(digits.prefix(7))
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A document fill: the number under its kind, plus the dates and serial printed on the
    /// same document. Never a second national number: a form asking for two gets one per fill.
    static func document(_ item: VaultItem, kind: String) -> [String: String] {
        guard case .identity(let identity) = item.content,
              let number = documentNumber(item, identity: identity, kind: kind) else { return [:] }
        var values = [kind: number]
        guard let template = item.template else { return values }
        let owners: [String: [ItemTemplate]] = [
            "passport-number": [.passport], "license-number": [.driversLicense, .jpDriversLicense, .krDriversLicense],
            "kr-rrn": [.krResidentRegistrationCard], "jp-my-number": [.jpMyNumberCard], "jp-residence-card": [.jpResidenceCard],
        ]
        guard owners[kind]?.contains(template) == true else { return values }
        let fields = item.metadataFields
        func add(_ key: String, _ name: String) {
            if let value = template.value(name, in: fields)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty { values[key] = value }
        }
        add("document-expiry", "expiry")
        add("document-issued", "issuedOn")
        if template == .krDriversLicense { add("kr-license-serial", "serial") }
        return values
    }

    /// The popover's order: the account chosen for a "Sign in with" step first, then
    /// `LoginMatchRanking` under the user's `LoginOrder` (priority, subdomain closeness,
    /// favorite, last used, name). Cards and addresses have no URI, so favorites and the item
    /// last used here lead for them too. Each entry says which saved host to show and whether
    /// the popover may preselect it: a sibling-subdomain login never is.
    static func order(_ items: [VaultItem], origin: String, suggested: String?, recent: String?,
                      order: LoginOrder = SharedPreferences.loginOrder(), lastUsed: [String: Date] = LoginUsage.lastUsed(),
                      priorityFieldNames: [String] = FieldIntegrations.current.readNames(.priority),
                      now: Date = Date(), listingMatches: [String: LoginURIMatch] = [:]) -> [LoginMatchRanking.Ranked] {
        // The item last used on this very origin (kept in memory by the session) beats the
        // shared last-used dates, which do not say where an item was used.
        var used = lastUsed
        if let recent { used[recent] = now }
        let ranked = LoginMatchRanking.rank(items, services: [origin], order: order, lastUsed: used,
                                            priorityFieldNames: priorityFieldNames, listingMatches: listingMatches)
        guard let suggested, let index = ranked.firstIndex(where: { $0.id == suggested }) else { return ranked }
        var result = ranked
        result.insert(result.remove(at: index), at: 0)
        return result
    }

    /// Worked out once when the item was decrypted; parsing the seed again per request is slow.
    static func hasCode(_ login: LoginContent) -> Bool {
        login.hasUsableOneTimeCode
    }

    /// Whether the login has a passkey the page may ask for: its relying party is the page's
    /// host or a registrable parent of it (WebAuthn Level 3 §5.1.3, "effective domain"). Only
    /// shown: macOS performs the sign-in, and its own check decides.
    static func hasPasskey(_ login: LoginContent, origin: String, suffixes: PublicSuffixList = .shared) -> Bool {
        guard !login.passkeys.isEmpty, let host = URLComponents(string: origin)?.host else { return false }
        return login.passkeys.contains { passkey in
            passkey.rpId.map { PasskeyRelyingParty.matches(rpId: $0, host: host, suffixes: suffixes) } ?? false
        }
    }

    /// The app's answer to "passkeys": how many passkeys this vault holds for the page's site
    /// and the names of the logins they belong to, so the extension can offer (or start) the
    /// system's passkey sign-in. Nothing else: no credential ID, user handle, relying party,
    /// item ID or user name; macOS and the CredentialProvider do the sign-in. Logins that ask
    /// for the master password again are counted but not named, as the popover hides them.
    /// Only HTTPS pages: WebAuthn needs a secure context, and VaultPass fills no login over HTTP.
    static func passkeyAnswer(_ items: [VaultItem], origin: String, suffixes: PublicSuffixList = .shared) -> [String: Any] {
        var count = 0
        var names: [String] = []
        if let parts = URLComponents(string: origin), parts.scheme == "https", let host = parts.host {
            for item in items where item.isInActiveVault {
                guard case .login(let login) = item.content else { continue }
                let matching = login.passkeys.filter { key in
                    key.rpId.map { PasskeyRelyingParty.matches(rpId: $0, host: host, suffixes: suffixes) } ?? false
                }
                guard !matching.isEmpty else { continue }
                count += matching.count
                if item.reprompt == 0, names.count < maxPasskeyNames { names.append(String(item.name.prefix(maxPasskeyNameLength))) }
            }
        }
        return ["version": 1, "status": "ok", "count": count, "names": names]
    }
    static let maxPasskeyNames = 5
    static let maxPasskeyNameLength = 64

    /// Name of the text field that imports use for tags.
    private static let tagsFieldName = "tags"

    /// What the popover's search finds besides title and username: saved hosts and tags. Never
    /// a hidden field, a note or a whole address. Bounded, as a list holds up to 100 rows.
    static func keywords(_ item: VaultItem) -> [String] {
        var words: [String] = []
        if case .login(let login) = item.content { words = login.uris.prefix(8).compactMap(SafariItemIndex.webHost) }
        for field in item.metadataFields where field.type == .text && field.name.lowercased() == tagsFieldName {
            if let tags = field.value { words.append(String(tags.prefix(128))) }
        }
        var room = 384
        return words.filter { word in
            room -= word.utf8.count
            return room >= 0
        }
    }

    /// `otp`: pass a known answer to skip parsing the seed (the Safari list never shows it).
    static func summary(_ item: VaultItem, signIn: String? = nil, otp knownCode: Bool? = nil) -> SafariFillSummary {
        var last4: String?
        var subtitle: String?
        var otp = false
        switch item.content {
        case .card(let card):
            last4 = card.number.map { String($0.filter(\.isNumber).suffix(4)) }
            subtitle = card.brand
        case .identity(let identity):
            let name = [identity.firstName, identity.lastName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            subtitle = [name, identity.email ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        case .login(let login):
            subtitle = login.username
            otp = knownCode ?? hasCode(login)
        default: break
        }
        func bounded(_ value: String?) -> String? {
            guard let value, !value.isEmpty else { return nil }
            return String(value.prefix(256))
        }
        return SafariFillSummary(id: item.id, title: String(item.name.prefix(256)), subtitle: bounded(subtitle),
                                 last4: last4, signIn: bounded(signIn), otp: otp)
    }

    /// A site login linked to a provider login ("Sign in with"). The provider is resolved
    /// through `resolveSignInChain`; its username is shown only when every linked item is
    /// an active, non-re-prompt login. Nothing from the provider is ever filled here.
    nonisolated struct SignIn: Equatable {
        let label: String
        let providerID: String?
    }

    static func signIn(for item: VaultItem, metadata: [String: ItemMetadata], items: [String: VaultItem]) -> SignIn? {
        guard case .login(let login) = item.content else { return nil }
        let link = metadata[item.id] ?? item.itemMetadata
        guard let text = link.signInWith else { return nil }
        func label(_ provider: String, _ username: String?) -> String {
            "Sign in with \(provider)" + (username.flatMap { $0.isEmpty ? nil : " — \($0)" } ?? "")
        }
        guard link.signInItemID != nil else { return SignIn(label: label(text, login.username), providerID: nil) }
        guard let chain = try? link.resolveSignInChain(itemID: item.id, metadata: metadata), let last = chain.last,
              let provider = items[last] else { return nil }
        let usable = chain.allSatisfy { id in
            guard let linked = items[id], linked.reprompt == 0, linked.isInActiveVault, case .login = linked.content else { return false }
            return true
        }
        guard usable, case .login(let providerLogin) = provider.content else {
            return SignIn(label: label(provider.name, nil), providerID: nil)
        }
        return SignIn(label: label(provider.name, providerLogin.username), providerID: provider.id)
    }

    /// The stored phone number in the forms a page may ask for: "tel" stays exactly as
    /// stored; the parts exist only when the number carries its own calling code, so a
    /// number saved without one never changes a page's country control. "tel-e164",
    /// "tel-subscriber" (national part without trunk prefix) and "tel-region" are VaultPass's
    /// own keys for choosing among page formats; the rest are HTML autocomplete tokens.
    static func phoneFields(_ stored: String, country: String?) -> [String: String] {
        guard let number = PhoneNumber(parsing: stored) else { return [:] }
        var values = ["tel-national": number.nationalWithTrunk]
        if let ext = number.extensionNumber { values["tel-extension"] = ext }
        guard let code = number.callingCode, let e164 = number.e164 else { return values }
        values["tel-country-code"] = "+" + code
        values["tel-e164"] = e164
        values["tel-subscriber"] = number.national
        // Shared codes (+1, +7, +44) name a region only when the identity's own country agrees.
        let own = country.map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
        if let region = number.region ?? PhoneNumber.countries.first(where: { $0.region == own && $0.callingCode == code })?.region {
            values["tel-region"] = region
        }
        // North American Numbering Plan: NPA-NXX-XXXX (ITU-T E.164 national plan for +1).
        if code == "1", number.national.count == 10 {
            let digits = Array(number.national)
            values["tel-area-code"] = String(digits[0..<3])
            values["tel-local"] = String(digits[3...])
            values["tel-local-prefix"] = String(digits[3..<6])
            values["tel-local-suffix"] = String(digits[6...])
        }
        return values
    }

    static func fields(_ item: VaultItem, kind: String? = nil) -> [String: String] {
        guard item.reprompt == 0, item.isInActiveVault else { return [:] }
        if let kind, SafariFillRequest.sensitiveKinds.contains(kind) { return document(item, kind: kind) }
        var values: [String: String?] = [:]
        switch item.content {
        case .card(let c):
            let names = c.cardholderName?.split(separator: " ").map(String.init) ?? []
            values = ["cc-name": c.cardholderName, "cc-type": c.brand, "cc-given-name": names.first,
                      "cc-family-name": names.dropFirst().joined(separator: " "), "cc-number": c.number,
                      "cc-exp-month": c.expMonth, "cc-exp-year": c.expYear, "cc-csc": c.code]
            if let m = c.expMonth, let y = c.expYear { values["cc-exp"] = "\(m)/\(y)" }
        case .identity(let i):
            // Native Bitwarden identity fields mapped to HTML autocomplete tokens (WHATWG
            // HTML §4.10.18.7). Passport, licence and SSN are deliberately absent: they
            // need their own kind and a named confirmation per fill.
            values = ["honorific-prefix": i.title, "given-name": i.firstName, "additional-name": i.middleName, "family-name": i.lastName,
                      "name": [i.firstName, i.middleName, i.lastName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " "),
                      "address-line1": i.address1, "address-line2": i.address2, "address-line3": i.address3,
                      "street-address": [i.address1, i.address2, i.address3].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"),
                      "address-level1": i.state, "address-level2": i.city, "postal-code": i.postalCode,
                      "country": i.country, "country-name": i.country, "username": i.username, "organization": i.company, "tel": i.phone, "email": i.email]
            if let phone = i.phone {
                for (key, value) in phoneFields(phone, country: i.country) where values[key] == nil { values[key] = value }
            }
        case .login(let l):
            values = ["username": l.username, "current-password": l.password]
            // Identifier-first pages often label the username box only as an email field.
            if let username = l.username, username.contains("@") { values["email"] = username }
        default: break
        }
        var result = values.compactMapValues { $0 }.filter { !$0.value.isEmpty }
        for (key, value) in customFieldValues(item) { result[key] = value }
        return result
    }

    /// The item's custom fields a page may take by name, id or label
    /// (`SafariPageAnalysis.customAssignments`), keyed `customFieldKeyPrefix` + field name.
    ///
    /// - Text fields always; hidden fields, and links to a password or security code, only
    ///   when the user may see them: never for a re-prompt item (already refused above), and
    ///   for an organization item only when the server says `viewPassword` (no answer is no).
    /// - Never: links to a passport, licence or Social Security number, which need their own
    ///   kind and a named confirmation per fill; Boolean fields (no text to type); fields that
    ///   hold VaultPass's own data: settings (sign-in links, icons, priority, item type, tags) and
    ///   everything under `vaultpass:` (sections and template fields, national numbers included).
    /// - Bounded: the first `maxCustomFields` usable fields, names and values capped.
    private static let reservedFieldPrefix = "vaultpass:"

    static func customFieldValues(_ item: VaultItem,
                                  configuration: FieldIntegrationSettings = FieldIntegrations.current) -> [String: String] {
        guard item.reprompt == 0, item.isInActiveVault else { return [:] }
        switch item.content {
        case .login, .card, .identity: break
        default: return [:]
        }
        let mayReveal = item.organizationId == nil || item.access.viewPassword == true
        let documents: Set<LinkedFieldId> = [.identitySsn, .identityPassportNumber, .identityLicenseNumber]
        var out: [String: String] = [:]
        for field in item.metadataFields {
            guard out.count < SafariPageAnalysis.maxCustomFields else { break }
            let name = field.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = SafariPageAnalysis.customFieldKeyPrefix + name
            guard !name.isEmpty, name.count <= SafariPageAnalysis.maxCustomFieldName, out[key] == nil,
                  !LegacyNames.current(name.lowercased()).hasPrefix(Self.reservedFieldPrefix), configuration.feature(reading: name) == nil,
                  name.lowercased() != tagsFieldName else { continue }
            let value: String?
            switch field.type {
            case .text: value = field.value
            case .hidden: value = mayReveal ? field.value : nil
            case .linked:
                guard let target = field.linkedId, !documents.contains(target),
                      mayReveal || !LinkedFieldValue.isConcealed(target) else { continue }
                value = LinkedFieldValue.value(target, in: item.content)
            case .boolean: value = nil
            }
            guard let value, !value.isEmpty, value.count <= SafariPageAnalysis.maxCustomFieldValue else { continue }
            out[key] = value
        }
        return out
    }
}

// The App Group socket and code-signing checks exist only on macOS.
#if os(macOS)
import Darwin
import Security
import os

/// Bounded, authenticated local transport. No payload is logged or persisted.
nonisolated enum SafariSocket {
    static let limit = 256 * 1024
    static func path() throws -> String {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.us.myong.vaultpass") else { throw SafariFillError.unavailable }
        return root.appendingPathComponent(fileName).path
    }
    static func address(_ path: String) throws -> sockaddr_un {
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: a.sun_path) else { throw SafariFillError.invalid }
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        a.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return a
    }
    /// Whether `path` fits `sun_path` (104 bytes with its terminator). The App Group path
    /// grows with the user's home folder and does not fit for long account names.
    static func fitsAddress(_ path: String) -> Bool {
        (try? address(path)) != nil
    }

    static let fileName = "safari.sock"
    /// Set by the app when it could not open the socket, cleared when it could; the extension
    /// reads it to tell "not running" from "running but Safari's connection failed".
    static let failureKey = "safari.bridge.failure"

    private static let directoryLock = NSLock()

    /// Calls `bind` or `connect` on the socket path. A path too long for `sun_path` is reached
    /// relative to the container folder: the working directory is changed for that one call,
    /// under a lock, and restored. Only the socket's own file name is ever used relatively.
    static func withAddress(_ operation: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        let full = try path()
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        if var direct = try? address(full) {
            return withUnsafePointer(to: &direct) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation($0, size) } }
        }
        var relative = try address(fileName)
        let directory = (full as NSString).deletingLastPathComponent
        return try directoryLock.withLock {
            let previous = FileManager.default.currentDirectoryPath
            guard chdir(directory) == 0 else { throw SafariFillError.unavailable }
            defer { chdir(previous) }
            return withUnsafePointer(to: &relative) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation($0, size) } }
        }
    }

    static func configure(_ fd: Int32) {
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
    }
    static func peerToken(_ fd: Int32) -> Data? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout.size(ofValue: token) else { return nil }
        return withUnsafeBytes(of: &token) { Data($0) }
    }
    /// This process's own team, read once: it never changes while the process runs, and
    /// reading signing information from disk on every request was the slowest part of a fill.
    private static let ownTeam: String? = {
        var own: SecCode?
        var info: CFDictionary?
        var staticOwn: SecStaticCode?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &staticOwn) == errSecSuccess, let staticOwn,
              SecCodeCopySigningInformation(staticOwn, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else {
            // Ad-hoc ("Sign to Run Locally") builds carry no team; the bridge fails closed.
            Logger(subsystem: "com.vaultpass", category: "Safari").error("Safari bridge requires a build signed with a development team.")
            return nil
        }
        return team
    }()

    /// Same team, given identifier. Compiled once per identifier; SecRequirement is an
    /// immutable CF object and safe to share between threads.
    nonisolated(unsafe) private static let requirements: [String: SecRequirement] = {
        guard ownTeam != nil else { return [:] }
        var result: [String: SecRequirement] = [:]
        for identifier in ["us.myong.vaultpass", "us.myong.vaultpass.safari"] {
            var requirement: SecRequirement?
            let expression = "anchor apple generic and identifier \"\(identifier)\""
            if SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess, let requirement {
                result[identifier] = requirement
            }
        }
        return result
    }()

    /// A verified peer of one connection. `SecCode` is re-validated (cheaply, against the
    /// kernel's code-signing state) and the audit token compared before every request.
    nonisolated final class Peer {
        let token: Data
        let code: SecCode
        let identifier: String
        init(token: Data, code: SecCode, identifier: String) { self.token = token; self.code = code; self.identifier = identifier }
    }

    /// The Apple-anchored signature and identifier are checked by Security.framework;
    /// team identity comes from authenticated signing metadata, independent of certificate OU
    /// and optional Hardened Runtime flags (which vary with distribution signing).
    static func acceptsPeer(ownTeam: String?, peerTeam: String?, validSignature: Bool) -> Bool {
        guard validSignature, let ownTeam, !ownTeam.isEmpty else { return false }
        return peerTeam == ownTeam
    }

    static func verify(_ fd: Int32, identifier: String) -> Peer? {
        guard let requirement = requirements[identifier], let token = peerToken(fd) else { return nil }
        var peer: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: token] as CFDictionary, [], &peer) == errSecSuccess,
              let peer, SecCodeCheckValidity(peer, [], requirement) == errSecSuccess else { return nil }
        var signing: CFDictionary?
        var staticPeer: SecStaticCode?
        guard SecCodeCopyStaticCode(peer, [], &staticPeer) == errSecSuccess, let staticPeer,
              SecCodeCopySigningInformation(staticPeer, SecCSFlags(rawValue: kSecCSSigningInformation), &signing) == errSecSuccess,
              acceptsPeer(ownTeam: ownTeam,
                          peerTeam: (signing as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
                          validSignature: true) else { return nil }
        return Peer(token: token, code: peer, identifier: identifier)
    }

    /// Before each request on a kept connection: same process instance (audit token includes
    /// the pid version) and its code still valid under the same requirement.
    static func stillTrusted(_ fd: Int32, _ peer: Peer) -> Bool {
        guard let requirement = requirements[peer.identifier], peerToken(fd) == peer.token else { return false }
        return SecCodeCheckValidity(peer.code, [], requirement) == errSecSuccess
    }

    static func trusted(_ fd: Int32, identifier: String, token: Data? = nil) -> Bool {
        guard let peer = verify(fd, identifier: identifier) else { return false }
        return token.map { $0 == peer.token } ?? true
    }

    private static func remaining(_ fd: Int32, deadline: Date) throws {
        let seconds = deadline.timeIntervalSinceNow
        guard seconds > 0 else { throw SafariFillError.invalid }
        var timeout = timeval(tv_sec: Int(seconds), tv_usec: Int32(max(1, (seconds - floor(seconds)) * 1_000_000)))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
    }
    static func write(_ data: Data, to fd: Int32, deadline: Date = Date().addingTimeInterval(2)) throws {
        guard data.count <= limit else { throw SafariFillError.invalid }
        var size = UInt32(data.count).bigEndian
        let packet = withUnsafeBytes(of: &size) { Data($0) } + data
        try packet.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try remaining(fd, deadline: deadline)
                let n = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                guard n > 0 else { throw SafariFillError.invalid }; offset += n
            }
        }
    }
    static func read(_ fd: Int32, maximum: Int = limit, deadline: Date = Date().addingTimeInterval(2)) throws -> Data {
        func exact(_ count: Int) throws -> Data {
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { buffer in
                var offset = 0
                while offset < count {
                    try remaining(fd, deadline: deadline)
                    let n = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), count - offset)
                    guard n > 0 else { throw SafariFillError.invalid }; offset += n
                }
            }
            return data
        }
        let header = try exact(4)
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard count > 0, count <= maximum else { throw SafariFillError.invalid }
        return try exact(count)
    }
    /// Opens and verifies a connection to the app: the app's signature first, then the app's
    /// nonce, which the first request echoes. Later requests reuse the connection.
    static func connect() throws -> (fd: Int32, peer: Peer, nonce: Data) {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SafariFillError.invalid }
        do {
            configure(fd)
            let connected = try withAddress { Darwin.connect(fd, $0, $1) }
            // No listener: VaultPass is not running (or another build owns the endpoint).
            guard connected == 0 else { throw SafariFillError.unavailable }
            guard let peer = verify(fd, identifier: "us.myong.vaultpass") else { throw SafariFillError.untrusted }
            let nonce = try read(fd, maximum: 64, deadline: Date().addingTimeInterval(2))
            guard nonce.count == 32, stillTrusted(fd, peer) else { throw SafariFillError.invalid }
            return (fd, peer, nonce)
        } catch {
            close(fd)
            throw error
        }
    }
}

/// How long each side of the socket waits. The app answers "appBusy" when its main thread did
/// not begin a request in time; that request then never runs. The extension waits longer than
/// the app ever takes, so it hears that answer instead of guessing.
nonisolated enum SafariPatience {
    /// The app's main thread must begin a request within this time...
    static let start: TimeInterval = 2
    /// ...or this, for the request that follows an "appBusy" answer on the same connection.
    static let startAfterBusy: TimeInterval = 5
    /// A request that began must finish within this time, or the connection closes unanswered.
    static let finish: TimeInterval = 3
    static let answer: TimeInterval = startAfterBusy + finish + 1
}

/// One request's place in the connection's queue. Cancelling it (the popover closed, or a newer
/// listing started) stops it before it is sent, or ends the wait for its reply at once, so it
/// never holds up the request the user is waiting for.
nonisolated final class SafariRequestTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var fd: Int32 = -1

    func cancel() {
        lock.withLock {
            cancelled = true
            // Wakes a blocked read. `detach` runs before the descriptor is closed, so this
            // never reaches a reused descriptor number.
            if fd >= 0 { shutdown(fd, SHUT_RDWR) }
        }
    }
    func check() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
    func attach(_ descriptor: Int32) throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            fd = descriptor
        }
    }
    func detach() { lock.withLock { fd = -1 } }
}

/// The extension's one connection to the app, kept open between requests (connecting and
/// verifying both signatures cost more than a whole listing). Blocking socket I/O runs on its
/// own serial queue, never on the cooperative pool. All state is confined to that queue.
nonisolated final class SafariConnection: @unchecked Sendable {
    /// An open connection. `trusted` re-checks the peer's audit token and code signature.
    nonisolated struct Link {
        let fd: Int32
        var nonce: Data?
        let trusted: () -> Bool
    }
    static let shared = SafariConnection()
    private static let log = Logger(subsystem: "com.vaultpass", category: "Safari")
    private let queue = DispatchQueue(label: "com.vaultpass.safari.connection", qos: .userInitiated)
    private let makeLink: () throws -> Link
    private var link: Link?

    /// `makeLink` is replaced only in tests; the default verifies the app's signature.
    init(makeLink: @escaping () throws -> Link = { try SafariConnection.appLink() }) { self.makeLink = makeLink }

    static func appLink() throws -> Link {
        let opened = try SafariSocket.connect()
        let (fd, peer) = (opened.fd, opened.peer)
        return Link(fd: fd, nonce: opened.nonce, trusted: { SafariSocket.stillTrusted(fd, peer) })
    }

    func request(_ data: Data, timeout: TimeInterval = SafariPatience.answer) async throws -> Data {
        let ticket = SafariRequestTicket()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: Result { try self.perform(data, timeout: timeout, ticket: ticket) }) }
            }
        } onCancel: {
            ticket.cancel()
        }
    }

    /// Connects ahead of the first request, while the popover still looks up Safari's tab.
    /// Sends nothing; the app closes a connection that stays unused.
    func warm() {
        queue.async {
            self.dropIfClosed()
            guard self.link == nil else { return }
            do { self.link = try self.makeLink() } catch {
                // Not shown here: the request that follows meets the same problem and reports it.
                Self.log.debug("Early connection failed: \(String(describing: type(of: error)), privacy: .public)")
            }
        }
    }

    /// Any failure drops the connection, so a later request never reads bytes left over from
    /// a failed or timed-out one. A request that was sent is never sent again: the app may
    /// have carried it out (a fill uses up its grant, a save opens a sheet).
    private func perform(_ data: Data, timeout: TimeInterval, ticket: SafariRequestTicket) throws -> Data {
        while true {
            try ticket.check()
            dropIfClosed()
            let reused = link != nil
            var sent = false
            do {
                return try exchange(data, timeout: timeout, ticket: ticket, sent: &sent)
            } catch {
                drop()
                try ticket.check()
                // Only an unsent request on a kept connection gets one fresh connection; the
                // second pass is never `reused`, so this loop ends.
                guard !sent, reused, (error as? SafariFillError) == .invalid else { throw error }
            }
        }
    }

    private func exchange(_ data: Data, timeout: TimeInterval, ticket: SafariRequestTicket, sent: inout Bool) throws -> Data {
        let current = try link ?? makeLink()
        link = current
        try ticket.attach(current.fd)
        defer { ticket.detach() }
        guard current.trusted() else { throw SafariFillError.invalid }
        let deadline = Date().addingTimeInterval(timeout)
        // Only the first request carries the nonce; it proves this connection's handshake.
        // A frame that was not written whole is never acted on by the app.
        try SafariSocket.write((current.nonce ?? Data()) + data, to: current.fd, deadline: deadline)
        sent = true
        link?.nonce = nil
        let response: Data
        do { response = try SafariSocket.read(current.fd, deadline: deadline) } catch { throw SafariFillError.noAnswer }
        guard current.trusted() else { throw SafariFillError.invalid }
        return response
    }

    /// The app closes idle connections, and quitting closes all: noticed before sending, so a
    /// request is not lost to a connection that ended earlier. Waiting bytes answer nothing.
    private func dropIfClosed() {
        guard let link else { return }
        var byte: UInt8 = 0
        let count = recv(link.fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        if count >= 0 || (errno != EAGAIN && errno != EWOULDBLOCK) { drop() }
    }

    private func drop() {
        if let link { close(link.fd) }
        link = nil
    }
}

/// "Save Login" and the popup's password generator. The app opens a sheet the user must
/// confirm; nothing is saved silently, and no stored password is ever sent to the page.
#endif

nonisolated enum SafariSavePolicy {
    static let maxUsername = 512
    static let maxPassword = 1024
    /// Unconfirmed credentials are dropped after this long, or at lock / account switch.
    static let pendingLifetime: TimeInterval = 300
    /// A generated password whose popup never asks to save still reaches the save sheet.
    static let generatedFallbackDelay: TimeInterval = 15

    static func acceptsUsername(_ value: String) -> Bool {
        value.count <= maxUsername && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
    static func acceptsPassword(_ value: String) -> Bool {
        value.count <= maxPassword && !value.unicodeScalars.contains { $0.value == 0 }
    }

    /// The same URI rules as filling: only logins whose own URIs match the page.
    static func candidates(_ items: [VaultItem], origin: String) -> [VaultItem] {
        guard let site = SafariItemIndex.site(ofOrigin: origin) else { return [] }
        // The full URI match is costly: only logins saved for the same site get that far.
        var siteOfHost: [String: String] = [:]
        func sameSite(_ uri: LoginURI) -> Bool {
            guard let host = SafariItemIndex.webHost(uri) else { return false }
            if let known = siteOfHost[host] { return known == site }
            let found = SafariItemIndex.site(host)
            siteOfHost[host] = found
            return found == site
        }
        return items.filter { item in
            guard item.isInActiveVault, case .login(let login) = item.content else { return false }
            return login.uris.contains { sameSite($0) && $0.matches(service: origin) }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Update the login with the same username; otherwise propose a new login.
    static func defaultTarget(_ candidates: [VaultItem], username: String) -> VaultItem? {
        let wanted = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        return candidates.first { item in
            guard case .login(let login) = item.content else { return false }
            return login.username?.caseInsensitiveCompare(wanted) == .orderedSame
        }
    }

    /// What the save sheet proposes for a submitted login.
    nonisolated enum Decision: Equatable {
        /// No editable login of this site has that user name.
        case saveNew
        /// Same user name, another password: "Update password for <item>". The edit keeps
        /// the old password in history (`PasswordHistoryRule`).
        case update(itemID: String)
        /// Same user name and password: nothing to save; the sheet still names the item.
        case unchanged(itemID: String)
    }

    /// The match decision. `candidates` are this site's logins (`candidates(_:origin:)`); one
    /// the user may not edit (a read-only collection) is never proposed, so the submitted login
    /// is offered as a new one instead.
    static func decision(_ candidates: [VaultItem], username: String, password: String,
                         canEdit: (VaultItem) -> Bool = { _ in true }) -> Decision {
        guard let item = defaultTarget(candidates.filter(canEdit), username: username),
              case .login(let login) = item.content else { return .saveNew }
        return password == (login.password ?? "") ? .unchanged(itemID: item.id) : .update(itemID: item.id)
    }

    nonisolated enum Change: Equatable {
        case username(from: String?, to: String)
        /// The previous password moves to password history through the normal edit path.
        case password
    }

    static func changes(to item: VaultItem, username: String, password: String) -> [Change] {
        guard case .login(let login) = item.content else { return [] }
        var result: [Change] = []
        let typed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty, typed != (login.username ?? "") { result.append(.username(from: login.username, to: typed)) }
        if password != (login.password ?? "") { result.append(.password) }
        return result
    }

    static func suggestedName(origin: String) -> String {
        let host = URLComponents(string: origin)?.host ?? origin
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    nonisolated enum CharacterClass: Hashable, Sendable { case upper, lower, digit, special }

    /// The simple part of a page's `passwordrules` (WebKit Password Manager Resources
    /// syntax) and its minlength/maxlength. Custom special-character sets cannot be honoured
    /// by the generator's fixed symbol set, so they turn symbols off unless symbols are required.
    nonisolated struct Rules: Equatable, Sendable {
        var minLength: Int?
        var maxLength: Int?
        var required: Set<CharacterClass> = []
        var allowed: Set<CharacterClass>?
        var limitedSpecial = false
        var isEmpty: Bool { minLength == nil && maxLength == nil && required.isEmpty && allowed == nil }
    }

    static func rules(_ text: String?, minLength: Int?, maxLength: Int?) -> Rules {
        var rules = Rules(minLength: minLength.flatMap { $0 > 0 ? $0 : nil }, maxLength: maxLength.flatMap { $0 > 0 ? $0 : nil })
        for clause in (text ?? "").split(separator: ";") {
            let parts = clause.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "minlength": if let n = Int(parts[1]) { rules.minLength = max(rules.minLength ?? 0, n) }
            case "maxlength": if let n = Int(parts[1]) { rules.maxLength = min(rules.maxLength ?? Int.max, n) }
            case "required", "allowed":
                var classes = Set<CharacterClass>()
                for token in parts[1].split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                    switch token {
                    case "upper": classes.insert(.upper)
                    case "lower": classes.insert(.lower)
                    case "digit": classes.insert(.digit)
                    case "special": classes.insert(.special)
                    case "ascii-printable", "unicode": classes.formUnion([.upper, .lower, .digit, .special])
                    default:
                        guard token.hasPrefix("["), token.hasSuffix("]") else { continue }
                        for character in token.dropFirst().dropLast() {
                            if character.isUppercase { classes.insert(.upper) }
                            else if character.isLowercase { classes.insert(.lower) }
                            else if character.isNumber { classes.insert(.digit) }
                            else { classes.insert(.special); rules.limitedSpecial = true }
                        }
                    }
                }
                if parts[0] == "required" { rules.required.formUnion(classes) }
                else { rules.allowed = (rules.allowed ?? []).union(classes) }
            default: continue
            }
        }
        // No "allowed" clause means any printable ASCII; required classes are always allowed.
        if rules.allowed != nil { rules.allowed?.formUnion(rules.required) }
        return rules
    }
}

/// Actor-confined one-use capabilities contain coordinates and IDs, never values.
/// The remembered "last used" and "Sign in with" hints are item IDs held in app memory
/// for the current vault generation only; nothing is written to extension storage.
// The socket session to the Mac app; the iOS web extension talks to its native handler instead.
#if os(macOS)
actor SafariFillSession {
    nonisolated struct Grant: Sendable {
        let item: String; let origin: String; let top: String; let kind: String
        let tab: Int; let frame: Int; let generation: UInt64; let expires: Date
        /// Until then a fill may still use this grant after `expires`, or for another frame of
        /// the same tab and top page, once the item is matched again against the fill's own
        /// target: the check a new listing would make, without its round trip.
        let renewable: Date
        /// The vault context the listing was ordered by. A fill or row action that names no
        /// context is checked against this one, always under the configuration as it is at
        /// that moment (so no revision needs comparing: every check is a fresh one).
        var context: String? = nil
    }
    /// The provider login a user is about to use after choosing a linked site item.
    nonisolated struct SignInHint: Sendable {
        let provider: String; let generation: UInt64; let expires: Date
    }

    /// Opening the popover lists once (twice when the page's kind differs from the last one)
    /// and an old row renews its grant once; 60 keeps that fast without allowing a scrape.
    static let requestsPerMinute = 60
    static let grantLifetime: TimeInterval = 20
    /// A popover left open this long still fills in one request; older grants are gone.
    static let grantRenewalWindow: TimeInterval = 300
    /// Grants kept at most; expired ones go first when the bound is reached.
    static let maxGrants = 400
    static let signInHintLifetime: TimeInterval = 300

    private var grants: [String: Grant] = [:]
    /// What a listing needs that depends only on the vault state and the target page, kept
    /// for the index it was made with; grants and order (recent, suggested) stay per request.
    private var listings: [ListingKey: Listing] = [:]
    // One ordering only. Never retain grants, selected context or generated response data.
    private struct Ordering {
        let key: ListingKey
        let order: LoginOrder
        let usage: [String: Date]
        let ranked: [LoginMatchRanking.Ranked]
    }
    private var lastOrdering: Ordering?
    private(set) var orderingHits = 0
    /// Listings worked out so far; tests check that an unchanged vault reuses them.
    private(set) var listingsBuilt = 0
    private var hints: [Int: (hint: SignInHint, created: Date)] = [:]
    private var lastUsed: [String: String] = [:]
    /// The login filled last in each tab, for the one-time-code step that follows it.
    private var tabLogins: [Int: (item: String, expires: Date)] = [:]
    private var memoryGeneration: UInt64?
    private var window = Date.distantPast
    private var count = 0
    /// Rebuilt only when the vault's items, the field-name settings or the equivalent domains change.
    private var index: SafariItemIndex?
    private var indexSettings: [String] = []
    private var indexRevision: UInt64?
    /// Passes over the whole vault taken so far; tests check that known revisions skip them.
    private(set) var fingerprintsTaken = 0
    /// Counts `forget()`, so an index prepared for a session that ended meanwhile is dropped.
    private(set) var forgotten: UInt64 = 0
    private let signposter = OSSignposter(subsystem: "com.vaultpass", category: "SafariPerformance")

    /// The index for this vault state. `revision`, when the caller has a counter that changes
    /// with the vault, saves even the cheap pass over all items; without it the fingerprint
    /// decides. After an edit only the changed items are parsed again.
    func index(for items: [VaultItem], revision: UInt64? = nil) -> SafariItemIndex {
        let integrations = FieldIntegrations.current
        // Equivalent domains decide which site keys a page looks up: a sync that changes them
        // must not leave listings cached from the old groups.
        let domains = URIMatchEnvironment.shared.equivalentDomains
        let settings = integrations.readNames(.priority) + integrations.readNames(.signIn)
            + ["equivalent-domains:\(domains.fingerprint)"]
        let sameSettings = settings == indexSettings
        if let index, sameSettings, let revision, revision == indexRevision { return index }
        let fingerprint = SafariItemIndex.fingerprint(items, settings: settings, revision: revision)
        fingerprintsTaken += 1
        indexRevision = revision
        if let index, index.fingerprint == fingerprint { return index }
        let state = signposter.beginInterval("index-build")
        // The field names decide which field is a link, so a change of settings starts over.
        let built = SafariItemIndex(items: items, fingerprint: fingerprint, previous: sameSettings ? index : nil,
                                    equivalentDomains: domains)
        signposter.endInterval("index-build", state)
        index = built
        indexSettings = settings
        return built
    }

    /// Builds the index right after unlock, so the first popover does not wait for it.
    /// `ticket` is `forgotten` as read before the items were: a lock in between wins.
    func prewarm(_ items: [VaultItem], revision: UInt64? = nil, ticket: UInt64) {
        guard ticket == forgotten, !items.isEmpty else { return }
        _ = index(for: items, revision: revision)
    }

    /// Navigation or screen changes: outstanding grants are void, remembered order stays.
    func invalidate() { grants.removeAll() }

    nonisolated struct ListingKey: Hashable {
        let index: Int; let generation: UInt64
        let kind: String; let origin: String; let topOrigin: String; let confirmHTTP: Bool; let confirmFrame: Bool
    }
    nonisolated struct Listing {
        let eligible: [VaultItem]
        let matches: [String: LoginURIMatch]
        let links: [String: SafariFillProjection.SignIn]
        /// Row fields that depend on the item and the origin only, made when first shown.
        var rows: [String: [String: Any]] = [:]
    }

    /// The eligible items and sign-in links for this request's target, reused while the index
    /// (vault items and field settings) and session generation are unchanged.
    private func cachedListing(for request: SafariFillRequest, lookup: SafariItemIndex, items: [VaultItem],
                         generation: UInt64) -> (key: ListingKey, listing: Listing) {
        let key = ListingKey(index: lookup.fingerprint, generation: generation, kind: request.kind, origin: request.origin,
                             topOrigin: request.topOrigin, confirmHTTP: request.confirmHTTP, confirmFrame: request.confirmFrame)
        if let known = listings[key] { return (key, known) }
        // Another index or generation makes every kept listing stale.
        if listings.keys.contains(where: { $0.index != key.index || $0.generation != generation }) {
            listings.removeAll()
            lastOrdering = nil
        } else if listings.count >= 64, let victim = listings.keys.first {
            listings.removeValue(forKey: victim)
        }
        // Resolve each URI once for listing and ordering. Delivery still independently
        // revalidates eligibility on the current item and origin.
        var matches: [String: LoginURIMatch] = [:]
        let eligible = lookup.candidates(for: request, in: items).filter { item in
            guard request.kind == "login" || request.kind == "otp" else {
                return SafariFillProjection.eligible(item, request: request)
            }
            guard item.reprompt == 0, item.isInActiveVault, case .login(let login) = item.content,
                  request.kind == "login" || SafariFillProjection.hasCode(login),
                  let match = LoginMatchRanking.bestMatch(for: item, services: [request.origin]) else { return false }
            matches[item.id] = match
            return true
        }
        var total = listings.values.reduce(eligible.count) { $0 + $1.eligible.count }
        while total > 30_000, let victim = listings.keys.first {
            total -= listings.removeValue(forKey: victim)?.eligible.count ?? 0
        }
        let links = request.kind == "login" ? signIns(for: eligible, index: lookup, items: items) : [:]
        let made = Listing(eligible: eligible, matches: matches, links: links)
        listings[key] = made
        listingsBuilt += 1
        return (key, made)
    }

    /// Lock, sign-out and account switch: forget every grant and remembered item ID.
    func forget() {
        forgotten &+= 1
        grants.removeAll(); hints.removeAll(); lastUsed.removeAll(); tabLogins.removeAll()
        memoryGeneration = nil; index = nil; indexRevision = nil; listings.removeAll(); lastOrdering = nil
    }

    func handlePending(_ data: Data, peerTrusted: Bool, generation: UInt64,
                       items: @Sendable () async throws -> [VaultItem],
                       currentGeneration: @Sendable () async -> UInt64,
                       oneTimeCode: @Sendable (_ seed: String) async throws -> String = { _ in throw SafariFillError.invalid }) async throws -> Data {
        try await handlePending(data, peerTrusted: peerTrusted, generation: generation,
                                revisioned: { (items: try await items(), revision: nil) }, currentGeneration: currentGeneration, oneTimeCode: oneTimeCode)
    }

    /// `revisioned`: the items with the vault's items revision, read together, so an unchanged
    /// vault is matched without a pass over every item.
    func handlePending(_ data: Data, peerTrusted: Bool, generation: UInt64,
                       revisioned: @Sendable () async throws -> (items: [VaultItem], revision: UInt64?),
                       currentGeneration: @Sendable () async -> UInt64,
                       oneTimeCode: @Sendable (_ seed: String) async throws -> String = { _ in throw SafariFillError.invalid },
                       contexts: SafariContextState? = nil) async throws -> Data {
        guard peerTrusted else { throw SafariFillError.invalid }
        let (snapshot, revision) = try await revisioned()
        guard await currentGeneration() == generation else { invalidate(); throw SafariFillError.invalid }
        let request = try SafariFillRequest.decode(data)
        var response = try handle(data, peerTrusted: true, generation: generation, items: snapshot, revision: revision, contexts: contexts)
        if request.action == "fill", request.kind == "otp" {
            // handle() has already matched itemID to the single-use grant, origin and eligibility.
            // The code is computed here, for the one chosen item only.
            guard let item = index(for: snapshot, revision: revision).item(request.itemID, in: snapshot), case .login(let login) = item.content,
                  let seed = login.totp else { throw SafariFillError.invalid }
            // Only the current code leaves the app, never the seed.
            let code = try await oneTimeCode(seed)
            let object: [String: Any] = ["version": 1, "status": "ok", "fields": ["one-time-code": code]]
            response = try JSONSerialization.data(withJSONObject: object)
        }
        guard await currentGeneration() == generation else { invalidate(); throw SafariFillError.invalid }
        return response
    }

    /// Shared per-minute budget for every request kind, including save and generate.
    func admit(now: Date = Date()) throws {
        if now.timeIntervalSince(window) >= 60 { window = now; count = 0 }
        count += 1
        guard count <= Self.requestsPerMinute else { throw SafariFillError.invalid }
    }

    /// The toolbar badge asks on tab switches and navigations, so it has a budget of its own:
    /// a busy page cannot use up the popover's, and each request costs a cached listing at most.
    static let countsPerMinute = 240
    private var countWindow = Date.distantPast
    private var countsAdmitted = 0

    /// Toolbar badge: how many logins the popover would list for this top page. Only a number
    /// leaves the app and no grant is made, so nothing can be filled with this reply.
    func matchCount(_ data: Data, peerTrusted: Bool, generation: UInt64, items: [VaultItem], revision: UInt64? = nil,
                    now: Date = Date()) throws -> Data {
        guard peerTrusted else { throw SafariFillError.invalid }
        if now.timeIntervalSince(countWindow) >= 60 { countWindow = now; countsAdmitted = 0 }
        countsAdmitted += 1
        guard countsAdmitted <= Self.countsPerMinute else { throw SafariFillError.invalid }
        let r = try SafariFillRequest.decode(data)
        guard r.action == "count", r.origin == r.topOrigin else { throw SafariFillError.invalid }
        let listing = cachedListing(for: r, lookup: index(for: items, revision: revision), items: items, generation: generation).listing
        return try JSONSerialization.data(withJSONObject: ["version": 1, "status": "ok", "count": listing.eligible.count] as [String: Any])
    }

    /// Row icons (`icons`) have a budget of their own, as the badge does: the popover asks as
    /// rows appear, and an answer holds no secret.
    static let iconsPerMinute = 240
    /// Rows per icons request; the popover splits longer lists.
    static let maxIconItems = SafariFillRequest.maxIconItems
    private var iconWindow = Date.distantPast
    private var iconsAdmitted = 0

    /// The popover's row icons: the items whose listing grants check out as a row action's do
    /// (`rowItem`: session, renewal window, tab, top page, frame origin, kind, item), still
    /// listed for this target (`SafariFillProjection.eligible`) and shown by the window's
    /// context. Grants are not used up. A row that does not check out is left out instead of
    /// failing the request, so one stale row costs no other row its icon. Only items leave
    /// here; the caller answers with icons the app already holds in memory.
    func iconItems(_ r: SafariFillRequest, generation: UInt64, items: [VaultItem], revision: UInt64? = nil,
                   now: Date = Date(), contexts: SafariContextState? = nil) throws -> [VaultItem] {
        if now.timeIntervalSince(iconWindow) >= 60 { iconWindow = now; iconsAdmitted = 0 }
        iconsAdmitted += 1
        guard iconsAdmitted <= Self.iconsPerMinute else { throw SafariFillError.invalid }
        guard r.action == "icons", let tab = r.tabID, let itemIDs = r.itemIDs, let requestIDs = r.requestIDs,
              itemIDs.count == requestIDs.count, itemIDs.count <= Self.maxIconItems else { throw SafariFillError.invalid }
        let lookup = index(for: items, revision: revision)
        var found: [VaultItem] = []
        for (itemID, requestID) in zip(itemIDs, requestIDs) {
            guard let grant = grants[requestID], grant.generation == generation, grant.renewable > now, grant.tab == tab,
                  grant.top == r.topOrigin, grant.origin == r.origin, grant.kind == r.kind, grant.item == itemID,
                  let item = lookup.item(grant.item, in: items), SafariFillProjection.eligible(item, request: r),
                  contexts?.allows(item, contextID: r.context ?? grant.context) ?? true,
                  !found.contains(where: { $0.id == item.id }) else { continue }
            found.append(item)
        }
        return found
    }

    /// The popover's row actions (copy, reveal): the item a listing grant names, checked as a
    /// fill checks it (session, tab, top page, frame origin, kind, item, renewal window) but
    /// not used up, so the row still fills afterwards. The item must still be saved for this
    /// page. Which of its values may leave is decided by the caller (`SafariRowAccess`), which
    /// also sees reprompt and collection permissions.
    func rowItem(_ r: SafariFillRequest, generation: UInt64, items: [VaultItem], revision: UInt64? = nil,
                 now: Date = Date(), contexts: SafariContextState? = nil) throws -> VaultItem {
        guard SafariFillRequest.rowFields[r.action] != nil, let id = r.requestID, let tab = r.tabID, let grant = grants[id],
              grant.generation == generation, grant.renewable > now, grant.tab == tab, grant.top == r.topOrigin,
              grant.origin == r.origin, grant.kind == r.kind, grant.item == r.itemID else { throw SafariFillError.invalid }
        guard let item = index(for: items, revision: revision).item(grant.item, in: items), item.isInActiveVault,
              case .login(let login) = item.content, login.uris.contains(where: { $0.matches(service: r.origin) }),
              contexts?.allows(item, contextID: r.context ?? grant.context) ?? true else {
            throw SafariFillError.noLongerListed
        }
        return item
    }

    /// `contexts`: the saved vault contexts and the unlocked account. A listing is ordered (or
    /// narrowed) by the context it names; a fill is checked against the context it names (else
    /// the one its grant was listed under) under the configuration as it is now. Nil, or no
    /// contexts: everything exactly as without them.
    func handle(_ data: Data, peerTrusted: Bool, generation: UInt64, items: [VaultItem], revision: UInt64? = nil, now: Date = Date(),
                contexts: SafariContextState? = nil) throws -> Data {
        guard peerTrusted else { throw SafariFillError.invalid }
        try admit(now: now)
        let r = try SafariFillRequest.decode(data)
        if r.action == "passkeys" {
            // Counts and names only: no grant, hint or "last used" entry is made or touched.
            return try JSONSerialization.data(withJSONObject: SafariFillProjection.passkeyAnswer(items, origin: r.origin))
        }
        guard ["summaries", "fill"].contains(r.action) else { throw SafariFillError.invalid }
        guard let tab = r.tabID, let frame = r.frameID, tab >= 0, frame >= 0 else { throw SafariFillError.invalid }
        if memoryGeneration != generation {
            hints.removeAll(); lastUsed.removeAll(); tabLogins.removeAll(); memoryGeneration = generation
        }
        grants = grants.filter { $0.value.renewable > now && $0.value.generation == generation }
        if generation != listings.keys.first?.generation { listings.removeAll(); lastOrdering = nil }
        hints = hints.filter { $0.value.hint.expires > now && $0.value.hint.generation == generation }
        tabLogins = tabLogins.filter { $0.value.expires > now }
        let recentKey = r.kind + " " + r.origin
        var response: [String: Any] = ["version": 1, "status": "ok"]
        let lookup = index(for: items, revision: revision)
        if r.action == "summaries" {
            let (key, found) = cachedListing(for: r, lookup: lookup, items: items, generation: generation)
            var kept = found
            let eligible = kept.eligible, links = kept.links
            let suggested = r.kind == "login" ? suggestedProvider(tab: tab) : nil
            // After a password fill, the second step of the same sign-in asks for that login's code.
            // The tab decides first: the code page may be on another host of the same site.
            let justUsed = r.kind == "otp" ? tabLogins[tab]?.item : nil
            let recent = justUsed ?? lastUsed[recentKey] ?? (r.kind == "otp" ? lastUsed["login " + r.origin] : nil)
            let order = SharedPreferences.loginOrder()
            let usage = LoginUsage.lastUsed()
            let reusable = suggested == nil && recent == nil && eligible.count <= 30_000
            let matched: [LoginMatchRanking.Ranked]
            if reusable, let cached = lastOrdering, cached.key == key, cached.order == order, cached.usage == usage {
                matched = cached.ranked
                orderingHits &+= 1
            } else {
                matched = SafariFillProjection.order(eligible, origin: r.origin, suggested: suggested ?? justUsed,
                                                     recent: recent, order: order, lastUsed: usage, listingMatches: kept.matches)
                lastOrdering = reusable ? Ordering(key: key, order: order, usage: usage, ranked: matched) : nil
            }
            // Only grants for rows that are listed are made: "only this context" also limits fills.
            let context = contexts?.order(for: r.context)
            let ordered = context.map { $0.apply(matched) } ?? matched
            var rows: [[String: Any]] = []
            // Over the cap, the oldest go first (by when they stop being renewable), leaving room
            // for this list: dropping every grant made the rows of an open popover fail to fill.
            if grants.count + min(ordered.count, 100) > Self.maxGrants {
                let excess = grants.count + min(ordered.count, 100) - Self.maxGrants
                for (id, _) in grants.sorted(by: { $0.value.renewable < $1.value.renewable }).prefix(excess) { grants[id] = nil }
            }
            for entry in ordered.prefix(100) {
                let item = entry.item
                let id = UUID().uuidString
                grants[id] = Grant(item: item.id, origin: r.origin, top: r.topOrigin, kind: r.kind, tab: tab, frame: frame,
                                   generation: generation, expires: now.addingTimeInterval(Self.grantLifetime),
                                   renewable: now.addingTimeInterval(Self.grantRenewalWindow),
                                   context: context?.context.id)
                var row: [String: Any]
                if let known = kept.rows[item.id] {
                    row = known
                } else {
                    row = Self.baseRow(entry, request: r, signIn: links[item.id]?.label)
                    kept.rows[item.id] = row
                }
                row["requestID"] = id
                if item.id == suggested { row["suggested"] = true }
                if item.id == recent { row["recent"] = true }
                rows.append(row)
            }
            listings[key] = kept
            response["items"] = rows
        } else {
            guard r.action == "fill", let id = r.requestID, let grant = grants.removeValue(forKey: id),
                  grant.generation == generation, grant.tab == tab, grant.top == r.topOrigin, grant.kind == r.kind,
                  grant.item == r.itemID else { throw SafariFillError.invalid }
            // Exactly what was listed, while fresh: as before. Otherwise the grant is renewed in
            // this request (an old popover, or a card fill moved into a payment frame), so the
            // item must match this fill's own origin again, as a new listing would require.
            let exact = grant.expires > now && grant.frame == frame && grant.origin == r.origin
            guard exact || (r.renew == true && grant.renewable > now) else { throw SafariFillError.invalid }
            guard let item = lookup.item(grant.item, in: items), SafariFillProjection.eligible(item, request: r),
                  exact || lookup.candidates(for: r, in: items).contains(where: { $0.id == item.id }) else {
                throw exact ? SafariFillError.invalid : SafariFillError.noLongerListed
            }
            // The window's context now (the fill's own, else the listing's), under the saved
            // configuration now: a login that an "only this context" choice or rule made after
            // the listing hides is no longer listed, so its grant fills nothing, renewed or not.
            guard contexts?.allows(item, contextID: r.context ?? grant.context) ?? true else {
                throw SafariFillError.noLongerListed
            }
            let link = r.kind == "login" ? signIns(for: [item], index: lookup, items: items)[item.id] : nil
            if let link, case .login(let login) = item.content, login.password == nil {
                // Nothing to type on this site: name the button to press, and list the
                // provider first when its own page asks next. Its values are not sent here.
                if let provider = link.providerID, r.privateWindow != true {
                    hints[tab] = (SignInHint(provider: provider, generation: generation,
                                             expires: now.addingTimeInterval(Self.signInHintLifetime)), now)
                }
                response["fields"] = [String: String]()
                response["signIn"] = link.label
            } else {
                response["fields"] = r.kind == "otp" ? [String: String]() : SafariFillProjection.fields(item, kind: r.kind)
                if hints[tab]?.hint.provider == item.id { hints[tab] = nil }
            }
            // A private window leaves nothing behind, not even in memory.
            if r.privateWindow != true {
                if lastUsed.count >= 500 { lastUsed.removeAll() }
                lastUsed[recentKey] = item.id
                if r.kind == "login" {
                    if tabLogins.count >= 100 { tabLogins.removeAll() }
                    tabLogins[tab] = (item.id, now.addingTimeInterval(Self.signInHintLifetime))
                }
            }
        }
        var encoded = try JSONSerialization.data(withJSONObject: response)
        if encoded.count > SafariSocket.limit, let rows = response["items"] as? [[String: Any]] {
            // Unusually long names: the list matters more than finding rows by host or tag.
            response["items"] = rows.map { $0.filter { $0.key != "keywords" } }
            encoded = try JSONSerialization.data(withJSONObject: response)
        }
        guard encoded.count <= SafariSocket.limit else { throw SafariFillError.invalid }
        return encoded
    }

    /// The row fields that depend only on the item and the listing's origin. Only what the
    /// list shows; no code is computed or flagged per row.
    nonisolated private static func baseRow(_ entry: LoginMatchRanking.Ranked, request r: SafariFillRequest, signIn: String?) -> [String: Any] {
        let item = entry.item
        let summary = SafariFillProjection.summary(item, signIn: signIn, otp: false)
        var row: [String: Any] = ["id": summary.id, "title": summary.title]
        if let subtitle = summary.subtitle { row["subtitle"] = subtitle }
        if let last4 = summary.last4 { row["last4"] = last4 }
        if let signIn = summary.signIn { row["signIn"] = signIn }
        if item.isFavorite { row["favorite"] = true }
        if r.kind == "login" || r.kind == "otp" {
            if let host = entry.reason.displayedSavedHost { row["host"] = String(host.prefix(253)) }
            if !entry.reason.isAutoSelectable { row["sibling"] = true }
        }
        if r.kind == "login", case .login(let login) = item.content, SafariFillProjection.hasPasskey(login, origin: r.origin) {
            row["passkey"] = true
        }
        let keywords = SafariFillProjection.keywords(item)
        if !keywords.isEmpty { row["keywords"] = keywords }
        return row
    }

    /// This tab's hint first; a provider page opened as a separate sign-in window has its
    /// own tab, so fall back to the newest hint. Either way it only reorders items that
    /// already match this page by their own URIs.
    private func suggestedProvider(tab: Int) -> String? {
        if let own = hints[tab] { return own.hint.provider }
        return hints.values.max { $0.created < $1.created }?.hint.provider
    }

    /// Only listed items that link are read, and only the items on their chains.
    private func signIns(for candidates: [VaultItem], index: SafariItemIndex, items: [VaultItem]) -> [String: SafariFillProjection.SignIn] {
        let linking = candidates.filter { index.linked.contains($0.id) }
        guard !linking.isEmpty else { return [:] }
        var metadata: [String: ItemMetadata] = [:]
        var chain: [String: VaultItem] = [:]
        for start in linking {
            var current: VaultItem? = start
            var steps = 0
            while let node = current, metadata[node.id] == nil, steps <= 16 {
                let meta = node.itemMetadata
                metadata[node.id] = meta
                chain[node.id] = node
                current = index.item(meta.signInItemID, in: items)
                steps += 1
            }
        }
        var result: [String: SafariFillProjection.SignIn] = [:]
        for item in linking {
            result[item.id] = SafariFillProjection.signIn(for: item, metadata: metadata, items: chain)
        }
        return result
    }
}

// MARK: - Open & Fill

/// "Open & Fill": the app asks the Safari extension (`SFSafariApplication.dispatchMessage`,
/// `messageName`) to open an item's website; the extension opens that tab itself and fills the
/// login there once, without a click (`SafariOpenAndFill`). Only the item ID and the URL cross
/// over; the values still come from the app through the usual grant, origin and session checks.
#endif

nonisolated struct PendingOpenFill: Equatable, Sendable {
    let itemID: String
    /// Lowercased host of the opened website; the page must have exactly this host.
    let host: String
    let created: Date

    /// An Open & Fill whose page is not ready by then fills nothing.
    static let lifetime: TimeInterval = 60
    static let messageName = "openAndFill"
    static let extensionIdentifier = "us.myong.vaultpass.safari"

    /// The website to open: the item's primary (first) URI when it is http(s) with a host and
    /// may match at all. Nil for reprompt items (filling needs the master password), deleted
    /// items and logins without a password.
    static func website(of item: VaultItem) -> URL? {
        guard item.reprompt == 0, item.isInActiveVault, case .login(let login) = item.content, login.password?.isEmpty == false,
              let first = login.uris.first, first.matchType != .never,
              let url = URL(string: first.uri), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return url
    }
}
