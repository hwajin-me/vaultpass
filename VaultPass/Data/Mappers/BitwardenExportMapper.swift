import Foundation

/// Bitwarden's unencrypted JSON export (`"encrypted": false`) ⇄ VaultPass.
///
/// Layout (bitwarden/clients, `libs/common/src/models/export/*.ts`): `folders[{id, name}]` and
/// `items[]` with `type` 1 login, 2 secure note, 3 card, 4 identity, 5 SSH key; `fields[{name,
/// value, type, linkedId}]`, `login{uris[{match, uri}], username, password, totp,
/// fido2Credentials[]}`, `card{…}`, `identity{…}`, `sshKey{privateKey, publicKey,
/// keyFingerprint}`, `passwordHistory[{lastUsedDate, password}]`, ISO 8601 dates. Organization
/// exports add `collections` and `collectionIds`.
///
/// The password-protected envelope around this JSON is `PasswordProtectedExportCrypto`.
/// Never writes files and never logs item contents.
nonisolated enum BitwardenExportMapper {
    nonisolated enum Failure: Error, Equatable {
        case malformed
        case tooManyItems(Int)
    }

    // `Kind.onePasswordFile` is the file-import kind; `displayName` and `identifier` say which file.
    static let source = CredentialExchangeSource(kind: .onePasswordFile, displayName: "Bitwarden export file",
                                                 identifier: "bitwarden-json")

    nonisolated enum ItemType: Int {
        case login = 1, secureNote = 2, card = 3, identity = 4, sshKey = 5
    }

    // MARK: - Import

    static func batch(root: [String: Any]) throws -> CredentialImportBatch {
        guard let rawItems = root["items"] as? [Any] else { throw Failure.malformed }
        guard rawItems.count <= CredentialExchangeLimits.maximumImportItems else {
            throw Failure.tooManyItems(CredentialExchangeLimits.maximumImportItems)
        }
        var folderNames: [String: String] = [:]
        for folder in root["folders"] as? [[String: Any]] ?? [] {
            guard let id = string(folder["id"]), let name = nonEmpty(folder["name"]) else { continue }
            folderNames[id] = String(name.prefix(256))
        }
        var batch = CredentialImportBatch(drafts: [], pending: [])
        batch.source = source
        let collections = (root["collections"] as? [Any])?.count ?? 0
        if collections > 0 { batch.notConverted["organization collections (choose the destination in the review)", default: 0] += collections }
        // Items that will be there to link to.
        let itemIDs = Set(rawItems.compactMap { $0 as? [String: Any] }.filter { !($0["deletedDate"] is String) }.compactMap { string($0["id"]) })
        var trashed = 0
        for (index, element) in rawItems.enumerated() {
            guard let raw = element as? [String: Any] else {
                batch.pending.append(.init(title: "Item \(index + 1)", reason: "Not a valid Bitwarden item; not imported"))
                continue
            }
            if raw["deletedDate"] is String { trashed += 1; continue }
            var reader = ItemReader(raw, itemIDs: itemIDs)
            guard let draft = reader.draft() else {
                batch.pending.append(.init(title: reader.title,
                    reason: "Bitwarden item type \(integer(raw["type"]).map { String($0) } ?? "unknown") is not one VaultPass stores; not imported"))
                continue
            }
            batch.notConverted.merge(reader.notConverted, uniquingKeysWith: +)
            for reason in reader.passkeyProblems { batch.pending.append(.init(title: reader.title, reason: reason)) }
            batch.origins[draft.id] = CredentialImportOrigin(
                sourceKey: string(raw["id"]).map { id in
                    CredentialExchangeMapper.sourceKey(["bitwarden-json", id].map { Data($0.utf8) })
                },
                folderPath: string(raw["folderId"]).flatMap { folderNames[$0] },
                passkeyCount: reader.passkeys.count, sourceItemID: string(raw["id"]).map(linkID),
                signInSourceID: reader.signInItem.map(linkID), relatedSourceIDs: reader.relatedItems.map(linkID))
            batch.drafts.append(draft)
        }
        if trashed > 0 {
            batch.pending.append(.init(title: "\(trashed) item(s)", reason: "In Bitwarden's trash; not imported"))
        }
        return batch
    }

    private static func linkID(_ id: String) -> String { "bitwarden/" + id }

    nonisolated private struct ItemReader {
        let raw: [String: Any]
        let title: String
        var notConverted: [String: Int] = [:]
        var passkeys: [CryptoKitPasskeyCredential] = []
        var passkeyProblems: [String] = []

        /// IDs in the file of the items this one links to.
        var signInItem: String?
        var relatedItems: [String] = []
        private let itemIDs: Set<String>

        init(_ raw: [String: Any], itemIDs: Set<String>) {
            self.raw = raw
            self.itemIDs = itemIDs
            let name = string(raw["name"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            title = name.isEmpty ? "Untitled" : name
        }

        mutating func draft() -> DraftVaultItem? {
            guard let type = integer(raw["type"]).flatMap(ItemType.init(rawValue:)) else { return nil }
            let notes = nonEmpty(raw["notes"])
            let fields = customFields() + passwordHistory()
            var content: ItemContent
            switch type {
            case .login:
                let login = raw["login"] as? [String: Any] ?? [:]
                let uris = (login["uris"] as? [[String: Any]] ?? []).compactMap { entry -> LoginURI? in
                    guard let uri = nonEmpty(entry["uri"]) else { return nil }
                    return LoginURI(uri: uri, matchType: integer(entry["match"]).flatMap(URIMatchType.init(rawValue:)))
                }
                readPasskeys(login["fido2Credentials"] as? [[String: Any]] ?? [])
                content = .login(LoginContent(username: nonEmpty(login["username"]), password: nonEmpty(login["password"]),
                    uris: uris, totp: nonEmpty(login["totp"]), notes: notes, customFields: fields,
                    passkeys: passkeys.map { PasskeySummary(rpId: $0.rpId, userName: $0.userName, creationDate: nil,
                                                            credentialId: $0.credentialId, userHandle: $0.userHandle) }))
                if !passkeys.isEmpty { content.updateContext = CipherUpdateContext(state: ImportedPasskeys(passkeys)) }
            case .secureNote:
                content = .secureNote(SecureNoteContent(notes: notes, customFields: fields))
            case .card:
                let card = raw["card"] as? [String: Any] ?? [:]
                content = .card(CardContent(cardholderName: nonEmpty(card["cardholderName"]), brand: nonEmpty(card["brand"]),
                    number: nonEmpty(card["number"]), expMonth: nonEmpty(card["expMonth"]), expYear: nonEmpty(card["expYear"]),
                    code: nonEmpty(card["code"]), notes: notes, customFields: fields))
            case .identity:
                let id = raw["identity"] as? [String: Any] ?? [:]
                func value(_ key: String) -> String? { nonEmpty(id[key]) }
                content = .identity(IdentityContent(title: value("title"), firstName: value("firstName"),
                    middleName: value("middleName"), lastName: value("lastName"), address1: value("address1"),
                    address2: value("address2"), address3: value("address3"), city: value("city"), state: value("state"),
                    postalCode: value("postalCode"), country: value("country"), company: value("company"),
                    email: value("email"), phone: value("phone"), ssn: value("ssn"), username: value("username"),
                    passportNumber: value("passportNumber"), licenseNumber: value("licenseNumber"),
                    notes: notes, customFields: fields))
            case .sshKey:
                let key = raw["sshKey"] as? [String: Any] ?? [:]
                content = .sshKey(SSHKeyContent(privateKey: nonEmpty(key["privateKey"]), publicKey: nonEmpty(key["publicKey"]),
                    keyFingerprint: nonEmpty(key["keyFingerprint"]), notes: notes, customFields: fields))
            }
            let created = date(raw["creationDate"]) ?? Date()
            let revised = date(raw["revisionDate"]) ?? created
            return DraftVaultItem(VaultItem(id: UUID().uuidString, name: title, isFavorite: bool(raw["favorite"]),
                                            isDeleted: false, creationDate: created, revisionDate: revised, content: content,
                                            reprompt: integer(raw["reprompt"]) == 1 ? 1 : 0))
        }

        /// VaultPass keeps links and icons in fields that name IDs of the vault the file came from.
        /// Links to items in the file are made again with the new IDs; an icon attachment is not in
        /// the file, so its field would name a picture that does not exist.
        private mutating func isResolved(_ name: String, _ value: String?, remaining: inout String) -> Bool {
            guard let value, !value.isEmpty else { return false }
            let configuration = FieldIntegrationSettings()
            if configuration.ownedNames(.icon).contains(name) {
                guard value.hasPrefix(ItemMetadata.attachmentIconPrefix) else { return false }
                notConverted["custom icons (not part of the file)", default: 0] += 1
                return true
            }
            if configuration.ownedNames(.signIn).contains(name), signInItem == nil, value.hasPrefix("item:") {
                let id = String(value.dropFirst(5))
                guard itemIDs.contains(id) else { return false }
                signInItem = id
                return true
            }
            if configuration.ownedNames(.related).contains(name), relatedItems.isEmpty {
                let ids = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                relatedItems = ids.filter(itemIDs.contains)
                // The others may still be in the vault the file came from.
                remaining = ids.filter { !itemIDs.contains($0) }.joined(separator: ",")
                return remaining.isEmpty
            }
            return false
        }

        private mutating func customFields() -> [CustomField] {
            var result: [CustomField] = []
            for field in raw["fields"] as? [[String: Any]] ?? [] {
                var remaining = ""
                if isResolved(string(field["name"]) ?? "", string(field["value"]), remaining: &remaining) { continue }
                let type = integer(field["type"]).flatMap(CustomFieldType.init(rawValue:)) ?? .text
                result.append(CustomField(name: string(field["name"]) ?? "", value: remaining.isEmpty ? string(field["value"]) : remaining, type: type,
                    linkedId: type == .linked ? integer(field["linkedId"]).flatMap(LinkedFieldId.init(rawValue:)) : nil))
            }
            return result
        }

        /// Bitwarden's server writes password history on edits; a client cannot create it.
        /// Previous passwords are kept as concealed fields instead, newest first.
        private mutating func passwordHistory() -> [CustomField] {
            let history = (raw["passwordHistory"] as? [[String: Any]] ?? []).compactMap { entry -> (String, Date)? in
                guard let password = nonEmpty(entry["password"]) else { return nil }
                return (password, date(entry["lastUsedDate"]) ?? .distantPast)
            }.sorted { $0.1 > $1.1 }
            if !history.isEmpty { notConverted["previous passwords", default: 0] += history.count }
            return history.map { CustomField(name: "Previous password (\(ItemTemplate.isoDate($0.1)))", value: $0.0,
                                             type: .hidden, linkedId: nil) }
        }

        /// Bitwarden exports passkeys with their PKCS#8 private key (`keyValue`, base64url).
        /// Each one must pass `PasskeyImportValidator`; one that fails is reported, never stored.
        private mutating func readPasskeys(_ records: [[String: Any]]) {
            for record in records {
                guard let keyText = nonEmpty(record["keyValue"]), let der = PasskeyImportValidator.pkcs8(fromText: keyText) else {
                    passkeyProblems.append(PasskeyImportValidator.Failure.missingPrivateKey.reason)
                    continue
                }
                let candidate = PasskeyImportValidator.Candidate(
                    credentialID: credentialID(string(record["credentialId"])) ?? Data(),
                    rpId: string(record["rpId"]) ?? "",
                    userHandle: nonEmpty(record["userHandle"]).flatMap(PasskeyImportValidator.pkcs8(fromText:)),
                    userName: string(record["userName"]) ?? "",
                    userDisplayName: string(record["userDisplayName"]) ?? "",
                    key: .pkcs8(der),
                    publicKey: nil)
                switch PasskeyImportValidator.validate(candidate) {
                case .success(let credential): passkeys.append(credential)
                case .failure(let failure): passkeyProblems.append(failure.reason)
                }
            }
        }

        /// Bitwarden stores a 16-byte credential ID as a GUID string and any other as "b64." +
        /// base64url (bitwarden/clients `guid-utils.ts`, `parseCredentialId`).
        private func credentialID(_ text: String?) -> Data? {
            guard let text, !text.isEmpty else { return nil }
            if text.hasPrefix("b64.") { return PasskeyImportValidator.pkcs8(fromText: String(text.dropFirst(4))) }
            if let uuid = UUID(uuidString: text) { return withUnsafeBytes(of: uuid.uuid) { Data($0) } }
            return PasskeyImportValidator.pkcs8(fromText: text)
        }
    }

    // MARK: - Export

    /// Builds the unencrypted export object for `items` (already chosen by the caller) and `folders`.
    /// Attachments and passkeys are counted, not written: VaultPass holds neither in readable form.
    static func export(items: [VaultItem], folders: [Folder]) -> (object: [String: Any], summary: VaultExportSummary) {
        var summary = VaultExportSummary()
        let folderIDs = Set(folders.map(\.id))
        var objects: [[String: Any]] = []
        objects.reserveCapacity(items.count)
        for item in items {
            var object: [String: Any] = [
                "id": item.id,
                "organizationId": NSNull(),
                "folderId": nullable(item.folderId.flatMap { folderIDs.contains($0) ? $0 : nil }),
                "reprompt": item.reprompt == 1 ? 1 : 0,
                "name": item.name,
                "favorite": item.isFavorite,
                "collectionIds": NSNull(),
                "creationDate": isoString(item.creationDate),
                "revisionDate": isoString(item.revisionDate),
                "deletedDate": NSNull(),
                "passwordHistory": NSNull()
            ]
            let notes: String?
            let fields: [CustomField]
            switch item.content {
            case .login(let login):
                object["type"] = ItemType.login.rawValue
                object["login"] = [
                    "uris": login.uris.map { ["match": $0.matchType.map { $0.rawValue as Any } ?? NSNull(), "uri": $0.uri] as [String: Any] },
                    "username": nullable(login.username), "password": nullable(login.password), "totp": nullable(login.totp),
                    "fido2Credentials": [Any]()
                ] as [String: Any]
                if !login.passwordHistory.isEmpty {
                    object["passwordHistory"] = login.passwordHistory.map {
                        ["lastUsedDate": isoString($0.lastUsedDate), "password": $0.password]
                    }
                }
                summary.skippedPasskeys += login.passkeys.count
                notes = login.notes; fields = login.customFields
            case .secureNote(let note):
                object["type"] = ItemType.secureNote.rawValue
                object["secureNote"] = ["type": 0]
                notes = note.notes; fields = note.customFields
            case .card(let card):
                object["type"] = ItemType.card.rawValue
                object["card"] = [
                    "cardholderName": nullable(card.cardholderName), "brand": nullable(card.brand),
                    "number": nullable(card.number), "expMonth": nullable(card.expMonth),
                    "expYear": nullable(card.expYear), "code": nullable(card.code)
                ] as [String: Any]
                notes = card.notes; fields = card.customFields
            case .identity(let identity):
                object["type"] = ItemType.identity.rawValue
                object["identity"] = [
                    "title": nullable(identity.title), "firstName": nullable(identity.firstName),
                    "middleName": nullable(identity.middleName), "lastName": nullable(identity.lastName),
                    "address1": nullable(identity.address1), "address2": nullable(identity.address2),
                    "address3": nullable(identity.address3), "city": nullable(identity.city),
                    "state": nullable(identity.state), "postalCode": nullable(identity.postalCode),
                    "country": nullable(identity.country), "company": nullable(identity.company),
                    "email": nullable(identity.email), "phone": nullable(identity.phone), "ssn": nullable(identity.ssn),
                    "username": nullable(identity.username), "passportNumber": nullable(identity.passportNumber),
                    "licenseNumber": nullable(identity.licenseNumber)
                ] as [String: Any]
                notes = identity.notes; fields = identity.customFields
            case .sshKey(let key):
                object["type"] = ItemType.sshKey.rawValue
                object["sshKey"] = [
                    "privateKey": nullable(key.privateKey), "publicKey": nullable(key.publicKey),
                    "keyFingerprint": nullable(key.keyFingerprint)
                ] as [String: Any]
                notes = key.notes; fields = key.customFields
            }
            object["notes"] = nullable(notes)
            object["fields"] = fields.map {
                ["name": $0.name, "value": nullable($0.value), "type": $0.type.rawValue,
                 "linkedId": $0.linkedId.map { $0.rawValue as Any } ?? NSNull()] as [String: Any]
            }
            summary.skippedAttachments += item.attachments.count
            objects.append(object)
        }
        summary.exportedItems = objects.count
        summary.exportedFolders = folders.count
        let object: [String: Any] = [
            "encrypted": false,
            "folders": folders.map { ["id": $0.id, "name": $0.name] },
            "items": objects
        ]
        return (object, summary)
    }

    private static func nullable(_ value: String?) -> Any { value.map { $0 as Any } ?? NSNull() }

    /// Bitwarden writes `toISOString()`: UTC with milliseconds.
    private static func isoString(_ date: Date) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }
}

// MARK: - JSON scalars

nonisolated private func string(_ value: Any?) -> String? {
    switch value {
    case let text as String: text
    case let number as NSNumber: number.stringValue
    default: nil
    }
}

nonisolated private func nonEmpty(_ value: Any?) -> String? {
    guard let text = string(value), !text.isEmpty else { return nil }
    return text
}

nonisolated private func integer(_ value: Any?) -> Int? {
    switch value {
    case let number as NSNumber:
        let double = number.doubleValue
        return double.rounded() == double && abs(double) < 1e12 ? number.intValue : nil
    case let text as String: return Int(text)
    default: return nil
    }
}

nonisolated private func bool(_ value: Any?) -> Bool {
    switch value {
    case let number as NSNumber: number.boolValue
    case let text as String: text == "true" || text == "1"
    default: false
    }
}

nonisolated private func date(_ value: Any?) -> Date? {
    guard let text = string(value) else { return nil }
    return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
        ?? (try? Date.ISO8601FormatStyle().parse(text))
}
