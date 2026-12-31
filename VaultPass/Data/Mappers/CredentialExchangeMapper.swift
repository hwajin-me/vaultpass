import AuthenticationServices
import CryptoKit
import Foundation

/// Decrypted passkey material for an export, produced by the vault repository on request.
/// Lives only for the duration of one export; never stored or logged.
nonisolated struct ExportablePasskey: Sendable {
    let credentialID: Data
    let rpId: String
    let userName: String
    let userDisplayName: String
    let userHandle: Data
    /// PKCS#8 DER (RFC 5208) of the P-256 private key, as CXF `Passkey.key` expects.
    let pkcs8: Data
}

/// FIDO Credential Exchange Format (CXF, Apple `ASImportable*`) ⇄ VaultPass items.
///
/// Every kind with a native VaultPass home maps both ways: sign-ins, verification codes, notes,
/// cards, identities (names, address, passport, driver's licence, identity document), Wi-Fi
/// and API keys (as their templates), SSH keys, custom fields and P-256 passkeys. Anything
/// else is kept verbatim in a concealed field so a later export can return it, and is counted.
/// Never writes files or logs credential contents.
nonisolated enum CredentialExchangeMapper {
    nonisolated struct ExportBatch {
        let account: ASImportableAccount
        let skippedAttachments: Int
        let skippedItems: Int
        let skippedPasskeys: Int
        let skippedURLs: Int
        let skippedTOTPs: Int
        let skippedFolders: Int
        let skippedCollections: Int
        let skippedURLMatchRules: Int
        /// Other categories that did not map, by name.
        var notExported: [String: Int] = [:]
        /// VaultPass IDs of the items in `account`.
        var exportedItemIDs: Set<String> = []
    }

    /// Name of the concealed field that keeps a credential VaultPass cannot represent natively.
    static let preservedCredentialName = "Credential Exchange data"
    /// Field IDs starting with this carry the VaultPass field name, so a re-import restores
    /// template fields and metadata exactly; other apps see the human label.
    private static let vaultpassNamePrefix = "vaultpass:"
    private static let linkedPrefix = "vaultpass:linked:"
    private static let identityEmail = "vaultpass:identity.email"
    private static let identityCompany = "vaultpass:identity.company"
    private static let identityUsername = "vaultpass:identity.username"
    /// Marks a CXF identity document that carries VaultPass's `ssn` (a US Social Security number),
    /// so a re-import puts it back there and not into a national-ID template field.
    private static let identitySSN = Data("vaultpass:identity.ssn".utf8)

    // MARK: - Import

    /// `exporter` is the sending app's relying-party identifier; with the account and item IDs
    /// it forms each item's source key, so a repeat transfer of the same item is recognised.
    static func importAccount(_ account: ASImportableAccount, exporter: String = "") throws -> CredentialImportBatch {
        var batch = CredentialImportBatch(drafts: [], pending: [])
        let folders = folderPaths(account.collections, account: account.id)
        for item in account.items {
            // One unreadable item never stops the rest.
            do {
                let result = try importItem(item)
                let baseComponents = [Data(exporter.utf8), account.id, item.id]
                let discriminators = result.drafts.map(splitDiscriminator)
                var counts: [String: Int] = [:]
                for disc in discriminators { counts[disc, default: 0] += 1 }
                for (index, draft) in result.drafts.enumerated() {
                    let disc = discriminators[index]
                    let baseKey = sourceKey(baseComponents)
                    let splitKey = counts[disc] == 1 ? sourceKey(baseComponents + [Data("split:".utf8), Data(disc.utf8)]) : nil
                    // Single-draft items keep the stable item-ID base key (survives username/URL edits
                    // and matches Apple Sync + pre-1.0.19 history), with splitKey as fallback after
                    // deleting a sibling. Multi-draft items use unique split keys (nil when ambiguous)
                    // with guarded baseKey fallback for single-to-multi transitions.
                    let key: String?
                    let fallbackKey: String?
                    if result.drafts.count == 1 {
                        key = baseKey
                        fallbackKey = splitKey
                    } else {
                        key = splitKey
                        fallbackKey = splitKey == nil ? nil : baseKey
                    }
                    var origin = CredentialImportOrigin(sourceKey: key,
                                                        folderPath: folders[item.id], tags: item.tags,
                                                        legacySourceKey: fallbackKey)
                    origin.passkeyCount = (draft.updateContext?.state as? ImportedPasskeys)?.credentials.count ?? 0
                    batch.origins[draft.id] = origin
                }
                batch.drafts += result.drafts
                batch.pending += result.pending
                batch.notConverted.merge(result.notConverted, uniquingKeysWith: +)
            } catch {
                batch.pending.append(.init(title: item.title, reason: "This item could not be converted"))
            }
        }
        connectSignIns(&batch)
        return batch
    }

    // CXF has no native SSO relation. Resolve only a unique, credential-bearing
    // account in this transfer. Keep the provider text when resolution is ambiguous.
    private static func connectSignIns(_ batch: inout CredentialImportBatch) {
        let providerKey = FieldIntegrationSettings.Feature.signIn.defaultName
        let accountLabels: Set<String> = ["sign in account", "sign in username", "sign in email", "sign in with account",
                                          "sign in with sign in account", "sign in with username", "sign in with email"]
        var requests: [(id: String, domain: String, account: String?)] = []
        for draft in batch.drafts {
            guard case .login(let login) = draft.content,
                  let provider = login.customFields.first(where: { $0.name == providerKey && $0.type == .text })?.value,
                  let domain = SignInWithFields.providerDomain(provider) else { continue }
            let account = login.customFields.first { accountLabels.contains(labelKey($0.name)) }?.value
            requests.append((draft.id, domain, account))
        }
        guard !requests.isEmpty else { return }
        let domains = Set(requests.map(\.domain))
        var targets: [String: [String: String]] = [:]
        var seen = Set<String>()
        var repeated = Set<String>()
        for draft in batch.drafts {
            guard let key = batch.origins[draft.id]?.sourceKey else { continue }
            if !seen.insert(key).inserted { repeated.insert(key) }
            guard case .login(let login) = draft.content, login.password?.isEmpty == false || !login.passkeys.isEmpty else { continue }
            for uri in login.uris {
                guard let host = URLComponents(string: uri.uri)?.host?.lowercased() else { continue }
                for domain in domains where host == domain || host.hasSuffix("." + domain) {
                    targets[domain, default: [:]][draft.id] = login.username ?? ""
                }
            }
        }
        for request in requests {
            guard let candidates = targets[request.domain] else { continue }
            let matches = candidates.lazy.filter { id, user in
                id != request.id && (request.account == nil || request.account == user)
            }.prefix(2)
            guard matches.count == 1, let id = matches.first?.key, let key = batch.origins[id]?.sourceKey,
                  !repeated.contains(key) else { continue }
            batch.origins[id]?.sourceItemID = key
            batch.origins[request.id]?.signInSourceID = key
        }
    }

    private static func labelKey(_ label: String) -> String {
        label.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    // Promote only the first matching value. A duplicate, a hidden value for a
    // visible slot, or a user-defined field with no native equivalent stays intact.
    private static func mappedFields(_ fields: [CustomField], template: ItemTemplate,
                                     aliases: [String: String], values: [String: String] = [:]) -> [CustomField] {
        var mapped = values.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var rest: [CustomField] = []
        let slots = Dictionary(uniqueKeysWithValues: template.fields.map { (labelKey($0.label), $0) })
        for field in fields {
            let label = labelKey(CustomFieldSections.displayLabel(field.name))
            guard let key = aliases[label] ?? slots[label]?.key, mapped[key] == nil,
                  let slot = template.fields.first(where: { $0.key == key }),
                  field.type == .text || (field.type == .hidden && slot.hidden), let value = field.value else {
                rest.append(field)
                continue
            }
            mapped[key] = value
        }
        return template.serialize(mapped, preserving: rest)
    }

    /// Stable per-draft identity inside a multi-draft CXF item so reordering or deleting
    /// sibling credentials never re-maps transfer history onto the wrong vault item.
    private static func splitDiscriminator(_ draft: DraftVaultItem) -> String {
        switch draft.content {
        case .login(let login):
            let hosts = Set(login.uris.map { ItemMerge.normalizedURI($0.uri) }.filter { !$0.isEmpty }).sorted().joined(separator: ",")
            return "login|\(hosts)|\(login.username ?? "")"
        case .card(let card):
            let digits = CredentialImportIdentity.cardDigits(card.number).map { String($0.suffix(4)) } ?? ""
            return "card|\(card.brand ?? "")|\(digits)|\(card.expMonth ?? "")/\(card.expYear ?? "")"
        case .identity:
            return "identity"
        case .sshKey(let key):
            return "ssh|\(key.keyFingerprint ?? "")"
        case .secureNote(let note):
            let template = ItemTemplate.parse(note.customFields.map(\.customField))?.rawValue ?? "note"
            return "note|\(template)"
        }
    }

    /// SHA-256 over length-prefixed components, hex. Length prefixes keep the boundaries
    /// unambiguous, so ("ab", "c") and ("a", "bc") never collide. The digest hides the
    /// source's own IDs; it only has to be stable, not secret.
    static func sourceKey(_ components: [Data]) -> String {
        var bytes = Data("vaultpass-credential-source-v1".utf8)
        for component in components {
            var length = UInt64(component.count).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
            bytes.append(component)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// CXF collections (with subcollections) as "/"-nested folder paths, by item ID. An item
    /// in several collections keeps the first; links to items of another account are ignored.
    private static func folderPaths(_ collections: [ASImportableCollection], account: Data,
                                    parent: String? = nil, depth: Int = 0) -> [Data: String] {
        var result: [Data: String] = [:]
        // Deeper nesting than any real folder tree is treated as hostile input and cut off.
        guard depth < 16 else { return result }
        for collection in collections {
            let title = collection.title.replacingOccurrences(of: "/", with: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let path = parent.map { $0 + "/" + title } ?? title
            for link in collection.items where link.account == nil || link.account == account {
                if result[link.item] == nil { result[link.item] = String(path.prefix(256)) }
            }
            result.merge(folderPaths(collection.subcollections, account: account, parent: path, depth: depth + 1)) { first, _ in first }
        }
        return result
    }

    nonisolated private struct IdentityParts {
        var names: [ASImportableCredential.PersonName] = []
        var addresses: [ASImportableCredential.Address] = []
        var passports: [ASImportableCredential.Passport] = []
        var licenses: [ASImportableCredential.DriversLicense] = []
        var documents: [ASImportableCredential.IdentityDocument] = []
        var isEmpty: Bool {
            names.isEmpty && addresses.isEmpty && passports.isEmpty && licenses.isEmpty && documents.isEmpty
        }
    }

    private static func importItem(_ item: ASImportableItem)
        throws -> (drafts: [DraftVaultItem], pending: [PendingCredentialImport], notConverted: [String: Int]) {
        var fields: [CustomField] = []
        var notes: [String] = []
        var logins: [ASImportableCredential.BasicAuthentication] = []
        var cards: [ASImportableCredential.CreditCard] = []
        var totps: [ASImportableCredential.TOTP] = []
        var passkeys: [CryptoKitPasskeyCredential] = []
        var identity = IdentityParts()
        var sshKeys: [(key: OpenSSHKeyCodec.Imported, source: ASImportableCredential.SSHKey)] = []
        var apiKeys: [ASImportableCredential.APIKey] = []
        var networks: [ASImportableCredential.WiFi] = []
        var pending: [PendingCredentialImport] = []
        var notConverted: [String: Int] = [:]

        func nonblank(_ value: String?) -> String? {
            value.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        let licenseKeys = ["license key", "licence key", "software license key", "registration code", "license code",
                           "라이선스 키", "라이센스 키", "제품 키", "등록 코드", "소프트웨어 라이선스 키", "소프트웨어 라이센스 키"]
        var licenseAliases = Dictionary(uniqueKeysWithValues: licenseKeys.map { ($0, "key") })
        for key in ["registered to", "registered name", "등록자", "등록 이름"] { licenseAliases[key] = "licensedTo" }
        for key in ["registered email", "등록 이메일"] { licenseAliases[key] = "email" }
        licenseAliases["버전"] = "version"
        licenseAliases["회사"] = "company"
        var layout = ReceivedLayout()
        for credential in item.credentials {
            // Fields kept from other credentials have no section or type of their own.
            defer { layout.fill(with: fields) }
            switch credential {
            case .basicAuthentication(let value): logins.append(value)
            case .creditCard(let value): cards.append(value)
            case .note(let value): if let text = nonblank(value.content.value) { notes.append(text) }
            case .totp(let value): totps.append(value)
            case .customFields(let value): fields += layout.add(value)
            case .wifi(let value): networks.append(value)
            case .apiKey(let value): apiKeys.append(value)
            case .personName(let value): identity.names.append(value)
            case .address(let value): identity.addresses.append(value)
            case .passport(let value): identity.passports.append(value)
            case .driversLicense(let value): identity.licenses.append(value)
            case .identityDocument(let value): identity.documents.append(value)
            case .passkey(let value):
                if #available(macOS 26.4, iOS 26.4, *), value.fido2Extensions != nil {
                    notConverted["passkey extensions", default: 0] += 1
                }
                switch importedPasskey(value) {
                case .success(let passkey): passkeys.append(passkey)
                // Never store a passkey that cannot sign; say why instead.
                case .failure(let failure): pending.append(.init(title: item.title, reason: failure.reason))
                }
            case .sshKey(let value):
                if let key = OpenSSHKeyCodec.imported(keyType: value.keyType, pkcs8: value.privateKey, comment: value.keyComment) {
                    sshKeys.append((key, value))
                } else {
                    fields.append(try preserved(credential))
                    notConverted["SSH keys of an unsupported type", default: 0] += 1
                }
            default:
                // Generated passwords, item references and kinds added after this SDK.
                fields.append(try preserved(credential))
                notConverted["other credentials", default: 0] += 1
            }
        }
        // Tags travel in the origin: the review step adds them as a field or uses them as folder.
        if #available(macOS 26.4, iOS 26.4, *), !item.extensions.isEmpty {
            notConverted["sharing metadata", default: 0] += 1
        }

        // Validate TOTP credentials before keeping them; invalid seeds would otherwise store broken URIs.
        var validTOTPs: [(uri: String, source: ASImportableCredential.TOTP)] = []
        for candidate in totps {
            if let uri = try? totpURI(candidate), (try? TOTPSeedParser.parse(uri)) != nil {
                validTOTPs.append((uri, candidate))
            } else {
                pending.append(.init(title: item.title,
                    reason: "A verification code could not be imported because its secret or parameters are invalid"))
            }
        }

        // Details about an item whose only credential was refused are no reason to create it.
        let hasContent = !(logins.isEmpty && cards.isEmpty && notes.isEmpty && validTOTPs.isEmpty && passkeys.isEmpty && fields.isEmpty
            && identity.isEmpty && sshKeys.isEmpty && apiKeys.isEmpty && networks.isEmpty)
        // A description of the item. Apps also send a login's user name or a masked card number here.
        let known = Set([item.title] + logins.compactMap { $0.userName?.value } + validTOTPs.compactMap(\.source.userName) + passkeys.compactMap(\.userName))
        if hasContent, let subtitle = item.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines), !subtitle.isEmpty,
           !known.contains(subtitle), !subtitle.contains(where: { "•*".contains($0) }) {
            let subtitleField = CustomField(name: "Subtitle", value: subtitle, type: .text, linkedId: nil)
            fields.append(subtitleField)
            layout.fill(with: fields)
        }
        let note = notes.isEmpty ? nil : notes.joined(separator: "\n\n")
        var uris = item.scope?.urls.map { LoginURI(uri: $0.absoluteString, matchType: nil) } ?? []
        uris += item.scope?.androidApps.map { LoginURI(uri: "androidapp://" + $0.bundleID, matchType: nil) } ?? []
        let totp = validTOTPs.first?.uri
        let providerKeys = ["sign in with", "sign in with sign in provider", "sign in with provider"]
        let providers = fields.indices.filter { fields[$0].type == .text && providerKeys.contains(labelKey(fields[$0].name)) }
        let federated = providers.count == 1 && cards.isEmpty && identity.isEmpty && networks.isEmpty && sshKeys.isEmpty && apiKeys.isEmpty
        if federated, let index = providers.first, let provider = fields[index].value,
           !provider.hasPrefix("item:") {
            fields[index] = CustomField(name: FieldIntegrationSettings.Feature.signIn.defaultName,
                                        value: OnePasswordExportMapper.providerName(provider), type: .text, linkedId: nil)
        }
        // In a mixed export split only an explicitly labelled software group.
        // A generic "registration code" alongside a login may be its recovery code.
        var software: [CustomField] = []
        if !logins.isEmpty, ItemTemplate.parse(fields) == nil {
            let indices = layout.softwareFields(in: fields)
            if indices.contains(where: { licenseKeys.contains(labelKey(CustomFieldSections.displayLabel(fields[$0].name))) }) {
                software = indices.map { fields[$0] }
                for index in indices.reversed() { fields.remove(at: index) }
            }
        }
        var loginFields = fields
        for extra in validTOTPs.dropFirst() {
            let extraField = CustomField(name: "Additional TOTP", value: extra.uri, type: .hidden, linkedId: nil)
            loginFields.append(extraField)
            layout.addTypedField(extraField, kind: .oneTimePassword)
        }

        let fallbackUsername = validTOTPs.first?.source.userName ?? passkeys.first?.userName
        var seenPasskeyHosts = Set<String>()
        let passkeyURIs = uris.isEmpty ? passkeys.compactMap { passkey -> LoginURI? in
            let host = passkey.rpId.lowercased()
            guard seenPasskeyHosts.insert(host).inserted else { return nil }
            return LoginURI(uri: "https://" + passkey.rpId, matchType: nil)
        } : uris
        var contents: [ItemContent] = logins.enumerated().map { index, login in
            let rawUser = nonblank(login.userName?.value)
            let username = (rawUser?.isEmpty == false ? rawUser : nil)
                ?? (index == 0 ? fallbackUsername : nil)
            return .login(LoginContent(username: username,
                                       password: nonblank(login.password?.value),
                                       uris: passkeyURIs,
                                       totp: index == 0 ? totp : nil,
                                       notes: note,
                                       customFields: index == 0 ? loginFields : []))
        }
        if logins.isEmpty, totp != nil || !passkeys.isEmpty || federated {
            contents.append(.login(LoginContent(username: fallbackUsername,
                password: nil, uris: passkeyURIs, totp: totp, notes: note, customFields: loginFields)))
        }
        if contents.isEmpty, hasContent {
            // Only logins have websites of their own.
            fields += uris.map { CustomField(name: "Website", value: $0.uri, type: .text, linkedId: nil) }
        }
        for card in cards { contents.append(.card(cardContent(card, notes: note, fields: fields))) }
        let identityFields = fields.filter { [identityEmail, identityCompany, identityUsername].contains($0.name) }
        if !identity.isEmpty || !identityFields.isEmpty {
            contents.append(.identity(identityContent(identity, notes: note, fields: fields)))
        }
        for (key, source) in sshKeys {
            var keyFields = fields
            appendField(&keyFields, "Created", source.creationDate)
            appendField(&keyFields, "Expires", source.expiryDate)
            appendField(&keyFields, "Generated by", source.keyGenerationSource)
            contents.append(.sshKey(SSHKeyContent(privateKey: key.privateKey, publicKey: key.publicKey,
                keyFingerprint: try? VaultPassCryptoServiceImpl.openSSHKeyFingerprint(key.publicKey),
                notes: note, customFields: keyFields)))
        }
        for apiKey in apiKeys {
            let values = ["key": apiKey.key?.value, "username": apiKey.userName?.value, "type": apiKey.keyType.map { OnePasswordExportMapper.templateValue("type", $0.value, of: .apiCredential) },
                          "hostname": apiKey.url?.value, "validFrom": apiKey.validFrom?.value, "expiry": apiKey.expiryDate?.value]
            contents.append(.secureNote(SecureNoteContent(notes: note,
                customFields: ItemTemplate.apiCredential.serialize(values.compactMapValues { $0 }, preserving: fields))))
        }
        for network in networks {
            let values = ["ssid": network.ssid?.value, "wifiPassword": network.passphrase?.value,
                          "security": network.networkSecurityType.map { OnePasswordExportMapper.templateValue("security", $0.value) }, "hidden": network.hidden?.value]
            contents.append(.secureNote(SecureNoteContent(notes: note,
                customFields: mappedFields(fields, template: .router, aliases: [
                    "ssid": "ssid", "network name": "ssid", "base station name": "baseStation",
                    "server ip address": "ipAddress", "wireless password": "wifiPassword"
                ], values: values.compactMapValues { $0 }))))
        }
        if !software.isEmpty {
            contents.append(.secureNote(SecureNoteContent(notes: nil, customFields:
                mappedFields(software, template: .softwareLicense, aliases: licenseAliases))))
        }
        if contents.isEmpty, note != nil || !fields.isEmpty {
            if ItemTemplate.parse(fields) == nil, fields.contains(where: { licenseKeys.contains(labelKey(CustomFieldSections.displayLabel($0.name))) }) {
                fields = mappedFields(fields, template: .softwareLicense, aliases: licenseAliases)
            }
            contents.append(.secureNote(SecureNoteContent(notes: note, customFields: fields)))
        }

        var drafts: [DraftVaultItem] = []
        var passkeysAttached = false
        for var content in contents {
            if !passkeysAttached, !passkeys.isEmpty, case .login(let login) = content {
                // New items have no server state yet; the received keys ride along in an opaque
                // handle until the create call encrypts them with the item's key.
                content = .login(LoginContent(username: login.username, password: login.password, uris: login.uris,
                    totp: login.totp, notes: login.notes, customFields: login.customFields,
                    passkeys: passkeys.map { PasskeySummary(rpId: $0.rpId, userName: $0.userName, creationDate: nil,
                                                            credentialId: $0.credentialId, userHandle: $0.userHandle) }))
                content.updateContext = CipherUpdateContext(state: ImportedPasskeys(passkeys))
                passkeysAttached = true
            }
            var draft = DraftVaultItem(VaultItem(id: UUID().uuidString, name: item.title,
                isFavorite: item.favorite, isDeleted: false, creationDate: item.created ?? Date(),
                revisionDate: item.lastModified ?? Date(), content: content))
            draft.metadataFields = layout.applied(to: draft.metadataFields)
            drafts.append(draft)
        }
        if drafts.isEmpty, item.credentials.isEmpty {
            pending.append(.init(title: item.title, reason: "This item contains no supported credentials"))
        }
        return (drafts, pending, notConverted)
    }

    /// CXF `Passkey.key` is PKCS#8 DER (CXF §Passkey; RFC 5208). Checks are those of
    /// `PasskeyImportValidator`: ES256 only, sane RP ID, user handle kept, counter 0.
    private static func importedPasskey(_ value: ASImportableCredential.Passkey)
        -> Result<CryptoKitPasskeyCredential, PasskeyImportValidator.Failure> {
        PasskeyImportValidator.validate(.init(credentialID: value.credentialID, rpId: value.relyingPartyIdentifier,
            userHandle: value.userHandle, userName: value.userName, userDisplayName: value.userDisplayName,
            key: value.key.isEmpty ? nil : .pkcs8(value.key), publicKey: nil))
    }

    private static func cardContent(_ card: ASImportableCredential.CreditCard, notes: String?, fields: [CustomField]) -> CardContent {
        var cardFields = fields
        if let pin = card.pin { cardFields.append(customField(pin, name: "PIN")) }
        if let validFrom = card.validFrom { cardFields.append(customField(validFrom, name: "Valid from")) }
        let expiry = card.expiryDate.flatMap { parseExpiry($0.value) }
        if let expiryField = card.expiryDate, expiry == nil {
            cardFields.append(customField(expiryField, name: "Expiry date"))
        }
        return CardContent(cardholderName: card.fullName?.value, brand: card.cardType?.value,
            number: card.number?.value, expMonth: expiry?.month, expYear: expiry?.year,
            code: card.verificationNumber?.value, notes: notes, customFields: cardFields)
    }

    /// Which kind of CXF identity document a VaultPass identity template corresponds to.
    nonisolated private enum DocumentFamily { case passport, license, idCard }

    private static func family(_ template: ItemTemplate?) -> DocumentFamily? {
        switch template {
        case .passport?: .passport
        case .driversLicense?, .jpDriversLicense?, .krDriversLicense?: .license
        case .idCard?, .jpMyNumberCard?, .jpResidenceCard?, .krResidentRegistrationCard?: .idCard
        default: nil
        }
    }

    /// The template field that holds a national identification number (never `ssn`, which
    /// means a US Social Security number to every Bitwarden client).
    private static func nationalNumberKey(_ template: ItemTemplate?) -> String? {
        template?.fields.first(where: \.nationalNumber)?.key
    }

    /// Merges every identity-like credential of one item into one Identity.
    ///
    /// The identity takes a document template: the one a VaultPass export carried in its fields,
    /// otherwise the first document received (passport, then driver's licence, then identity
    /// document). That document's values fill the template; values of other documents and
    /// values without a home become labelled custom fields, so nothing is dropped.
    private static func identityContent(_ parts: IdentityParts, notes: String?, fields: [CustomField]) -> IdentityContent {
        var extra = fields.filter { ![identityEmail, identityCompany, identityUsername].contains($0.name) }
        func value(_ name: String) -> String? { fields.first { $0.name == name }?.value }
        func add(_ label: String, _ field: ASImportableEditableField?) { appendField(&extra, label, field) }
        let documents = parts.documents.filter { $0.identificationNumber?.id != identitySSN || hasDocumentData($0) }
        let carried = ItemTemplate.parse(fields).flatMap { $0.isIdentity ? $0 : nil }
        let template: ItemTemplate? = carried
            ?? (!parts.passports.isEmpty ? .passport : !parts.licenses.isEmpty ? .driversLicense
                : !documents.isEmpty ? .idCard : nil)
        let templateFamily = family(template)
        var templateValues: [String: String] = [:]
        /// Fills the template when this document is the template's kind, otherwise keeps a field.
        func put(_ key: String, _ field: ASImportableEditableField?, _ label: String, from kind: DocumentFamily) {
            guard let field, !field.value.isEmpty else { return }
            if kind == templateFamily, let template, template.fields.contains(where: { $0.key == key }),
               templateValues[key] == nil {
                templateValues[key] = field.value
            } else {
                add(label, field)
            }
        }
        var title: String?, first: String?, middle: String?, last: String?
        if let name = parts.names.first {
            title = name.title?.value; first = name.given?.value; middle = name.given2?.value; last = name.surname?.value
            add("Informal name", name.givenInformal); add("Surname prefix", name.surnamePrefix)
            add("Second surname", name.surname2); add("Credentials", name.credentials); add("Generation", name.generation)
        }
        let fullName = parts.passports.first?.fullName ?? parts.licenses.first?.fullName ?? documents.first?.fullName
        if let fullName {
            let joined = [first, middle, last].compactMap { $0 }.joined(separator: " ")
            if joined.isEmpty { (first, middle, last) = splitName(fullName.value) }
            else if joined != fullName.value { add("Full name", fullName) }
        }
        var address1: String?, address2: String?, address3: String?
        var city: String?, state: String?, postalCode: String?, country: String?, phone: String?
        if let address = parts.addresses.first {
            let lines = (address.streetAddress?.value ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if address.streetAddress != nil {
                address1 = lines.first
                address2 = lines.count > 1 ? lines[1] : nil
                address3 = lines.count > 2 ? lines[2...].joined(separator: "\n") : nil
            }
            city = address.city?.value; state = address.territory?.value; postalCode = address.postalCode?.value
            country = address.country?.value; phone = address.telephone?.value
        }
        var passportNumber: String?, licenseNumber: String?, ssn: String?
        if let passport = parts.passports.first {
            passportNumber = passport.passportNumber?.value
            put("personalNumber", passport.nationalIdentificationNumber, "National identification number", from: .passport)
            put("type", passport.passportType, "Passport type", from: .passport)
            put("issuingCountry", passport.issuingCountry, "Passport issuing country", from: .passport)
            put("nationality", passport.nationality, "Nationality", from: .passport)
            put("dateOfBirth", passport.birthDate, "Date of birth", from: .passport)
            put("placeOfBirth", passport.birthPlace, "Place of birth", from: .passport)
            put("sex", passport.sex, "Sex", from: .passport)
            put("issuedOn", passport.issueDate, "Passport issued", from: .passport)
            put("expiry", passport.expiryDate, "Passport expires", from: .passport)
            put("issuingAuthority", passport.issuingAuthority, "Passport issuing authority", from: .passport)
        }
        if let license = parts.licenses.first {
            licenseNumber = license.licenseNumber?.value
            put("region", license.territory, "Licence territory", from: .license)
            put("issuingCountry", license.country, "Licence country", from: .license)
            put("classes", license.licenseClass, "Licence class", from: .license)
            put("issuedOn", license.issueDate, "Licence issued", from: .license)
            put("expiry", license.expiryDate, "Licence expires", from: .license)
            put("issuingAuthority", license.issuingAuthority, "Licence issuing authority", from: .license)
            put("dateOfBirth", license.birthDate, "Date of birth", from: .license)
        }
        if let marked = parts.documents.first(where: { $0.identificationNumber?.id == identitySSN }) {
            ssn = marked.identificationNumber?.value
        }
        if let document = documents.first {
            if document.identificationNumber?.id != identitySSN {
                put(nationalNumberKey(template) ?? "number", document.identificationNumber,
                    "Identification number", from: .idCard)
            }
            add("Document number", document.documentNumber)
            put("issuingCountry", document.issuingCountry, "Document issuing country", from: .idCard)
            put("nationality", document.nationality, "Nationality", from: .idCard)
            put("dateOfBirth", document.birthDate, "Date of birth", from: .idCard)
            put("sex", document.sex, "Sex", from: .idCard)
            put("issuedOn", document.issueDate, "Document issued", from: .idCard)
            put("expiry", document.expiryDate, "Document expires", from: .idCard)
            put("issuingAuthority", document.issuingAuthority, "Document issuing authority", from: .idCard)
            add("Place of birth", document.birthPlace)
        }
        // Further documents of the same kind keep every value, as data.
        var surplus: [ASImportableCredential] = parts.names.dropFirst().map { .personName($0) }
        surplus += parts.addresses.dropFirst().map { .address($0) }
        surplus += parts.passports.dropFirst().map { .passport($0) }
        surplus += parts.licenses.dropFirst().map { .driversLicense($0) }
        surplus += documents.dropFirst().map { .identityDocument($0) }
        for credential in surplus { if let field = try? preserved(credential) { extra.append(field) } }
        if let template { extra = template.serialize(templateValues, preserving: extra) }
        return IdentityContent(title: title, firstName: first, middleName: middle, lastName: last,
            address1: address1, address2: address2, address3: address3, city: city, state: state,
            postalCode: postalCode, country: country, company: value(identityCompany), email: value(identityEmail),
            phone: phone, ssn: ssn, username: value(identityUsername), passportNumber: passportNumber,
            licenseNumber: licenseNumber, notes: notes, customFields: extra)
    }

    /// True when an identity document carries more than a VaultPass SSN marker.
    private static func hasDocumentData(_ document: ASImportableCredential.IdentityDocument) -> Bool {
        [document.issuingCountry, document.documentNumber, document.nationality, document.fullName,
         document.birthDate, document.birthPlace, document.sex, document.issueDate, document.expiryDate,
         document.issuingAuthority].contains { $0 != nil }
    }

    private static func splitName(_ full: String) -> (String?, String?, String?) {
        let words = full.split(whereSeparator: \.isWhitespace).map(String.init)
        switch words.count {
        case 0: return (nil, nil, nil)
        case 1: return (words[0], nil, nil)
        case 2: return (words[0], nil, words[1])
        default: return (words[0], words.dropFirst().dropLast().joined(separator: " "), words.last)
        }
    }

    private static func preserved(_ credential: ASImportableCredential) throws -> CustomField {
        // Keep the whole structure, not a lossy description that may omit values.
        let data = try JSONEncoder().encode(credential)
        return CustomField(name: preservedCredentialName, value: String(decoding: data, as: UTF8.self),
                           type: .hidden, linkedId: nil)
    }

    // MARK: - Export

    static func exportItems(_ items: [VaultItem], folders: [Folder] = [], collections: [OrgCollection] = [],
                            passkeys: [String: [ExportablePasskey]] = [:]) throws -> ExportBatch {
        var exported: [ASImportableItem] = []
        var skipped = 0
        var skippedPasskeys = 0
        var skippedURLs = 0
        var skippedTOTPs = 0
        var notExported: [String: Int] = [:]
        var exportedIDs = Set<String>()
        // One read per export: the field configuration sits behind a lock.
        let configuration = FieldIntegrations.current
        for item in items where !item.isDeleted {
            guard item.canViewPassword(in: collections) else {
                // The organization hides this item's secrets from this user.
                notExported["items whose passwords are hidden by an organization", default: 0] += 1
                continue
            }
            do {
                let result = try exportItem(item, passkeys: passkeys[item.id] ?? [], configuration: configuration)
                exported.append(result.item)
                exportedIDs.insert(item.id)
                skippedPasskeys += result.skippedPasskeys
                skippedURLs += result.skippedURLs
                skippedTOTPs += result.skippedTOTPs
                notExported.merge(result.notExported, uniquingKeysWith: +)
            } catch { skipped += 1 }
        }
        // Folders travel as CXF collections that list their items.
        // One pass groups the exported items by folder; a scan per folder would be folders × items.
        var byFolder: [String: [VaultItem]] = [:]
        for item in items where exportedIDs.contains(item.id) {
            if let folder = item.folderId { byFolder[folder, default: []].append(item) }
        }
        let collectionsOut: [ASImportableCollection] = folders.compactMap { folder in
            guard let members = byFolder[folder.id], !members.isEmpty else { return nil }
            return ASImportableCollection(id: Data(folder.id.utf8), created: nil, lastModified: nil, title: folder.name,
                                          items: members.map { ASImportableLinkedItem(item: Data($0.id.utf8)) })
        }
        let knownFolders = Set(folders.map(\.id))
        let exportedItems = items.filter { exportedIDs.contains($0.id) }
        return ExportBatch(account: .init(id: Data("vaultpass".utf8), userName: "VaultPass", email: "",
                                          collections: collectionsOut, items: exported),
                           skippedAttachments: exportedItems.reduce(0) { $0 + $1.attachments.count },
                           skippedItems: skipped, skippedPasskeys: skippedPasskeys,
                           skippedURLs: skippedURLs, skippedTOTPs: skippedTOTPs,
                           skippedFolders: Set(exportedItems.compactMap(\.folderId).filter { !knownFolders.contains($0) }).count,
                           skippedCollections: Set(exportedItems.flatMap(\.collectionIds)).count,
                           skippedURLMatchRules: exportedItems.reduce(0) { count, item in
                               guard case .login(let login) = item.content else { return count }
                               return count + login.uris.filter { $0.matchType != nil }.count
                           },
                           notExported: notExported, exportedItemIDs: exportedIDs)
    }

    nonisolated private struct ExportedItem {
        let item: ASImportableItem
        var skippedPasskeys = 0
        var skippedURLs = 0
        var skippedTOTPs = 0
        var notExported: [String: Int] = [:]
    }

    private static func exportItem(_ item: VaultItem, passkeys material: [ExportablePasskey],
                                   configuration: FieldIntegrationSettings) throws -> ExportedItem {
        var credentials: [ASImportableCredential] = []
        var urls: [URL] = []
        var androidApps: [ASImportableCredentialScope.AndroidAppID] = []
        var skippedPasskeys = 0, skippedURLs = 0, skippedTOTPs = 0
        var notExported: [String: Int] = [:]
        var notes: String?
        var fields: [CustomField]
        /// Field names consumed by a native credential, so they are not exported twice.
        var consumed = Set<String>()
        switch item.content {
        case .login(let login):
            credentials.append(.basicAuthentication(.init(userName: login.username.map { field($0) },
                                                          password: login.password.map { field($0, concealed: true) })))
            for uri in login.uris where !uri.uri.isEmpty {
                let raw = uri.uri.trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.lowercased().hasPrefix("androidapp://") {
                    androidApps.append(.init(bundleID: String(raw.dropFirst("androidapp://".count)), certificate: nil, name: nil))
                    continue
                }
                guard let url = LoginLink.webURL(raw) else { skippedURLs += 1; continue }
                urls.append(url)
            }
            if let seed = login.totp, !seed.isEmpty {
                if let totp = exportedTOTP(seed) { credentials.append(.totp(totp)) } else { skippedTOTPs += 1 }
            }
            for summary in login.passkeys {
                guard let id = summary.credentialId, let key = material.first(where: { $0.credentialID == id }) else {
                    skippedPasskeys += 1
                    continue
                }
                credentials.append(.passkey(.init(credentialID: key.credentialID, relyingPartyIdentifier: key.rpId,
                    userName: key.userName, userDisplayName: key.userDisplayName, userHandle: key.userHandle, key: key.pkcs8)))
            }
            notes = login.notes
            fields = login.customFields
        case .card(let card):
            let expiry = normalizedExpiry(month: card.expMonth, year: card.expYear)
            let pin = card.customFields.first { $0.name == "PIN" }
            let validFrom = card.customFields.first { $0.name == "Valid from" }
            consumed.formUnion([pin?.name, validFrom?.name].compactMap { $0 })
            credentials.append(.creditCard(.init(number: card.number.map { field($0, concealed: true) },
                fullName: card.cardholderName.map { field($0) }, cardType: card.brand.map { field($0) },
                verificationNumber: card.code.map { field($0, concealed: true) },
                pin: pin.flatMap { $0.value.map { value in field(value, concealed: pin?.type == .hidden) } },
                expiryDate: expiry.map { .init(id: nil, fieldType: .yearMonth, value: $0) },
                validFrom: validFrom.flatMap { $0.value.map { field($0) } })))
            notes = card.notes
            fields = card.customFields
            if expiry == nil {
                if let month = card.expMonth { fields.append(.init(name: "Expiry month", value: month, type: .text, linkedId: nil)) }
                if let year = card.expYear { fields.append(.init(name: "Expiry year", value: year, type: .text, linkedId: nil)) }
            }
        case .secureNote(let note):
            notes = note.notes
            fields = note.customFields
            switch ItemTemplate.parse(fields, configuration: configuration) {
            case .router?:
                let template = ItemTemplate.router
                credentials.append(.wifi(.init(ssid: template.value("ssid", in: fields).map { field($0) },
                    networkSecurityType: template.value("security", in: fields).map { .init(id: nil, fieldType: .wifiNetworkSecurityType, value: $0) },
                    passphrase: template.value("wifiPassword", in: fields).map { field($0, concealed: true) },
                    hidden: template.value("hidden", in: fields).map { .init(id: nil, fieldType: .boolean, value: $0) })))
                consumed.formUnion(["ssid", "security", "wifiPassword", "hidden"].map { template.prefix + $0 })
            case .apiCredential?:
                let template = ItemTemplate.apiCredential
                func value(_ key: String) -> String? { template.value(key, in: fields) }
                credentials.append(.apiKey(.init(key: value("key").map { field($0, concealed: true) },
                    userName: value("username").map { field($0) }, keyType: value("type").map { field($0) },
                    url: value("hostname").map { field($0) },
                    validFrom: value("validFrom").map { .init(id: nil, fieldType: .date, value: $0) },
                    expiryDate: value("expiry").map { .init(id: nil, fieldType: .date, value: $0) })))
                consumed.formUnion(["key", "username", "type", "hostname", "validFrom", "expiry"].map { template.prefix + $0 })
            default:
                break
            }
        case .sshKey(let key):
            notes = key.notes
            fields = key.customFields
            if let privateKey = key.privateKey, let exportable = OpenSSHKeyCodec.exportable(privateKey: privateKey) {
                credentials.append(.sshKey(.init(keyType: exportable.keyType, privateKey: exportable.pkcs8,
                    keyComment: exportable.comment, creationDate: nil, expiryDate: nil, keyGenerationSource: nil)))
            } else if key.privateKey != nil || key.publicKey != nil {
                // RSA, passphrase-protected or otherwise unconvertible keys still leave as text.
                fields += [CustomField(name: "SSH private key", value: key.privateKey, type: .hidden, linkedId: nil),
                           CustomField(name: "SSH public key", value: key.publicKey, type: .text, linkedId: nil),
                           CustomField(name: "SSH fingerprint", value: key.keyFingerprint, type: .text, linkedId: nil)]
                notExported["SSH keys sent as text fields (unsupported key type)", default: 0] += 1
            }
        case .identity(let identity):
            notes = identity.notes
            fields = identity.customFields
            credentials += identityCredentials(identity, fields: fields, consumed: &consumed,
                                                configuration: configuration)
            fields += [(identityEmail, identity.email), (identityCompany, identity.company), (identityUsername, identity.username)]
                .compactMap { name, value in value.map { CustomField(name: name, value: $0, type: .text, linkedId: nil) } }
        }
        // Credentials kept verbatim at import go back out as themselves.
        for custom in fields where custom.name == preservedCredentialName {
            if let data = custom.value?.data(using: .utf8),
               let credential = try? JSONDecoder().decode(ASImportableCredential.self, from: data) {
                credentials.append(credential)
                consumed.insert(custom.name)
            }
        }
        if let notes { credentials.append(.note(.init(content: field(notes, concealed: true)))) }
        let remaining = portableNames(fields.filter { !consumed.contains($0.name) }, configuration: configuration)
        if !remaining.isEmpty {
            credentials.append(.customFields(.init(fields: try remaining.map { try exportedField($0, in: item.content) })))
        }
        let exportedItem = ASImportableItem(id: Data(item.id.utf8), created: item.creationDate, lastModified: item.revisionDate,
            title: item.name, favorite: item.isFavorite, scope: .init(urls: urls, androidApps: androidApps),
            credentials: credentials)
        return ExportedItem(item: exportedItem, skippedPasskeys: skippedPasskeys, skippedURLs: skippedURLs,
                            skippedTOTPs: skippedTOTPs, notExported: notExported)
    }

    private static func identityCredentials(_ identity: IdentityContent, fields: [CustomField],
                                            consumed: inout Set<String>,
                                            configuration: FieldIntegrationSettings) -> [ASImportableCredential] {
        var result: [ASImportableCredential] = []
        if [identity.title, identity.firstName, identity.middleName, identity.lastName].contains(where: { $0 != nil }) {
            result.append(.personName(.init(title: identity.title.map { field($0) }, given: identity.firstName.map { field($0) },
                givenInformal: nil, given2: identity.middleName.map { field($0) }, surnamePrefix: nil,
                surname: identity.lastName.map { field($0) }, surname2: nil, credentials: nil, generation: nil)))
        }
        let street = [identity.address1, identity.address2, identity.address3].compactMap { $0 }
        if !street.isEmpty || [identity.city, identity.state, identity.postalCode, identity.country, identity.phone].contains(where: { $0 != nil }) {
            result.append(.address(.init(streetAddress: street.isEmpty ? nil : field(street.joined(separator: "\n")),
                postalCode: identity.postalCode.map { field($0) }, city: identity.city.map { field($0) },
                territory: identity.state.map { field($0) }, country: identity.country.map { field($0) },
                telephone: identity.phone.map { field($0) })))
        }
        let template = ItemTemplate.parse(fields, configuration: configuration).flatMap { $0.isIdentity ? $0 : nil }
        let documentFamily = family(template)
        /// A template value as a CXF field, only for the document of the template's kind.
        func value(_ key: String?, _ kind: DocumentFamily, _ type: ASImportableEditableField.FieldType = .string)
            -> ASImportableEditableField? {
            guard let key, kind == documentFamily, let template,
                  let text = template.value(key, in: fields), !text.isEmpty else { return nil }
            consumed.insert(template.prefix + key)
            let hidden = template.fields.first { $0.key == key }.map { $0.hidden || $0.nationalNumber } ?? false
            return .init(id: nil, fieldType: hidden ? .concealedString : type, value: text)
        }
        // The plain template of each document kind is implied by the document itself; regional
        // variants keep their Item Type field so a VaultPass re-import restores them exactly.
        if let template, [.passport, .driversLicense, .idCard].contains(template) {
            consumed.formUnion(configuration.readNames(.itemType))
        }
        if identity.passportNumber != nil || documentFamily == .passport {
            result.append(.passport(.init(issuingCountry: value("issuingCountry", .passport),
                passportType: value("type", .passport),
                passportNumber: identity.passportNumber.map { field($0, concealed: true) },
                nationalIdentificationNumber: value("personalNumber", .passport),
                nationality: value("nationality", .passport), fullName: nil,
                birthDate: value("dateOfBirth", .passport, .date), birthPlace: value("placeOfBirth", .passport),
                sex: value("sex", .passport), issueDate: value("issuedOn", .passport, .date),
                expiryDate: value("expiry", .passport, .date), issuingAuthority: value("issuingAuthority", .passport))))
        }
        if identity.licenseNumber != nil || documentFamily == .license {
            result.append(.driversLicense(.init(fullName: nil, birthDate: value("dateOfBirth", .license, .date),
                issueDate: value("issuedOn", .license, .date), expiryDate: value("expiry", .license, .date),
                issuingAuthority: value("issuingAuthority", .license), territory: value("region", .license),
                country: value("issuingCountry", .license),
                licenseNumber: identity.licenseNumber.map { field($0, concealed: true) },
                licenseClass: value("classes", .license))))
        }
        if documentFamily == .idCard {
            result.append(.identityDocument(.init(issuingCountry: value("issuingCountry", .idCard), documentNumber: nil,
                identificationNumber: value(nationalNumberKey(template), .idCard), nationality: value("nationality", .idCard),
                fullName: nil, birthDate: value("dateOfBirth", .idCard, .date), birthPlace: nil,
                sex: value("sex", .idCard), issueDate: value("issuedOn", .idCard, .date),
                expiryDate: value("expiry", .idCard, .date), issuingAuthority: value("issuingAuthority", .idCard))))
        }
        if let ssn = identity.ssn {
            // A US Social Security number travels as an identity document's identification
            // number, tagged so VaultPass puts it back into `ssn` on re-import.
            result.append(.identityDocument(.init(issuingCountry: nil, documentNumber: nil,
                identificationNumber: .init(id: identitySSN, fieldType: .concealedString, value: ssn),
                nationality: nil, fullName: nil, birthDate: nil, birthPlace: nil, sex: nil, issueDate: nil,
                expiryDate: nil, issuingAuthority: nil)))
        }
        return result
    }

    /// A custom field for CXF. VaultPass-owned names (templates, metadata) and links travel in the
    /// field ID so a VaultPass re-import restores them; the label is what other apps show.
    private static func exportedField(_ custom: CustomField, in content: ItemContent) throws -> ASImportableEditableField {
        var value = custom.value
        var type: ASImportableEditableField.FieldType = custom.type == .hidden ? .concealedString
            : custom.type == .boolean ? .boolean : .string
        var id: Data? = custom.name.hasPrefix(vaultpassNamePrefix) ? Data(custom.name.utf8) : nil
        if custom.type == .linked {
            guard let linked = custom.linkedId else { throw CredentialExchangeError.invalidData }
            value = try linkedValue(linked, in: content)
            if [.loginPassword, .cardCode, .cardNumber].contains(linked) { type = .concealedString }
            id = Data((linkedPrefix + String(linked.rawValue)).utf8)
        }
        return .init(id: id, fieldType: type, value: value ?? "", label: displayName(custom.name))
    }

    /// Exports stay portable: a feature field saved under a name chosen in Settings > Custom
    /// Fields leaves under the feature's default name, which every VaultPass reads whatever its
    /// own settings, so the receiving vault applies its own names when the item is saved.
    /// At most one text field per feature is renamed, and only when no field of the item
    /// already uses the default name, so a re-import never sees two fields compete. Expiry keeps the user's name: it is an ordinary
    /// visible field. Fields of a feature that is off stay as they are.
    static func portableNames(_ fields: [CustomField], configuration: FieldIntegrationSettings) -> [CustomField] {
        var names = Set(fields.map(\.name))
        return fields.map { custom in
            guard custom.type == .text, let feature = configuration.feature(reading: custom.name), feature != .expiry,
                  custom.name != feature.defaultName, !names.contains(feature.defaultName) else { return custom }
            names.insert(feature.defaultName)
            return CustomField(name: feature.defaultName, value: custom.value, type: custom.type, linkedId: custom.linkedId)
        }
    }

    private static func displayName(_ name: String) -> String {
        if name == FieldIntegrationSettings.Feature.itemType.defaultName { return "Item type" }
        if name == identityEmail { return "Email" }
        if name == identityCompany { return "Company" }
        if name == identityUsername { return "Username" }
        for template in ItemTemplate.allCases {
            if let field = template.fields.first(where: { template.prefix + $0.key == name }) { return field.label }
        }
        return name
    }

    private static func exportedTOTP(_ seed: String) -> ASImportableCredential.TOTP? {
        guard let config = try? TOTPSeedParser.parse(seed),
              let period = UInt16(exactly: config.period), let digits = UInt16(exactly: config.digits) else { return nil }
        let algorithm: ASImportableCredential.TOTP.Algorithm
        switch config.algorithm {
        case .sha1: algorithm = .sha1
        case .sha256: algorithm = .sha256
        case .sha512: algorithm = .sha512
        }
        let metadata = totpMetadata(seed)
        return .init(secret: config.secret, period: period, digits: digits,
                     userName: metadata.account, algorithm: algorithm, issuer: metadata.issuer)
    }

    private static func appendField(_ fields: inout [CustomField], _ label: String, _ field: ASImportableEditableField?) {
        guard let field, !field.value.isEmpty else { return }
        fields.append(customField(field, name: label))
    }

    private static func normalizedExpiry(month: String?, year: String?) -> String? {
        guard let month, let year,
              (1...2).contains(month.count), [2, 4].contains(year.count),
              month.utf8.allSatisfy({ (48...57).contains($0) }),
              year.utf8.allSatisfy({ (48...57).contains($0) }),
              let m = Int(month), (1...12).contains(m), let y = Int(year), y > 0 || year.count == 2 else { return nil }
        return String(format: "%04d-%02d", year.count == 2 ? 2000 + y : y, m)
    }

    private static func parseExpiry(_ raw: String) -> (year: String, month: String)? {
        let separator: Character = raw.contains("/") ? "/" : "-"
        let parts = raw.split(separator: separator, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2,
              let normalized = normalizedExpiry(month: parts[separator == "/" ? 0 : 1],
                                                year: parts[separator == "/" ? 1 : 0]) else { return nil }
        return (String(normalized.prefix(4)), String(normalized.suffix(2)))
    }

    private static func totpMetadata(_ seed: String) -> (issuer: String?, account: String?) {
        guard let uri = URLComponents(string: seed.trimmingCharacters(in: .whitespacesAndNewlines)),
              uri.scheme?.lowercased() == "otpauth" else { return (nil, nil) }
        let label = String(uri.path.dropFirst())
        let parts = label.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let issuer = uri.queryItems?.first { $0.name.lowercased() == "issuer" }?.value
            ?? (parts.count == 2 ? parts[0] : nil)
        return (issuer, label.isEmpty ? nil : parts.last)
    }

    /// Linked fields store only a native-field reference, never their current value.
    /// Reject invalid cross-type links rather than silently exporting empty text.
    private static func linkedValue(_ id: LinkedFieldId, in content: ItemContent) throws -> String? {
        switch (content, id) {
        case (.login(let login), .loginUsername): return login.username
        case (.login(let login), .loginPassword): return login.password
        case (.card(let card), .cardCardholderName): return card.cardholderName
        case (.card(let card), .cardExpMonth): return card.expMonth
        case (.card(let card), .cardExpYear): return card.expYear
        case (.card(let card), .cardCode): return card.code
        case (.card(let card), .cardBrand): return card.brand
        case (.card(let card), .cardNumber): return card.number
        default: throw CredentialExchangeError.invalidData
        }
    }

    private static func field(_ value: String, concealed: Bool = false) -> ASImportableEditableField {
        .init(id: nil, fieldType: concealed ? .concealedString : .string, value: value)
    }

    /// Restores the VaultPass name or link carried in the field ID; otherwise uses the label.
    /// The sections and types of the received custom fields, which the fields themselves cannot hold.
    ///
    /// There is one entry per received field, in order. The item kinds only leave out or append
    /// fields, so walking both lists in order finds each field's own entry even when another
    /// section holds the very same field.
    private struct ReceivedLayout {
        private struct Entry { let field: CustomField; var section: Int?; var kind: CustomFieldKind? }
        private var names: [String] = []
        private var entries: [Entry] = []
        private var paths: [String: Int] = [:]

        mutating func add(_ group: ASImportableCredential.CustomFields) -> [CustomField] {
            var section: Int?
            let label = group.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let populated = group.fields.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !label.isEmpty, !populated.isEmpty,
               names.count < CustomFieldSections.maximumSections {
                section = names.count
                names.append(String(label.prefix(CustomFieldSections.maximumNameLength)))
            }
            let added = populated.map { value in
                var field = customField(value, section: group.label)
                var membership = section
                if label.isEmpty, let separator = field.name.range(of: " · ", options: .backwards) {
                    let path = String(field.name[..<separator.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !path.isEmpty, paths[path] == nil, names.count < CustomFieldSections.maximumSections {
                        paths[path] = names.count
                        names.append(String(path.prefix(CustomFieldSections.maximumNameLength)))
                    }
                    membership = paths[path]
                }
                if labelKey(label) == "sign in with", field.type == .text {
                    let name: String
                    switch labelKey(field.name) {
                    case "provider", "sign in provider", "service": name = "sign in with"
                    case "account", "username", "email", "sign in account": name = "Sign-in account"
                    default: name = field.name
                    }
                    field = CustomField(name: name, value: field.value, type: field.type, linkedId: field.linkedId)
                }
                return Entry(field: field, section: membership,
                      kind: fieldKind(value.fieldType).flatMap { $0.validationMessage(value.value) == nil ? $0 : nil })
            }
            entries += added
            return added.map(\.field)
        }

        func softwareFields(in fields: [CustomField]) -> [Int] {
            fields.indices.filter { index in
                guard entries.indices.contains(index), let section = entries[index].section else { return false }
                return ["software license", "software licence", "소프트웨어 라이선스", "소프트웨어 라이센스"].contains(labelKey(names[section]))
            }
        }

        mutating func fill(with fields: [CustomField]) {
            entries += fields.dropFirst(entries.count).map { Entry(field: $0) }
        }

        mutating func addTypedField(_ field: CustomField, kind: CustomFieldKind) {
            entries.append(Entry(field: field, section: nil, kind: kind))
        }

        /// An item exported by VaultPass brings its own layout, which stays.
        func applied(to fields: [DraftCustomField]) -> [DraftCustomField] {
            let stored = fields.map(\.customField)
            guard CustomFieldSections.storageIndex(in: stored) == nil else { return fields }
            var members: [Int?] = [], kinds: [CustomFieldKind?] = []
            // Template promotion can move or consume original fields. Match by
            // occurrence, retaining distinct memberships for identical values.
            var positions: [CustomField: [Int]] = [:]
            for index in entries.indices.reversed() { positions[entries[index].field, default: []].append(index) }
            for field in stored {
                let index = positions[field]?.popLast()
                members.append(index.flatMap { entries[$0].section })
                kinds.append(index.flatMap { entries[$0].kind })
            }
            guard members.contains(where: { $0 != nil }) || kinds.contains(where: { $0 != nil }) else { return fields }
            var layout = CustomFieldSections.references(names: names, member: members, fields: stored, storage: nil, kinds: kinds).encoded()
            if !CustomFieldSections.fits(layout) {
                layout = CustomFieldSections.references(names: names, member: members, fields: stored, storage: nil).encoded()
            }
            guard CustomFieldSections.fits(layout) else { return fields }
            return fields + [DraftCustomField(CustomField(name: CustomFieldSections.fieldName, value: layout, type: .text, linkedId: nil))]
        }
    }

    private static func fieldKind(_ type: ASImportableEditableField.FieldType) -> CustomFieldKind? {
        switch type {
        case .email: .email
        case .number: .number
        case .date: .date
        case .yearMonth: .monthYear
        case .countryCode: .country
        default: nil
        }
    }

    private static func customField(_ value: ASImportableEditableField, section: String? = nil) -> CustomField {
        if let id = value.id, let storedName = String(data: id, encoding: .utf8), LegacyNames.current(storedName).hasPrefix(vaultpassNamePrefix) {
            let name = LegacyNames.current(storedName)
            if name.hasPrefix(linkedPrefix), let raw = Int(name.dropFirst(linkedPrefix.count)),
               let linked = LinkedFieldId(rawValue: raw) {
                return CustomField(name: value.label ?? "Linked field", value: nil, type: .linked, linkedId: linked)
            }
            return customField(value, name: name)
        }
        return customField(value, name: value.label ?? section ?? "Imported field")
    }

    private static func customField(_ value: ASImportableEditableField, name: String) -> CustomField {
        .init(name: name, value: value.value, type: value.fieldType == .concealedString ? .hidden : value.fieldType == .boolean ? .boolean : .text, linkedId: nil)
    }

    private static func totpURI(_ value: ASImportableCredential.TOTP) throws -> String {
        guard !value.secret.isEmpty else { throw CredentialExchangeError.invalidData }
        var uri = URLComponents()
        uri.scheme = "otpauth"
        uri.host = "totp"
        uri.path = "/" + (value.issuer.map { $0 + ":" } ?? "") + (value.userName ?? "")
        uri.queryItems = [URLQueryItem(name: "secret", value: base32(value.secret)),
                          URLQueryItem(name: "algorithm", value: value.algorithm.rawValue.uppercased()),
                          URLQueryItem(name: "digits", value: String(value.digits)),
                          URLQueryItem(name: "period", value: String(value.period))]
        if let issuer = value.issuer { uri.queryItems?.append(.init(name: "issuer", value: issuer)) }
        guard let result = uri.string else { throw CredentialExchangeError.invalidData }
        return result
    }

    /// RFC 4648 §6 encoding only; TOTP generation remains behind the existing crypto service.
    private static func base32(_ data: Data) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var result = [UInt8]()
        result.reserveCapacity((data.count * 8 + 4) / 5)
        var buffer: UInt32 = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                result.append(alphabet[Int((buffer >> bits) & 31)])
            }
        }
        if bits > 0 { result.append(alphabet[Int((buffer << (5 - bits)) & 31)]) }
        return String(decoding: result, as: UTF8.self)
    }
}
