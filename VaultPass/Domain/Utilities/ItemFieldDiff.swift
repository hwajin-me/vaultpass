import Foundation

/// Compares two decrypted versions of one item field by field, for the local change history.
///
/// Only what the user edits is compared: favorite, folder, collections, attachments and
/// revision dates are not fields, and re-encrypting an unchanged value compares equal because
/// plaintext is compared. Empty and missing values are treated as the same.
nonisolated enum ItemFieldDiff {
    struct Delta: Equatable, Sendable {
        let fieldKey: String
        let label: String
        let oldValue: String?
        let change: ItemFieldChange.Change
        let concealed: Bool
    }

    private struct Entry {
        let key: String
        let label: String
        let value: String?
        let concealed: Bool
    }

    static func deltas(from old: VaultItem, to new: VaultItem,
                       configuration: FieldIntegrationSettings) -> [Delta] {
        // The Custom Fields settings are read once for the whole comparison, not per field.
        let before = entries(of: old, configuration: configuration)
        let after = entries(of: new, configuration: configuration)
        let afterByKey = Dictionary(after.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let beforeKeys = Set(before.map(\.key))
        var result: [Delta] = []
        for entry in before {
            let now = afterByKey[entry.key]?.value
            guard entry.value != now else { continue }
            result.append(Delta(fieldKey: entry.key, label: entry.label, oldValue: entry.value,
                                change: entry.value == nil ? .added : (now == nil ? .removed : .changed),
                                concealed: entry.concealed || afterByKey[entry.key]?.concealed == true))
        }
        for entry in after where !beforeKeys.contains(entry.key) && entry.value != nil {
            result.append(Delta(fieldKey: entry.key, label: entry.label, oldValue: nil, change: .added,
                                concealed: entry.concealed))
        }
        return result
    }

    private static func entries(of item: VaultItem, configuration: FieldIntegrationSettings) -> [Entry] {
        let template = item.template(configuration: configuration)
        func entry(_ key: String, _ label: String, _ value: String?, concealed: Bool = false) -> Entry {
            Entry(key: key, label: label, value: value.flatMap { $0.isEmpty ? nil : $0 }, concealed: concealed)
        }
        var list = [entry("name", "Name", item.name)]
        let notes: String?
        let fields: [CustomField]
        switch item.content {
        case .login(let login):
            list += [entry("login.username", "Username", login.username),
                     entry("login.password", "Password", login.password, concealed: true),
                     entry("login.totp", "One-Time Code Key", login.totp, concealed: true)]
            for (index, uri) in login.uris.enumerated() {
                list.append(entry("uri.\(index)", index == 0 ? "Website" : "Website \(index + 1)", uri.uri))
            }
            // Passkeys are listed by site and user name only; key material never reaches history.
            for (index, passkey) in login.passkeys.enumerated() {
                let id = passkey.credentialId.map { $0.base64EncodedString() } ?? "#\(index)"
                let summary = [passkey.userName, passkey.rpId].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                list.append(entry("passkey:\(id)", "Passkey", summary.isEmpty ? "Passkey" : summary))
            }
            (notes, fields) = (login.notes, login.customFields)
        case .card(let card):
            list += [entry("card.cardholderName", "Cardholder Name", card.cardholderName),
                     entry("card.brand", "Brand", card.brand),
                     entry("card.number", "Card Number", card.number, concealed: true),
                     entry("card.expMonth", "Expiry Month", card.expMonth),
                     entry("card.expYear", "Expiry Year", card.expYear),
                     entry("card.code", "Security Code", card.code, concealed: true)]
            (notes, fields) = (card.notes, card.customFields)
        case .identity(let identity):
            let document = template?.documentNumber?.label
            list += [entry("identity.title", "Title", identity.title),
                     entry("identity.firstName", "First Name", identity.firstName),
                     entry("identity.middleName", "Middle Name", identity.middleName),
                     entry("identity.lastName", "Last Name", identity.lastName),
                     entry("identity.address1", "Address 1", identity.address1),
                     entry("identity.address2", "Address 2", identity.address2),
                     entry("identity.address3", "Address 3", identity.address3),
                     entry("identity.city", "City", identity.city),
                     entry("identity.state", "State / Province", identity.state),
                     entry("identity.postalCode", "Postal Code", identity.postalCode),
                     entry("identity.country", "Country", identity.country),
                     entry("identity.company", "Company", identity.company),
                     entry("identity.email", "Email", identity.email),
                     entry("identity.phone", "Phone", identity.phone),
                     entry("identity.ssn", "Social Security Number", identity.ssn, concealed: true),
                     entry("identity.username", "Username", identity.username),
                     entry("identity.passportNumber", template == .passport ? (document ?? "Passport Number") : "Passport Number",
                           identity.passportNumber, concealed: true),
                     entry("identity.licenseNumber", template?.documentNumberStorage == .licenseNumber ? (document ?? "License Number") : "License Number",
                           identity.licenseNumber, concealed: true)]
            (notes, fields) = (identity.notes, identity.customFields)
        case .secureNote(let note):
            (notes, fields) = (note.notes, note.customFields)
        case .sshKey(let key):
            list += [entry("ssh.privateKey", "Private Key", key.privateKey, concealed: true),
                     entry("ssh.publicKey", "Public Key", key.publicKey),
                     entry("ssh.fingerprint", "Fingerprint", key.keyFingerprint)]
            (notes, fields) = (key.notes, key.customFields)
        }
        list.append(entry("notes", "Notes", notes))

        // Item Type markers (configured or default name) are not content; with the feature off
        // they are ordinary fields and are compared like any other.
        let markerNames = Set(configuration.readNames(.itemType))
        var occurrences: [String: Int] = [:]
        for field in ItemMetadata.unreservedFields(fields, configuration: configuration)
            where field.type != .linked && !markerNames.contains(field.name) {
            let occurrence = occurrences[field.name, default: 0]
            occurrences[field.name] = occurrence + 1
            let templateField = template.flatMap { kind in kind.fields.first { kind.prefix + $0.key == field.name } }
            let label = templateField?.label ?? InternalFieldName.label(field.name, configuration: configuration)
            let concealed = field.type == .hidden || templateField?.hidden == true
                || ItemTemplate.isNationalNumberField(field.name)
            list.append(entry("field:\(field.name)#\(occurrence)", label.isEmpty ? "Custom Field" : label, field.value,
                              concealed: concealed))
        }
        return list
    }
}
