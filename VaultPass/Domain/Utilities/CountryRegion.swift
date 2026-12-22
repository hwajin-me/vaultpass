import Foundation

/// Countries and regions as ISO 3166-1 alpha-2 codes ("KR", "JP", "US").
///
/// Stored values: a country chosen in VaultPass is stored as its code, in Bitwarden's free-text
/// `Identity.country` and in template country fields alike. Bitwarden's own clients store
/// whatever was typed there, so any other text ("Korea", "대한민국") is valid too: it is kept
/// exactly as written and shown as written. Only a value that is exactly a known code (any
/// letter case) is read as a code.
nonisolated enum CountryRegion {
    /// Two-letter ISO regions, without the codes that name no country or territory.
    static let codes: [String] = {
        let excluded: Set<String> = ["EU", "EZ", "UN", "QO", "ZZ"]
        return Locale.Region.isoRegions.map(\.identifier)
            .filter { $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isUppercase } && !excluded.contains($0) }
            .sorted()
    }()
    private static let codeSet = Set(codes)

    /// The code a stored value holds, or nil for empty or free text.
    static func code(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), text.count == 2 else { return nil }
        let upper = text.uppercased()
        return codeSet.contains(upper) ? upper : nil
    }

    /// The country's name in `locale`'s language, or nil for an unknown code.
    static func name(_ code: String, locale: Locale = .current) -> String? {
        let upper = code.uppercased()
        guard codeSet.contains(upper) else { return nil }
        return locale.localizedString(forRegionCode: upper)
    }

    /// The flag emoji: the code's two letters as Unicode regional indicator symbols.
    static func flag(_ code: String) -> String {
        let base: UInt32 = 0x1F1E6
        let scalars = code.uppercased().unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            guard (65...90).contains(scalar.value) else { return nil }
            return Unicode.Scalar(base + scalar.value - 65)
        }
        guard scalars.count == 2 else { return "" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    /// How a stored value reads: a code as its localized name (with its flag for display),
    /// free text unchanged.
    nonisolated struct Display: Equatable, Sendable {
        let code: String?
        /// The localized name for a code, else the stored text. What Copy copies.
        let name: String
        let flag: String?
        /// Flag and name, for display.
        var text: String { flag.map { "\($0) \(name)" } ?? name }
    }

    static func display(_ value: String, locale: Locale = .current) -> Display {
        if let code = code(value), let name = name(code, locale: locale) {
            return Display(code: code, name: name, flag: flag(code))
        }
        return Display(code: nil, name: value, flag: nil)
    }

    /// Best guess at the country a value means, for formatting an address: the code itself, or
    /// free text naming a country in English, Korean, Japanese or the user's language, or a
    /// common short form ("USA", "UK", "Korea"). Never written back to the item.
    static func resolve(_ value: String?, locale: Locale = .current) -> String? {
        if let code = code(value) { return code }
        guard let value else { return nil }
        let key = folded(value)
        guard !key.isEmpty else { return nil }
        if let code = aliases[key] { return code }
        if let code = namesByLanguage[key] { return code }
        return codes.first { name($0, locale: locale).map(folded) == key }
    }

    private static let aliases: [String: String] = [
        "usa": "US", "unitedstatesofamerica": "US", "america": "US", "uk": "GB", "greatbritain": "GB", "england": "GB",
        "korea": "KR", "southkorea": "KR", "republicofkorea": "KR", "korearepublicof": "KR", "rok": "KR", "한국": "KR", "남한": "KR",
        "日本国": "JP", "nippon": "JP", "中国": "CN", "prc": "CN", "uae": "AE",
    ]

    private static let namesByLanguage: [String: String] = {
        var result: [String: String] = [:]
        for identifier in ["en_US", "ko_KR", "ja_JP", "zh_Hans", "de_DE", "fr_FR", "es_ES"] {
            let locale = Locale(identifier: identifier)
            for code in codes {
                if let name = locale.localizedString(forRegionCode: code) { result[folded(name)] = result[folded(name)] ?? code }
            }
        }
        return result
    }()

    /// Lower case, without spaces, dots or punctuation, so "U.S.A." and "usa" compare equal.
    static func folded(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// Codes listed first in a picker: recently chosen ones, then the user's own region.
    static func suggested(recent: [String], locale: Locale = .current) -> [String] {
        var result: [String] = []
        let candidates = recent.compactMap { code($0) } + [locale.region?.identifier].compactMap { $0 }
        for candidate in candidates where codeSet.contains(candidate) && !result.contains(candidate) {
            result.append(candidate)
        }
        return result
    }

    /// Every code, ordered by its localized name as the user's language sorts.
    static func codesByName(locale: Locale = .current) -> [String] {
        codes.map { (code: $0, name: name($0, locale: locale) ?? $0) }
            .sorted { $0.name.compare($1.name, options: [.caseInsensitive, .diacriticInsensitive], range: nil, locale: locale) == .orderedAscending }
            .map(\.code)
    }

    /// Other names a country is searched by: its code and its English name.
    static func searchNames(_ code: String) -> [String] {
        [code, name(code, locale: Locale(identifier: "en_US"))].compactMap { $0 }
    }

    /// Codes whose code or name (in `locale` or English) contains every word of `query`.
    static func search(_ query: String, locale: Locale = .current) -> [String] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return codes }
        let english = Locale(identifier: "en_US")
        return codes.filter { code in
            let haystack = [code, name(code, locale: locale) ?? "", name(code, locale: english) ?? ""].joined(separator: " ").lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }
}

