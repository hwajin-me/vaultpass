import Foundation

/// Pure parsers and validators behind the format kinds of `CustomFieldKind`.
///
/// Everything here reads a value the user typed and never changes what is stored: the wire
/// value of a custom field stays an ordinary Bitwarden string. Nothing touches the network,
/// and nothing here verifies a signature or checks a key against its provider.
nonisolated enum CustomFieldFormat {

    /// Values longer than this get no decoded form (Base64 text, JWT claims).
    static let decodableBytes = 16 * 1024

    // MARK: - Base64

    /// Bytes of a Base64 value (RFC 4648 §4), or of its URL-safe alphabet (§5).
    ///
    /// Padding is optional and line breaks are ignored, so PEM bodies and unpadded URL-safe
    /// values (JWT segments) both decode. A single leftover character encodes no byte and is
    /// rejected rather than silently dropped.
    static func base64Data(_ value: String) -> Data? {
        // A decoded form is for reading: a value of many megabytes (from a shared item) would
        // stall every render that decodes it.
        guard value.utf8.count <= decodableBytes else { return nil }
        let compact = value.filter { !$0.isWhitespace }
        let body = compact.prefix { $0 != "=" }
        let padding = compact.count - body.count
        guard !body.isEmpty, padding <= 2, compact.dropFirst(body.count).allSatisfy({ $0 == "=" }),
              padding == 0 || compact.count.isMultiple(of: 4),
              body.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+/-_".contains($0)) }),
              body.count % 4 != 1 else { return nil }
        var standard = String(body).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.count % 4) % 4)
        return Data(base64Encoded: standard)
    }

    /// The decoded value as UTF-8 text; nil for binary data, which has no readable form.
    static func base64Text(_ value: String) -> String? {
        guard let data = base64Data(value), let text = String(data: data, encoding: .utf8),
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control && !"\n\r\t".unicodeScalars.contains($0) })
        else { return nil }
        return text
    }

    // MARK: - Identifiers

    /// 8-4-4-4-12 hexadecimal form (RFC 9562 §4), either case.
    static func isUUID(_ value: String) -> Bool { UUID(uuidString: value) != nil }

    /// A random (version 4) UUID, lowercase: RFC 9562 §4 asks for lowercase output, while
    /// `UUID.uuidString` is uppercase.
    static func newUUID() -> String { UUID().uuidString.lowercased() }

    /// Hexadecimal digits with an optional `0x` prefix. Odd lengths are allowed (colours,
    /// short masks); separators are not, so a typo shows instead of being skipped.
    static func isHex(_ value: String) -> Bool {
        let digits = value.hasPrefix("0x") || value.hasPrefix("0X") ? value.dropFirst(2) : Substring(value)
        return !digits.isEmpty && digits.allSatisfy(\.isHexDigit)
    }

    // MARK: - Network addresses

    /// 4 or 6 for an IPv4 (dotted quad) or IPv6 (RFC 4291 §2.2) address, else nil. A CIDR
    /// prefix length (`/24`) is accepted, and an IPv6 zone (`%en0`) without one.
    static func ipVersion(_ value: String) -> Int? {
        let parts = value.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let address = String(parts[0])
        let prefix: Int?
        if parts.count == 2 {
            guard let length = Int(parts[1]), parts[1].allSatisfy(\.isASCII), parts[1].allSatisfy(\.isNumber) else { return nil }
            prefix = length
        } else {
            prefix = nil
        }
        if isIPv4(address) { return (prefix ?? 0) <= 32 ? 4 : nil }
        let zoneParts = address.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        if zoneParts.count == 2, zoneParts[1].isEmpty || prefix != nil { return nil }
        guard isIPv6(String(zoneParts[0])) else { return nil }
        return (prefix ?? 0) <= 128 ? 6 : nil
    }

    /// Leading zeros are rejected: `010` means 8 to some parsers and 10 to others.
    private static func isIPv4(_ value: String) -> Bool {
        let octets = value.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy { octet in
            (1...3).contains(octet.count) && octet.allSatisfy { $0.isASCII && $0.isNumber }
                && (octet == "0" || !octet.hasPrefix("0")) && Int(octet).map { $0 <= 255 } == true
        }
    }

    private static func isIPv6(_ value: String) -> Bool {
        let halves = value.components(separatedBy: "::")
        guard halves.count <= 2 else { return false }
        func groups(_ half: String, last: Bool) -> Int? {
            guard !half.isEmpty else { return 0 }
            let pieces = half.split(separator: ":", omittingEmptySubsequences: false)
            var count = 0
            for (index, piece) in pieces.enumerated() {
                // An embedded IPv4 address (::ffff:192.0.2.1) fills the last two groups.
                if last, index == pieces.count - 1, piece.contains(".") {
                    guard isIPv4(String(piece)) else { return nil }
                    count += 2
                } else {
                    guard (1...4).contains(piece.count), piece.allSatisfy(\.isHexDigit) else { return nil }
                    count += 1
                }
            }
            return count
        }
        guard let left = groups(halves[0], last: halves.count == 1) else { return false }
        if halves.count == 1 { return left == 8 }
        guard let right = groups(halves[1], last: true) else { return false }
        // `::` stands for at least one group of zeros.
        return left + right <= 7
    }

    /// EUI-48 in the three usual spellings: `00:1A:2B:3C:4D:5E` (or with `-`, one separator
    /// throughout), Cisco `001a.2b3c.4d5e`, and bare `001A2B3C4D5E`.
    static func isMACAddress(_ value: String) -> Bool {
        let hex = "[0-9A-Fa-f]"
        return ["^\(hex){2}([:-])\(hex){2}(\\1\(hex){2}){4}\\z", "^\(hex){4}\\.\(hex){4}\\.\(hex){4}\\z", "^\(hex){12}\\z"]
            .contains { value.range(of: $0, options: .regularExpression) != nil }
    }

    // MARK: - Check digits

    /// IBAN with a valid ISO 13616 mod-97 check (ISO 7064 MOD 97-10). Spaces and case are
    /// ignored. The per-country length table is not checked: the checksum already catches
    /// single typos and transpositions, and the table changes as countries join.
    static func isValidIBAN(_ value: String) -> Bool {
        let compact = compactIBAN(value)
        guard compact.range(of: "^[A-Z]{2}[0-9]{2}[A-Z0-9]{11,30}\\z", options: .regularExpression) != nil else { return false }
        var remainder = 0
        for character in compact.dropFirst(4) + compact.prefix(4) {
            // Letters stand for the two-digit numbers 10 (A) ... 35 (Z); the regex above
            // already limited the characters to A-Z and 0-9.
            guard let ascii = character.asciiValue else { return false }
            let number = character.isNumber ? Int(ascii) - 48 : Int(ascii) - 55
            remainder = ((number >= 10 ? remainder * 100 : remainder * 10) + number) % 97
        }
        return remainder == 1
    }

    /// The IBAN without spaces, uppercased: the form bank forms accept.
    static func compactIBAN(_ value: String) -> String { value.filter { $0 != " " }.uppercased() }

    /// Groups of four, the paper form of ISO 13616.
    static func groupedIBAN(_ value: String) -> String? {
        guard isValidIBAN(value) else { return nil }
        let compact = compactIBAN(value)
        return stride(from: 0, to: compact.count, by: 4).map { String(compact.dropFirst($0).prefix(4)) }.joined(separator: " ")
    }

    /// "ISBN-10" or "ISBN-13" when the check digit (ISO 2108) is right, else nil. Hyphens
    /// and spaces are ignored.
    static func isbnVariant(_ value: String) -> String? {
        let compact = Array(value.filter { $0 != "-" && $0 != " " })
        if compact.count == 10 {
            // Weights 10...1, sum divisible by 11; X is 10 and only in the check position.
            var sum = 0
            for (index, character) in compact.enumerated() {
                let digit: Int
                if index == 9, character == "X" || character == "x" { digit = 10 }
                else if character.isASCII, let value = character.wholeNumberValue { digit = value }
                else { return nil }
                sum += (10 - index) * digit
            }
            return sum % 11 == 0 ? "ISBN-10" : nil
        }
        guard compact.count == 13, compact.allSatisfy({ $0.isASCII && $0.isNumber }),
              ["978", "979"].contains(String(compact.prefix(3))) else { return nil }
        // EAN-13: weights alternate 1 and 3, sum divisible by 10.
        let sum = compact.enumerated().reduce(0) { $0 + ($1.offset.isMultiple(of: 2) ? 1 : 3) * ($1.element.wholeNumberValue ?? 0) }
        return sum % 10 == 0 ? "ISBN-13" : nil
    }

    // MARK: - JSON and JWT

    /// The value re-indented for reading, keys sorted so the layout is stable; nil when it is
    /// not JSON (RFC 8259). Numbers may be re-spelt (`1.0` as `1`): display only, never stored.
    static func prettyJSON(_ value: String) -> String? {
        // `isValidJSONObject` first: serializing a non-finite number (`1e999`) raises an
        // Objective-C exception that `try?` cannot catch.
        guard let object = jsonObject(value),
              JSONSerialization.isValidJSONObject([object]),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func jsonObject(_ value: String) -> Any? {
        guard let data = value.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    /// The readable parts of a JSON Web Token.
    struct JWT: Equatable, Sendable {
        /// Pretty JSON of the JOSE header and of the claims set.
        var header: String
        var payload: String
        var expiry: Date?
        var issuedAt: Date?
    }

    /// Decodes a compact JWS (RFC 7515 §7.1, RFC 7519): three base64url segments, the first
    /// two JSON objects, the header naming an `alg`.
    ///
    /// Security: this only *reads* the token so the user can see what it claims. The signature
    /// is intentionally NOT verified — there is no key here, and a decoded token proves nothing
    /// about who issued it. Callers must never treat the claims as trusted.
    static func jwt(_ value: String) -> JWT? {
        guard value.utf8.count <= decodableBytes else { return nil }
        let segments = value.split(separator: ".", omittingEmptySubsequences: false)
        let alphabet = { (character: Character) in character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_") }
        guard segments.count == 3, !segments[0].isEmpty, !segments[1].isEmpty,
              segments.allSatisfy({ $0.allSatisfy(alphabet) }),
              let headerText = base64Data(String(segments[0])).flatMap({ String(data: $0, encoding: .utf8) }),
              let payloadText = base64Data(String(segments[1])).flatMap({ String(data: $0, encoding: .utf8) }),
              let header = jsonObject(headerText) as? [String: Any], header["alg"] is String,
              let claims = jsonObject(payloadText) as? [String: Any],
              let prettyHeader = prettyJSON(headerText), let prettyPayload = prettyJSON(payloadText)
        else { return nil }
        // NumericDate (RFC 7519 §2): seconds since the epoch.
        // JSON `true` also bridges to NSNumber; a boolean is not a date.
        func date(_ key: String) -> Date? {
            guard let number = claims[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else { return nil }
            return Date(timeIntervalSince1970: number.doubleValue)
        }
        return JWT(header: prettyHeader, payload: prettyPayload, expiry: date("exp"), issuedAt: date("iat"))
    }

    // MARK: - Dates

    /// Seconds since 1970 (optionally fractional, optionally negative). Thirteen or more
    /// integer digits are read as milliseconds: as seconds they would be past the year 5000,
    /// while JavaScript and Java write milliseconds. Dates beyond year 9999 are rejected.
    static func unixDate(_ value: String) -> Date? {
        guard value.range(of: "^-?[0-9]{1,16}([.][0-9]+)?\\z", options: .regularExpression) != nil,
              var seconds = Double(value) else { return nil }
        let integerDigits = value.drop { $0 == "-" }.prefix { $0 != "." }.count
        if integerDigits >= 13 { seconds /= 1000 }
        guard abs(seconds) < 253_402_300_800 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// Gregorian start of each modern Japanese era, as ICU's Japanese calendar (and so the
    /// display formatter) dates them. Abbreviations are the usual initials (R6.5.1).
    private static let eras: [(names: [String], start: (year: Int, month: Int, day: Int))] = [
        (["明治", "M"], (1868, 9, 8)),
        (["大正", "T"], (1912, 7, 30)),
        (["昭和", "S"], (1926, 12, 25)),
        (["平成", "H"], (1989, 1, 8)),
        (["令和", "R"], (2019, 5, 1)),
    ]

    /// Built once: the editor checks the value on every keystroke.
    private static let japaneseDatePattern = try? NSRegularExpression(
        pattern: "^(明治|大正|昭和|平成|令和|[MTSHRmtshr])\\s*(元|[0-9]{1,2})\\s*(?:年|[./-])\\s*([0-9]{1,2})\\s*(?:月|[./-])\\s*([0-9]{1,2})\\s*日?\\z")

    /// The ISO `yyyy-MM-dd` form of a date typed as ISO or in a Japanese era
    /// (`令和6年5月1日`, `令和元年5月1日`, `R6.5.1`, `H31/4/30`); nil when it is neither, or when
    /// the date falls outside the named era (`H31.5.1` is already Reiwa).
    static func japaneseDateISO(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if isoDate(trimmed) != nil { return trimmed }
        // Japanese keyboards often type full-width digits and punctuation.
        let halfWidth = trimmed.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? trimmed
        guard let regex = japaneseDatePattern,
              let match = regex.firstMatch(in: halfWidth, range: NSRange(halfWidth.startIndex..., in: halfWidth)) else { return nil }
        let group = { (index: Int) in Range(match.range(at: index), in: halfWidth).map { String(halfWidth[$0]) } ?? "" }
        let name = group(1).uppercased()
        guard let eraIndex = eras.firstIndex(where: { $0.names.contains(name) }),
              let eraYear = group(2) == "元" ? 1 : Int(group(2)), eraYear >= 1,
              let month = Int(group(3)), let day = Int(group(4)) else { return nil }
        let start = eras[eraIndex].start
        let iso = String(format: "%04d-%02d-%02d", start.year + eraYear - 1, month, day)
        let startISO = String(format: "%04d-%02d-%02d", start.year, start.month, start.day)
        guard isoDate(iso) != nil, iso >= startISO else { return nil }
        if eraIndex + 1 < eras.count {
            let next = eras[eraIndex + 1].start
            guard iso < String(format: "%04d-%02d-%02d", next.year, next.month, next.day) else { return nil }
        }
        return iso
    }

    /// A Japanese-calendar date in the user's language: 令和6年5月1日 in Japanese,
    /// "May 1, 6 Reiwa" in English.
    static func japaneseDateDisplay(_ value: String, locale: Locale) -> String? {
        guard let iso = japaneseDateISO(value), let date = isoDate(iso) else { return nil }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .japanese)
        formatter.locale = locale
        // ISO dates are calendar days, not instants: UTC on both sides keeps the day.
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateStyle = .long
        return formatter.string(from: date)
    }

    /// Built once: parsing runs on every keystroke and render. `DateFormatter` is thread-safe
    /// for formatting and parsing, and this one is never mutated after creation.
    nonisolated(unsafe) private static let isoDateFormatter: DateFormatter = {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyy-MM-dd"; formatter.isLenient = false
        return formatter
    }()

    private static func isoDate(_ value: String) -> Date? {
        let formatter = isoDateFormatter
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else { return nil }
        return date
    }

    // MARK: - API keys

    /// Known key prefixes, most specific first (`sk-ant-` before `sk-`). Prefix and shape
    /// only: a match names the likely provider, it does not mean the key works.
    private static let apiKeyPrefixes: [(prefix: String, provider: String)] = [
        ("sk-ant-", "Anthropic"),
        ("sk-proj-", "OpenAI project key"),
        ("sk-", "OpenAI"),
        ("github_pat_", "GitHub fine-grained token"),
        ("ghp_", "GitHub personal token"),
        ("gho_", "GitHub OAuth token"),
        ("ghu_", "GitHub user-to-server token"),
        ("ghs_", "GitHub server-to-server token"),
        ("ghr_", "GitHub refresh token"),
        ("glpat-", "GitLab personal token"),
        ("AIza", "Google API key"),
        ("sk_live_", "Stripe secret key (live)"),
        ("sk_test_", "Stripe secret key (test)"),
        ("pk_live_", "Stripe publishable key (live)"),
        ("pk_test_", "Stripe publishable key (test)"),
        ("rk_live_", "Stripe restricted key (live)"),
        ("rk_test_", "Stripe restricted key (test)"),
        ("xoxb-", "Slack bot token"),
        ("xoxp-", "Slack user token"),
        ("SG.", "SendGrid"),
        ("npm_", "npm token"),
        ("pypi-", "PyPI token"),
        ("dop_v1_", "DigitalOcean token"),
        ("hf_", "Hugging Face token"),
        ("shpat_", "Shopify access token"),
        ("key-", "Mailgun"),
    ]

    /// The provider a key's prefix points to, or nil when no known prefix matches.
    static func apiKeyProvider(_ value: String) -> String? {
        // Short prefixes that are also ordinary words need the full key shape as well.
        if value.range(of: "^AKIA[A-Z0-9]{16}\\z", options: .regularExpression) != nil { return "AWS access key" }
        if value.range(of: "^ASIA[A-Z0-9]{16}\\z", options: .regularExpression) != nil { return "AWS temporary access key" }
        if value.range(of: "^SK[0-9a-fA-F]{32}\\z", options: .regularExpression) != nil { return "Twilio API key" }
        return apiKeyPrefixes.first { value.hasPrefix($0.prefix) && value.count > $0.prefix.count }?.provider
    }
}
