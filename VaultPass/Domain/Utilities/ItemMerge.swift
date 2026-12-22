import Foundation

/// Lossless merge preparation. No repository writes occur here.
nonisolated enum ItemMerge {
    struct Refusal: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static func defaultKeeper(_ items: [VaultItem]) -> String? {
        // Only the keeper can retain attachments or passkeys. If several require
        // this, validation rejects the merge regardless of which one is chosen.
        if let required = items.first(where: { item in
            if !item.attachments.isEmpty { return true }
            if case .login(let login) = item.content { return !login.passkeys.isEmpty }
            return false
        }) { return required.id }
        return items.min { $0.revisionDate == $1.revisionDate ? $0.id < $1.id : $0.revisionDate > $1.revisionDate }?.id
    }

    /// Toolbar eligibility must not construct a merged draft for every possible keeper.
    static func validate(_ items: [VaultItem], keeping id: String,
                         canModify: (VaultItem) -> Bool) throws -> VaultItem {
        func refuse(_ reason: String) throws -> Never { throw Refusal(reason: reason) }
        guard items.count >= 2, Set(items.map(\.id)).count == items.count else { try refuse("Select at least two distinct items.") }
        guard let keeper = items.first(where: { $0.id == id }) else { try refuse("Choose an item to keep.") }
        func kind(_ content: ItemContent) -> Int {
            switch content { case .login: 0; case .card: 1; case .identity: 2; case .secureNote: 3; case .sshKey: 4 }
        }
        for item in items {
            guard kind(item.content) == kind(keeper.content) else { try refuse("Only items of the same type can be merged.") }
            guard !item.isDeleted else { try refuse("Restore items from Trash before merging.") }
            guard !item.hasUnreadableFields else { try refuse("Partially decrypted items cannot be merged.") }
            guard canModify(item) else { try refuse("Read-only items cannot be merged.") }
            guard item.organizationId == keeper.organizationId else { try refuse("Items must belong to the same organization.") }
            // Sources go to Trash after the merge, so collection members who could only see a source would lose access.
            guard item.organizationId == nil || Set(item.collectionIds) == Set(keeper.collectionIds) else {
                try refuse("Items must be in the same collections.")
            }
            if item.id != id {
                guard item.attachments.isEmpty else { try refuse("Move attachments to the kept item first.") }
                if case .login(let login) = item.content, !login.passkeys.isEmpty { try refuse("Move passkeys to the kept item first.") }
            }
        }
        return keeper
    }

    static func merge(_ items: [VaultItem], keeping id: String,
                      canModify: (VaultItem) -> Bool = { $0.canEdit(in: [OrgCollection]()) && $0.canDelete(in: [OrgCollection]()) }) throws -> DraftVaultItem {
        let keeper = try validate(items, keeping: id, canModify: canModify)
        var result = DraftVaultItem(keeper)
        for item in items where item.id != id {
            let source = DraftVaultItem(item)
            var fields = result.metadataFields
            for field in source.metadataFields where !ItemTags.isTagField(field.customField) {
                append(field, source: item.name, to: &fields)
            }
            switch (result.content, source.content) {
            case (.login(var a), .login(let b)):
                preserve(b.username, against: a.username, name: "Username", hidden: false, source: item.name, fields: &fields)
                preserve(b.password, against: a.password, name: "Password", hidden: true, source: item.name, fields: &fields)
                preserve(b.totp, against: a.totp, name: "TOTP", hidden: true, source: item.name, fields: &fields)
                // Saving keeps only the kept item's encrypted history, so retired passwords of the sources become fields.
                if case .login(let original) = item.content {
                    for entry in original.passwordHistory where entry.password != b.password {
                        preserve(entry.password, against: a.password, name: "Previous Password", hidden: true, source: item.name, fields: &fields)
                    }
                }
                // The match rule is part of the URI: the same address with another rule autofills differently.
                func key(_ uri: String, _ match: some Any) -> String { normalizedURI(uri) + "|" + String(describing: match) }
                var seen = Set(a.uris.map { key($0.uri, $0.matchType) })
                for uri in b.uris where seen.insert(key(uri.uri, uri.matchType)).inserted { a.uris.append(DraftLoginURI(uri: uri.uri, matchType: uri.matchType)) }
                a.notes = notes(a.notes, adding: b.notes, source: item.name)
                result.content = .login(a)
            case (.card(var a), .card(let b)):
                if a.cardholderName?.isEmpty != false { a.cardholderName = b.cardholderName } else { preserve(b.cardholderName, against: a.cardholderName, name: "Cardholder Name", hidden: false, source: item.name, fields: &fields) }
                if a.brand?.isEmpty != false { a.brand = b.brand } else { preserve(b.brand, against: a.brand, name: "Brand", hidden: false, source: item.name, fields: &fields) }
                if a.number?.isEmpty != false { a.number = b.number } else { preserve(b.number, against: a.number, name: "Card Number", hidden: true, source: item.name, fields: &fields) }
                if a.expMonth?.isEmpty != false { a.expMonth = b.expMonth } else { preserve(b.expMonth, against: a.expMonth, name: "Expiry Month", hidden: false, source: item.name, fields: &fields) }
                if a.expYear?.isEmpty != false { a.expYear = b.expYear } else { preserve(b.expYear, against: a.expYear, name: "Expiry Year", hidden: false, source: item.name, fields: &fields) }
                if a.code?.isEmpty != false { a.code = b.code } else { preserve(b.code, against: a.code, name: "Security Code", hidden: true, source: item.name, fields: &fields) }
                a.notes = notes(a.notes, adding: b.notes, source: item.name)
                result.content = .card(a)
            case (.identity(var a), .identity(let b)):
                if a.title?.isEmpty != false { a.title = b.title } else { preserve(b.title, against: a.title, name: "Title", hidden: false, source: item.name, fields: &fields) }
                if a.firstName?.isEmpty != false { a.firstName = b.firstName } else { preserve(b.firstName, against: a.firstName, name: "FirstName", hidden: false, source: item.name, fields: &fields) }
                if a.middleName?.isEmpty != false { a.middleName = b.middleName } else { preserve(b.middleName, against: a.middleName, name: "MiddleName", hidden: false, source: item.name, fields: &fields) }
                if a.lastName?.isEmpty != false { a.lastName = b.lastName } else { preserve(b.lastName, against: a.lastName, name: "LastName", hidden: false, source: item.name, fields: &fields) }
                if a.address1?.isEmpty != false { a.address1 = b.address1 } else { preserve(b.address1, against: a.address1, name: "Address1", hidden: false, source: item.name, fields: &fields) }
                if a.address2?.isEmpty != false { a.address2 = b.address2 } else { preserve(b.address2, against: a.address2, name: "Address2", hidden: false, source: item.name, fields: &fields) }
                if a.address3?.isEmpty != false { a.address3 = b.address3 } else { preserve(b.address3, against: a.address3, name: "Address3", hidden: false, source: item.name, fields: &fields) }
                if a.city?.isEmpty != false { a.city = b.city } else { preserve(b.city, against: a.city, name: "City", hidden: false, source: item.name, fields: &fields) }
                if a.state?.isEmpty != false { a.state = b.state } else { preserve(b.state, against: a.state, name: "State", hidden: false, source: item.name, fields: &fields) }
                if a.postalCode?.isEmpty != false { a.postalCode = b.postalCode } else { preserve(b.postalCode, against: a.postalCode, name: "PostalCode", hidden: false, source: item.name, fields: &fields) }
                if a.country?.isEmpty != false { a.country = b.country } else { preserve(b.country, against: a.country, name: "Country", hidden: false, source: item.name, fields: &fields) }
                if a.company?.isEmpty != false { a.company = b.company } else { preserve(b.company, against: a.company, name: "Company", hidden: false, source: item.name, fields: &fields) }
                if a.email?.isEmpty != false { a.email = b.email } else { preserve(b.email, against: a.email, name: "Email", hidden: false, source: item.name, fields: &fields) }
                if a.phone?.isEmpty != false { a.phone = b.phone } else { preserve(b.phone, against: a.phone, name: "Phone", hidden: false, source: item.name, fields: &fields) }
                if a.ssn?.isEmpty != false { a.ssn = b.ssn } else { preserve(b.ssn, against: a.ssn, name: "Ssn", hidden: true, source: item.name, fields: &fields) }
                if a.username?.isEmpty != false { a.username = b.username } else { preserve(b.username, against: a.username, name: "Username", hidden: false, source: item.name, fields: &fields) }
                if a.passportNumber?.isEmpty != false { a.passportNumber = b.passportNumber } else { preserve(b.passportNumber, against: a.passportNumber, name: "PassportNumber", hidden: true, source: item.name, fields: &fields) }
                if a.licenseNumber?.isEmpty != false { a.licenseNumber = b.licenseNumber } else { preserve(b.licenseNumber, against: a.licenseNumber, name: "LicenseNumber", hidden: true, source: item.name, fields: &fields) }
                a.notes = notes(a.notes, adding: b.notes, source: item.name)
                result.content = .identity(a)
            case (.secureNote(var a), .secureNote(let b)):
                a.notes = notes(a.notes, adding: b.notes, source: item.name)
                result.content = .secureNote(a)
            case (.sshKey(var a), .sshKey(let b)):
                preserve(b.privateKey, against: a.privateKey, name: "Private Key", hidden: true, source: item.name, fields: &fields)
                preserve(b.publicKey, against: a.publicKey, name: "Public Key", hidden: false, source: item.name, fields: &fields)
                preserve(b.keyFingerprint, against: a.keyFingerprint, name: "Fingerprint", hidden: false, source: item.name, fields: &fields)
                a.notes = notes(a.notes, adding: b.notes, source: item.name)
                result.content = .sshKey(a)
            default: throw Refusal(reason: "Only items of the same type can be merged.")
            }
            result.metadataFields = fields
        }
        // A protected source's secrets now live in the kept item, so it stays protected.
        result.reprompt = items.map(\.reprompt).max() ?? keeper.reprompt
        let tags = items.flatMap { ItemTags.tags(of: $0) }
        result.metadataFields = DraftCustomField.rebuilding(ItemTags.setting(tags, in: result.metadataFields.map(\.customField)), preserving: result.metadataFields)
        return result
    }

    static func normalizedURI(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var url = URLComponents(string: trimmed), url.host != nil else { return trimmed }
        url.scheme = url.scheme?.lowercased()
        url.host = url.host?.lowercased()
        if (url.scheme == "https" && url.port == 443) || (url.scheme == "http" && url.port == 80) { url.port = nil }
        if url.path == "/" { url.path = "" }
        return url.string ?? trimmed
    }

    private static func append(_ field: DraftCustomField, source: String, to fields: inout [DraftCustomField]) {
        guard !fields.contains(where: { $0.name == field.name && $0.value == field.value && $0.type == field.type && $0.linkedId == field.linkedId
            && $0.kind == field.kind && $0.choices == field.choices && $0.country == field.country }) else { return }
        var field = field
        if fields.contains(where: { $0.name == field.name }) { field.name += " (\(source))" }
        fields.append(field)
    }

    private static func preserve(_ value: String?, against kept: String?, name: String, hidden: Bool,
                                 source: String, fields: inout [DraftCustomField]) {
        guard let value, !value.isEmpty, value != kept else { return }
        var field = DraftCustomField(name: "\(name) (\(source))", type: hidden ? .hidden : .text)
        field.value = value
        append(field, source: source, to: &fields)
    }

    private static func notes(_ kept: String?, adding value: String?, source: String) -> String? {
        guard let value, !value.isEmpty, value != kept else { return kept }
        return (kept ?? "") + "\n\n--- \(source) ---\n" + value
    }
}