/// A postal address laid out as its country writes it. Used for display and the Maps query;
/// the stored fields are never reordered.
nonisolated struct PostalAddress: Equatable, Sendable {
    var lines: [String] = []
    var city: String? = nil
    var state: String? = nil
    var postalCode: String? = nil
    /// The stored country: a code or free text.
    var country: String? = nil

    private static func clean(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// Lines in the country's order:
    /// - KR: postcode, then province/city/district and road address (도로명주소), then detail (상세주소).
    /// - JP: 〒postcode, then prefecture, city and street (都道府県・市区町村・番地), then building.
    /// - US: street lines, then "City, ST ZIP".
    /// - Elsewhere: street lines, then "City State Postcode".
    /// The country's name ends the address (localized when stored as a code).
    func formattedLines(locale: Locale = .current) -> [String] {
        let street = lines.compactMap(Self.clean)
        let city = Self.clean(city), state = Self.clean(state), postal = Self.clean(postalCode)
        var result: [String]
        switch CountryRegion.resolve(country, locale: locale) {
        case "KR":
            result = [postal].compactMap { $0 }
            let road = [state, city, street.first].compactMap { $0 }.joined(separator: " ")
            if !road.isEmpty { result.append(road) }
            result += street.dropFirst()
        case "JP":
            result = [postal.map { "〒" + $0 }].compactMap { $0 }
            let region = [state, city, street.first].compactMap { $0 }.joined(separator: " ")
            if !region.isEmpty { result.append(region) }
            result += street.dropFirst()
        case "US":
            result = street
            let place = [city, [state, postal].compactMap { $0 }.joined(separator: " ")].compactMap { $0 }
                .filter { !$0.isEmpty }.joined(separator: ", ")
            if !place.isEmpty { result.append(place) }
        default:
            result = street
            let place = [city, state, postal].compactMap { $0 }.joined(separator: " ")
            if !place.isEmpty { result.append(place) }
        }
        if let country = Self.clean(country) { result.append(CountryRegion.display(country, locale: locale).name) }
        return result
    }

    func formatted(locale: Locale = .current) -> String { formattedLines(locale: locale).joined(separator: "\n") }

    /// One line for Apple Maps: the same parts, comma separated.
    func mapsQuery(locale: Locale = .current) -> String { formattedLines(locale: locale).joined(separator: ", ") }

    /// What the map looks up, tried in order until one is found: the whole address, then its
    /// first line, then its postal code. Each ends with the country, because a line or a code
    /// alone can match another country (04342 is a Seoul code and a Maine ZIP code).
    ///
    /// The whole address is in geocoder order (street, city, region, code, country), not in the
    /// country's display order: a Korean address shown with its postal code first was not found.
    func mapLookupQueries(locale: Locale = .current) -> [String] {
        let street = lines.compactMap(Self.clean)
        let country = Self.clean(country).map { CountryRegion.display($0, locale: locale).name }
        func query(_ parts: [String?]) -> String? {
            let parts = parts.compactMap { $0 }
            return parts.isEmpty || parts.allSatisfy({ $0 == country }) ? nil : parts.joined(separator: ", ")
        }
        let candidates = [
            query(street.map(Optional.some) + [Self.clean(city), Self.clean(state), Self.clean(postalCode), country]),
            query([street.first, country]),
            query([Self.clean(postalCode), country]),
        ]
        var seen = Set<String>()
        return candidates.compactMap { $0 }.filter { seen.insert($0).inserted }
    }
}

nonisolated extension IdentityContent {
    var postalAddress: PostalAddress {
        PostalAddress(lines: [address1, address2, address3].compactMap { $0 }, city: city, state: state,
                      postalCode: postalCode, country: country)
    }
}
