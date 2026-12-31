import Foundation

/// A section of the item detail view that the user can move. The raw values are stored in the
/// synced settings, so they must not change.
nonisolated enum DetailPart: String, CaseIterable, Sendable {
    case signIn, related, template, main, identification, contact, address
    case passkeys, codes, wifi, websites, notes, custom, attachments, history
}

/// The user's order of the sections and fields in the item detail view, per item type.
///
/// Stored as lists under two kinds of keys: `login` for the sections of a login and `login.main`
/// for the fields of its main section. Only names from these fixed lists are kept, so a synced
/// order can never carry text from an item.
nonisolated enum DetailLayout {
    typealias Orders = [String: [String]]

    /// The sections of a type in their standard order.
    static func parts(for type: ItemType) -> [DetailPart] {
        let own: [DetailPart] = switch type {
        case .login: [.main, .passkeys, .codes, .websites, .notes, .wifi, .custom]
        case .card, .sshKey: [.main, .notes, .custom]
        case .identity: [.template, .main, .identification, .contact, .address, .notes, .wifi, .custom]
        case .secureNote: [.template, .wifi, .notes, .custom]
        }
        return [.signIn, .related] + own + [.attachments, .history]
    }

    /// The fields of a section in their standard order; empty when they cannot be moved here.
    /// (Custom fields are ordered per item, in the editor.)
    static func fields(for type: ItemType, in part: DetailPart) -> [String] {
        switch (type, part) {
        case (.login, .main): ["Username", "Password"]
        case (.card, .main): ["Cardholder Name", "Brand", "Card Number", "Expiration", "Security Code"]
        case (.sshKey, .main): ["Public Key", "Fingerprint", "Private Key"]
        case (.identity, .main): ["Title", "First Name", "Middle Name", "Last Name", "Company"]
        case (.identity, .identification): ["SSN", "Passport Number", "License Number"]
        case (.identity, .contact): ["Email", "Phone", "Username"]
        case (.identity, .address): ["Address 1", "Address 2", "Address 3", "City", "State", "Postal Code", "Country"]
        default: []
        }
    }

    static func title(of part: DetailPart, for type: ItemType) -> String {
        switch part {
        case .signIn: "Sign in with"
        case .related: "Related Items"
        case .template: "Category Details"
        case .main:
            switch type {
            case .login: "Credentials"
            case .card: "Card Details"
            case .identity: "Name"
            case .secureNote: "Note"
            case .sshKey: "Key"
            }
        case .identification: "Identification"
        case .contact: "Contact"
        case .address: "Address"
        case .passkeys: "Passkeys"
        case .codes: "Verification Code"
        case .wifi: "Wi-Fi"
        case .websites: "Websites"
        case .notes: "Notes"
        case .custom: "Custom Fields"
        case .attachments: "Attachments"
        case .history: "History"
        }
    }

    static func parts(for type: ItemType, in orders: Orders) -> [DetailPart] {
        merged(parts(for: type).map(\.rawValue), saved: orders[type.rawValue]).compactMap(DetailPart.init)
    }

    static func fields(for type: ItemType, in part: DetailPart, orders: Orders) -> [String] {
        merged(fields(for: type, in: part), saved: orders[key(type, part)])
    }

    static func setting(_ parts: [DetailPart], for type: ItemType, in orders: Orders) -> Orders {
        bounded(orders.merging([type.rawValue: parts.map(\.rawValue)]) { $1 })
    }

    static func setting(_ fields: [String], for type: ItemType, in part: DetailPart, orders: Orders) -> Orders {
        bounded(orders.merging([key(type, part): fields]) { $1 })
    }

    static func resetting(_ type: ItemType, in orders: Orders) -> Orders {
        orders.filter { $0.key != type.rawValue && !$0.key.hasPrefix(type.rawValue + ".") }
    }

    static func isCustomized(_ type: ItemType, in orders: Orders) -> Bool { resetting(type, in: orders) != orders }

    /// Keeps known keys and names only, once each, and drops an order equal to the standard one.
    static func bounded(_ orders: Orders) -> Orders {
        var result: Orders = [:]
        for type in ItemType.allCases {
            let lists = [(type.rawValue, parts(for: type).map(\.rawValue))]
                + parts(for: type).map { (key(type, $0), fields(for: type, in: $0)) }
            for (key, standard) in lists {
                guard let saved = orders[key] else { continue }
                let order = merged(standard, saved: saved)
                if order != standard { result[key] = order }
            }
        }
        return result
    }

    private static func key(_ type: ItemType, _ part: DetailPart) -> String { type.rawValue + "." + part.rawValue }

    /// The saved order with everything it does not know (added by a newer version) placed after
    /// its neighbour in the standard order.
    private static func merged(_ standard: [String], saved: [String]?) -> [String] {
        guard let saved else { return standard }
        var seen = Set<String>()
        var result = saved.filter { standard.contains($0) && seen.insert($0).inserted }
        for (index, name) in standard.enumerated() where !seen.contains(name) {
            let previous = index > 0 ? result.firstIndex(of: standard[index - 1]) : nil
            result.insert(name, at: previous.map { $0 + 1 } ?? 0)
        }
        return result
    }
}

/// The user's folder icons: SF Symbol names keyed by folder ID. Bitwarden folders have no icon,
/// so they live in the synced VaultPass settings. A folder ID is a random server identifier; the
/// folder's name, which is encrypted in the vault, is never stored here.
nonisolated enum FolderIcons {
    static let standard = "folder"
    static let maxCount = 500

    static func symbol(for folderID: String, in icons: [String: String]) -> String { icons[folderID] ?? standard }

    /// Only the shape of a symbol name is checked: another system version may know other symbols.
    static func bounded(_ icons: [String: String]) -> [String: String] {
        let valid = icons.filter { id, symbol in
            (1...64).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                && (1...80).contains(symbol.count)
                && symbol.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") }
                && symbol != standard
        }
        guard valid.count > maxCount else { return valid }
        return Dictionary(uniqueKeysWithValues: valid.sorted { $0.key < $1.key }.prefix(maxCount).map { ($0.key, $0.value) })
    }
}
