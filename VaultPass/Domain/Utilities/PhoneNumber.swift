import Foundation

/// A telephone number split into its ITU-T E.164 country calling code and national part.
///
/// Parsing is structural, not a validity check: it knows the calling codes (ITU-T E.164
/// assignments, longest-prefix match), international prefixes ("+" and "00"), common
/// separators, extensions and trunk prefixes, but not each country's numbering plan.
/// A number written without "+"/"00" gets a calling code only from `defaultRegion`;
/// nothing is guessed.
nonisolated struct PhoneNumber: Equatable, Sendable {
    /// Digits only, without "+". Nil when the number was stored without one.
    let callingCode: String?
    /// Digits after the calling code, trunk prefix removed (Italy keeps its leading 0).
    /// Without a calling code: the digits as stored, trunk prefix included.
    let national: String
    /// Digits after "ext", "x", "#", "내선", "," or ";"; never merged into `national`.
    let extensionNumber: String?

    nonisolated struct Country: Identifiable, Hashable, Sendable {
        let region: String
        let callingCode: String
        var id: String { region }
    }

    /// Splits "+82 10…" while it is being typed: as soon as the digits after "+" complete a
    /// calling code, without waiting for a number (`init(parsing:)` needs one). No calling code
    /// is the start of another (ITU-T E.164), so the first match is the only one.
    static func typedCallingCode(_ text: String) -> (callingCode: String, rest: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first == "+" || first == "＋" else { return nil }
        let number = trimmed.dropFirst().drop { $0 == " " }
        let digits = String(number.prefix { $0.isASCII && $0.isNumber })
        guard let code = (1...3).lazy.filter({ digits.count >= $0 }).map({ String(digits.prefix($0)) })
            .first(where: allCallingCodes.contains) else { return nil }
        return (code, String(number.dropFirst(code.count)))
    }

    init?(parsing raw: String, defaultRegion: String? = nil) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("tel:") { text.removeFirst(4) }
        // Extension first, so its digits can never join the main number.
        var extensionDigits: String?
        if let match = text.range(of: #"(?i)\s*(?:;ext=|ext\.?|extension|x|#|내선|,|;)\s*([0-9]{1,10})\s*$"#, options: .regularExpression) {
            extensionDigits = String(text[match].filter { $0.isASCII && $0.isNumber })
            text.removeSubrange(match)
        }
        var digits = ""
        var plus = false
        for character in text {
            if let value = character.wholeNumberValue, character.isNumber, (0...9).contains(value),
               character.unicodeScalars.first?.properties.numericType == .decimal {
                digits.append(String(value))       // Fullwidth and other decimal digits become ASCII.
            } else if character == "+" || character == "＋" {
                guard digits.isEmpty, !plus else { return nil }
                plus = true
            } else if !Self.separators.contains(character) {
                return nil
            }
        }
        var international = plus
        if !plus, digits.hasPrefix("00") {
            international = true
            digits.removeFirst(2)
        }
        if international {
            guard let code = Self.callingCode(prefixOf: digits) else { return nil }
            var rest = String(digits.dropFirst(code.count))
            // "+44 (0)20 …", "+36 06 1 …", "+7 8 812 …": a trunk prefix written after the calling
            // code is not dialled. Russian national numbers have ten digits, and 8 also starts
            // some of them (812, 800), so a leading 8 is a trunk only in an eleventh digit.
            let trunk = Self.trunkPrefix(callingCode: code)
            if trunk.count > 1, rest.hasPrefix(trunk) {
                rest.removeFirst(trunk.count)
            } else if trunk == "8" {
                if rest.count == 11, rest.hasPrefix("8") { rest.removeFirst() }
            } else if rest.hasPrefix("0"), !Self.keepsLeadingZero.contains(code) {
                rest.removeFirst()
            }
            guard rest.count >= 4, code.count + rest.count <= 15 else { return nil }
            callingCode = code
            national = rest
        } else if let region = defaultRegion?.uppercased(), let code = Self.codesByRegion[region] {
            let trunk = Self.trunkPrefix(region: region)
            var rest = digits
            if !trunk.isEmpty, rest.hasPrefix(trunk), rest.count - trunk.count >= 4 {
                // NANP writes a trunk "1" only before a full ten-digit number.
                if trunk != "1" || rest.count == 11 { rest.removeFirst(trunk.count) }
            }
            guard rest.count >= 4, code.count + rest.count <= 15 else { return nil }
            callingCode = code
            national = rest
        } else {
            guard (3...15).contains(digits.count) else { return nil }
            callingCode = nil
            national = digits
        }
        extensionNumber = extensionDigits
    }

    /// "+<code><national>", or nil when the calling code is unknown.
    var e164: String? { callingCode.map { "+" + $0 + national } }

    /// The national number with its trunk prefix, as dialled inside the country
    /// (HTML autocomplete "tel-national"). Shared codes use the common prefix of the code.
    var nationalWithTrunk: String {
        guard let callingCode else { return national }
        let trunk = Self.trunkPrefix(callingCode: callingCode)
        // `national` never carries the trunk (both parse paths remove it), so it is always added:
        // a Russian number may itself begin with 8 (+7 812 … → 8 812 …).
        return trunk + national
    }

    /// Readable, not authoritative: "+1 415-555-2671", "+82 10 1234 5678", or the stored digits.
    var formatted: String {
        var main: String
        if let callingCode {
            main = "+" + callingCode + " " + Self.group(national, callingCode: callingCode)
        } else {
            main = national
        }
        if let extensionNumber { main += " ext. " + extensionNumber }
        return main
    }

    /// The region when the calling code belongs to exactly one (82 → KR; 1, 7, 44 → nil).
    var region: String? {
        guard let callingCode else { return nil }
        let regions = Self.countries.filter { $0.callingCode == callingCode }
        return regions.count == 1 ? regions[0].region : nil
    }

    // MARK: - Tables

    private static let separators: Set<Character> = [" ", "\u{00A0}", "-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2014}",
                                                     "\u{2212}", ".", "/", "(", ")", "\u{3000}", "ー", "－"]
    /// Italy, San Marino and Vatican City dial the leading 0 even from abroad.
    private static let keepsLeadingZero: Set<String> = ["39", "378", "379"]
    /// Calling codes whose countries dial no trunk prefix inside the country.
    private static let noTrunk: Set<String> = ["1", "30", "34", "39", "45", "47", "65", "297", "298", "299", "350", "351", "352",
                                               "354", "356", "357", "371", "372", "376", "377", "378", "379", "852", "853",
                                               "965", "968", "973", "974"]

    private static func trunkPrefix(callingCode: String) -> String {
        switch callingCode {
        case "7": "8"
        case "36": "06"
        default: noTrunk.contains(callingCode) ? "" : "0"
        }
    }

    private static func trunkPrefix(region: String) -> String {
        if codesByRegion[region] == "1" { return "1" }
        if region == "BY" { return "8" }
        return codesByRegion[region].map(trunkPrefix(callingCode:)) ?? "0"
    }

    private static func callingCode(prefixOf digits: String) -> String? {
        for length in stride(from: 3, through: 1, by: -1) where digits.count > length {
            let prefix = String(digits.prefix(length))
            if allCallingCodes.contains(prefix) { return prefix }
        }
        return nil
    }

    private static func group(_ national: String, callingCode: String) -> String {
        let digits = Array(national)
        if callingCode == "1", digits.count == 10 {
            return String(digits[0..<3]) + "-" + String(digits[3..<6]) + "-" + String(digits[6...])
        }
        // Fours from the right; a short leading group carries the area or mobile prefix.
        var groups: [String] = []
        var end = digits.count
        while end > 0 {
            let start = max(0, end - 4)
            groups.insert(String(digits[start..<end]), at: 0)
            end = start
        }
        if groups.count > 1, groups[0].count == 1 { groups[1] = groups[0] + groups[1]; groups.removeFirst() }
        return groups.joined(separator: " ")
    }

    /// Non-geographic codes (ITU-T E.164 global services): parsed, never listed as countries.
    private static let nonGeographic: Set<String> = ["800", "808", "870", "878", "881", "882", "883", "888", "979"]
    private static let allCallingCodes: Set<String> = Set(countries.map(\.callingCode)).union(nonGeographic)
    private static let codesByRegion: [String: String] = Dictionary(countries.map { ($0.region, $0.callingCode) },
                                                                    uniquingKeysWith: { first, _ in first })

    /// ISO 3166-1 regions and their ITU-T E.164 country calling codes (shared codes repeat).
    static let countries: [Country] = table.split(separator: " ").compactMap { pair in
        let parts = pair.split(separator: ":")
        return parts.count == 2 ? Country(region: String(parts[0]), callingCode: String(parts[1])) : nil
    }

    private static let table = """
    US:1 CA:1 AG:1 AI:1 AS:1 BB:1 BM:1 BS:1 DM:1 DO:1 GD:1 GU:1 JM:1 KN:1 KY:1 LC:1 MP:1 MS:1 PR:1 SX:1 TC:1 TT:1 VC:1 VG:1 VI:1 \
    RU:7 KZ:7 EG:20 ZA:27 GR:30 NL:31 BE:32 FR:33 ES:34 HU:36 IT:39 VA:39 RO:40 CH:41 AT:43 GB:44 GG:44 IM:44 JE:44 \
    DK:45 SE:46 NO:47 SJ:47 PL:48 DE:49 PE:51 MX:52 CU:53 AR:54 BR:55 CL:56 CO:57 VE:58 MY:60 AU:61 CX:61 CC:61 ID:62 \
    PH:63 NZ:64 SG:65 TH:66 JP:81 KR:82 VN:84 CN:86 TR:90 IN:91 PK:92 AF:93 LK:94 MM:95 IR:98 \
    SS:211 MA:212 EH:212 DZ:213 TN:216 LY:218 GM:220 SN:221 MR:222 ML:223 GN:224 CI:225 BF:226 NE:227 TG:228 BJ:229 \
    MU:230 LR:231 SL:232 GH:233 NG:234 TD:235 CF:236 CM:237 CV:238 ST:239 GQ:240 GA:241 CG:242 CD:243 AO:244 GW:245 \
    IO:246 AC:247 SC:248 SD:249 RW:250 ET:251 SO:252 DJ:253 KE:254 TZ:255 UG:256 BI:257 MZ:258 ZM:260 MG:261 RE:262 \
    YT:262 ZW:263 NA:264 MW:265 LS:266 BW:267 SZ:268 KM:269 SH:290 TA:290 ER:291 AW:297 FO:298 GL:299 \
    GI:350 PT:351 LU:352 IE:353 IS:354 AL:355 MT:356 CY:357 FI:358 AX:358 BG:359 LT:370 LV:371 EE:372 MD:373 AM:374 \
    BY:375 AD:376 MC:377 SM:378 UA:380 RS:381 ME:382 XK:383 HR:385 SI:386 BA:387 MK:389 CZ:420 SK:421 LI:423 \
    FK:500 BZ:501 GT:502 SV:503 HN:504 NI:505 CR:506 PA:507 PM:508 HT:509 GP:590 BL:590 MF:590 BO:591 GY:592 EC:593 \
    GF:594 PY:595 MQ:596 SR:597 UY:598 CW:599 BQ:599 TL:670 NF:672 AQ:672 BN:673 NR:674 PG:675 TO:676 SB:677 VU:678 \
    FJ:679 PW:680 WF:681 CK:682 NU:683 WS:685 KI:686 NC:687 TV:688 PF:689 TK:690 FM:691 MH:692 KP:850 HK:852 MO:853 \
    KH:855 LA:856 BD:880 TW:886 MV:960 LB:961 JO:962 SY:963 IQ:964 KW:965 SA:966 YE:967 OM:968 PS:970 AE:971 IL:972 \
    BH:973 QA:974 BT:975 MN:976 NP:977 TJ:992 TM:993 AZ:994 GE:995 KG:996 UZ:998
    """
}
