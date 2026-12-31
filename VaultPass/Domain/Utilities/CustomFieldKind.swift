import Foundation

/// Rich presentation semantics; wire values remain ordinary Bitwarden strings.
nonisolated enum CustomFieldKind: String, CaseIterable, Sendable, Hashable {
    case text, multiline, password, oneTimePassword, email, phone, url, date, monthYear
    case number, currency, percentage, postalCode, nationalID, creditCard, pin
    case securityQuestion, address, country, choice, toggle
    // Raw values are persisted in the sections metadata: append new kinds, never rename.
    // Older app versions read an unknown kind as `.text`, so these degrade to plain text.
    case base64, uuid, japaneseDate, apiKey, hex, jwt, ipAddress, macAddress, iban, isbn, json, unixTimestamp
    case appPassword, gender, bankAccount

    /// The "Add Field" and "Field Type" menus: everyday types first, the rest in named submenus,
    /// so 33 types are not one long list. Every case appears exactly once (tested).
    static let menuGroups: [(title: String?, kinds: [CustomFieldKind])] = [
        (nil, [.text, .multiline, .password, .appPassword, .apiKey, .email, .phone, .url, .oneTimePassword, .toggle, .choice]),
        ("Dates & Numbers", [.date, .monthYear, .japaneseDate, .unixTimestamp, .number, .currency, .percentage]),
        ("Personal", [.gender, .address, .country, .postalCode, .nationalID, .securityQuestion]),
        ("Financial & IDs", [.bankAccount, .creditCard, .pin, .iban, .isbn, .uuid]),
        ("Developer", [.jwt, .base64, .hex, .json, .ipAddress, .macAddress]),
    ]

    var displayName: String {
        switch self {
        case .multiline: "Multiline Text"
        case .oneTimePassword: "One-Time Password"
        case .monthYear: "Month / Year"
        case .postalCode: "Postal Code"
        case .nationalID: "SSN / National ID"
        case .creditCard: "Credit Card Number"
        case .securityQuestion: "Security Question"
        case .url: "URL"
        case .pin: "PIN"
        case .base64: "Base64"
        case .uuid: "UUID"
        case .japaneseDate: "Japanese Calendar Date"
        case .apiKey: "API Key"
        case .appPassword: "App Password"
        case .bankAccount: "Bank Account"
        case .hex: "Hex String"
        case .jwt: "JWT"
        case .ipAddress: "IP Address"
        case .macAddress: "MAC Address"
        case .iban: "IBAN"
        case .isbn: "ISBN"
        case .json: "JSON"
        case .unixTimestamp: "Unix Timestamp"
        default: rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }
    var symbol: String {
        switch self {
        case .password, .pin, .nationalID: "lock"
        case .email: "envelope"
        case .phone: "phone"
        case .url: "link"
        case .date, .monthYear: "calendar"
        case .currency, .creditCard: "creditcard"
        case .toggle: "checkmark.square"
        case .country, .address, .postalCode: "globe"
        case .oneTimePassword: "timer"
        case .japaneseDate: "calendar"
        case .unixTimestamp: "clock"
        case .apiKey: "key"
        case .appPassword: "key.horizontal"
        case .gender: "person"
        case .bankAccount: "building.columns"
        case .jwt: "checkmark.seal"
        case .uuid, .hex, .isbn: "number"
        case .base64: "doc.plaintext"
        case .ipAddress, .macAddress: "network"
        case .iban: "building.columns"
        case .json: "curlybraces"
        default: "textformat"
        }
    }
    var storageType: CustomFieldType {
        switch self {
        case .password, .oneTimePassword, .nationalID, .creditCard, .pin, .securityQuestion, .apiKey, .jwt, .appPassword, .bankAccount: .hidden
        case .toggle: .boolean
        default: .text
        }
    }
    static func fallback(_ type: CustomFieldType) -> Self {
        type == .hidden ? .password : (type == .boolean ? .toggle : .text)
    }
    func canonical(_ value: String) -> String {
        switch self {
        case .creditCard, .pin: return value.allSatisfy { $0.isASCII && ($0.isNumber || $0 == " " || $0 == "-") } ? value.filter(\.isNumber) : value
        case .nationalID: return value.allSatisfy({ $0.isNumber || $0 == "-" || $0 == " " }) ? value.filter(\.isNumber) : value
        case .phone:
            guard let phone = PhoneNumber(parsing: value) else { return value }
            return (phone.e164 ?? phone.national) + (phone.extensionNumber.map { " ext " + $0 } ?? "")
        // Era input (R6.5.1) is stored as ISO, so other Bitwarden clients and sorting see a date.
        case .japaneseDate: return CustomFieldFormat.japaneseDateISO(value) ?? value
        case .iban: return CustomFieldFormat.isValidIBAN(value) ? CustomFieldFormat.compactIBAN(value) : value
        default: return value
        }
    }
    /// Construct only the action appropriate to the field. Keep the stored string intact.
    func actionURL(_ raw: String) -> URL? {
        switch self {
        case .phone:
            guard let phone = PhoneNumber(parsing: raw) else { return nil }
            return URL(string: "tel:" + (phone.e164 ?? phone.national))
        case .email:
            var address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if address.lowercased().hasPrefix("mailto:") {
                guard let decoded = String(address.dropFirst(7)).removingPercentEncoding else { return nil }
                address = decoded
            }
            let parts = address.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[0].hasPrefix("."), !parts[0].hasSuffix("."),
                  !address.contains(".."),
                  parts[0].allSatisfy({ $0.isLetter || $0.isNumber || ".!$%&'*+/=^_~{|}-".contains($0) }),
                  parts[1].split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                      !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
                          && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
                  }),
                  let encoded = address.addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".@+-_"))) else { return nil }
            return URL(string: "mailto:" + encoded)
        case .url:
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.lowercased().hasPrefix("tel:") { return Self.phone.actionURL(value) }
            if value.lowercased().hasPrefix("mailto:") { return Self.email.actionURL(value) }
            return LoginLink.webURL(value)
        default: return nil
        }
    }

    func validationMessage(_ value: String, country: String? = nil) -> String? {
        guard !value.isEmpty else { return nil }
        let valid: Bool
        switch self {
        case .email, .url: valid = actionURL(value) != nil
        case .date: valid = Self.isoDate(value) != nil
        case .monthYear: valid = Self.isoDate(value + "-01") != nil
        case .number, .percentage: valid = Self.decimal(value) != nil
        case .currency:
            let parts = value.split(separator: " ")
            valid = parts.count == 2 && Self.decimal(String(parts[0])) != nil && Locale.commonISOCurrencyCodes.contains(String(parts[1]))
        case .phone: valid = PhoneNumber(parsing: value) != nil
        case .creditCard: valid = value.allSatisfy { $0.isNumber || $0 == " " || $0 == "-" } && (12...19).contains(canonical(value).count)
        case .pin: valid = value.allSatisfy { $0.isASCII && $0.isNumber }
        case .bankAccount: valid = value.allSatisfy { ($0.isASCII && $0.isNumber) || $0 == " " || $0 == "-" }
        case .postalCode:
            let patterns = ["KR": "^[0-9]{5}$", "US": "^[0-9]{5}(-?[0-9]{4})?$", "JP": "^[0-9]{3}-?[0-9]{4}$", "CA": "^[A-Za-z][0-9][A-Za-z] ?[0-9][A-Za-z][0-9]$", "GB": "^[A-Za-z]{1,2}[0-9][A-Za-z0-9]? ?[0-9][A-Za-z]{2}$"]
            valid = country.flatMap { patterns[$0] }.map { value.range(of: $0, options: .regularExpression) != nil } ?? true
        case .nationalID:
            let patterns = ["US": "^[0-9]{3}-?[0-9]{2}-?[0-9]{4}$", "KR": "^[0-9]{6}-?[0-9]{7}$"]
            valid = country.flatMap { patterns[$0] }.map { value.replacingOccurrences(of: " ", with: "").range(of: $0, options: .regularExpression) != nil } ?? true
        case .securityQuestion:
            let parts = value.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            valid = parts.count == 2 && parts.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        case .toggle: valid = value == "true" || value == "false"
        case .oneTimePassword: valid = (try? TOTPSeedParser.parse(value)) != nil
        case .base64: valid = CustomFieldFormat.base64Data(value) != nil
        case .uuid: valid = CustomFieldFormat.isUUID(value)
        case .japaneseDate: valid = CustomFieldFormat.japaneseDateISO(value) != nil
        // Any provider's key is valid; whitespace inside one is almost always a paste error.
        case .apiKey: valid = !value.contains(where: \.isWhitespace)
        case .hex: valid = CustomFieldFormat.isHex(value)
        case .jwt: valid = CustomFieldFormat.jwt(value) != nil
        case .ipAddress: valid = CustomFieldFormat.ipVersion(value) != nil
        case .macAddress: valid = CustomFieldFormat.isMACAddress(value)
        case .iban: valid = CustomFieldFormat.isValidIBAN(value)
        case .isbn: valid = CustomFieldFormat.isbnVariant(value) != nil
        case .json: valid = CustomFieldFormat.prettyJSON(value) != nil
        case .unixTimestamp: valid = CustomFieldFormat.unixDate(value) != nil
        default: valid = true
        }
        return valid ? nil : "Enter a valid \(validationNoun)."
    }
    /// The kind's name inside a sentence: lowercased, except acronyms and proper nouns.
    private var validationNoun: String {
        switch self {
        case .base64, .uuid, .jwt, .iban, .isbn, .json: displayName
        case .apiKey: "API key"
        case .ipAddress: "IP address"
        case .macAddress: "MAC address"
        case .japaneseDate: "date (YYYY-MM-DD or era, like R6.5.1)"
        case .unixTimestamp: "Unix timestamp"
        default: displayName.lowercased()
        }
    }
    /// Machine values (keys, identifiers, encodings) read better, and are compared more
    /// easily character by character, in a fixed-width font.
    var prefersMonospaced: Bool {
        switch self {
        case .base64, .uuid, .apiKey, .hex, .jwt, .ipAddress, .macAddress, .iban, .json: true
        default: false
        }
    }
    var isMultiLine: Bool { self == .multiline || self == .address || self == .json }
    /// A short note shown beside the field's label: the card brand, the API key's likely
    /// provider, the IP version or the ISBN form. Nil when there is nothing to add.
    func valueBadge(_ value: String) -> String? {
        switch self {
        case .creditCard: cardBrand(value)
        case .apiKey: CustomFieldFormat.apiKeyProvider(value)
        case .ipAddress: CustomFieldFormat.ipVersion(value).map { "IPv\($0)" }
        case .isbn: CustomFieldFormat.isbnVariant(value)
        default: nil
        }
    }
    func formatted(_ value: String, locale: Locale = .current, country: String? = nil, timeZone: TimeZone = .current) -> String {
        switch self {
        case .japaneseDate: return CustomFieldFormat.japaneseDateDisplay(value, locale: locale) ?? value
        case .iban: return CustomFieldFormat.groupedIBAN(value) ?? value
        case .json: return CustomFieldFormat.prettyJSON(value) ?? value
        case .unixTimestamp:
            guard let date = CustomFieldFormat.unixDate(value) else { return value }
            let formatter = DateFormatter(); formatter.locale = locale; formatter.timeZone = timeZone
            formatter.dateStyle = .medium; formatter.timeStyle = .medium
            return formatter.string(from: date)
        case .date:
            guard let date = Self.isoDate(value) else { return value }
            let formatter = DateFormatter(); formatter.locale = locale; formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateStyle = .medium
            return formatter.string(from: date)
        case .monthYear:
            guard Self.isoDate(value + "-01") != nil else { return value }
            let formatter = DateFormatter(); formatter.locale = locale; formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.setLocalizedDateFormatFromTemplate("yMMMM")
            return Self.isoDate(value + "-01").map { formatter.string(from: $0) } ?? value
        case .currency:
            let parts = value.split(separator: " ")
            guard parts.count == 2, let amount = Self.decimal(String(parts[0])) else { return value }
            let formatter = NumberFormatter(); formatter.locale = locale; formatter.numberStyle = .currency; formatter.currencyCode = String(parts[1])
            return formatter.string(from: NSDecimalNumber(decimal: amount)) ?? value
        case .creditCard:
            let digits = canonical(value)
            guard validationMessage(value) == nil else { return value }
            if digits.count == 15, digits.hasPrefix("34") || digits.hasPrefix("37") {
                return String(digits.prefix(4)) + " " + String(digits.dropFirst(4).prefix(6)) + " " + digits.suffix(5)
            }
            return stride(from: 0, to: digits.count, by: 4).map { String(digits.dropFirst($0).prefix(4)) }.joined(separator: " ")
        case .nationalID:
            let digits = canonical(value)
            if country == "US", digits.count == 9 { return String(digits.prefix(3)) + "-" + String(digits.dropFirst(3).prefix(2)) + "-" + String(digits.suffix(4)) }
            if country == "KR", digits.count == 13 { return String(digits.prefix(6)) + "-" + String(digits.suffix(7)) }
            return value
        case .postalCode:
            let compact = value.filter { !$0.isWhitespace }.uppercased()
            if country == "US", compact.count == 9, compact.allSatisfy(\.isNumber) { return String(compact.prefix(5)) + "-" + compact.suffix(4) }
            if country == "JP", compact.count == 7, compact.allSatisfy(\.isNumber) { return String(compact.prefix(3)) + "-" + compact.suffix(4) }
            if country == "CA", compact.range(of: "^[A-Z][0-9][A-Z][0-9][A-Z][0-9]$", options: .regularExpression) != nil { return String(compact.prefix(3)) + " " + compact.suffix(3) }
            if country == "GB", compact.range(of: "^[A-Z]{1,2}[0-9][A-Z0-9]?[0-9][A-Z]{2}$", options: .regularExpression) != nil { return String(compact.dropLast(3)) + " " + compact.suffix(3) }
            return value
        case .phone: return PhoneNumber(parsing: value)?.formatted ?? value
        case .country: return CountryRegion.display(value).text
        case .number, .percentage:
            guard let amount = Self.decimal(value) else { return value }
            let formatter = NumberFormatter(); formatter.locale = locale
            formatter.numberStyle = self == .percentage ? .percent : .decimal
            formatter.multiplier = 1; formatter.maximumFractionDigits = 38
            return formatter.string(from: NSDecimalNumber(decimal: amount)) ?? value
        default: return value
        }
    }
    func cardBrand(_ value: String) -> String? {
        let digits = canonical(value)
        guard self == .creditCard, validationMessage(value) == nil else { return nil }
        if digits.hasPrefix("4") { return "Visa" }
        if digits.hasPrefix("34") || digits.hasPrefix("37") { return "American Express" }
        if let prefix = Int(digits.prefix(2)), (51...55).contains(prefix) { return "Mastercard" }
        if let prefix = Int(digits.prefix(4)), (2221...2720).contains(prefix) { return "Mastercard" }
        if digits.hasPrefix("6011") || digits.hasPrefix("65") { return "Discover" }
        return nil
    }
    static func decimal(_ value: String) -> Decimal? {
        guard value.range(of: "^[+-]?[0-9]+([.][0-9]+)?$", options: .regularExpression) != nil else { return nil }
        return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
    }
    private static func isoDate(_ value: String) -> Date? {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyy-MM-dd"; formatter.isLenient = false
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else { return nil }
        return date
    }
}
