import Foundation

/// Turns the values VaultPass released for one item into assignments for one snapshot.
nonisolated extension SafariPageAnalysis {

    enum FillPlan: Equatable, Sendable {
        case fill([SafariFillCommand.Assignment])
        /// Nothing on this page takes these values.
        case nothing
        /// The only box for the requested national number could mean another one: nothing is
        /// filled and the popover says why.
        case ambiguous
    }

    /// One form only: the visible form with the most fields that have a value. Ambiguous
    /// national-number boxes count, so their form is refused rather than another one chosen.
    /// The item's custom fields (`customFieldKeyPrefix` keys) then fill boxes of that form by
    /// name, id or label; with no such form, the form they match best (`customAssignments`).
    static func plan(values all: [String: String], snapshot: SafariPageSnapshot, preferredLanguages: [String] = Locale.preferredLanguages) -> FillPlan {
        var standard: [String: String] = [:]
        var custom: [(name: String, value: String)] = []
        for (key, value) in all {
            if key.hasPrefix(customFieldKeyPrefix) {
                custom.append((String(key.dropFirst(customFieldKeyPrefix.count)), value))
            } else if key == "kr-rrn" {
                // Also cap direct planner inputs, before any fallback can split the number.
                let digits = value.filter { !$0.isWhitespace && $0 != "-" }
                if [7, 13].contains(digits.count), digits.allSatisfy(\.isASCIIDigit) {
                    standard[key] = String(digits.prefix(7))
                }
            } else {
                standard[key] = value
            }
        }
        // Dictionary order is random: a stable order keeps "first match wins" repeatable.
        custom.sort { $0.name < $1.name }
        let base = standardPlan(values: standard, snapshot: snapshot, preferredLanguages: preferredLanguages)
        guard !custom.isEmpty else { return base.plan }
        switch base.plan {
        case .ambiguous:
            return .ambiguous
        case .fill(let assignments):
            let extra = customAssignments(custom, snapshot: snapshot, form: base.form, taken: Set(assignments.map(\.element)))
            return .fill(assignments + extra)
        case .nothing:
            let extra = customAssignments(custom, snapshot: snapshot, form: nil, taken: [])
            return extra.isEmpty ? .nothing : .fill(extra)
        }
    }

    /// `form` is the form the plan filled (`.some(nil)` for fields outside any form), or nil
    /// when nothing was filled.
    private static func standardPlan(values: [String: String], snapshot: SafariPageSnapshot,
                                     preferredLanguages: [String]) -> (plan: FillPlan, form: Int??) {
        var values = expanded(values)
        let national = nationalKeys.first { values[$0] != nil }
        func isNational(_ key: String?) -> Bool { key != nil && (key == national || (national == "ssn" && key == "ssn-last4")) }
        let all = entries(snapshot, values: values)
        var order: [Int?] = []
        var stats: [Int?: (count: Int, visible: Bool)] = [:]
        for (field, key) in all {
            guard let key, values[key] != nil || (national != nil && key == "national-ambiguous") else { continue }
            if stats[field.form] == nil { order.append(field.form) }
            let current = stats[field.form] ?? (0, false)
            stats[field.form] = (current.count + 1, current.visible || inView(field.rect, viewport: snapshot.viewport))
        }
        var chosen: Int?? = nil
        var best = 0
        for form in order { if let s = stats[form], s.visible, s.count > best { chosen = .some(form); best = s.count } }
        guard best > 0, let form = chosen else { return (.nothing, nil) }
        let scoped = oneAddressGroup(all.filter { $0.field.form == form }, focused: snapshot.focusedField)
        values = streetValues(values, keys: Set(scoped.compactMap(\.key)))
        if national != nil, !scoped.contains(where: { isNational($0.key) }) {
            return (scoped.contains(where: { $0.key == "national-ambiguous" }) ? .ambiguous : .nothing, nil)
        }
        var context = Context(languages: [snapshot.language] + preferredLanguages + ["en"])
        var out: [SafariFillCommand.Assignment] = []
        func set(_ field: SafariFieldSnapshot, _ value: String) { out.append(.init(element: field.element, value: value)) }

        // The calling code goes first: how the phone box is filled depends on whether it was set.
        for (field, key) in scoped where key == "tel-country-code" && values["tel-country-code"] != nil {
            if let value = value(for: "tel-country-code", field: field, values: values, context: context) {
                set(field, value); context.separateCode = true
            }
        }
        var i = 0
        while i < scoped.count {
            defer { i += 1 }
            let (field, key) = scoped[i]
            guard let key, let raw = values[key], key != "tel-country-code" else { continue }
            if key == "tel" {
                var group = [field]
                var j = i + 1
                while j < scoped.count && group.count < 3 {
                    let next = scoped[j]
                    guard next.key == "tel" else { break }
                    group.append(next.field); j += 1
                }
                let digits = (context.separateCode ? values["tel-subscriber"] : nil) ?? values["tel-national"]
                if group.count > 1, let digits, let parts = phoneParts(group, digits: digits, values: values) {
                    zip(group, parts).forEach { set($0, $1) }
                    i += group.count - 1
                    continue
                }
            }
            if key == "license-number", let license = KRLicense(raw) {
                let used = planKRLicense(scoped, at: i, license: license, set: set)
                if used > 0 { i += used - 1 }
                continue
            }
            if nationalKeys.contains(key), field.maxLength == nil, i + 1 < scoped.count, scoped[i + 1].key == key {
                // Several boxes for one number with no stated sizes: split only by the number's
                // known layout (주민등록번호 6/7, マイナンバー 4/4/4); otherwise fill none of them.
                var group = [field]
                var j = i + 1
                while j < scoped.count && scoped[j].key == key { group.append(scoped[j].field); j += 1 }
                if let parts = nationalParts(key, raw, boxes: group) { zip(group, parts).forEach { set($0, $1) } }
                i += group.count - 1
                continue
            }
            guard let value = value(for: key, field: field, values: values, context: context), !value.isEmpty else { continue }
            if key == "email", field.after.hasPrefix("@"), let local = values["email-local"] { set(field, local); continue }
            if nationalKeys.contains(key), field.maxLength != nil {
                let group = scoped[i...].prefix { $0.key == key }.map(\.field)
                if group.count > 1, let parts = nationalParts(key, raw, boxes: group) {
                    zip(group, parts).forEach { set($0, $1) }
                    i += group.count - 1
                    continue
                }
            }
            let splittable = key == "one-time-code" || key == "cc-number" || nationalKeys.contains(key) || key == "kr-license-serial"
                || (key == "postal-code" && value.replacingOccurrences(of: #"[\s-]"#, with: "", options: .regularExpression).allSatisfy(\.isASCIIDigit))
            if splittable, let max = field.maxLength, max < value.count {
                // A code, card number or postal code split over boxes (one digit each, groups of
                // four, 〒123-4567). Continue into following unlabeled boxes; all or nothing.
                let whole = key == "one-time-code" || key == "cc-number" ? value : value.replacingOccurrences(of: #"[\s-]"#, with: "", options: .regularExpression)
                var group = [field]
                var capacity = max
                var j = i + 1
                while j < scoped.count && capacity < whole.count {
                    let next = scoped[j]
                    guard next.key == key, let size = next.field.maxLength, next.field.tag != "select" else { break }
                    group.append(next.field); capacity += size; j += 1
                }
                guard capacity >= whole.count else { continue }
                var rest = Substring(whole)
                for box in group {
                    let size = box.maxLength ?? 0
                    set(box, String(rest.prefix(size))); rest = rest.dropFirst(size)
                }
                i += group.count - 1
                continue
            }
            if let max = field.maxLength, field.tag != "select", value.count > max { continue }
            set(field, value)
        }
        return out.isEmpty ? (.nothing, nil) : (.fill(out), .some(form))
    }

    struct Context {
        var languages: [String]
        var separateCode = false
    }

    /// Adds the parts a form may ask for separately: a date's year, month and day, the last
    /// four digits of an SSN, the two sides of an e-mail address.
    static func expanded(_ values: [String: String]) -> [String: String] {
        var out = values
        for key in ["bday", "document-expiry", "document-issued"] {
            guard let parts = values[key]?.split(separator: "-").map(String.init), parts.count == 3, parts[0].count == 4 else { continue }
            for (name, part) in zip(["year", "month", "day"], parts) where out[key + "-" + name] == nil { out[key + "-" + name] = part }
        }
        // The month and year are kept on their own; a single expiry box takes both.
        if out["cc-exp"] == nil, let month = values["cc-exp-month"], let year = values["cc-exp-year"] { out["cc-exp"] = month + "/" + year }
        if let digits = values["ssn"]?.filter(\.isASCIIDigit), digits.count == 9 { out["ssn-last4"] = String(digits.suffix(4)) }
        if let email = values["email"], let at = email.lastIndex(of: "@") {
            out["email-local"] = String(email[..<at]); out["email-domain"] = String(email[email.index(after: at)...])
        }
        return out
    }

    // MARK: - Values

    static func value(for key: String, field: SafariFieldSnapshot, values: [String: String], context: Context) -> String? {
        let text = field.tag != "select"
        if key == "tel" { return text ? phone(field, values: values, separateCode: context.separateCode) : nil }
        if key == "tel-national" {
            let value = context.separateCode ? (values["tel-subscriber"] ?? values["tel-national"]) : values["tel-national"]
            return value.flatMap { fits(field, $0) ? $0 : nil }
        }
        if key == "tel-country-code" {
            guard let value = values["tel-country-code"] else { return nil }
            if text { return fits(field, value) ? value : fits(field, String(value.dropFirst())) ? String(value.dropFirst()) : nil }
            return callingCodeOption(field.options, values: values)?.value
        }
        var candidate = values[key]
        if key == "cc-exp", let monthValue = values["cc-exp-month"], let year = values["cc-exp-year"] {
            let month = monthValue.count < 2 ? "0" + monthValue : monthValue
            let fullYear = year.count == 2 ? "20" + year : year
            candidate = field.type == "month" ? fullYear + "-" + month
                : DateStyle(field: field, monthOnly: true, language: context.languages.first ?? "").text(year: fullYear, month: month, day: "")
        }
        guard var value = candidate, !value.isEmpty else { return nil }
        // Prefer digits: grouping can exceed the site's maximum length.
        if key == "cc-number" { value = value.filter(\.isASCIIDigit) }
        if text, key.hasSuffix("-month") || key.hasSuffix("-day"), value.count < 2 { value = "0" + value }
        if text, key.hasSuffix("-year") {
            let short = field.maxLength == 2 || (field.maxLength == nil && folded(field.placeholder) == "yy")
            if short { value = String(value.suffix(2)) } else if value.count == 2 { value = "20" + value }
        }
        if text, key == "country", !field.autocomplete.split(separator: " ").contains("country") { value = countryName(value, language: context.languages.first ?? "") }
        if text, key == "address-level1", field.maxLength == 2, value.count > 2,
           let code = usStates.first(where: { folded($0.value) == folded(value) })?.key { value = code }
        // "123-45-6789" for a box that takes digits only.
        if text, nationalKeys.contains(key) || key == "postal-code", !fits(field, value) {
            let digits = value.filter { $0 != "-" && $0 != " " }
            if fits(field, digits) { value = digits }
        }
        if key == "street-address" && field.tag != "textarea" { value = value.replacingOccurrences(of: "\n", with: ", ") }
        // ZIP+4 into a five-character ZIP box.
        if key == "postal-code" && text && field.maxLength == 5,
           value.range(of: #"^\d{5}-\d{4}$"#, options: .regularExpression) != nil { value = String(value.prefix(5)) }
        if ["document-expiry", "document-issued", "bday"].contains(key) && text { value = date(field, value, language: context.languages.first ?? "") }
        if !text { return option(field, key: key, value: value, values: values, languages: context.languages)?.value }
        return value
    }

    /// maxlength, numeric-only inputs and the page's own pattern decide which phone form fits.
    static func fits(_ field: SafariFieldSnapshot, _ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        if let max = field.maxLength, value.count > max { return false }
        if (field.type == "number" || field.inputMode == "numeric") && !value.allSatisfy(\.isASCIIDigit) { return false }
        // An invalid pattern is ignored by browsers too.
        if !field.pattern.isEmpty, let regex = try? NSRegularExpression(pattern: "^(?:" + field.pattern + ")$"),
           regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil { return false }
        return true
    }

    static func phone(_ field: SafariFieldSnapshot, values: [String: String], separateCode: Bool) -> String? {
        // With the country chosen in its own control, the box takes the national part only.
        let order = separateCode ? ["tel-subscriber", "tel-national"] : ["tel", "tel-e164", "tel-national", "tel-subscriber"]
        return order.lazy.compactMap { values[$0] }.first { fits(field, $0) }
    }

    /// One number over two or three boxes: 010 / 1234 / 5678, 415 / 555 / 2671, a prefix
    /// dropdown plus boxes. nil when the boxes look like separate phone fields.
    static func phoneParts(_ boxes: [SafariFieldSnapshot], digits: String, values: [String: String]) -> [String]? {
        guard (2...3).contains(boxes.count) else { return nil }
        let first = boxes[0], rest = Array(boxes.dropFirst())
        let select = first.tag == "select"
        let named = boxes.count == 3 && boxes.enumerated().allSatisfy { n, b in (b.name.isEmpty ? b.idAttribute : b.name).hasSuffix(String(n + 1)) }
        let short = boxes.allSatisfy { $0.tag == "select" || (($0.maxLength ?? 0) > 0 && ($0.maxLength ?? 0) <= 5) }
        guard select || short || named, !rest.contains(where: { $0.tag == "select" }) else { return nil }
        let code = values["tel-country-code"]
        let head: String
        if select {
            guard let found = first.options.map({ $0.value.trimmingCharacters(in: .whitespaces) })
                .filter({ (1...4).contains($0.count) && $0.allSatisfy(\.isASCIIDigit) && digits.hasPrefix($0) })
                .max(by: { $0.count < $1.count }) else { return nil }
            head = found
        } else {
            // With +82 selected, subscriber digits omit the domestic trunk prefix.
            let koreanHead = digits.hasPrefix("0") ? (digits.hasPrefix("02") ? 2 : 3) : (digits.hasPrefix("2") ? 1 : 2)
            var size = code == "+1" ? 3 : code == "+82" ? koreanHead
                : digits.count - rest.reduce(0) { $0 + ($1.maxLength ?? 4) }
            if let max = first.maxLength { size = min(size, max) }
            guard size >= 1 else { return nil }
            head = String(digits.prefix(size))
        }
        let remaining = String(digits.dropFirst(head.count))
        var parts = [remaining]
        if rest.count == 2 {
            let last = min(rest[1].maxLength ?? 4, 4, remaining.count - 1)
            guard last >= 0 else { return nil }
            parts = [String(remaining.prefix(remaining.count - last)), String(remaining.suffix(last))]
        }
        for (n, part) in parts.enumerated() {
            if part.isEmpty { return nil }
            if let max = rest[n].maxLength, part.count > max { return nil }
        }
        return [head] + parts
    }

    /// How a page writes a date: from its own hint ("MM/YY", "TT.MM.JJJJ", "1990-01-31"),
    /// the size of the box, then the page's language.
    struct DateStyle: Equatable, Sendable {
        enum Part: Equatable, Sendable { case year, shortYear, month, day }
        var parts: [Part] = [.year, .month, .day]
        var separator = "-"

        private static let word = #"(yyyy|yy|jjjj|jj|aaaa|aa|mm|dd|tt|gg)"#
        private static let gap = #"\s*([/.\-–년월]?)\s*"#
        private static let three = Pattern(#"(?<![a-z])"# + word + gap + word + gap + word + #"(?![a-z])"#, caseInsensitive: true)
        private static let two = Pattern(#"(?<![a-z])"# + word + gap + word + #"(?![a-z])"#, caseInsensitive: true)
        private static let yearFirst = Pattern(#"\b(?:19|20)\d{2}([/.\-]?)\d{2}\1\d{2}\b"#)
        private static let yearLast = Pattern(#"\b(\d{2})([/.\-])(\d{2})\2(?:19|20)\d{2}\b"#)

        private static func groups(_ pattern: Pattern, _ text: String) -> [String]? {
            guard let match = pattern.regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
        }

        /// "jj" is a French day beside "aaaa" and a German year otherwise.
        private static func part(_ word: String, among all: [String]) -> Part {
            switch word {
            case "yyyy", "jjjj", "aaaa": .year
            case "yy", "aa": .shortYear
            case "jj": all.contains { $0.hasPrefix("a") } ? .day : .shortYear
            case "mm": .month
            default: .day
            }
        }

        init(field: SafariFieldSnapshot, monthOnly: Bool = false, language: String) {
            let hint = [field.placeholder, field.described, field.label, field.ariaLabel, field.title, field.before].joined(separator: " ").lowercased()
            if !monthOnly, let found = Self.groups(Self.three, hint) {
                let words = [found[1], found[3], found[5]]
                (parts, separator) = (words.map { Self.part($0, among: words) }, found[2])
                return
            }
            if monthOnly, let found = Self.groups(Self.two, hint) {
                let words = [found[1], found[3]]
                let read = words.map { Self.part($0, among: ["yy"]) }
                if read.contains(.month), !read.contains(.day) { (parts, separator) = (read, found[2]); return }
            }
            if monthOnly {
                let long = [6, 7].contains(field.maxLength ?? 0)
                (parts, separator) = ([.month, long ? .year : .shortYear], [4, 6].contains(field.maxLength ?? 0) ? "" : "/")
                return
            }
            if let found = Self.groups(Self.yearFirst, hint) { (parts, separator) = ([.year, .month, .day], found[1]); return }
            let locale = language.lowercased()
            let monthFirst = locale == "en-us"
            if let found = Self.groups(Self.yearLast, hint) {
                let first = Int(found[1]) ?? 0, second = Int(found[3]) ?? 0
                (parts, separator) = (second > 12 || (first <= 12 && monthFirst) ? [.month, .day, .year] : [.day, .month, .year], found[2])
                return
            }
            let size = field.maxLength ?? 99
            if size == 6 { (parts, separator) = ([.shortYear, .month, .day], ""); return }
            switch locale.prefix(2) {
            case "de": (parts, separator) = ([.day, .month, .year], ".")
            case "fr", "es", "it", "pt": (parts, separator) = ([.day, .month, .year], "/")
            case "en" where locale.count > 2: (parts, separator) = (monthFirst ? [.month, .day, .year] : [.day, .month, .year], "/")
            default: (parts, separator) = ([.year, .month, .day], locale.hasPrefix("ja") ? "/" : "-")
            }
            if size < 10 { separator = "" }
        }

        func text(year: String, month: String, day: String) -> String {
            parts.map { part in
                switch part {
                case .year: year
                case .shortYear: String(year.suffix(2))
                case .month: month
                case .day: day
                }
            }.joined(separator: ["년", "월"].contains(separator) ? "-" : separator)
        }
    }

    /// Dates are stored yyyy-mm-dd; written the way the box asks for.
    static func date(_ field: SafariFieldSnapshot, _ value: String, language: String = "") -> String {
        let parts = value.split(separator: "-").map(String.init)
        guard parts.map(\.count) == [4, 2, 2], parts.allSatisfy({ $0.allSatisfy(\.isASCIIDigit) }) else { return value }
        if field.type == "date" { return value }
        if field.type == "month" { return String(value.prefix(7)) }
        return DateStyle(field: field, language: language).text(year: parts[0], month: parts[1], day: parts[2])
    }

    // MARK: - Dropdowns

    static let usStates: [String: String] = ["AL": "Alabama", "AK": "Alaska", "AZ": "Arizona", "AR": "Arkansas", "CA": "California",
        "CO": "Colorado", "CT": "Connecticut", "DE": "Delaware", "DC": "District of Columbia", "FL": "Florida", "GA": "Georgia",
        "HI": "Hawaii", "ID": "Idaho", "IL": "Illinois", "IN": "Indiana", "IA": "Iowa", "KS": "Kansas", "KY": "Kentucky",
        "LA": "Louisiana", "ME": "Maine", "MD": "Maryland", "MA": "Massachusetts", "MI": "Michigan", "MN": "Minnesota",
        "MS": "Mississippi", "MO": "Missouri", "MT": "Montana", "NE": "Nebraska", "NV": "Nevada", "NH": "New Hampshire",
        "NJ": "New Jersey", "NM": "New Mexico", "NY": "New York", "NC": "North Carolina", "ND": "North Dakota", "OH": "Ohio",
        "OK": "Oklahoma", "OR": "Oregon", "PA": "Pennsylvania", "RI": "Rhode Island", "SC": "South Carolina", "SD": "South Dakota",
        "TN": "Tennessee", "TX": "Texas", "UT": "Utah", "VT": "Vermont", "VA": "Virginia", "WA": "Washington", "WV": "West Virginia",
        "WI": "Wisconsin", "WY": "Wyoming", "PR": "Puerto Rico", "GU": "Guam", "VI": "U.S. Virgin Islands", "AS": "American Samoa",
        "MP": "Northern Mariana Islands"]

    /// ISO 3166 alpha-3 codes and the everyday names the system's own lists leave out.
    private static let countryAliases: [String: String] = [
        "US": "usa|united states of america|the united states|u s a|america|미합중국|米国|アメリカ合衆国|美利坚合众国|estados unidos de america|etats unis d amerique",
        "KR": "kor|korea|republic of korea|korea republic of|south korea|korea south|korea south republic of|대한민국|한국|韓国|大韓民国|韩国|republik korea|coree|corea", "KP": "prk|north korea",
        "JP": "jpn|일본|日本国", "CN": "chn|people s republic of china|中国|中國|중화인민공화국|mainland china", "TW": "twn|taiwan|대만|台湾|台灣", "HK": "hkg|hong kong|홍콩|香港",
        "MO": "mac|macau|macao", "GB": "gbr|uk|great britain|united kingdom of great britain and northern ireland|england|영국|英国|英國|grossbritannien",
        "DE": "deu|ger|독일|ドイツ|德国", "FR": "fra|프랑스|フランス|法国", "ES": "esp|espana", "IT": "ita", "PT": "prt", "BR": "bra", "CA": "can", "AU": "aus", "NZ": "nzl",
        "IN": "ind", "MX": "mex", "CH": "che", "AT": "aut", "NL": "nld|holland|the netherlands", "BE": "bel", "SE": "swe", "NO": "nor", "DK": "dnk", "FI": "fin", "PL": "pol",
        "IE": "irl|republic of ireland", "SG": "sgp", "VN": "vnm|vietnam|viet nam", "TH": "tha", "PH": "phl", "ID": "idn", "MY": "mys", "RU": "rus|russia|russian federation",
        "TR": "tur|turkey|turkiye", "UA": "ukr", "CZ": "cze|czech republic|czechia", "GR": "grc", "HU": "hun", "IL": "isr", "AE": "are|uae", "SA": "sau", "ZA": "zaf", "AR": "arg",
        "CL": "chl", "CO": "col", "EG": "egy"]

    /// Folded country name or code → alpha-2 code, in every language VaultPass recognizes forms in.
    /// Names two countries share are left out.
    private static let regionCodes: [String: String] = {
        var names: [String: String] = [:]
        var shared: Set<String> = []
        func add(_ name: String, _ code: String) {
            if let known = names[name], known != code { shared.insert(name) } else { names[name] = code }
        }
        let locales = ["en", "ko", "ja", "zh-Hans", "zh-Hant", "de", "fr", "es", "pt", "it"].map(Locale.init(identifier:))
        for region in Locale.Region.isoRegions where region.identifier.count == 2 && region.identifier.allSatisfy(\.isLetter) {
            for locale in locales { if let name = locale.localizedString(forRegionCode: region.identifier) { add(folded(name), region.identifier) } }
        }
        for name in shared { names[name] = nil }
        for (code, list) in countryAliases { for name in list.split(separator: "|") { names[String(name)] = code } }
        for region in Locale.Region.isoRegions where region.identifier.count == 2 && region.identifier.allSatisfy(\.isLetter) { names[region.identifier.lowercased()] = region.identifier }
        return names
    }()

    /// The country a stored value or an option means: "KR", "KOR", "대한민국", "South Korea (+82)".
    static func regionCode(_ text: String) -> String? {
        let name = folded(text)
        if let code = regionCodes[name] { return code }
        let outside = text.prefix { $0 != "(" && $0 != "[" }.drop { !$0.isLetter }
        guard outside.count >= 3, outside.count < text.count else { return nil }
        return regionCodes[folded(String(outside))]
    }

    /// A stored country code spelled out for a text box, in the page's language.
    private static func countryName(_ value: String, language: String) -> String {
        guard value.count == 2, let code = regionCode(value) else { return value }
        return Locale(identifier: language.isEmpty ? "en" : language).localizedString(forRegionCode: code) ?? value
    }

    /// Korean provinces and Japanese prefectures under their full, short and English names.
    private static let provinces: [[String]] = [
        "서울특별시|서울|서울시|seoul", "부산광역시|부산|부산시|busan", "대구광역시|대구|대구시|daegu", "인천광역시|인천|인천시|incheon", "광주광역시|광주|광주시|gwangju",
        "대전광역시|대전|대전시|daejeon", "울산광역시|울산|울산시|ulsan", "세종특별자치시|세종|세종시|sejong", "경기도|경기|gyeonggi|gyeonggi-do", "강원특별자치도|강원도|강원|gangwon|gangwon-do",
        "충청북도|충북|chungbuk|chungcheongbuk-do", "충청남도|충남|chungnam|chungcheongnam-do", "전북특별자치도|전라북도|전북|jeonbuk|jeollabuk-do", "전라남도|전남|jeonnam|jeollanam-do",
        "경상북도|경북|gyeongbuk|gyeongsangbuk-do", "경상남도|경남|gyeongnam|gyeongsangnam-do", "제주특별자치도|제주도|제주|jeju|jeju-do",
        "北海道|hokkaido", "青森県|青森|aomori", "岩手県|岩手|iwate", "宮城県|宮城|miyagi", "秋田県|秋田|akita", "山形県|山形|yamagata", "福島県|福島|fukushima", "茨城県|茨城|ibaraki",
        "栃木県|栃木|tochigi", "群馬県|群馬|gunma", "埼玉県|埼玉|saitama", "千葉県|千葉|chiba", "東京都|東京|tokyo", "神奈川県|神奈川|kanagawa", "新潟県|新潟|niigata", "富山県|富山|toyama",
        "石川県|石川|ishikawa", "福井県|福井|fukui", "山梨県|山梨|yamanashi", "長野県|長野|nagano", "岐阜県|岐阜|gifu", "静岡県|静岡|shizuoka", "愛知県|愛知|aichi", "三重県|三重|mie",
        "滋賀県|滋賀|shiga", "京都府|京都|kyoto", "大阪府|大阪|osaka", "兵庫県|兵庫|hyogo", "奈良県|奈良|nara", "和歌山県|和歌山|wakayama", "鳥取県|鳥取|tottori", "島根県|島根|shimane",
        "岡山県|岡山|okayama", "広島県|広島|hiroshima", "山口県|山口|yamaguchi", "徳島県|徳島|tokushima", "香川県|香川|kagawa", "愛媛県|愛媛|ehime", "高知県|高知|kochi", "福岡県|福岡|fukuoka",
        "佐賀県|佐賀|saga", "長崎県|長崎|nagasaki", "熊本県|熊本|kumamoto", "大分県|大分|oita", "宮崎県|宮崎|miyazaki", "鹿児島県|鹿児島|kagoshima", "沖縄県|沖縄|okinawa",
        "ontario|on", "quebec|qc", "british columbia|bc", "alberta|ab", "manitoba|mb", "saskatchewan|sk", "nova scotia|ns", "new brunswick|nb",
        "newfoundland and labrador|nl", "prince edward island|pe", "yukon|yt", "northwest territories|nt", "nunavut|nu",
    ].map { $0.split(separator: "|").map { folded(String($0)) } } + usStates.map { [folded($0.key), folded($0.value)] }

    private static let sexNames: [Set<String>] = [
        ["male", "m", "man", "남", "남성", "남자", "男", "男性", "mannlich", "herr", "homme", "masculin", "hombre", "masculino", "maschio", "uomo", "homem"],
        ["female", "f", "woman", "여", "여성", "여자", "女", "女性", "weiblich", "frau", "femme", "feminin", "mujer", "femenino", "femmina", "donna", "mulher", "feminino"]]

    private static let plusCode = Pattern(#"\+\s?(\d{1,3})\b"#)
    private static let regionToken = Pattern(#"(?:^|[^A-Z])([A-Z]{2})(?:[^A-Z]|$)"#)

    /// Calling-code dropdowns: "+82", "82", "KR", "South Korea (+82)". Shared codes (+1, +7,
    /// +44) are matched to a region only when VaultPass knows it; otherwise nothing is chosen.
    static func callingCodeOption(_ all: [SafariSelectOption], values: [String: String]) -> SafariSelectOption? {
        let options = all.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
        let code = (values["tel-country-code"] ?? "").filter(\.isASCIIDigit)
        guard !code.isEmpty else { return nil }
        func capture(_ pattern: Pattern, _ text: String) -> String? {
            guard let match = pattern.regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[range])
        }
        func codeOf(_ o: SafariSelectOption) -> String? {
            if let found = capture(plusCode, o.value + " " + o.text) { return found }
            let value = o.value.trimmingCharacters(in: .whitespaces)
            return (1...3).contains(value.count) && value.allSatisfy(\.isASCIIDigit) ? value : nil
        }
        func regionOf(_ o: SafariSelectOption) -> String? { capture(regionToken, o.value.uppercased()) }
        let byCode = options.filter { codeOf($0) == code }
        if let region = values["tel-region"] {
            if let both = byCode.first(where: { regionOf($0) == region }) { return both }
            let regional = options.filter { regionOf($0) == region && (codeOf($0) == nil || codeOf($0) == code) }
            if regional.count == 1 { return regional[0] }
        }
        return !byCode.isEmpty && Set(byCode.map(\.value)).count == 1 ? byCode[0] : nil
    }

    static func option(_ field: SafariFieldSnapshot, key: String, value: String, values: [String: String], languages: [String]) -> SafariSelectOption? {
        let options = field.options.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
        if key == "tel-country-code" { return callingCodeOption(options, values: values) }
        let wanted = folded(value)
        if let exact = options.first(where: { folded($0.value) == wanted || folded($0.text) == wanted }), key != "cc-exp-month" { return exact }
        if key == "country" || key == "country-name" || key == "nationality" {
            guard let code = regionCode(value) else { return nil }
            return options.first { regionCode($0.text) == code || regionCode($0.value) == code }
        }
        if key.hasSuffix("-month") || key.hasSuffix("-day") {
            guard let number = Int(value) else { return nil }
            // The text first: "January" may carry the value 0.
            func stands(_ option: SafariSelectOption) -> Int? {
                (key.hasSuffix("-month") ? monthNumber(name: option.text) : nil) ?? optionNumber(option) ?? Int(option.value)
            }
            return options.first { stands($0) == number }
        }
        if key.hasSuffix("-year") {
            return options.first { $0.value == value } ?? options.first { ($0.value.suffix(2) == value.suffix(2)) && Int($0.value) != nil }
                ?? options.first { optionNumber($0).map { $0 % 100 == (Int(value) ?? -1) % 100 } ?? false }
        }
        if key == "sex", let names = sexNames.first(where: { $0.contains(wanted) }) {
            return options.first { names.contains(folded($0.text)) || names.contains(folded($0.value)) }
        }
        if key == "address-level1", let names = provinces.first(where: { $0.contains(wanted) }),
           let match = options.first(where: { names.contains(folded($0.text)) || names.contains(folded($0.value)) }) { return match }
        if key == "address-level1" || key == "address-level2" {
            // "성남시" ↔ "성남시 분당구": only a single unambiguous prefix match.
            let prefixed = wanted.count < 2 ? [] : options.filter { let t = folded($0.text); return t.hasPrefix(wanted) || (t.count >= 2 && wanted.hasPrefix(t)) }
            if prefixed.count == 1 { return prefixed[0] }
        }
        return nil
    }

    // MARK: - National numbers

    /// Known box layouts of national numbers; nil when the boxes say they are sized otherwise.
    static func nationalParts(_ key: String, _ value: String, boxes: [SafariFieldSnapshot]) -> [String]? {
        let digits = value.filter { !$0.isWhitespace && $0 != "-" }
        if key == "kr-rrn", boxes.count == 2 {
            guard [7, 13].contains(digits.count), digits.allSatisfy(\.isASCIIDigit),
                  (boxes[0].maxLength ?? 6) == 6, [1, 7].contains(boxes[1].maxLength ?? 1),
                  boxes.allSatisfy({ $0.tag == "input" }) else { return nil }
            return [String(digits.prefix(6)), String(digits.dropFirst(6).prefix(1))]
        }
        let layouts: [String: [Int: [Int]]] = ["jp-my-number": [3: [4, 4, 4]], "license-number": [4: [2, 2, 6, 2]], "ssn": [3: [3, 2, 4]]]
        guard let sizes = layouts[key]?[boxes.count], sizes.reduce(0, +) == digits.count,
              zip(boxes, sizes).allSatisfy({ ($0.maxLength ?? $1) >= $1 }) else { return nil }
        var rest = Substring(digits)
        return sizes.map { size in defer { rest = rest.dropFirst(size) }; return String(rest.prefix(size)) }
    }

    /// Korean licence regions: code and name. "11-…" and "서울-…" are the same licence.
    static let krLicenseRegions: [String: String] = ["11": "서울", "12": "부산", "13": "경기", "14": "강원", "15": "충북", "16": "충남",
        "17": "전북", "18": "전남", "19": "경북", "20": "경남", "21": "제주", "22": "대구", "23": "인천", "24": "광주",
        "25": "대전", "26": "울산", "28": "경기북부"]

    struct KRLicense: Equatable {
        let code: String, name: String, rest: String
        /// Only the Korean layouts NN-NN-NNNNNN-NN or "서울-NN-NNNNNN-NN": twelve bare digits may
        /// be a Japanese licence.
        init?(_ value: String) {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if let match = text.wholeMatch(of: #/([가-힣]+)[\s-]*(\d{2})[\s-]*(\d{6})[\s-]*(\d{2})/#) {
                let name = String(match.1)
                guard let code = krLicenseRegions.first(where: { $0.value == name })?.key else { return nil }
                self.code = code; self.name = name; rest = String(match.2) + String(match.3) + String(match.4)
                return
            }
            guard text.wholeMatch(of: #/\d{2}-\d{2}-\d{6}-\d{2}/#) != nil else { return nil }
            let digits = text.filter(\.isASCIIDigit)
            guard let name = krLicenseRegions[String(digits.prefix(2))] else { return nil }
            code = String(digits.prefix(2)); self.name = name; rest = String(digits.dropFirst(2))
        }
    }

    /// The option of a licence-region dropdown for this licence, or nil: never a guess.
    static func krRegionOption(_ field: SafariFieldSnapshot, _ license: KRLicense) -> SafariSelectOption? {
        let exact = field.options.filter { option in
            [option.value, option.text].contains { raw in
                let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return v == license.code || v == license.name || v.filter { !$0.isWhitespace } == license.name + "(" + license.code + ")"
            }
        }
        return exact.count == 1 ? exact[0] : nil
    }

    /// An optional region dropdown just before the number boxes, then one box or boxes
    /// 2-2-6-2 (2-6-2 after the dropdown). Returns entries used; 0 when the page does not fit.
    static func planKRLicense(_ scoped: [(field: SafariFieldSnapshot, key: String?)], at i: Int, license: KRLicense,
                              set: (SafariFieldSnapshot, String) -> Void) -> Int {
        let first = scoped[i].field
        if first.tag == "select" {
            // The dropdown itself is labelled as the licence number.
            guard let option = krRegionOption(first, license),
                  let boxes = krLicenseBoxes(scoped, from: i + 1, digits: license.rest, afterRegion: true) else { return 0 }
            set(first, option.value); boxes.forEach { set($0.0, $0.1) }
            return boxes.count + 1
        }
        if i > 0, scoped[i - 1].field.tag == "select", let region = krRegionOption(scoped[i - 1].field, license) {
            guard let boxes = krLicenseBoxes(scoped, from: i, digits: license.rest, afterRegion: false) else { return 0 }
            set(scoped[i - 1].field, region.value); boxes.forEach { set($0.0, $0.1) }
            return boxes.count
        }
        guard let boxes = krLicenseBoxes(scoped, from: i, digits: license.code + license.rest, afterRegion: false) else { return 0 }
        boxes.forEach { set($0.0, $0.1) }
        return boxes.count
    }

    private static func krLicenseBoxes(_ scoped: [(field: SafariFieldSnapshot, key: String?)], from start: Int, digits: String,
                                       afterRegion: Bool) -> [(SafariFieldSnapshot, String)]? {
        var group: [SafariFieldSnapshot] = []
        var j = start
        while j < scoped.count && group.count < 4 {
            let (field, key) = scoped[j]
            // Right after the region dropdown the number boxes are often unlabeled.
            guard field.tag != "select", key == "license-number" || (key == nil && (!group.isEmpty || afterRegion)) else { break }
            // A first box that holds the whole number takes no unlabeled followers.
            if key == nil && !afterRegion && group.count == 1 && !((group[0].maxLength ?? 0) > 0 && (group[0].maxLength ?? 0) < digits.count) { break }
            group.append(field); j += 1
        }
        guard !group.isEmpty else { return nil }
        if group.count == 1 {
            let box = group[0]
            let d = Array(digits)
            let dashed: String
            switch d.count {
            case 12:
                dashed = "\(String(d[0..<2]))-\(String(d[2..<4]))-\(String(d[4..<10]))-\(String(d[10...]))"
            case 10:
                dashed = "\(String(d[0..<2]))-\(String(d[2..<8]))-\(String(d[8...]))"
            default:
                dashed = digits
            }
            if box.maxLength == nil || (box.maxLength ?? 0) >= dashed.count { return [(box, dashed)] }
            return (box.maxLength ?? 0) >= digits.count ? [(box, digits)] : nil
        }
        let sizes: [Int]?
        if group.allSatisfy({ $0.maxLength != nil }) { sizes = group.map { $0.maxLength ?? 0 } }
        else if digits.count == 12 && group.count == 4 { sizes = [2, 2, 6, 2] }
        else if digits.count == 10 && group.count == 3 { sizes = [2, 6, 2] }
        else { sizes = nil }
        guard let sizes, sizes.reduce(0, +) == digits.count else { return nil }
        var rest = Substring(digits)
        return zip(group, sizes).map { box, size in defer { rest = rest.dropFirst(size) }; return (box, String(rest.prefix(size))) }
    }
}

nonisolated private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

// MARK: - Custom fields

/// The item's own custom fields, matched to boxes by the names the user gave them
/// (Bitwarden's custom-field autofill). Values come from `SafariFillProjection.customFieldValues`.
nonisolated extension SafariPageAnalysis {
    /// Prefix of the fill values that are custom fields: `custom-field:` + the field's name.
    static let customFieldKeyPrefix = "custom-field:"
    static let maxCustomFields = 20
    static let maxCustomFieldName = 128
    /// Bitwarden's limit for a custom field value.
    static let maxCustomFieldValue = 5_000

    /// Assignments for custom fields, each box filled at most once, in two passes so a name
    /// or id the page set exactly always wins over a label:
    /// 1. the box's `name` or `id` attribute equals the field's name (case-sensitive, as HTML);
    /// 2. the box's label or ARIA label equals the field's name, ignoring case, spacing and a
    ///    trailing ":" or "*".
    ///
    /// - Security goal: a page must not collect custom values the user cannot see. Only usable
    ///   boxes are considered (`usable`: visible, enabled, writable, not `type=hidden`, not
    ///   off-canvas, transparent, clipped or covered), the same honeypot rules as every fill.
    ///   Selects, checkboxes and other non-text controls are never filled.
    /// - One form only, as every plan: `form` is the form the standard plan filled. With none
    ///   (nil), the form with the most matches wins (earliest on ties), and only when one of its
    ///   boxes is in view.
    /// - Bounded: `maxCustomFields` values against `SafariPageMessage.maxFields` boxes.
    static func customAssignments(_ custom: [(name: String, value: String)], snapshot: SafariPageSnapshot,
                                  form: Int??, taken: Set<Int>) -> [SafariFillCommand.Assignment] {
        let wanted = Array(custom.prefix(maxCustomFields))
        guard !wanted.isEmpty else { return [] }
        let boxes = snapshot.fields.filter { field in
            (field.tag == "input" || field.tag == "textarea") && !taken.contains(field.element)
                && usable(field, viewport: snapshot.viewport) && (form.map { field.form == $0 } ?? true)
        }
        guard !boxes.isEmpty else { return [] }
        var used: Set<Int> = []
        var chosen: [(box: SafariFieldSnapshot, value: String)] = []
        var open = wanted.filter { !$0.value.isEmpty && $0.value.count <= maxCustomFieldValue }
        func fits(_ box: SafariFieldSnapshot, _ value: String) -> Bool { box.maxLength.map { value.count <= $0 } ?? true }
        func take(_ matches: (SafariFieldSnapshot, String) -> Bool) {
            open = open.filter { entry in
                guard let box = boxes.first(where: { !used.contains($0.element) && matches($0, entry.name) && fits($0, entry.value) })
                else { return true }
                used.insert(box.element)
                chosen.append((box, entry.value))
                return false
            }
        }
        take { box, name in box.name == name || box.idAttribute == name }
        take { box, name in
            let target = labelKey(name)
            return !target.isEmpty && (labelKey(box.label) == target || labelKey(box.ariaLabel) == target)
        }
        guard !chosen.isEmpty else { return [] }
        chosen.sort { $0.box.element < $1.box.element }
        if form == nil {
            // Several forms matched: keep the one with the most matches, as the standard plan does.
            var counts: [Int?: Int] = [:]
            var order: [Int?] = []
            for entry in chosen {
                if counts[entry.box.form] == nil { order.append(entry.box.form) }
                counts[entry.box.form, default: 0] += 1
            }
            // `max(by:)` keeps the first of equal elements: the form earliest in the page wins a tie.
            guard let winner = order.max(by: { (counts[$0] ?? 0) < (counts[$1] ?? 0) }) else { return [] }
            chosen = chosen.filter { $0.box.form == winner }
            guard chosen.contains(where: { inView($0.box.rect, viewport: snapshot.viewport) }) else { return [] }
        }
        return chosen.map { .init(element: $0.box.element, value: $0.value) }
    }

    /// A label reduced for comparison: lower case, single spaces, without a trailing
    /// ":" or "*" (required-field marks).
    static func labelKey(_ text: String) -> String {
        var words = text.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        while let last = words.last, last == ":" || last == "*" || last == " " { words.removeLast() }
        return words
    }
}
