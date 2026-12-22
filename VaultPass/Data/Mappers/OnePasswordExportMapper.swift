import Foundation

/// 1Password export (.1pux, `export.data` JSON) → VaultPass import batch.
///
/// The .1pux layout (accounts → vaults → items, with `categoryUuid`, `details.loginFields`,
/// `details.sections[].fields[]` and `overview`) is 1Password's documented unencrypted export
/// format. Every category maps to the closest VaultPass kind or template; a value without a native
/// home becomes a custom field under its 1Password label, so nothing is silently dropped.
///
/// Passkeys: 1Password does not put passkey private keys into export files. A passkey record
/// without a usable key is counted and reported, never stored (a passkey that cannot sign is
/// worse than none). Should a file ever carry a key, it must pass `PasskeyImportValidator`.
///
/// Links between items ("sign in with" and item references) name 1Password item IDs. They are
/// kept in the item's `CredentialImportOrigin` and made by `CredentialImportApplier` once the
/// linked items have VaultPass IDs. 1Password does not document the `ssoLogin` and `file` value
/// shapes, so those are read tolerantly and anything unreadable is reported.
///
/// Never writes files and never logs item contents.
nonisolated enum OnePasswordExportMapper {
    nonisolated enum Failure: Error, Equatable {
        case malformed
        case tooManyItems(Int)
    }

    /// 1Password category identifiers (`categoryUuid`).
    nonisolated enum Category: String {
        case login = "001", creditCard = "002", secureNote = "003", identity = "004", password = "005"
        case document = "006", softwareLicense = "100", bankAccount = "101", database = "102"
        case driverLicense = "103", outdoorLicense = "104", membership = "105", passport = "106"
        case rewardProgram = "107", socialSecurityNumber = "108", wirelessRouter = "109", server = "110"
        case emailAccount = "111", apiCredential = "112", medicalRecord = "113", sshKey = "114"
        case cryptoWallet = "115"
    }

    static let movePasskeyReason = "1Password leaves passkeys out of export files. Move this passkey on iPhone or iPad: 1Password → Settings → Advanced → Start Export, then choose VaultPass"

    /// A file in the archive's `files/` folder, named `<documentId>__<file name>` (two or three
    /// underscores, depending on the 1Password version).
    nonisolated struct ArchiveFile: Sendable {
        let name: String
        let size: Int
        var isTooLarge = false
        let load: @Sendable () throws -> Data
    }

    static func batch(exportData: Data, files: [ArchiveFile] = []) throws -> CredentialImportBatch {
        guard let root = (try? JSONSerialization.jsonObject(with: exportData)) as? [String: Any],
              let accounts = root["accounts"] as? [[String: Any]] else { throw Failure.malformed }
        var batch = CredentialImportBatch(drafts: [], pending: [])
        batch.source = .onePasswordFile
        var count = 0
        var trashed = 0
        var attachmentsMissing = 0
        var claimed = Set<String>()
        // By document ID: scanning every file for every attachment is slow on a large export.
        var filesByID: [String: ArchiveFile] = [:]
        for file in files {
            guard let separator = file.name.range(of: "__") else { continue }
            filesByID[String(file.name[..<separator.lowerBound])] = file
        }
        for (accountIndex, account) in accounts.enumerated() {
            // Names a "sign in with" item that is not imported (its ID would say nothing).
            var titles: [String: String] = [:]
            var occurrences: [String: Int] = [:]
            for raw in (account["vaults"] as? [[String: Any]] ?? []).flatMap({ $0["items"] as? [[String: Any]] ?? [] }) {
                guard let uuid = string(raw["uuid"]) else { continue }
                occurrences[uuid, default: 0] += 1
                guard let title = string((raw["overview"] as? [String: Any])?["title"]) else { continue }
                titles[uuid] = title
            }
            let accountID = string((account["attrs"] as? [String: Any])?["uuid"]) ?? ""
            // Links stay within one account, also when a damaged file does not name it.
            let linkScope = accountID.isEmpty ? "#\(accountIndex)" : accountID
            for vault in account["vaults"] as? [[String: Any]] ?? [] {
                let attributes = vault["attrs"] as? [String: Any]
                let vaultID = string(attributes?["uuid"]) ?? ""
                let vaultName = string(attributes?["name"])?.trimmingCharacters(in: .whitespacesAndNewlines)
                for raw in vault["items"] as? [[String: Any]] ?? [] {
                    count += 1
                    guard count <= CredentialExchangeLimits.maximumImportItems else {
                        throw Failure.tooManyItems(CredentialExchangeLimits.maximumImportItems)
                    }
                    let state = string(raw["state"]) ?? "active"
                    guard state == "active" || state == "archived" else { trashed += 1; continue }
                    var item = ItemReader(raw, files: filesByID, titles: titles)
                    let draft = item.draft()
                    batch.notConverted.merge(item.notConverted, uniquingKeysWith: +)
                    batch.passkeysNeedingTransfer += item.passkeysWithoutKey
                    attachmentsMissing += item.missingAttachments
                    claimed.formUnion(item.attachments.map(\.id))
                    if item.passkeysWithoutKey > 0 { batch.pending.append(.init(title: item.title, reason: movePasskeyReason)) }
                    for failure in item.passkeyFailures { batch.pending.append(.init(title: item.title, reason: failure.reason)) }
                    if item.missingAttachments > 0 {
                        batch.pending.append(.init(title: item.title,
                            reason: "\(item.missingAttachments) attached file(s) not imported: missing from the export or too large. Save them from 1Password and add them to the item in VaultPass"))
                    }
                    guard let draft else {
                        batch.pending.append(.init(title: item.title, reason: "This item contains nothing VaultPass can store"))
                        continue
                    }
                    let uuid = string(raw["uuid"]) ?? draft.id
                    batch.origins[draft.id] = CredentialImportOrigin(
                        sourceKey: CredentialExchangeMapper.sourceKey(
                            ["1password-1pux", accountID, vaultID, uuid].map { Data($0.utf8) }),
                        folderPath: vaultName.flatMap { $0.isEmpty ? nil : String($0.replacingOccurrences(of: "/", with: "-").prefix(256)) },
                        tags: item.tags, isArchived: state == "archived", passkeyCount: item.passkeys.count,
                        // An ID used twice names no single item: a link to it is reported, not guessed.
                        sourceItemID: occurrences[uuid] == 1 ? linkID(account: linkScope, item: uuid) : nil,
                        signInSourceID: item.signInItem.map { linkID(account: linkScope, item: $0) },
                        relatedSourceIDs: item.relatedItems.map { linkID(account: linkScope, item: $0) },
                        attachments: item.attachments)
                    batch.drafts.append(draft)
                }
            }
        }
        if trashed > 0 {
            batch.pending.append(.init(title: "\(trashed) item(s)", reason: "In 1Password's trash; not imported"))
        }
        // Files present in the archive but not referenced by any imported item are reported too.
        batch.attachmentsNotImported = attachmentsMissing + files.filter { !claimed.contains($0.name) && !$0.isTooLarge }.count
        return batch
    }

    /// Item IDs are unique within an account.
    private static func linkID(account: String, item: String) -> String { account + "/" + item }

    // MARK: - One item

    nonisolated private struct Field {
        let id: String
        let title: String
        var value: String
        var type: CustomFieldType
        var kind: Kind
        var section: Int? = nil
        /// How VaultPass shows and edits it (1Password's field type), when the value fits.
        var fieldKind: CustomFieldKind? = nil
        nonisolated enum Kind { case text, totp, url, address([String: String]), ssh([String: Any]), file }
    }

    /// VaultPass's kind for a 1Password field type that has one; nil keeps plain text.
    nonisolated static func fieldKind(_ onePasswordType: String) -> CustomFieldKind? {
        switch onePasswordType {
        case "phone": .phone
        // Menus and card types stay text: the export has only the chosen option, and a
        // one-option picker would leave the user unable to choose another.
        case "creditCardNumber": .creditCard
        default: nil
        }
    }

    nonisolated private struct ItemReader {
        let raw: [String: Any]
        let title: String
        let category: Category?
        var tags: [String] = []
        var notConverted: [String: Int] = [:]
        var passkeys: [CryptoKitPasskeyCredential] = []
        var passkeysWithoutKey = 0
        var passkeyFailures: [PasskeyImportValidator.Failure] = []
        var attachments: [CredentialImportAttachment] = []
        var missingAttachments = 0
        /// 1Password ID of the item this one signs in with.
        var signInItem: String?
        /// 1Password IDs of items this one refers to.
        var relatedItems: [String] = []
        private var signInProvider: String?
        private let files: [String: ArchiveFile]
        private let titles: [String: String]
        private var fields: [Field] = []
        private var consumed = Set<Int>()
        private var sectionNames: [String] = []

        init(_ raw: [String: Any], files: [String: ArchiveFile], titles: [String: String]) {
            self.raw = raw
            self.files = files
            self.titles = titles
            let overview = raw["overview"] as? [String: Any] ?? [:]
            let name = string(overview["title"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            title = name.isEmpty ? "Untitled" : name
            category = string(raw["categoryUuid"]).flatMap(Category.init(rawValue:))
            tags = (overview["tags"] as? [Any] ?? []).compactMap(string).filter { !$0.isEmpty }
        }

        private var details: [String: Any] { raw["details"] as? [String: Any] ?? [:] }
        private var overview: [String: Any] { raw["overview"] as? [String: Any] ?? [:] }

        mutating func draft() -> DraftVaultItem? {
            readFields()
            readPasskeys()
            var content = buildContent()
            if !passkeys.isEmpty {
                if case .login(let login) = content {
                    content = .login(LoginContent(username: login.username, password: login.password, uris: login.uris,
                        totp: login.totp, notes: login.notes, customFields: login.customFields,
                        passkeys: passkeys.map { PasskeySummary(rpId: $0.rpId, userName: $0.userName, creationDate: nil,
                                                                credentialId: $0.credentialId, userHandle: $0.userHandle) }))
                    content?.updateContext = CipherUpdateContext(state: ImportedPasskeys(passkeys))
                } else {
                    // Only logins hold passkeys in Bitwarden's format.
                    passkeyFailures += passkeys.map { _ in PasskeyImportValidator.Failure.unsupportedKey }
                    passkeys = []
                }
            }
            // A Document item can consist of its file alone.
            guard let content, !isEmpty(content) || !attachments.isEmpty else { return nil }
            let created = (raw["createdAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } ?? Date()
            let updated = (raw["updatedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } ?? created
            let favorite = ((raw["favIndex"] as? NSNumber)?.intValue ?? 0) > 0
            return DraftVaultItem(VaultItem(id: UUID().uuidString, name: title, isFavorite: favorite, isDeleted: false,
                                            creationDate: created, revisionDate: updated, content: content))
        }

        // MARK: Reading

        private mutating func readFields() {
            for login in details["loginFields"] as? [[String: Any]] ?? [] {
                guard let value = string(login["value"]), !value.isEmpty else { continue }
                let designation = string(login["designation"]) ?? ""
                let fieldType = string(login["fieldType"]) ?? "T"
                // Buttons and radio choices are form mechanics, not data.
                guard !["B", "I", "R"].contains(fieldType) else { continue }
                let id = designation.isEmpty ? (string(login["name"]) ?? "") : designation
                let label = string(login["name"]).flatMap { $0.isEmpty ? nil : $0 } ?? (designation.isEmpty ? "Field" : designation)
                let type: CustomFieldType = fieldType == "P" ? .hidden : fieldType == "C" ? .boolean : .text
                fields.append(Field(id: id.lowercased(), title: label, value: type == .boolean ? "true" : value,
                                    type: type, kind: .text))
            }
            for section in details["sections"] as? [[String: Any]] ?? [] {
                let start = fields.count
                let sectionIndex: Int?
                let title = string(section["title"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !title.isEmpty, sectionNames.count < CustomFieldSections.maximumSections {
                    sectionIndex = sectionNames.count
                    sectionNames.append(String(title.prefix(CustomFieldSections.maximumNameLength)))
                } else {
                    sectionIndex = nil
                }
                defer {
                    for index in start..<fields.count { fields[index].section = sectionIndex }
                }
                for field in section["fields"] as? [[String: Any]] ?? [] {
                    let id = (string(field["id"]) ?? "").lowercased()
                    let label = string(field["title"]).flatMap { $0.isEmpty ? nil : $0 } ?? (id.isEmpty ? "Field" : id)
                    guard let value = field["value"] as? [String: Any],
                          let entry = value.first(where: { !($0.value is NSNull) }) else { continue }
                    let kind = entry.key, payload = entry.value
                    switch kind {
                    case "concealed":
                        if let text = string(payload), !text.isEmpty { add(id, label, text, .hidden, fieldKind: .password) }
                    case "string", "phone", "menu", "gender", "creditCardType", "creditCardNumber":
                        if let text = string(payload), !text.isEmpty {
                            add(id, label, text, kind == "creditCardNumber" ? .hidden : .text,
                                fieldKind: OnePasswordExportMapper.fieldKind(kind))
                        }
                    case "url":
                        if let text = string(payload), !text.isEmpty { add(id, label, text, .text, kind: .url, fieldKind: .url) }
                    case "email":
                        let text = (payload as? [String: Any]).flatMap { string($0["email_address"]) } ?? string(payload)
                        if let text, !text.isEmpty { add(id, label, text, .text, fieldKind: .email) }
                    case "totp":
                        if let text = string(payload), !text.isEmpty { add(id, label, text, .hidden, kind: .totp, fieldKind: .oneTimePassword) }
                    case "date":
                        if let seconds = (payload as? NSNumber)?.doubleValue {
                            add(id, label, ItemTemplate.isoDate(Date(timeIntervalSince1970: seconds)), .text, fieldKind: .date)
                        }
                    case "monthYear":
                        if let raw = (payload as? NSNumber)?.intValue, raw > 0 {
                            add(id, label, String(format: "%04d-%02d", raw / 100, raw % 100), .text, fieldKind: .monthYear)
                        }
                    case "address":
                        if let address = payload as? [String: Any] {
                            let parts = address.compactMapValues { string($0) }.filter { !$0.value.isEmpty }
                            if !parts.isEmpty { add(id, label, formatted(parts), .text, kind: .address(parts), fieldKind: .address) }
                        }
                    case "sshKey":
                        if let key = payload as? [String: Any] { add(id, label, "", .hidden, kind: .ssh(key)) }
                    case "file":
                        readAttachment(payload as? [String: Any])
                    case "reference":
                        if let id = OnePasswordExportMapper.itemID(in: payload) {
                            if !relatedItems.contains(id) { relatedItems.append(id) }
                        } else if let text = string(payload), !text.isEmpty { add(id, label, text, .text) }
                    case "ssoLogin":
                        readSignIn(payload, id: id, label: label)
                    case "passkey":
                        if let record = payload as? [String: Any] { readPasskey(record) }
                    default:
                        if let text = string(payload), !text.isEmpty { add(id, label, text, .text) }
                        else { notConverted["1Password fields of an unknown kind", default: 0] += 1 }
                    }
                }
            }
            if let document = details["documentAttributes"] as? [String: Any] { readAttachment(document) }
        }

        private mutating func readAttachment(_ record: [String: Any]?) {
            guard let record, let id = string(record["documentId"]) ?? string(record["documentID"]), !id.isEmpty,
                  let file = files[id], !file.isTooLarge else { missingAttachments += 1; return }
            guard !attachments.contains(where: { $0.id == file.name }) else { return }
            let stored = file.name.dropFirst(id.count).drop { $0 == "_" }
            let name = string(record["fileName"]).flatMap { $0.isEmpty ? nil : $0 } ?? (stored.isEmpty ? "Attachment" : String(stored))
            attachments.append(CredentialImportAttachment(id: file.name, fileName: name, size: file.size, load: file.load))
        }

        /// "Sign in with": the provider's name and, when the user linked one, the item that
        /// holds the provider's account.
        private mutating func readSignIn(_ payload: Any, id: String, label: String) {
            let record = payload as? [String: Any]
            let provider = record.flatMap { string($0["provider"]) ?? string($0["providerName"]) ?? string($0["name"]) }
                ?? (record == nil ? string(payload) : nil)
            let item = record.flatMap { OnePasswordExportMapper.itemID(in: $0["item"] ?? $0) }
            guard signInProvider == nil, signInItem == nil else {
                // VaultPass holds one per item; a further one stays readable, and its item related.
                if let provider, !provider.isEmpty { add(id, label, provider, .text) }
                if let item, !relatedItems.contains(item) { relatedItems.append(item) }
                return
            }
            signInItem = item
            signInProvider = provider.flatMap { $0.isEmpty ? nil : OnePasswordExportMapper.providerName($0) }
            if signInProvider == nil, let item { signInProvider = titles[item].flatMap { $0.isEmpty ? nil : $0 } }
            if signInItem == nil, signInProvider == nil { notConverted["1Password fields of an unknown kind", default: 0] += 1 }
        }

        private mutating func add(_ id: String, _ title: String, _ value: String, _ type: CustomFieldType,
                                  kind: Field.Kind = .text, fieldKind: CustomFieldKind? = nil) {
            // Only a value the kind accepts: an odd one stays plain text rather than flagged invalid.
            let accepted = fieldKind.flatMap { $0.validationMessage(value) == nil ? $0 : nil }
            fields.append(Field(id: id, title: title, value: value, type: type, kind: kind, fieldKind: accepted))
        }

        private mutating func readPasskeys() {
            if let one = details["passkey"] as? [String: Any] { readPasskey(one) }
            for record in details["passkeys"] as? [[String: Any]] ?? [] { readPasskey(record) }
        }

        private mutating func readPasskey(_ record: [String: Any]) {
            func text(_ keys: String...) -> String? { keys.lazy.compactMap { string(record[$0]) }.first { !$0.isEmpty } }
            func bytes(_ keys: String...) -> Data? {
                keys.lazy.compactMap { string(record[$0]) }.compactMap(PasskeyImportValidator.pkcs8(fromText:)).first
            }
            let keyValue = record["privateKey"] ?? record["private_key"] ?? record["key"]
            let material: PasskeyImportValidator.KeyMaterial?
            if let jwk = keyValue as? [String: Any] { material = .jwk(jwk) }
            else if let text = string(keyValue), let der = PasskeyImportValidator.pkcs8(fromText: text) { material = .pkcs8(der) }
            else { material = nil }
            guard let material else { passkeysWithoutKey += 1; return }
            let candidate = PasskeyImportValidator.Candidate(
                credentialID: bytes("credentialId", "credentialID", "credential_id") ?? Data(),
                rpId: text("rpId", "rpID", "rp_id", "relyingParty") ?? "",
                userHandle: bytes("userHandle", "user_handle"),
                userName: text("userName", "username") ?? "",
                userDisplayName: text("userDisplayName", "displayName") ?? "",
                key: material,
                publicKey: bytes("publicKey", "public_key"))
            switch PasskeyImportValidator.validate(candidate) {
            case .success(let credential): passkeys.append(credential)
            case .failure(let failure): passkeyFailures.append(failure)
            }
        }

        // MARK: Mapping

        /// Takes the first unconsumed field whose ID is one of `ids`.
        private mutating func take(_ ids: String...) -> Field? {
            for id in ids {
                if let index = fields.indices.first(where: { !consumed.contains($0) && fields[$0].id == id }) {
                    consumed.insert(index)
                    return fields[index]
                }
            }
            return nil
        }

        private mutating func takeKind(_ match: (Field.Kind) -> Bool) -> [Field] {
            let indices = fields.indices.filter { !consumed.contains($0) && match(fields[$0].kind) }
            consumed.formUnion(indices)
            return indices.map { fields[$0] }
        }

        /// Fields not used by a native slot, as custom fields under their 1Password labels.
        private mutating func remaining(priorFields: [CustomField] = []) -> [CustomField] {
            var result: [CustomField] = []
            var members: [Int?] = Array(repeating: nil, count: priorFields.count)
            var kinds: [CustomFieldKind?] = Array(repeating: nil, count: priorFields.count)
            for index in fields.indices where !consumed.contains(index) {
                let field = fields[index]
                members.append(field.section)
                kinds.append(field.fieldKind)
                switch field.kind {
                case .totp:
                    result.append(CustomField(name: field.title, value: field.value, type: .hidden, linkedId: nil))
                    notConverted["verification codes on items that are not logins", default: 0] += 1
                case .ssh(let key):
                    let text = OnePasswordExportMapper.sshText(key)
                    result.append(CustomField(name: field.title, value: text.privateKey, type: .hidden, linkedId: nil))
                default:
                    result.append(CustomField(name: field.title, value: field.value, type: field.type, linkedId: nil))
                }
            }
            consumed.formUnion(fields.indices)
            result += passwordHistory()
            result += websiteLabels()
            // VaultPass's own field; linking replaces the name with the item once both exist.
            if let provider = signInProvider {
                result.append(CustomField(name: FieldIntegrationSettings.Feature.signIn.defaultName, value: provider,
                                          type: .text, linkedId: nil))
            }
            if members.contains(where: { $0 != nil }) || kinds.contains(where: { $0 != nil }) {
                var metadata = CustomFieldSections.references(
                    names: sectionNames, member: members, fields: priorFields + result, storage: nil,
                    kinds: kinds).encoded()
                // Kinds are the extra: at the size limit keep the sections without them.
                if !CustomFieldSections.fits(metadata), members.contains(where: { $0 != nil }) {
                    metadata = CustomFieldSections.references(
                        names: sectionNames, member: members, fields: priorFields + result, storage: nil).encoded()
                }
                if !CustomFieldSections.fits(metadata) {
                    notConverted["field types on items with very many fields (kept as text)", default: 0] += 1
                }
                if CustomFieldSections.fits(metadata) {
                    result.append(CustomField(name: CustomFieldSections.fieldName, value: metadata, type: .text, linkedId: nil))
                }
            }
            return result
        }

        /// Bitwarden's password history is written by the server on edits; a client cannot
        /// create it. Previous passwords are kept as concealed fields instead, newest first.
        private mutating func passwordHistory() -> [CustomField] {
            let history = (details["passwordHistory"] as? [[String: Any]] ?? []).compactMap { entry -> (String, Date)? in
                guard let value = string(entry["value"]), !value.isEmpty else { return nil }
                return (value, Date(timeIntervalSince1970: (entry["time"] as? NSNumber)?.doubleValue ?? 0))
            }.sorted { $0.1 > $1.1 }
            if !history.isEmpty { notConverted["previous passwords", default: 0] += history.count }
            return history.map { CustomField(name: "Previous password (\(ItemTemplate.isoDate($0.1)))", value: $0.0,
                                             type: .hidden, linkedId: nil) }
        }

        /// Bitwarden websites have no label. A label the user wrote is kept as a text field with
        /// its address; 1Password's own default labels say nothing and are dropped.
        private func websiteLabels() -> [CustomField] {
            let labelled = (overview["urls"] as? [[String: Any]] ?? []).compactMap { entry -> (label: String, url: String)? in
                guard let label = string(entry["label"])?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty,
                      let url = string(entry["url"]), !url.isEmpty,
                      !["website", "url", "웹사이트", "웹 사이트"].contains(label.lowercased()) else { return nil }
                return (label, url)
            }
            return labelled.map { CustomField(name: $0.label, value: $0.url, type: .text, linkedId: nil) }
        }

        private mutating func urls() -> [LoginURI] {
            var seen = Set<String>()
            var result: [String] = []
            for entry in overview["urls"] as? [[String: Any]] ?? [] {
                if let url = string(entry["url"]) { result.append(url) }
            }
            if let url = string(overview["url"]) { result.insert(url, at: 0) }
            // A Server item keeps its address in a "url" field.
            while let field = take("url") { result.append(field.value) }
            return result.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
                .map { LoginURI(uri: $0, matchType: nil) }
        }

        private var notes: String? {
            string(details["notesPlain"]).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }

        private mutating func buildContent() -> ItemContent? {
            switch category {
            case .login?, .password?, .database?, .server?, .emailAccount?:
                return login()
            case nil where hasLoginShape:
                return login()
            case .creditCard?: return card()
            case .identity?: return identity()
            case .socialSecurityNumber?: return socialSecurity()
            case .passport?: return document(.passport, [
                    "type": "type", "issuing_country": "issuingCountry", "sex": "sex", "nationality": "nationality",
                    "issuing_authority": "issuingAuthority", "birthdate": "dateOfBirth", "birthplace": "placeOfBirth",
                    "issue_date": "issuedOn", "expiry_date": "expiry"], numberIDs: ["number"])
            case .driverLicense?: return document(.driversLicense, [
                    "class": "classes", "conditions": "conditions", "state": "region", "country": "issuingCountry",
                    "birthdate": "dateOfBirth", "expiry_date": "expiry", "issue_date": "issuedOn",
                    "issuing_authority": "issuingAuthority"], numberIDs: ["number"])
            case .membership?: return document(.idCard, [
                    "org_name": "issuingAuthority", "member_since": "issuedOn", "expiry_date": "expiry"],
                    numberIDs: [], fixed: ["documentType": "Membership"], nameIDs: ["member_name"])
            case .softwareLicense?: return template(.softwareLicense, [
                    "product_version": "version", "reg_code": "key", "reg_name": "licensedTo", "reg_email": "email",
                    "company": "company", "download_link": "downloadPage", "publisher_name": "publisher",
                    "publisher_website": "publisherWebsite", "retail_price": "retailPrice", "support_email": "supportEmail",
                    "order_date": "purchaseDate", "order_number": "orderNumber", "order_total": "orderTotal",
                    "expiry_date": "expiry"])
            case .bankAccount?: return template(.bankAccount, [
                    "bankname": "bankName", "owner": "accountHolder", "accounttype": "accountType", "routingno": "routingCode",
                    "accountno": "accountNumber", "swift": "swift", "iban": "iban", "telephonepin": "pin",
                    "branchphone": "branchPhone", "branchaddress": "branchAddress"])
            case .wirelessRouter?: return template(.router, [
                    "name": "baseStation", "password": "stationPassword", "server": "ipAddress", "network_name": "ssid",
                    "wireless_security": "security", "wireless_password": "wifiPassword", "disk_password": "storagePassword"])
            case .apiCredential?: return template(.apiCredential, [
                    "username": "username", "credential": "key", "type": "type", "filename": "filename",
                    "validfrom": "validFrom", "expires": "expiry", "hostname": "hostname"])
            case .sshKey?: return ssh()
            default:
                if category == nil { notConverted["1Password items of an unknown category", default: 0] += 1 }
                return .secureNote(SecureNoteContent(notes: notes, customFields: remaining()))
            }
        }

        private var hasLoginShape: Bool {
            (details["loginFields"] as? [Any])?.isEmpty == false || string(details["password"]) != nil
        }

        private mutating func login() -> ItemContent {
            let username = take("username", "pop_username", "smtp_username")?.value
            let password = take("password", "pop_password", "smtp_password")?.value
                ?? string(details["password"]).flatMap { $0.isEmpty ? nil : $0 }
            let uris = urls()
            let codes = takeKind { if case .totp = $0 { return true }; return false }
            var extra = remaining()
            for code in codes.dropFirst() {
                extra.append(CustomField(name: "Additional TOTP", value: code.value, type: .hidden, linkedId: nil))
            }
            return .login(LoginContent(username: username, password: password, uris: uris, totp: codes.first?.value,
                                       notes: notes, customFields: extra))
        }

        private mutating func card() -> ItemContent {
            let holder = take("cardholder")?.value
            let brand = take("type")?.value
            let number = take("ccnum")?.value
            let code = take("cvv")?.value
            let expiry = take("expiry")?.value.split(separator: "-").map(String.init)
            var extra: [CustomField] = []
            if let pin = take("pin") { extra.append(CustomField(name: "PIN", value: pin.value, type: .hidden, linkedId: nil)) }
            if let from = take("validfrom") { extra.append(CustomField(name: "Valid from", value: from.value, type: .text, linkedId: nil)) }
            return .card(CardContent(cardholderName: holder, brand: brand, number: number,
                expMonth: expiry?.count == 2 ? expiry?[1] : nil, expYear: expiry?.count == 2 ? expiry?[0] : nil,
                code: code, notes: notes, customFields: extra + remaining(priorFields: extra)))
        }

        private mutating func identity() -> ItemContent {
            let first = take("firstname")?.value, middle = take("initial")?.value, last = take("lastname")?.value
            let address = takeAddress()
            let phone = take("defphone", "cellphone", "homephone", "busphone")?.value
            let company = take("company")?.value, email = take("email")?.value, username = take("username")?.value
            let extra = remaining(), text = notes
            return .identity(IdentityContent(title: nil, firstName: first, middleName: middle, lastName: last,
                address1: address.lines.first, address2: address.lines.count > 1 ? address.lines[1] : nil, address3: nil,
                city: address.parts["city"], state: address.parts["state"], postalCode: address.parts["zip"],
                country: address.parts["country"], company: company, email: email,
                phone: phone, ssn: nil, username: username, passportNumber: nil, licenseNumber: nil,
                notes: text, customFields: extra))
        }

        /// 1Password's Social Security Number item is the US number, which is exactly `ssn`.
        private mutating func socialSecurity() -> ItemContent {
            let name = OnePasswordExportMapper.splitName(take("name")?.value)
            let number = take("number")?.value
            let extra = remaining(), text = notes
            return .identity(IdentityContent(title: nil, firstName: name.0, middleName: name.1, lastName: name.2,
                address1: nil, address2: nil, address3: nil, city: nil, state: nil, postalCode: nil, country: nil,
                company: nil, email: nil, phone: nil, ssn: number, username: nil, passportNumber: nil,
                licenseNumber: nil, notes: text, customFields: extra))
        }

        /// Identity document templates: the holder's name and address use the identity's own
        /// fields, the document number its native slot where the meaning is identical.
        private mutating func document(_ template: ItemTemplate, _ map: [String: String], numberIDs: [String],
                                       fixed: [String: String] = [:], nameIDs: [String] = ["fullname"]) -> ItemContent {
            var values = fixed
            for (id, key) in map { if let field = take(id) { values[key] = field.value } }
            var name: (String?, String?, String?) = (nil, nil, nil)
            for id in nameIDs where name.0 == nil { name = OnePasswordExportMapper.splitName(take(id)?.value) }
            var number: String?
            for id in numberIDs where number == nil { number = take(id)?.value }
            let address = takeAddress()
            let fields = template.serialize(values, preserving: remaining())
            let text = notes
            return .identity(IdentityContent(title: nil, firstName: name.0, middleName: name.1, lastName: name.2,
                address1: address.lines.first, address2: address.lines.count > 1 ? address.lines[1] : nil, address3: nil,
                city: address.parts["city"], state: address.parts["state"], postalCode: address.parts["zip"],
                country: address.parts["country"], company: nil, email: nil, phone: nil, ssn: nil, username: nil,
                passportNumber: template.documentNumberStorage == .passportNumber ? number : nil,
                licenseNumber: template.documentNumberStorage == .licenseNumber ? number : nil,
                notes: text, customFields: fields))
        }

        private mutating func template(_ template: ItemTemplate, _ map: [String: String]) -> ItemContent {
            var values: [String: String] = [:]
            for (id, key) in map { if let field = take(id) { values[key] = field.value } }
            let fields = template.serialize(values, preserving: remaining())
            return .secureNote(SecureNoteContent(notes: notes, customFields: fields))
        }

        private mutating func ssh() -> ItemContent {
            guard let field = takeKind({ if case .ssh = $0 { return true }; return false }).first,
                  case .ssh(let key) = field.kind else {
                return .secureNote(SecureNoteContent(notes: notes, customFields: remaining()))
            }
            let text = OnePasswordExportMapper.sshText(key)
            let prefix = text.converted ? [] : ["SSH private key", "SSH public key", "SSH fingerprint"].map {
                CustomField(name: $0, value: nil, type: .text, linkedId: nil)
            }
            let extra = remaining(priorFields: prefix)
            guard text.converted else {
                // RSA and other kinds stay readable as text rather than as a key VaultPass cannot use.
                notConverted["SSH keys kept in their original format", default: 0] += 1
                return .secureNote(SecureNoteContent(notes: notes, customFields: [
                    CustomField(name: "SSH private key", value: text.privateKey, type: .hidden, linkedId: nil),
                    CustomField(name: "SSH public key", value: text.publicKey, type: .text, linkedId: nil),
                    CustomField(name: "SSH fingerprint", value: text.fingerprint, type: .text, linkedId: nil)] + extra))
            }
            let fingerprint = text.publicKey.flatMap { try? VaultPassCryptoServiceImpl.openSSHKeyFingerprint($0) } ?? text.fingerprint
            return .sshKey(SSHKeyContent(privateKey: text.privateKey, publicKey: text.publicKey,
                keyFingerprint: fingerprint, notes: notes, customFields: extra))
        }

        private mutating func takeAddress() -> (lines: [String], parts: [String: String]) {
            guard let field = takeKind({ if case .address = $0 { return true }; return false }).first,
                  case .address(let parts) = field.kind else { return ([], [:]) }
            let lines = (parts["street"] ?? "").split(separator: "\n").map(String.init)
            return (lines, parts)
        }

        private func isEmpty(_ content: ItemContent) -> Bool {
            switch content {
            case .login(let login):
                login.username == nil && login.password == nil && login.uris.isEmpty && login.totp == nil
                    && login.notes == nil && login.customFields.isEmpty && login.passkeys.isEmpty
            case .secureNote(let note): note.notes == nil && note.customFields.isEmpty
            default: false
            }
        }

        private func formatted(_ parts: [String: String]) -> String {
            [parts["street"], [parts["city"], parts["state"], parts["zip"]].compactMap { $0 }.joined(separator: " "), parts["country"]]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    // MARK: - Helpers

    /// A 1Password item ID: 26 lowercase letters and digits, alone or in an object that names it.
    static func itemID(in payload: Any?) -> String? {
        if let text = payload as? String {
            return text.count == 26 && text.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) } ? text : nil
        }
        guard let record = payload as? [String: Any] else { return nil }
        return ["itemUuid", "itemUUID", "itemId", "itemID", "item", "uuid", "id"].lazy.compactMap { itemID(in: record[$0]) }.first
    }

    /// 1Password stores providers in lowercase ("google"); VaultPass uses their display names.
    static func providerName(_ provider: String) -> String {
        let names = ["google": "Google", "apple": "Apple", "microsoft": "Microsoft", "github": "GitHub", "facebook": "Facebook",
                     "kakao": "Kakao", "naver": "NAVER", "line": "LINE", "twitter": "Twitter", "okta": "Okta",
                     "slack": "Slack", "discord": "Discord", "amazon": "Amazon", "linkedin": "LinkedIn", "gitlab": "GitLab"]
        return names[provider.lowercased()] ?? provider
    }

    /// 1Password stores SSH keys as PKCS#8 PEM, with the OpenSSH form and public key in
    /// `metadata`. VaultPass stores the OpenSSH form (as Bitwarden does). Conversion goes through
    /// `OpenSSHKeyCodec`, which checks that the public key matches; RSA is kept as text.
    static func sshText(_ key: [String: Any]) -> (privateKey: String?, publicKey: String?, fingerprint: String?, converted: Bool) {
        let metadata = key["metadata"] as? [String: Any] ?? [:]
        let pem = string(key["privateKey"]) ?? string(metadata["privateKey"])
        let publicKey = string(metadata["publicKey"])
        let fingerprint = string(metadata["fingerprint"])
        if let openSSH = [string(metadata["privateKey"]), pem].compactMap({ $0 })
            .first(where: { $0.contains("BEGIN OPENSSH PRIVATE KEY") }),
           OpenSSHKeyCodec.exportable(privateKey: openSSH) != nil {
            return (openSSH, publicKey, fingerprint, true)
        }
        if let pem, pem.contains("BEGIN PRIVATE KEY"), let der = PasskeyImportValidator.pkcs8(fromText: pem) {
            let declared = (string(metadata["keyType"]) ?? "").lowercased()
            let candidates = declared.contains("ed25519") ? ["ssh-ed25519"]
                : ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"]
            for type in candidates {
                if let imported = OpenSSHKeyCodec.imported(keyType: type, pkcs8: der, comment: nil) {
                    return (imported.privateKey, imported.publicKey, fingerprint, true)
                }
            }
        }
        return (pem, publicKey, fingerprint, false)
    }

    static func splitName(_ full: String?) -> (String?, String?, String?) {
        let words = (full ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
        switch words.count {
        case 0: return (nil, nil, nil)
        case 1: return (words[0], nil, nil)
        case 2: return (words[0], nil, words[1])
        default: return (words[0], words.dropFirst().dropLast().joined(separator: " "), words.last)
        }
    }
}

/// Scalars from 1Password JSON as text; numbers and booleans are written as JSON writes them.
nonisolated private func string(_ value: Any?) -> String? {
    switch value {
    case let text as String: text
    case let number as NSNumber: number.stringValue
    default: nil
    }
}
