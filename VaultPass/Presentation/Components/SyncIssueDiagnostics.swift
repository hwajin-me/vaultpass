import Foundation

/// Diagnostics contain no item names, values, credentials or raw errors.
nonisolated enum SyncIssueDiagnostics {
    static func blocksEditing(_ issue: CipherDecryptionFailure) -> Bool {
        issue.blocksEditing
    }

    /// The item's kind, from the server's cipher type; nil for a type this version does not know.
    static func itemType(_ issue: CipherDecryptionFailure) -> ItemType? {
        [1: ItemType.login, 2: .secureNote, 3: .card, 4: .identity, 5: .sshKey][issue.cipherType]
    }

    static func typeName(_ issue: CipherDecryptionFailure) -> String {
        itemType(issue)?.displayName ?? "Unknown type (\(issue.cipherType))"
    }

    static func reason(_ issue: CipherDecryptionFailure) -> String {
        switch issue.reason {
        case let code where code.hasPrefix("unsupportedCipherType("): "needs a newer version"
        case "partialDecryption": blocksEditing(issue) ? "Some fields could not be decrypted; this item is read-only" : "Some attachments, passkeys or password history could not be decrypted; the item can still be edited"
        case "nameUndecryptable": "Item name could not be decrypted"
        case "cipherKeyUnwrapFailed": "Item encryption key could not be opened"
        case "organizationKeyUnavailable": "Organization key is unavailable"
        case "macMismatch": "Encrypted data failed its integrity check"
        case "malformedEncString": "Encrypted data is malformed"
        case "wrongKeyType": "Unsupported encryption format"
        default: "Encrypted data could not be read"
        }
    }

    static func affectedFields(_ issue: CipherDecryptionFailure) -> [String] {
        issue.failedFieldNames.map { field -> String in
            let known = ["name": "Name", "notes": "Notes", "login.username": "Username",
                         "login.password": "Password", "login.uris": "Websites", "login.totp": "Verification Code",
                         "number": "Card Number", "username": "Username", "password": "Password",
                         "totp": "Verification Code", "uri": "Website", "brand": "Card Brand",
                         "code": "Security Code", "cardholderName": "Cardholder Name",
                         "expMonth": "Expiration Month", "expYear": "Expiration Year",
                         "card.number": "Card Number", "card.code": "Security Code", "customFields": "Custom Fields"]
            if let label = known[field] { return label }
            if field.hasPrefix("passkey.") { return "Passkey" }
            if field.hasPrefix("attachment.") { return "Attachment" }
            if field.hasPrefix("Custom field ") || field.hasPrefix("field.") { return "Custom Field" }
            return field == "Password history" ? "Password History" : "Other field"
        }
    }

    static func text(_ issue: CipherDecryptionFailure) -> String {
        let labels = affectedFields(issue)
        return "\(typeName(issue)) · \(issue.cipherID.prefix(8)) · \(reason(issue))"
            + (labels.isEmpty ? "" : "\nAffected fields: " + labels.joined(separator: ", "))
    }
}
