import Foundation

/// Field matching and fill planning for Safari pages, on snapshots from `vaultpass-page.js`.
///
/// Pure and synchronous: no page access, no vault access. The extension takes a snapshot,
/// asks the app for the chosen item's values, and sends the resulting plan back to the page.
/// Keys are HTML autocomplete tokens (WHATWG HTML §4.10.18.7) plus VaultPass's own document keys
/// ("kr-rrn", "jp-my-number", "jp-residence-card", "document-expiry", "document-issued",
/// "kr-license-serial") and "national-ambiguous" for boxes VaultPass refuses to guess.
nonisolated enum SafariPageAnalysis {

    // MARK: - Patterns

    /// A constant pattern. Patterns are literals in this file; `SafariPageAnalysisTests`
    /// compiles every one, so `try!` cannot fail in a shipped build.
    struct Pattern: @unchecked Sendable {   // NSRegularExpression is immutable and thread-safe.
        let regex: NSRegularExpression
        init(_ pattern: String, caseInsensitive: Bool = false) {
            regex = try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
        }
        func test(_ text: String) -> Bool {
            regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
    }

    /// Tokens VaultPass understands, whether or not it stores such a value.
    static let knownTokens: Set<String> = ["passport-number", "license-number", "ssn", "cc-name", "cc-given-name", "cc-family-name",
        "cc-type", "cc-number", "cc-exp", "cc-exp-month", "cc-exp-year", "cc-csc", "honorific-prefix", "name", "given-name",
        "additional-name", "family-name", "street-address", "address-line1", "address-line2", "address-line3", "address-level1",
        "address-level2", "postal-code", "country", "country-name", "tel", "tel-country-code", "tel-national", "tel-area-code",
        "tel-local", "tel-local-prefix", "tel-local-suffix", "tel-extension", "email", "organization", "organization-title",
        "bday", "bday-day", "bday-month", "bday-year", "sex", "username", "current-password", "one-time-code"]

    /// National and document numbers VaultPass fills, one per document fill. "주민(외국인)등록번호"
    /// is the one Korean registration-number field, not a choice between two numbers.
    static let nationalKeys = ["kr-rrn", "jp-my-number", "jp-residence-card", "passport-number", "license-number", "ssn"]

    static func normalized(_ hint: String) -> String {
        hint.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The key for one box judged alone, or nil (never fill). Pages are judged by `matches`,
    /// where the fields of a form confirm each other.
    static func classify(autocomplete: String, hint: String, type: String) -> String? {
        var field = SafariFieldSnapshot(element: 0, tag: "input", type: type)
        field.autocomplete = autocomplete.lowercased()
        field.label = hint
        return alone(field).key
    }

    /// `classify` for a snapshot field, judged alone.
    static func key(for field: SafariFieldSnapshot) -> String? { alone(field).key }

    // MARK: - Visibility

    static let excludedTypes: Set<String> = ["hidden", "checkbox", "radio", "submit", "button", "reset", "file", "image", "range", "color"]

    /// Visible, enabled, writable and inside the page. Off-canvas, microscopic, transparent,
    /// clipped or covered inputs are a known way for a page to collect more than the user can
    /// see. Scrolled containers and fields below the fold stay usable.
    static func usable(_ field: SafariFieldSnapshot, viewport: SafariRect) -> Bool {
        guard !field.disabled, !field.readOnly, !excludedTypes.contains(field.type) else { return false }
        return visible(field.rect, field.visibility, viewport: viewport)
    }

    static func usable(_ control: SafariControlSnapshot, viewport: SafariRect) -> Bool {
        !control.disabled && visible(control.rect, control.visibility, viewport: viewport)
    }

    static func visible(_ rect: SafariRect, _ facts: SafariVisibility, viewport: SafariRect) -> Bool {
        guard facts.rendered, !facts.hiddenByStyle, facts.opacity >= 0.1, !facts.clipped else { return false }
        guard rect.width >= 4, rect.height >= 4, rect.maxX > 0, rect.x < viewport.width, rect.maxY + viewport.y > 0 else { return false }
        let shown = facts.visibleRect
        guard shown.width >= 4, shown.height >= 4, shown.width * shown.height >= rect.width * rect.height * 0.25 else { return false }
        // Covered: points were sampled and none of them hit the element or its own label.
        return facts.sampledPoints == 0 || facts.ownPoints > 0
    }

    static func inView(_ rect: SafariRect, viewport: SafariRect) -> Bool { rect.maxY > 0 && rect.y < viewport.height }

    /// Usable fields with the keys a plan may fill, in document order. `values`: what is about
    /// to be filled; a sign-in box labelled "Email" takes the email when no login is filled.
    static func entries(_ snapshot: SafariPageSnapshot, values: [String: String] = [:]) -> [(field: SafariFieldSnapshot, key: String?)] {
        matches(snapshot).map { match in
            var key = match.key
            if key == "current-password" && match.field.type != "password" { key = nil }
            if key == "cc-exp" && values["cc-exp"] == nil && values["document-expiry"] != nil { key = "document-expiry" }
            if key == "username", let alternate = match.alternate, values["current-password"] == nil, values[alternate] != nil { key = alternate }
            return (match.field, key)
        }
    }

    /// What an identity or address item fills. Documents, cards and sign-ins have their own kinds.
    static let identityKeys: Set<String> = ["honorific-prefix", "name", "given-name", "additional-name", "family-name", "street-address",
        "address-line1", "address-line2", "address-line3", "address-level1", "address-level2", "postal-code", "country", "country-name",
        "organization", "organization-title", "bday", "bday-day", "bday-month", "bday-year", "sex", "nationality"]

    // MARK: - Street address and address groups

    /// The item's address lines, in order: a line 1 pasted with line breaks counts as several
    /// lines; blank lines and surrounding spaces are dropped. A Korean address keeps its order:
    /// 도로명 or 지번 address first, 상세주소 after it.
    static func addressLines(_ values: [String: String]) -> [String] {
        let stored = ["address-line1", "address-line2", "address-line3"].compactMap { values[$0] }
        let source = stored.isEmpty ? [values["street-address"] ?? ""] : stored
        return source.flatMap { $0.components(separatedBy: .newlines) }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The street values for the boxes this page has (`keys`). One street-address box takes
    /// every line (the plan joins them with ", " unless the box is a textarea); separate line
    /// boxes take a line each, and the last box present takes whatever is left, joined with
    /// ", ", so no line is lost and none is invented.
    static func streetValues(_ values: [String: String], keys: Set<String>) -> [String: String] {
        let lines = addressLines(values)
        guard !lines.isEmpty else { return values }
        var out = values
        out["street-address"] = lines.joined(separator: "\n")
        let boxes = ["address-line1", "address-line2", "address-line3"].filter(keys.contains)
        for key in boxes {
            // A page may have already resolved the street and ask only for the unit.
            // A missing earlier box must not shift the street into the unit field.
            let index = key == "address-line3" ? 2 : key == "address-line2" ? 1 : 0
            if index > 0 && !keys.contains("address-line1"), values["address-line1"] == nil,
               let detail = values[key], !detail.isEmpty {
                out[key] = detail
                continue
            }
            if key == boxes.last {
                let rest = lines.dropFirst(index)
                out[key] = rest.isEmpty ? nil : rest.joined(separator: ", ")
            } else {
                out[key] = index < lines.count ? lines[index] : nil
            }
        }
        return out
    }

    /// Which address a box belongs to: its autocomplete `section-*` name, else "shipping" or
    /// "billing" from its token or from its section heading; nil when it says nothing.
    static func addressGroup(_ field: SafariFieldSnapshot) -> String? {
        let tokens = field.autocomplete.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        if let section = tokens.first(where: { $0.hasPrefix("section-") }) { return section }
        if tokens.contains("shipping") { return "shipping" }
        if tokens.contains("billing") { return "billing" }
        var reading = Evidence()
        readContexts(field.legend.isEmpty ? field.heading : field.legend, into: &reading)
        switch (reading.own.contains("#shipping"), reading.own.contains("#billing")) {
        case (true, false): return "shipping"
        case (false, true): return "billing"
        default: return nil
        }
    }

    /// A form asking for a shipping and a billing address (or two `section-*` groups) gets
    /// one of them: the one with the focused box, else the first. The other may be a
    /// different person's or the same; the user fills it on purpose, never as a side effect.
    static func oneAddressGroup(_ entries: [(field: SafariFieldSnapshot, key: String?)], focused: Int?) -> [(field: SafariFieldSnapshot, key: String?)] {
        let grouped = entries.map { entry in identityKeys.contains(entry.key ?? "") ? addressGroup(entry.field) : nil }
        var groups: [String] = []
        for group in grouped.compactMap({ $0 }) where !groups.contains(group) { groups.append(group) }
        guard groups.count > 1 else { return entries }
        let chosen = entries.indices.first { entries[$0].field.element == focused }.flatMap { grouped[$0] } ?? groups[0]
        return entries.indices.filter { grouped[$0] == nil || grouped[$0] == chosen }.map { entries[$0] }
    }

    /// Which kind of fill this page most likely wants.
    static func detectKind(_ snapshot: SafariPageSnapshot) -> String? {
        let all = matches(snapshot)
        let signUps = Set(all.filter { $0.role == "new-password" }.map(\.field.form))
        var found = Set<String>()
        for match in all {
            guard let key = match.key else { continue }
            if key == "one-time-code" { found.insert("otp") }
            else if key == "current-password" { if match.field.type == "password" { found.insert("login") } }
            else if key == "username" { if !signUps.contains(match.field.form) { found.insert("login") } }
            else if key.hasPrefix("cc-") { found.insert("card") }
            else if key == "ssn-last4" { found.insert("ssn") }
            else if nationalKeys.contains(key) { found.insert(key) }
            else if identityKeys.contains(key) { found.insert("identity") }
        }
        return (["otp", "login", "card", "identity"] + nationalKeys).first(where: found.contains)
    }

    // MARK: - Away from the main actor

    /// Builds the word tables ahead of the first page, e.g. when the extension starts.
    @concurrent static func prepare() async {
        _ = lexicon
        _ = contextLexicon
    }

    /// `plan` on the cooperative pool: the popover stays responsive on pages with many fields.
    @concurrent static func makePlan(values: [String: String], snapshot: SafariPageSnapshot,
                                     preferredLanguages: [String] = Locale.preferredLanguages) async -> FillPlan {
        plan(values: values, snapshot: snapshot, preferredLanguages: preferredLanguages)
    }

    /// The kind the page wants and whether it has card fields, read in one analysis.
    @concurrent static func survey(_ snapshot: SafariPageSnapshot) async -> (kind: String?, hasCardFields: Bool) {
        (detectKind(snapshot), entries(snapshot).contains { $0.key?.hasPrefix("cc-") == true })
    }
}

// MARK: - Words

/// The words of one hint text, folded: lowercase, no diacritics, full and half width alike.
/// Chinese, Japanese and Korean characters are kept apart, without spaces or punctuation,
/// because labels space and punctuate them freely ("시/도", "카드 번호").
nonisolated struct SafariFieldWords: Sendable {
    var words: [String] = []
    var characters: [Character] = []
    var isEmpty: Bool { words.isEmpty && characters.isEmpty }

    private enum Kind { case lower, upper, digit, wide, other, apostrophe }

    private static func kind(_ scalar: Unicode.Scalar) -> Kind {
        switch scalar.value {
        case 0x61...0x7A: return .lower
        case 0x41...0x5A: return .upper
        case 0x30...0x39: return .digit
        case 0x27, 0x2019: return .apostrophe
        case 0..<0x80: return .other
        case 0x3012, 0x3005, 0x3040...0x30FA, 0x30FC...0x30FF, 0x1100...0x11FF, 0x3130...0x318F, 0x3400...0x9FFF, 0xAC00...0xD7A3, 0xF900...0xFAFF: return .wide
        default:
            let properties = scalar.properties
            return properties.isUppercase ? .upper : properties.isAlphabetic ? .lower : .other
        }
    }

    /// `identifier`: also split camelCase ("expMonth", "SSNNumber").
    init(_ raw: String, identifier: Bool = false) {
        guard !raw.isEmpty else { return }
        let ascii = raw.utf8.allSatisfy { $0 < 0x80 }
        let text = ascii ? raw : raw.precomposedStringWithCompatibilityMapping.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        let scalars = Array(text.unicodeScalars.prefix(240))
        var word = ""
        var digits = false
        func flush(_ words: inout [String]) { if !word.isEmpty { words.append(word.lowercased()); word = "" } }
        for (index, scalar) in scalars.enumerated() {
            let kind = Self.kind(scalar)
            switch kind {
            case .lower, .upper:
                if digits { flush(&words) }
                if identifier, kind == .upper, index > 0 {
                    let before = Self.kind(scalars[index - 1])
                    let next = index + 1 < scalars.count ? Self.kind(scalars[index + 1]) : .other
                    if before == .lower || (before == .upper && next == .lower) { flush(&words) }
                }
                digits = false
                word.unicodeScalars.append(scalar)
            case .digit:
                if !digits { flush(&words) }
                digits = true
                word.unicodeScalars.append(scalar)
                // "주소 2", "탑승객2", "뒤 4자리": the number belongs to the characters before it.
                if !characters.isEmpty, index > 0 {
                    let before = Self.kind(scalars[index - 1])
                    let spaced = before == .other && index > 1 && Self.kind(scalars[index - 2]) == .wide
                    if before == .wide || before == .digit || spaced { characters.append(Character(scalar)) }
                }
            case .wide:
                flush(&words)
                characters.append(Character(scalar))
            case .apostrophe: break   // "driver's", "d'expiration" are one word.
            case .other: flush(&words)
            }
        }
        flush(&words)
    }
}

/// Phrases and what they mean, compiled once into dictionaries. Matching takes the longest
/// phrase at each position, so "card number" never counts as "number", nor "e-mail address"
/// as an address, and no rule order has to be maintained. No regular expressions.
nonisolated struct SafariFieldLexicon: Sendable {
    nonisolated struct Entry: Sendable {
        var key: String
        var weight: Double
        /// "=": counts only when it is all the text says (besides filler words).
        var alone = false
    }
    nonisolated struct Hit: Sendable {
        var key: String
        var weight: Double
        /// Share of the text's meaningful words this phrase covers.
        var cover: Double
        /// A number directly after the phrase ("Passenger 2").
        var number: Int?
    }

    private var latin: [String: Entry] = [:]
    private var wide: [Character: [(phrase: [Character], entry: Entry)]] = [:]
    private var longest = 1
    /// Every single word of any phrase, to take glued identifiers apart ("shippingfirstname").
    private var pieces: Set<String> = []

    /// Rows of (key, weight, phrases separated by "|"). The key "" marks filler words.
    init(_ rows: [(key: String, weight: Double, phrases: String)]) {
        for row in rows {
            for part in row.phrases.split(separator: "|") {
                let alone = part.hasPrefix("=")
                let phrase = SafariFieldWords(String(alone ? part.dropFirst() : part))
                let entry = Entry(key: row.key, weight: row.weight, alone: alone)
                if !phrase.characters.isEmpty {
                    wide[phrase.characters[0], default: []].append((phrase.characters, entry))
                    continue
                }
                guard !phrase.words.isEmpty else { continue }
                latin[phrase.words.joined(separator: " ")] = entry
                longest = max(longest, phrase.words.count)
                for word in phrase.words where word.count >= 3 { pieces.insert(word) }
                // "first name" is also written "firstname".
                if phrase.words.count > 1 {
                    let glued = Self.glue(phrase.words)
                    if latin[glued] == nil { latin[glued] = entry }
                }
            }
        }
        for key in wide.keys { wide[key]?.sort { $0.phrase.count > $1.phrase.count } }
    }

    /// Letters joined, numbers kept apart, as `SafariFieldWords` splits them.
    private static func glue(_ words: [String]) -> String {
        var out = ""
        var afterNumber = false
        for word in words {
            let number = word.first?.isNumber == true
            if !out.isEmpty && (number || afterNumber) { out += " " }
            out += word
            afterNumber = number
        }
        return out
    }

    private static func isNumber(_ word: String) -> Bool { word.utf8.allSatisfy { (0x30...0x39).contains($0) } }

    /// "shippingfirstname" → shipping, first, name: only when known words cover all of it.
    private func segments(_ word: String) -> [String]? {
        guard (7...40).contains(word.utf8.count), word.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        let letters = Array(word)
        var best: [[String]?] = Array(repeating: nil, count: letters.count + 1)
        best[0] = []
        for end in 3...letters.count {
            for start in 0...(end - 3) {
                guard let head = best[start], end - start <= 16, best[end].map({ head.count + 1 < $0.count }) ?? true else { continue }
                let piece = String(letters[start..<end])
                if pieces.contains(piece) { best[end] = head + [piece] }
            }
        }
        return best[letters.count]
    }

    func hits(_ text: SafariFieldWords) -> [Hit] {
        var found: [Hit] = []
        if !text.words.isEmpty {
            var words: [String] = []
            for word in text.words {
                if latin[word] == nil, !pieces.contains(word), let parts = segments(word) { words += parts } else { words.append(word) }
            }
            var raw: [(entry: Entry, span: Int, number: Int?)] = []
            var content = 0
            var i = 0
            while i < words.count {
                var span = 0
                var length = min(longest, words.count - i)
                while length > 0 {
                    let phrase = length == 1 ? words[i] : words[i..<(i + length)].joined(separator: " ")
                    if let entry = latin[phrase] {
                        let next = i + length < words.count && Self.isNumber(words[i + length]) ? Int(words[i + length].prefix(3)) : nil
                        raw.append((entry, length, next))
                        span = length
                        break
                    }
                    length -= 1
                }
                if span == 0 { if !Self.isNumber(words[i]) { content += 1 } } else if raw[raw.count - 1].entry.key != "" { content += span }
                i += max(span, 1)
            }
            Self.collect(raw, content: content, into: &found)
        }
        if !text.characters.isEmpty {
            let characters = text.characters
            var raw: [(entry: Entry, span: Int, number: Int?)] = []
            var content = 0
            var i = 0
            while i < characters.count {
                var span = 0
                for candidate in wide[characters[i]] ?? [] where candidate.phrase.count <= characters.count - i {
                    if zip(candidate.phrase, characters[i...]).allSatisfy({ $0 == $1 }) {
                        span = candidate.phrase.count
                        let next = i + span < characters.count ? characters[i + span].wholeNumberValue : nil
                        raw.append((candidate.entry, span, next))
                        break
                    }
                }
                if span == 0 { if !characters[i].isNumber { content += 1 } } else if raw[raw.count - 1].entry.key != "" { content += span }
                i += max(span, 1)
            }
            Self.collect(raw, content: content, into: &found)
        }
        return found
    }

    private static func collect(_ raw: [(entry: Entry, span: Int, number: Int?)], content: Int, into found: inout [Hit]) {
        for (entry, span, number) in raw where entry.key != "" {
            if entry.alone && span < content { continue }
            found.append(Hit(key: entry.key, weight: entry.weight, cover: Double(span) / Double(max(content, 1)), number: number))
        }
    }
}

// MARK: - Vocabulary

/// What fields are called, in English, Korean, Japanese, Chinese, German, French, Spanish,
/// Portuguese and Italian. Keys starting with "~" mean something only together with the rest
/// of the form ("Number", "Month"); "other" names things VaultPass must not mistake for a field
/// it fills.
nonisolated extension SafariPageAnalysis {
    static let vocabulary: [(key: String, weight: Double, phrases: String)] = [
        ("", 0, "the|a|an|your|my|our|please|enter|type in|type|input|field|form|txt|text|box|edit|tb|ctl|ctl00|content|placeholder|maincontent|main|required|optional|of|for|to|and|or|in|on|at|as|is|it|if|by|with|no spaces|only|here|this|value|val|data|fld|frm|el|js|react|select|choose|pick|current|primary|e g|eg|example|ex|customer|client|contact|person|personal|user|usr|student|guardian|parent|spouse|applicant|candidate|buyer|order|checkout|billing|shipping|ship|bill|delivery|mailing|home|residential|permanent|legal|profile|registration|register|signup|guest|member|information|info|details|de|du|des|la|le|les|l|el|del|der|die|das|den|und|oder|ihr|ihre|votre|vos|su|tu|seu|sua|il|lo|di|della|do|da|y|et|e|o|ou|bitte|eingeben|saisir|saisissez|introduzca|ingrese|inserisci|digite|pflichtfeld|obligatoire|obligatorio"),
        ("", 0, "영문|한글|국문|漢字|ローマ字|アルファベット|英文|拼音|필수|선택|입력|입력해주세요|입력하세요|해주세요|하세요|을|를|은|는|의|정확히|고객|본인|代表|必須|任意|入力|入力してください|してください|半角|全角|数字|英字|の|を|に|は|ご|お客様|お届け先|請求先|请|请输入|请填写|输入|輸入|必填|选填|您的|的"),

        // Names
        ("given-name", 1, "first name|given name|given names|forename|forenames|f name|first and middle name|first middle name|=first|=given|vorname|rufname|prénom|primer nombre|nombre de pila|primeiro nome|nome próprio|=名|=名前|이름영문|영문이름"),
        ("family-name", 1, "last name|surname|family name|family names|l name|second name|=last|=family|nachname|familienname|zuname|nom de famille|apellido|apellidos|primer apellido|cognome|sobrenome|apelido|último nome|=성|성씨|영문성|=姓|=名字|姓氏"),
        ("additional-name", 1, "middle name|middle names|middle initial|m i|=mi|middle|zweiter vorname|deuxième prénom|segundo nombre|nome do meio|secondo nome|중간이름"),
        ("~given", 1, "=nombre|=nome|이름"),
        ("~family", 1, "=nom"),
        ("name", 1, "緊急連絡先 氏名|full name|name surname|name and surname|first and last name|first last name|complete name|=name|=names|=fio|vollständiger name|vor und nachname|vorname und nachname|vorname nachname|nom complet|nom et prénom|prénom et nom|nombre completo|nombre y apellidos|nombre y apellido|nome completo|nome e cognome|nome e sobrenome|성명|성함|=氏名|氏名|お名前|姓名|真实姓名"),
        ("name", 0.6, "customer name|recipient name|receiver name|recipient|receiver|contact person|contact name|user full name|display name|주문하시는분|받으시는분|보내는분|보내시는분|신청하시는분|=받는분|=받는사람|=수령인|=수취인|=주문자|=신청자|=담당자|=收货人|=收件人|=联系人|=お届け先"),
        ("kana-family-name", 1, "=セイ|=せい"),
        ("kana-given-name", 1, "=メイ|=めい"),
        ("honorific-prefix", 1, "=title|salutation|honorific|name prefix|=prefix|anrede|civilité|tratamiento|titolo|tratamento|호칭|敬称|称谓"),
        ("sex", 1, "gender|=sex|성별|性別|性别|geschlecht|=sexe|=genre|=sexo|género|=gênero|=sesso"),
        ("nationality", 1, "nationality|citizenship|country of citizenship|국적|国籍|國籍|staatsangehörigkeit|staatsbürgerschaft|nationalité|nacionalidad|nazionalità|cittadinanza|nacionalidade"),
        ("organization", 1, "company|company name|organization|organisation|organization name|business name|=employer|current employer|employer name|회사|회사명|직장|직장명|상호|법인명|会社|会社名|法人名|勤務先|勤務先名|貴社名|公司|公司名称|单位名称|企业名称|firma|firmenname|unternehmen|arbeitgeber|société|entreprise|raison sociale|nom de l'entreprise|empresa|nombre de la empresa|nome da empresa|razón social|razão social|azienda|ragione sociale|nome azienda"),
        ("organization-title", 1, "job title|current title|position|current position|occupation|profession|직책|직위|직업|직급|役職|役職名|職業|职位|职业|beruf|berufsbezeichnung|fonction|intitulé du poste|puesto|cargo|ocupación|profesión|profissão|qualifica|professione"),

        // Contact
        ("email", 1, "email|e mail|email address|e mail address|mail address|=mail|email id|이메일|이메일주소|메일|메일주소|전자우편|電子メール|メール|メールアドレス|メアド|邮箱|邮箱地址|电子邮件|电子邮箱|郵箱|電子郵件|e mail adresse|email adresse|mailadresse|courriel|adresse e mail|adresse email|adresse mail|adresse électronique|correo|correo electrónico|dirección de correo|indirizzo email|indirizzo e mail|posta elettronica|endereço de email|endereço de e mail"),
        ("tel", 1, "phone|phone number|phone no|telephone|telephone number|tel|tel no|mobile|mobile number|mobile phone|mobile phone number|mobile no|cell|cell phone|cell number|cellphone|contact number|contact no|daytime phone|=hp|휴대폰|휴대폰번호|휴대전화|휴대전화번호|핸드폰|핸드폰번호|전화|전화번호|연락처|자택전화|자택전화번호|電話|電話番号|携帯|携帯電話|携帯電話番号|携帯番号|連絡先|电话|电话号码|联系电话|手机|手机号|手机号码|電話號碼|手機|手機號碼|telefon|telefonnummer|handy|handynummer|mobilnummer|mobiltelefon|rufnummer|téléphone|numéro de téléphone|téléphone portable|téléphone mobile|=portable|teléfono|número de teléfono|teléfono móvil|móvil|celular|telefono|numero di telefono|cellulare|numero di cellulare|telefone|telefone celular|telemóvel|número de telefone"),
        ("tel-country-code", 1, "phone country code|phone country|country phone code|dial code|dialing code|dialling code|calling code|country calling code|international code|phone code|phone prefix|tel country code|mobile country code|국가번호|국제번호|国番号|国際番号|国家代码|区号|ländervorwahl|landesvorwahl|indicatif|indicatif pays|indicatif téléphonique|prefijo|prefijo internacional|prefisso|prefisso internazionale|código do país|código de país|ddi"),
        ("tel-country-code", 0.6, "country code"),
        ("tel-area-code", 1, "area code|phone area code|지역번호|市外局番|=vorwahl|ortsvorwahl|ddd"),
        ("tel-extension", 1, "=ext|phone ext|extension|phone extension|내선|내선번호|内線|内線番号|分机|分机号|durchwahl|número de extensión|ramal"),

        // Addresses
        ("street-address", 1, "address|=addr|full address|postal address|street address|=location|주소|배송지주소|배송지|집주소|자택주소|住所|ご住所|地址|详细地址|收货地址|adresse|anschrift|postanschrift|dirección|direccion|domicilio|endereço|morada|indirizzo"),
        ("address-line1", 1, "address line 1|address 1|addr 1|addr line 1|street 1|street line 1|line 1|address line one|street name|=street|street and number|street and house number|house number and street|street name and number|도로명|도로명주소|기본주소|주소1|번지|番地|丁目番地|町名番地|町名|丁目|それ以降の住所|住所1|街道|街道地址|straße|strasse|straße und hausnummer|straße hausnummer|straße nr|=rue|numéro et nom de rue|n° et rue|numéro et rue|numéro et voie|=voie|calle|calle y número|=rua|=avenida|logradouro|=via|via e numero civico|via e numero"),
        ("address-line2", 1, "address line 2|address 2|addr 2|addr line 2|street 2|street line 2|line 2|address line two|apartment|=apt|apt suite|apt suite unit|apt suite etc|apartment suite|apartment suite unit|apt number|apartment number|suite|=unit|unit number|building|building name|=bldg|floor|상세주소|나머지주소|세부주소|주소2|동호수|동호|건물명|建物|建物名|建物名部屋番号|建物名号室|マンション名|アパート名|部屋番号|住所2|楼栋门牌号|门牌号|adresszusatz|adresszeile 2|complément d'adresse|complément|appartement|bâtiment|piso|piso puerta|piso y puerta|departamento|complemento|interno|scala interno|presso"),
        ("address-line3", 1, "address line 3|address 3|addr 3|street 3|line 3|주소3|住所3"),
        ("house-number", 1, "house number|house no|hausnummer|=hausnr|numéro de rue|número exterior|numero civico|número da casa"),
        ("postal-code", 1, "zip|zip code|postal code|postcode|post code|postal|zip postal code|zip or postal code|우편번호|新郵便番号|郵便番号|〒|邮编|邮政编码|郵遞區號|plz|postleitzahl|code postal|=cp|=post|código postal|codigo postal|=cap|codice postale|codice avviamento postale|=cep"),
        ("address-level1", 1, "state|state province|state province region|state or province|province|prefecture|county|us state|administrative area|=region|시도|도시도|광역시도|都道府県|省份|=省|省市|bundesland|kanton|région|département|provincia|comunidad autónoma|=estado|=uf|=regione|distrito"),
        ("address-level2", 1, "city|town|town city|city town|suburb|locality|post town|municipality|시군구|시구군|=시|=도시|市区町村|市町村|市区郡|城市|=市|=ort|wohnort|=stadt|stadt|=ville|ville|commune|città|=comune|ciudad|población|localidad|municipio|município|cidade|localidade|gemeinde"),
        ("country", 1, "country|country region|country or region|country of residence|country name|국가|거주국가|나라|国|=国|国名|国地域|居住国|国家|國家|国家地区|=land|land region|=staat|=pays|pays région|pays de résidence|=país|país|país región|paese|=nazione|stato di residenza"),

        // Dates
        ("bday", 1, "date of birth|birth date|birthdate|birthday|=dob|dob|b day|=birth|생년월일|생일|출생일|출생일자|生年月日|誕生日|お誕生日|出生日期|出生年月日|生日|geburtsdatum|geburtstag|geb datum|date de naissance|=naissance|né le|née le|fecha de nacimiento|=nacimiento|data di nascita|=nascita|data de nascimento|=nascimento"),
        ("bday-month", 1, "birth month|month of birth|생월"),
        ("bday-year", 1, "birth year|year of birth|출생연도|출생년도"),
        ("bday-day", 1, "birth day|day of birth"),
        ("~month", 0.8, "month|mm|=월|=月|monat|mois|=mes|=mese|=mês"),
        ("~year", 0.8, "year|yyyy|yy|=년|=년도|=年|=jahr|année|=año|=ano|=anno"),
        ("~day", 0.8, "day|dd|=일|=日|=tag|=jour|=día|=dia|=giorno"),
        ("~expiry", 1, "expiry|expiration|expiry date|expiration date|exp date|expires|expires on|date of expiry|date of expiration|expire|expire date|=exp|exp|valid until|valid thru|valid through|valid to|good thru|유효기간|유효기한|만료일|만료일자|만기일|만료|有効期限|有効期間|有効期間満了日|満了日|有效期|有效期至|到期日|到期日期|ablaufdatum|gültig bis|verfallsdatum|gültigkeitsdatum|date d'expiration|date expiration|expire le|fin de validité|valable jusqu'au|fecha de caducidad|fecha de vencimiento|fecha de expiración|caducidad|vencimiento|scadenza|data di scadenza|validade|data de validade|data de expiração|vencimento"),
        ("~expiry-month", 1, "유효기간월|만료월|유효월"),
        ("~expiry-year", 1, "유효기간년|만료년|만료년도|유효년"),
        ("document-issued", 1, "issue date|date of issue|date issued|issued date|issued on|issuance date|date of issuance|발급일|발급일자|발급년월일|발행일|発行日|発行年月日|交付日|交付年月日|签发日期|发证日期|ausstellungsdatum|ausgestellt am|date de délivrance|date d'émission|délivré le|fecha de expedición|fecha de emisión|data di rilascio|data de emissão"),
        ("document-country", 1, "issuing country|country of issue|country of issuance|issue country|issued in|place of issue|issuing authority|issuing state|state of issue|issued by|license state|licence state|dl state|driver license state|passport country|passport issuing country|document country|발급국가|발급국|발행국|발급기관|発行国|交付者|签发国|签发机关|ausstellungsland|ausstellende behörde|ausstellungsort|pays de délivrance|pays émetteur|país emisor|país de expedición|paese di rilascio|país emissor"),

        // Accounts
        ("username", 1, "username|user name|user id|userid|login id|login name|=user|member id|account id|sign in id|sign in name|logon id|logon name|아이디|사용자이름|사용자명|사용자아이디|회원아이디|로그인아이디|ユーザー名|ユーザー|ログイン名|会員|用户名|用戶名|账号|帐号|账户|账户名|登录名|登录账号|帳號|benutzername|nutzername|anmeldename|benutzerkennung|nom d'utilisateur|identifiant|=usuario|nombre de usuario|nome utente|=utente|nome de usuário|=usuário|nome de utilizador|=utilizador"),
        ("username", 0.6, "login|=ログイン|sign in|signin|=account"),
        ("~id", 1, "=id"),
        ("~password", 1, "password|passwd|pwd|pass word|=pass|=pw|비밀번호|패스워드|암호|パスワード|暗証番号|密码|登录密码|密碼|passwort|kennwort|mot de passe|contraseña|clave|=senha|senha|palavra passe"),
        ("one-time-code", 1, "otp|totp|otp code|one time code|one time password|one time passcode|one time pin|passcode|verification code|verify code|verification number|authentication code|auth code|authenticator code|authorization code|two factor code|two factor|two step code|2fa code|2fa|mfa|mfa code|sms code|sms|text message code|login code|sign in code|access code|confirmation code|enter code|enter the code|6 digit code|six digit code|code we sent|code sent|the code from your|인증번호|인증코드|확인코드|승인번호입력|일회용비밀번호|認証コード|認証番号|確認コード|確認番号|ワンタイムパスワード|ワンタイムコード|验证码|驗證碼|短信验证码|校验码|动态密码|动态码|bestätigungscode|verifizierungscode|prüfcode|einmalcode|einmalpasswort|sicherheitscode sms|code de vérification|code de confirmation|code de validation|code à usage unique|code reçu|código de verificación|código de confirmación|código de un solo uso|codice di verifica|codice di conferma|codice monouso|código de verificação|código de confirmação"),
        ("~code", 0.7, "=code|=código|=codice|=코드|=コード"),

        // Cards
        ("cc-number", 1, "card number|card no|card num|cc number|cc num|cc no|=cc|cardnumber|credit card number|credit card no|debit card number|payment card number|=credit card|=credit card debit card|=card|pan|카드번호|신용카드번호|체크카드번호|カード番号|クレジットカード番号|卡号|信用卡号|信用卡卡号|银行卡号|卡號|信用卡號|kartennummer|kreditkartennummer|numéro de carte|numéro de la carte|numéro de carte bancaire|n° de carte|número de tarjeta|número de la tarjeta|numero carta|numero della carta|numero di carta|número do cartão|número de cartão"),
        ("cc-csc", 1, "cvv|cvc|csc|cvn|cid number|card code|card security code|card verification|card verification code|card verification number|card verification value|verification value|cvv code|cvc code|cvv number|cvc number|cvv cvc|cvc cvv|보안코드|카드보안코드|セキュリティコード|カード確認番号|安全码|卡安全码|安全碼|kartenprüfnummer|prüfnummer|kartenprüfcode|cryptogramme|cryptogramme visuel|código de seguridad|codice di sicurezza|código de segurança"),
        ("~security-code", 1, "security code|sicherheitscode|code de sécurité"),
        ("cc-name", 1, "name on card|name on the card|name as it appears on card|name as it appears on the card|name as shown on card|cardholder|cardholder name|cardholder's name|card holder|card holder name|card holder's name|card owner|card owner name|card name|cc name|cc holder|name of cardholder|holder name|=holder|카드소유자|카드소유자명|카드소유주|카드명의|카드명의자|카드명의인|카드상의이름|カード名義|カード名義人|名義人|カード名義人名|持卡人|持卡人姓名|持卡人姓名|karteninhaber|name auf der karte|name des karteninhabers|nom sur la carte|titulaire de la carte|nom du titulaire|nom du titulaire de la carte|titular de la tarjeta|nombre en la tarjeta|nombre del titular|titolare della carta|intestatario della carta|intestatario carta|nome sulla carta|nome no cartão|nome do titular|titular do cartão|nome impresso no cartão"),
        ("cc-given-name", 1, "cardholder first name|card first name"),
        ("cc-family-name", 1, "cardholder last name|card last name"),
        ("cc-type", 1, "card type|cc type|credit card type|card brand|카드종류|カード種類|カードの種類|カードブランド|卡类型|卡种|kartentyp|kartenart|type de carte|tipo de tarjeta|tipo di carta|bandeira|bandeira do cartão"),

        // National and document numbers
        ("ssn", 1, "ssn|social security|social security number|social security no|social security num|soc sec|ssn itin|ssn or itin|full ssn|us ssn"),
        ("passport-number", 1, "passport number|passport no|passport num|passport id|passport document number|=passport|=여권|=旅券|=パスポート|=护照|passport book number|여권번호|旅券番号|パスポート番号|护照号|护照号码|護照號碼|reisepassnummer|passnummer|reisepass nr|reisepass nummer|numéro de passeport|n° de passeport|número de pasaporte|numero di passaporto|numero passaporto|numero del passaporto|número do passaporte|número de passaporte"),
        ("license-number", 1, "driver's license number|drivers license number|driver license number|driver's licence number|driving licence number|driving license number|license number|licence number|=driver's license|=driver license|=driver's licence|=driving licence|driver's license no|driver license no|license no|licence no|dl number|=dl|=운전면허|운전면허번호|운전면허증번호|면허번호|면허증번호|運転免許証番号|運転免許番号|免許証番号|免許証の番号|驾驶证号|驾照号码|führerscheinnummer|führerschein nr|=führerschein|numéro de permis|numéro du permis|numéro de permis de conduire|=permis de conduire|número de licencia de conducir|número de permiso de conducir|numero patente|numero della patente|número da carta de condução|=cnh|número da cnh"),
        ("kr-rrn", 1, "주민등록번호|주민번호|주민외국인등록번호|주민등록증번호|rrn|resident registration number|resident registration no|korean resident registration number|korean rrn|jumin|jumin no|jumin number"),
        ("kr-alien", 1, "외국인등록번호|alien registration number|foreigner registration number"),
        ("jp-my-number", 1, "個人番号|個人番号マイナンバー|マイナンバー|my number|individual number"),
        ("jp-residence-card", 1, "=在留カード|在留カード番号|在留カードの番号|residence card number|residence card no|zairyu card number"),
        ("kr-license-serial", 1, "암호일련번호|면허암호일련번호|security serial|license serial number"),
        ("national-ambiguous", 1, "national id|national id number|national identity number|national identification number|identification number|identification no|identity number|identity card number|identity document number|government id number|id number|id no|id card number|id card no|신분증번호|본인확인번호|身分証番号|本人確認書類番号|身份证|身份证号|身份证号码|证件号|证件号码|身分證字號|personalausweisnummer|ausweisnummer|ausweis nr|numéro d'identité|numéro de carte d'identité|número de identidad|dni|=nie|documento de identidad|número de documento|numero carta d'identità|numero documento|número do documento|documento de identidade"),
        ("~number", 0.8, "=number|=no|=num|=nr|=번호|=番号|=号码|=nummer|=numéro|=número|=numero|document number|document no|card document number|문서번호"),

        // Banks and businesses (recognized so that nothing else lands in them)
        ("bank-iban", 1, "iban|iban number|bankverbindung"),
        ("bank-bic", 1, "bic|swift|swift code|bic code|swift bic|bic swift|swift bic code"),
        ("bank-routing", 1, "routing number|routing no|bank routing number|aba|aba number|aba routing number|transit number|sort code|bank code|bsb|지점코드|은행코드|銀行コード|金融機関コード|支店コード|支店番号|店番|店番号|联行号|blz|bankleitzahl|code banque|código del banco|codice abi"),
        ("bank-account", 1, "bank account number|bank account no|bank account|checking account number|savings account number|계좌번호|입금계좌번호|환불계좌번호|口座番号|银行账号|银行帐号|收款账号|kontonummer|numéro de compte|numéro de compte bancaire|número de cuenta|número de cuenta bancaria|numero di conto|numero conto|número da conta"),
        ("~account", 1, "account number|account no|acct number|acct no|account num"),
        ("bank-holder", 1, "account holder|account holder name|account holder's name|name of account holder|account owner|name on account|bank account name|beneficiary name|예금주|예금주명|口座名義|口座名義人|開户名|开户名|户名|kontoinhaber|name des kontoinhabers|titulaire du compte|titular de la cuenta|intestatario del conto|intestatario conto|titular da conta"),
        ("bank-name", 1, "bank name|name of bank|=bank|은행|은행명|은행선택|금융기관|銀行名|金融機関名|銀行|银行名称|开户行|开户银行|name der bank|kreditinstitut|nom de la banque|=banque|nombre del banco|=banco|nome do banco|nome della banca|=banca"),
        ("tax-number", 1, "tax id|tax id number|tax number|tax identification number|tax registration number|tin|=ein|ein number|itin|employer identification number|vat|vat number|vat id|vat no|vat registration number|gst number|=gst|납세자번호|納税者番号|纳税人识别号|税号|統一編號|steuernummer|steuer id|steueridentifikationsnummer|ust id|ust idnr|umsatzsteuer id|umsatzsteuer identifikationsnummer|numéro de tva|n° tva|tva intracommunautaire|numéro fiscal|nif|cif|partita iva|p iva|codice fiscale|=cpf|=cnpj|cpf cnpj|número fiscal"),
        ("company-number", 1, "company number|company registration number|company reg no|business registration number|business number|registration number|사업자등록번호|사업자번호|법인등록번호|法人番号|会社法人等番号|统一社会信用代码|营业执照号|handelsregisternummer|hrb|siret|siren|numéro siret|numéro siren|registro mercantil"),

        // Not VaultPass's
        ("other", 1.2, "search|search query|=q|query|keyword|keywords|find|검색|검색어|통합검색|検索|キーワード|搜索|搜尋|suche|suchbegriff|suchen|recherche|rechercher|buscar|búsqueda|cerca|ricerca|pesquisa|pesquisar"),
        ("other", 1.2, "captcha|captcha code|security question|security answer|secret question|보안문자|자동입력방지|画像認証|图形验证码"),
        ("other", 1.2, "coupon|coupon code|promo|promo code|promotion code|promotional code|discount code|discount|voucher|voucher code|gift card|gift card number|gift card code|gift code|gift certificate|referral code|invite code|invitation code|쿠폰|쿠폰번호|쿠폰코드|할인코드|추천인|추천인코드|추천인아이디|クーポン|クーポンコード|紹介コード|优惠码|优惠券|邀请码|推荐码|gutschein|gutscheincode|rabattcode|code promo|code promotionnel|bon de réduction|código promocional|cupón|cupom|codice sconto|codice promozionale|buono"),
        ("other", 1.2, "fax|fax number|telefax|telefax|pager|팩스|팩스번호|ファックス|ファクス|FAX番号|传真|傳真|télécopie"),
        ("other", 1.2, "comment|comments|message|notes|=note|order notes|delivery instructions|special instructions|instructions|subject|description|question|feedback|review|bio|about me|about you|cover letter|memo|문의내용|제목|내용|메모|배송메모|요청사항|배송요청사항|자기소개|備考|お問い合わせ内容|件名|本文|メモ|ご要望|备注|留言|bemerkung|bemerkungen|nachricht|betreff|anmerkung|message facultatif|commentaire|commentaires|objet|comentario|comentarios|mensaje|asunto|observações|mensagem|assunto|messaggio|oggetto|note aggiuntive"),
        ("other", 1.2, "quantity|qty|amount|price|total|donation amount|salary|expected salary|desired salary|수량|금액|희망연봉|数量|金額|数额|menge|betrag|quantité|montant|cantidad|importe|quantità|importo|quantidade|valor"),
        ("other", 1.2, "website|url|web address|homepage|linkedin|linkedin profile|github|portfolio|twitter|instagram|facebook|홈페이지|ウェブサイト|网址|webseite|site web|sitio web|sito web"),
        ("other", 1.2, "company size|team size|number of employees|industry|department|business type|부서|부서명|업종|직원수|部署|部署名|業種|従業員数|部门|行业|abteilung|branche|secteur|sector|nickname|nick name|닉네임|별명|ニックネーム|昵称|spitzname|pseudo|pseudonyme|apodo|card nickname|address nickname|address label|address name|배송지명|event name|project name|product name|file name|school|school name|university|college|degree|major|gpa|years of experience|experience|skills|학교|학교명|전공|학력|経歴|学校名|hochschule|école|universidad"),
        ("other", 1.2, "booking reference|booking code|booking number|reservation number|reservation code|confirmation number|order number|order id|order no|tracking number|invoice number|reference number|reference|ticket number|case number|policy number|policy no|claim number|contract number|employee id|employee number|employee no|student id|student id number|student number|member number|membership number|loyalty number|rewards number|frequent flyer|frequent flyer number|frequent flyer program|mileage number|known traveler number|known traveller number|ktn|redress number|serial number|license key|product key|license plate|license plate number|business license number|vin|meter number|주문번호|예약번호|송장번호|사번|학번|회원번호|차량번호|통관번호|개인통관고유부호|マイレージ番号|注文番号|予約番号|会員番号|学籍番号|订单号|bestellnummer|kundennummer|rechnungsnummer|buchungsnummer|vertragsnummer|mitgliedsnummer|numéro de commande|numéro client|número de pedido|número de cliente|numero ordine|número do pedido"),
        ("other", 1.2, "country of birth|place of birth|city of birth|birth place|birthplace|birth country|birth city|출생지|出生地|geburtsort|geburtsland|lieu de naissance|pays de naissance|lugar de nacimiento|país de nacimiento|luogo di nascita|local de nascimento|mother's maiden name|maiden name|geburtsname|nom de naissance|nom de jeune fille"),
        ("other", 1.2, "departure|departure date|departure city|return date|arrival|arrival date|destination|origin city|from city|to city|flying from|flying to|check in|check in date|check out|check out date|start date|end date|available from|availability|delivery date|travel date|date of travel|dates|출발일|도착일|출발지|도착지|희망일|배송일|出発日|到着日|チェックイン|出发日期|abreisedatum|anreise|abreise|anreisedatum|date de départ|date d'arrivée|fecha de salida|fecha de llegada|data di partenza|data de partida"),
        ("other", 1.2, "카드비밀번호|카드비밀번호앞2자리|카드비밀번호앞두자리|비밀번호앞2자리|비밀번호앞두자리|card pin|card password|=pin|pin code number|pin number|할부|할부개월|할부개월수|installments|installment|支払回数|parcelas|카드사|카드사선택|지번주소|지번|참고항목|주소참고항목"),
        ("other", 1.2, "ip address|mac address|wallet address|personnel number|sozialversicherungsnummer|numéro de sécurité sociale|número de la seguridad social|insurance number|national insurance number|health insurance number|基礎年金番号|保険証番号|nhs number|medicare number"),
    ]

    /// Words that say what a section, a form or a neighbouring text is about.
    static let contextVocabulary: [(key: String, weight: Double, phrases: String)] = [
        ("#payment", 1, "payment|payment details|payment method|pay by card|pay with card|credit card|debit card|credit or debit card|card details|card information|card info|card|cc|cardholder|creditcard|stripe|braintree|결제|결제정보|신용카드|체크카드|카드결제|카드정보|카드번호|カード情報|クレジットカード|お支払い|お支払い方法|支払い|信用卡|银行卡|支付|付款|kreditkarte|zahlung|zahlungsart|zahlungsdaten|carte bancaire|carte de crédit|paiement|moyen de paiement|tarjeta|tarjeta de crédito|pago|método de pago|carta di credito|pagamento|metodo di pagamento|cartão|cartão de crédito|dados do cartão"),
        ("", 0, "id card|identity card|residence card|gift card|membership card|loyalty card|library card|sim card|business card|national id card|在留カード|マイナンバーカード|personal id card|green card"),
        ("#passport", 1, "passport|passport details|passport information|apis|여권|여권정보|旅券|パスポート|护照|護照|reisepass|passeport|pasaporte|passaporto|passaporte"),
        ("#license", 1, "driver's license|driver license|driver's licence|driving licence|drivers license|운전면허|면허증|運転免許|運転免許証|免許証|驾驶证|führerschein|permis de conduire|permiso de conducir|carnet de conducir|patente di guida|carta de condução"),
        ("#id", 1, "id card|identity card|identity document|identity verification|national id|identification|id document|신분증|주민등록증|본인확인|身分証|本人確認書類|身份证|personalausweis|carte d'identité|pièce d'identité|documento de identidad|carta d'identità"),
        ("#bank", 1, "bank|bank account|bank details|bank information|direct deposit|routing|iban|direct debit|sepa|refund account|은행|계좌|계좌정보|환불계좌|자동이체|銀行|口座|口座情報|振込先|银行|银行账户|lastschrift|bankverbindung|konto|compte bancaire|coordonnées bancaires|rib|cuenta bancaria|datos bancarios|conto corrente|coordinate bancarie|conta bancária"),
        ("#birth", 1, "birth|date of birth|birthday|birthdate|dob|born|생년월일|생일|출생|生年月日|誕生日|出生|出生日期|生日|geburt|geburtsdatum|geburtstag|naissance|date de naissance|nacimiento|nascita|nascimento"),
        ("#expiry", 1, "expiry|expiration|expiry date|expiration date|exp|expires|valid until|valid thru|유효기간|만료|有効期限|有効期間|有效期|ablaufdatum|gültig bis|date d'expiration|expire|caducidad|vencimiento|scadenza|validade"),
        ("#issued", 1, "issue date|date of issue|issued|발급일|発行日|交付日|签发日期|ausstellungsdatum|date de délivrance|fecha de expedición|data di rilascio"),
        ("#login", 1, "log in|login|sign in|signin|log on|logon|signon|sign on|session|sessions|로그인|ログイン|サインイン|登录|登入|anmelden|anmeldung|einloggen|connexion|se connecter|connectez vous|iniciar sesión|inicia sesión|acceder|accedi|accesso|entrar|iniciar sessão|authenticate|welcome back"),
        ("#signup", 1, "sign up|signup|register|registration|create account|create an account|create your account|create my account|join|join now|new account|get started|enroll|new customer|new user|회원가입|가입|가입하기|계정만들기|会員登録|新規登録|アカウント作成|アカウントを作成|登録する|注册|立即注册|註冊|registrieren|registrierung|konto erstellen|konto anlegen|s'inscrire|inscription|créer un compte|créer mon compte|registrarse|regístrate|crear cuenta|registro|registrati|registrazione|crea account|crea un account|cadastrar|cadastre se|criar conta|criar uma conta"),
        ("#confirm", 1, "confirm|confirmation|repeat|retype|re enter|reenter|re type|verify|again|확인|재입력|다시|確認|確認用|再入力|もう一度|确认|再次输入|重复|確認用メール|wiederholen|wiederholung|bestätigen|bestätigung|confirmer|confirmez|répéter|confirmar|confirme|repetir|repita|conferma|ripeti"),
        ("#kana", 1, "フリガナ|ふりがな|カナ|かな|セイメイ|kana|furigana|phonetic|katakana|hiragana"),
        ("#passenger", 1, "passenger|passengers|traveler|travelers|traveller|travellers|pax|adult|guest|guests|participant|attendee|driver|applicant|occupant|ticket holder|tourist|승객|탑승객|탑승자|여행자|성인|투숙객|참가자|搭乗者|旅客|大人|宿泊者|参加者|乘客|乘机人|旅客信息|成人|reisender|reisende|passagier|erwachsener|passager|voyageur|adulte|pasajero|viajero|adulto|passeggero|viaggiatore|passageiro|viajante"),
        ("#child", 1, "child|children|infant|소아|유아|子供|小児|幼児|儿童|kind|kinder|enfant|niño|bambino|criança"),
        ("#other-person", 1, "emergency|emergency contact|emergency contact name|reference|references|referee|referrer|spouse|partner|guardian|parent|mother|father|next of kin|beneficiary|beneficiaries|dependent|co applicant|companion|friend|friend's|gift recipient|previous employer|supervisor|manager|비상연락처|비상연락망|긴급연락처|보호자|배우자|가족|추천인|동반자|緊急連絡先|保護者|配偶者|同伴者|紧急联系人|配偶|notfallkontakt|erziehungsberechtigter|ehepartner|contact d'urgence|personne à contacter|conjoint|contacto de emergencia|cónyuge|contatto di emergenza|coniuge|contato de emergência|cônjuge"),
        ("#otp", 1, "otp|2fa|mfa|two factor|two step|verification code|verify it's you|verify your identity|one time|authenticator|code we sent|sent a code|인증번호|본인인증|2단계인증|認証コード|確認コード|二段階認証|验证码|双重验证|bestätigungscode|zwei faktor|code de vérification|double authentification|código de verificación|verificación en dos pasos|codice di verifica|código de verificação"),
        ("#pin", 1, "pin|pin code|security pin|暗証番号|간편비밀번호|결제비밀번호"),
        ("#last-four", 1, "last 4|last four|last 4 digits|last four digits|last 4 digits of|final 4|final four|뒤 4자리|뒤4자리|마지막4자리|下4桁|last4"),
        ("#first-digits", 1, "앞6자리|앞자리|front 6"),
        ("#shipping", 1, "shipping|shipping address|ship to|delivery|delivery address|deliver to|배송|배송지|배송지정보|받는분|お届け先|配送先|lieferadresse|lieferanschrift|livraison|adresse de livraison|envío|dirección de envío|entrega|spedizione"),
        ("#billing", 1, "billing|billing address|bill to|invoice address|payment address|청구|청구지|청구지주소|請求先|ご請求先|rechnungsadresse|facturation|adresse de facturation|facturación|dirección de facturación|fatturazione"),
        // A mailing-list box asks for an address to write to, never for an account name.
        ("#newsletter", 1, "newsletter|newsletters|subscribe|subscription|get updates|get deals|email updates|join our mailing list|mailing list|뉴스레터|구독|구독하기|ニュースレター|メルマガ|メールマガジン|購読|订阅|newsletter abonnieren|abonnieren|abonnez vous|s'abonner|suscribirse|suscríbete|iscriviti"),
    ]
}

// MARK: - Evidence for one field

nonisolated extension SafariPageAnalysis {
    /// Built once, on first use (off the main actor with `prepare`).
    static let lexicon = SafariFieldLexicon(vocabulary)
    static let contextLexicon = SafariFieldLexicon(contextVocabulary)

    /// What one field says about itself, before the rest of the form is considered.
    struct Evidence: Sendable {
        var scores: [String: Double] = [:]
        /// Contexts named by the field's own texts, by the texts right around it (group name,
        /// preceding text), and by the heading of its section.
        var own: Set<String> = []
        var near: Set<String> = []
        var section: Set<String> = []
        /// The `autocomplete` token, when it names a field VaultPass knows.
        var token: String?
        /// "Passenger 2": which person this field is about.
        var person: Int?
        /// Any label, placeholder or preceding text at all.
        var described = false
        /// Two or more of mm/dd/yy in a format hint ("MM/YY"); with or without a day.
        var dateFormat: (hasDay: Bool, text: String)?

        var isMonth: Bool { scores["~month"] != nil }
        func context(_ name: String) -> Bool { own.contains(name) || near.contains(name) || section.contains(name) }

        /// The best supported meaning; nil below the threshold. Ties are broken by name so the
        /// same page always gives the same answer.
        var best: (key: String, score: Double)? {
            scores.filter { $0.value >= SafariPageAnalysis.threshold }.max { ($0.value, $1.key) < ($1.value, $0.key) }.map { (key: $0.key, score: $0.value) }
        }
    }

    static let threshold = 3.5
    private static let parts = ["month", "year", "day"]
    /// Between two names in these languages the first one is the subject: "Email de la empresa".
    private static let links: Set<String> = ["of", "for", "de", "du", "des", "del", "della", "di", "do", "da", "dell", "sur", "en", "no", "na"]
    private static let formatWords: Set<String> = ["mm", "dd", "yy", "yyyy", "jj", "jjjj", "aa", "aaaa", "tt", "gg"]
    private static let nationalSet = Set(nationalKeys + ["kr-alien"])
    private static let contactSet: Set<String> = ["email", "tel", "username"]

    /// Adds what one text says, weighted by how much that kind of text can be trusted.
    private static func read(_ raw: String, weight: Double, identifier: Bool = false, into evidence: inout Evidence) {
        guard !raw.isEmpty else { return }
        var text = SafariFieldWords(raw, identifier: identifier)
        guard !text.isEmpty else { return }
        let format = text.words.filter(formatWords.contains)
        if format.count >= 2 {
            // A format, not names: "MM/YY" asks for neither a month nor a year alone.
            if evidence.dateFormat == nil { evidence.dateFormat = (hasDay: format.contains { ["dd", "tt", "gg"].contains($0) || ($0 == "jj" && format.contains("aaaa")) }, text: raw.lowercased()) }
            text.words.removeAll(where: formatWords.contains)
        }
        for hit in contextLexicon.hits(text) {
            evidence.own.insert(hit.key)
            if hit.key == "#passenger" || hit.key == "#child", let number = hit.number, evidence.person == nil {
                evidence.person = number + (hit.key == "#child" ? 1000 : 0)
            }
        }
        let hits = lexicon.hits(text)
        guard !hits.isEmpty else { return }
        let keys = Set(hits.map(\.key))
        // "Passport or ID number": a label naming two national numbers gets neither.
        if keys.intersection(nationalSet).count > 1 { evidence.scores["national-ambiguous", default: 0] += weight * 2; return }
        // "Email or phone", "Username or email".
        if keys.intersection(contactSet).count > 1 && !keys.contains("other") { evidence.scores["username", default: 0] += weight; return }
        let first = !Set(text.words).isDisjoint(with: links)
        for (index, hit) in hits.enumerated() {
            let head = hits.count == 1 || index == (first ? 0 : hits.count - 1)
            evidence.scores[hit.key, default: 0] += weight * hit.weight * (0.4 + 0.6 * hit.cover) * (head ? 1 : 0.7)
        }
    }

    /// Placeholders that show an example instead of a name: "name@example.com", "123-45-6789".
    private static func example(_ placeholder: String, into evidence: inout Evidence) {
        guard !placeholder.isEmpty else { return }
        if placeholder.contains("@") && placeholder.contains(".") { evidence.scores["email", default: 0] += 6; return }
        var groups: [Int] = []
        var run = 0
        for scalar in placeholder.unicodeScalars {
            if (0x30...0x39).contains(scalar.value) || "xX#_•●*".unicodeScalars.contains(scalar) { run += 1 } else {
                if run > 0 { groups.append(run); run = 0 }
                if scalar.properties.isAlphabetic { return }
            }
        }
        if run > 0 { groups.append(run) }
        switch groups {
        case [3, 2, 4]: evidence.scores["ssn", default: 0] += 5
        case [4, 4, 4, 4]: evidence.scores["cc-number", default: 0] += 5
        case [6, 7]: evidence.scores["kr-rrn", default: 0] += 5
        case [3, 4, 4], [3, 3, 4]: evidence.scores["tel", default: 0] += 5
        default: break
        }
    }

    static func evidence(for field: SafariFieldSnapshot) -> Evidence {
        var sections = [String: Evidence]()
        return evidence(for: field, sections: &sections)
    }

    // Many fields share a heading and legend. Cache only within this snapshot, never across pages.
    private static func sectionEvidence(_ text: String, cache: inout [String: Evidence]) -> Evidence {
        guard !text.isEmpty else { return Evidence() }
        if let hit = cache[text] { return hit }
        var e = Evidence()
        read(text, weight: 5, into: &e)
        if cache.count < 64 { cache[text] = e }
        return e
    }

    private static func evidence(for field: SafariFieldSnapshot, sections: inout [String: Evidence]) -> Evidence {
        var e = Evidence()
        let tokens = field.autocomplete.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        // Widely misused to switch Safari's own AutoFill off, so it counts on password boxes only.
        e.token = tokens.first(where: knownTokens.contains)
        if tokens.contains("fax") || tokens.contains("pager") { e.token = "other" }
        if ["search", "url"].contains(field.type) { e.scores["other"] = 12 }

        read(field.label, weight: 10, into: &e)
        read(field.ariaLabel, weight: 10, into: &e)
        read(field.labelledBy, weight: 10, into: &e)
        read(field.placeholder, weight: 7, into: &e)
        example(field.placeholder, into: &e)
        read(field.title, weight: 6, into: &e)
        e.described = !e.scores.isEmpty
        var around = Evidence()
        if e.scores.keys.allSatisfy({ $0.hasPrefix("~") }) {
            // Nearest text first; a separator ("-", "@") or a unit of the previous box says nothing.
            for line in field.before.split(separator: "\n").reversed() {
                let text = String(line)
                if unit(text) != nil || text == field.heading { continue }
                read(text, weight: 8, into: &around)
                if !around.scores.isEmpty || around.own.contains("#kana") { break }
            }
            e.described = e.described || !around.scores.isEmpty
            for (key, score) in around.scores { e.scores[key, default: 0] += score }
        } else { read(field.before, weight: 1, into: &around) }
        e.near = around.own
        if e.person == nil { e.person = around.person }
        read(field.name, weight: 8, identifier: true, into: &e)
        if field.idAttribute != field.name { read(field.idAttribute, weight: 7, identifier: true, into: &e) }
        read(field.dataHint, weight: 6, identifier: true, into: &e)
        if e.dateFormat == nil, !field.described.isEmpty { var hint = Evidence(); read(field.described, weight: 1, into: &hint); e.dateFormat = hint.dateFormat }

        let legend = sectionEvidence(field.legend, cache: &sections)
        e.near.formUnion(legend.own)
        if e.scores.isEmpty { e.scores = legend.scores.filter { !$0.key.hasPrefix("~") } }
        let heading = sectionEvidence(field.heading, cache: &sections)
        e.section = legend.own.isEmpty ? heading.own : legend.own
        if legend.person != nil || heading.person != nil { e.person = legend.person ?? heading.person }

        if field.type == "email" { e.scores["email", default: 0] += 12 }
        if field.type == "tel", e.scores.isEmpty, field.before.isEmpty, field.label.isEmpty, field.placeholder.isEmpty, field.maxLength ?? 99 > 8 { e.scores["tel"] = 4 }
        if let after = unit(field.after), field.tag == "input" { e.scores["~" + after, default: 0] += 12 }
        if field.tag == "select" { readOptions(field, into: &e) }
        // "Last 4 digits" is no last name.
        if e.own.contains("#last-four") { e.scores["family-name"] = nil }
        combine(&e)
        return e
    }

    /// "월" after a box names that box.
    private static func unit(_ text: String) -> String? {
        switch text.trimmingCharacters(in: CharacterSet(charactersIn: " /.-")) {
        case "년", "年": "year"
        case "월", "月": "month"
        case "일", "日": "day"
        default: nil
        }
    }

    /// A month, year or day plus what it is a month of: the two may come from different texts.
    private static func combine(_ e: inout Evidence) {
        let found = parts.filter { (e.scores["~" + $0] ?? 0) > 0 }
        guard !found.isEmpty else { return }
        // "Expiry month / year" in one box is a whole date.
        guard found.count == 1, let part = found.first else {
            let strongest = found.max { e.scores["~" + $0] ?? 0 < e.scores["~" + $1] ?? 0 }
            let top = strongest.flatMap { e.scores["~" + $0] } ?? 0
            let rivals = found.filter { (e.scores["~" + $0] ?? 0) >= top * 0.6 }
            for name in found where rivals.count > 1 || name != strongest { e.scores["~" + name] = nil }
            if rivals.count == 1 { combine(&e) }
            return
        }
        for base in ["bday", "~expiry", "document-issued"] {
            let context = ["bday": "#birth", "~expiry": "#expiry", "document-issued": "#issued"][base] ?? ""
            guard e.scores[base] != nil || e.own.contains(context) else { continue }
            e.scores[base + "-" + part, default: 0] += (e.scores[base] ?? 0) + (e.scores["~" + part] ?? 0) + 1
            e.scores[base] = nil
            e.scores["~" + part] = nil
            return
        }
    }

    // MARK: Options

    private static let optionKinds: [(key: String, weight: Double, needed: Int, values: Set<String>)] = [
        ("country", 6, 3, ["us", "kr", "jp", "cn", "de", "fr", "gb", "es", "it", "ca", "usa", "kor", "jpn", "deu", "fra", "gbr", "united states", "united states of america", "united kingdom",
                           "south korea", "korea", "japan", "germany", "france", "spain", "italy", "canada", "china", "deutschland", "frankreich", "osterreich", "schweiz", "japon", "allemagne",
                           "etats unis", "espagne", "coree du sud", "espana", "alemania", "estados unidos", "francia", "대한민국", "한국", "미국", "일본", "중국", "日本", "アメリカ合衆国", "大韓民国", "韓国", "中国", "美国"]),
        ("address-level1", 8, 2, ["서울", "서울특별시", "서울시", "부산", "부산광역시", "경기", "경기도", "北海道", "東京都", "大阪府", "京都府", "北京", "北京市", "上海", "上海市", "bayern", "hessen", "berlin",
                              "california", "new york", "texas", "florida", "ontario", "quebec", "new south wales", "victoria", "queensland"]),
        ("cc-type", 9, 2, ["visa", "mastercard", "master card", "american express", "amex", "jcb", "discover", "diners club"]),
        ("honorific-prefix", 9, 2, ["mr", "mrs", "ms", "miss", "dr", "herr", "frau", "m", "mme", "monsieur", "madame", "sr", "sra", "senor", "senora", "sig", "sig ra"]),
        ("sex", 9, 2, ["male", "female", "man", "woman", "남", "여", "남성", "여성", "남자", "여자", "男", "女", "男性", "女性", "mannlich", "weiblich", "homme", "femme", "hombre", "mujer", "masculino", "femenino", "maschio", "femmina"]),
        ("tel", 8, 2, ["010", "011", "016", "017", "018", "019", "02", "070"]),
        ("email-domain", 12, 2, ["naver.com", "gmail.com", "daum.net", "hanmail.net", "nate.com", "yahoo.com", "yahoo.co.jp", "outlook.com", "hotmail.com", "docomo.ne.jp"]),
    ]

    /// What a dropdown's own choices say, whatever its label is.
    private static func readOptions(_ field: SafariFieldSnapshot, into e: inout Evidence) {
        let options = field.options.filter { !$0.value.isEmpty || !$0.text.isEmpty }
        guard options.count >= 2 else { return }
        let coded = options.prefix(40).filter { hasCallingCode($0.value) || hasCallingCode($0.text) }.count
        if coded * 2 > min(options.count, 40) { e.scores["tel-country-code", default: 0] += 14; return }
        let numbers = options.compactMap(optionNumber)
        if numbers.count >= options.count - 1, let low = numbers.min(), let high = numbers.max() {
            let set = Set(numbers)
            if set == Set(1...12) { e.scores["~month", default: 0] += 10 }
            else if low == 1, (28...31).contains(high), set.count == high { e.scores["~day", default: 0] += 10 }
            else if low >= 1900, high <= 2100, set.count >= 3 {
                e.scores["~year", default: 0] += 10
                let now = currentYear
                if high <= now + 1 && low < now - 15 { e.own.insert("#birth") }
                else if low >= now - 1 && high > now && !e.own.contains("#birth") { e.own.insert("#expiry") }
            } else if set.count >= 5, low >= currentYear % 100 - 1, high <= 99, high - low == set.count - 1, e.scores["~expiry"] != nil || e.scores["~year"] != nil {
                e.scores["~year", default: 0] += 8
            }
        } else if options.count <= 13, options.filter({ monthNumber(name: $0.text) != nil }).count >= 11 {
            e.scores["~month", default: 0] += 10
        }
        let choices = options.prefix(80).map { (folded($0.value), folded($0.text)) }
        for kind in optionKinds where choices.filter({ kind.values.contains($0.0) || kind.values.contains($0.1) }).count >= kind.needed {
            if kind.key == "country", ["nationality", "document-country", "tel-country-code"].contains(where: { (e.scores[$0] ?? 0) >= threshold && (e.scores[$0] ?? 0) > (e.scores["country"] ?? 0) }) { continue }
            e.scores[kind.key, default: 0] += kind.weight
        }
        if options.count >= 10, choices.filter({ foldedStates.contains($0.0) || foldedStates.contains($0.1) }).count >= 10 { e.scores["address-level1", default: 0] += 8 }
    }

    private static let currentYear = Calendar(identifier: .gregorian).component(.year, from: Date())
    private static let foldedStates = Set(usStates.flatMap { [folded($0.key), folded($0.value)] })

    /// Lowercase, no diacritics, single spaces, no punctuation except inside domains.
    static func folded(_ text: String) -> String {
        let plain = text.utf8.allSatisfy { $0 < 0x80 } ? text : text.precomposedStringWithCompatibilityMapping.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        let trimmed = plain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .,\t\n"))
        return trimmed.split { $0 == " " || $0 == "'" || $0 == "(" || $0 == ")" || $0 == "," }.joined(separator: " ")
    }

    private static func hasCallingCode(_ text: String) -> Bool {
        guard let plus = text.utf8.firstIndex(of: 0x2B) else { return false }
        return text.utf8[text.utf8.index(after: plus)...].first { $0 != 0x20 }.map { (0x30...0x39).contains($0) } ?? false
    }

    /// 1–12, 1990, "03", "3월", "1990年": the number an option stands for.
    static func optionNumber(_ option: SafariSelectOption) -> Int? {
        func number(_ text: String) -> Int? {
            var digits = text.trimmingCharacters(in: .whitespaces)
            if let last = digits.last, "년월일年月日".contains(last) { digits = String(digits.dropLast()).trimmingCharacters(in: .whitespaces) }
            guard (1...4).contains(digits.utf8.count), digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
            return Int(digits)
        }
        return number(option.text) ?? (option.text.isEmpty ? number(option.value) : nil)
    }

    private static let monthPrefixes: [[String]] = [
        ["jan", "janv", "ene", "gen"], ["feb", "fev", "febr"], ["mar", "marz", "mars", "mrz", "maerz"], ["apr", "avr", "abr"], ["may", "mai", "mag", "maggio", "mayo", "maio"],
        ["jun", "juin", "giu"], ["jul", "juil", "lug"], ["aug", "aou", "ago"], ["sep", "sept", "set"], ["oct", "okt", "ott", "out"], ["nov"], ["dec", "dez", "dic"]]

    /// "March", "01 - Januar", "févr." → 3, 1, 2.
    static func monthNumber(name: String) -> Int? {
        let words = folded(name).split { !$0.isLetter }
        guard let word = words.first(where: { $0.count >= 3 }) else { return nil }
        let matches = monthPrefixes.enumerated().compactMap { index, prefixes in prefixes.contains { word.hasPrefix($0) } ? index + 1 : nil }
        return matches.count == 1 ? matches[0] : nil
    }
}

// MARK: - The form decides

nonisolated extension SafariPageAnalysis {
    /// One usable field with its meaning in its form.
    struct Match: Sendable {
        var field: SafariFieldSnapshot
        /// What the box is for: an autocomplete token or one of VaultPass's own keys, including
        /// ones VaultPass never fills ("new-password", "bank-account", "other"); nil if unknown.
        var role: String?
        /// For a sign-in box labelled "Email" or "Phone": what it would be outside a sign-in.
        var alternate: String?
        /// "Passenger 2": whose data the box asks for, when the form has several people.
        var person: Int?
        /// The box belongs to somebody else (another passenger, an emergency contact).
        var foreign = false

        /// The key a plan may fill it with.
        var key: String? { foreign || SafariPageAnalysis.unfillable.contains(role ?? "") ? nil : role }
    }

    static let unfillable: Set<String> = ["", "other", "new-password", "confirm-password", "kr-alien", "house-number", "document-country",
                                          "bank-iban", "bank-bic", "bank-routing", "bank-account", "bank-holder", "bank-name", "tax-number", "company-number",
                                          "kana-name", "kana-given-name", "kana-family-name"]
    private static let documentContexts = ["#passport", "#license", "#id"]
    private static let splitLimit: [String: Int] = ["ssn": 3, "tel": 3, "kr-rrn": 2, "postal-code": 2, "cc-number": 4, "jp-my-number": 3, "license-number": 4,
                                                    "bank-routing": 3, "bank-account": 3, "company-number": 3, "one-time-code": 8]

    /// Every usable field with its meaning, in document order. Fields of one form confirm each
    /// other: a "Number" between a cardholder and a security code is a card number, an "Expiry
    /// date" next to a passport number is the passport's.
    static func matches(_ snapshot: SafariPageSnapshot) -> [Match] {
        let fields = snapshot.fields.filter { usable($0, viewport: snapshot.viewport) }
        var sections = [String: Evidence]()
        let evidence = fields.map { Self.evidence(for: $0, sections: &sections) }
        var matches = fields.map { Match(field: $0) }
        var groups: [Int?: [Int]] = [:]
        for index in fields.indices { groups[fields[index].form, default: []].append(index) }
        for (form, members) in groups {
            let hint = form.map { snapshot.formHints.indices.contains($0) ? snapshot.formHints[$0] : "" } ?? snapshot.looseHint
            var resolver = FormResolver(fields: members.map { fields[$0] }, evidence: members.map { evidence[$0] }, hint: hint, focused: snapshot.focusedField)
            for (index, match) in zip(members, resolver.resolve()) { matches[index] = match }
        }
        return matches
    }

    /// One box judged without a form around it.
    static func alone(_ field: SafariFieldSnapshot) -> Match {
        var resolver = FormResolver(fields: [field], evidence: [evidence(for: field)], hint: "", focused: nil)
        return resolver.resolve()[0]
    }

    private struct FormResolver {
        let fields: [SafariFieldSnapshot]
        let evidence: [Evidence]
        let hint: String
        let focused: Int?
        var roles: [String?]
        var alternates: [String?]

        init(fields: [SafariFieldSnapshot], evidence: [Evidence], hint: String, focused: Int?) {
            self.fields = fields; self.evidence = evidence; self.hint = hint; self.focused = focused
            roles = Array(repeating: nil, count: fields.count)
            alternates = roles
        }

        mutating func resolve() -> [Match] {
            for i in fields.indices { roles[i] = first(i) }
            oneDigitBoxes()
            for i in fields.indices { dateParts(i) }
            for i in fields.indices { generic(i) }
            splitNumbers()
            passwords()
            names()
            addresses()
            signIn()
            return people()
        }

        // MARK: One field

        /// The token, or the best supported meaning. Generic ones ("~number") are settled later.
        private func first(_ i: Int) -> String? {
            let e = evidence[i], field = fields[i]
            if field.type == "password" { return secret(i) }
            if let token = e.token {
                // A confirmation box is left to the user, even when marked with a known token.
                return ["email", "current-password"].contains(token) && e.own.contains("#confirm") ? "other" : token
            }
            guard var key = e.best?.key else { return e.own.union(e.near).contains("#kana") ? "kana-name" : nil }
            if key == "ssn", e.own.contains("#last-four") || (field.maxLength == 4 && !hasNeighbour(i, "ssn")) { return "ssn-last4" }
            if ["email", "tel", "bank-account", "~account", "bank-iban"].contains(key), e.own.contains("#confirm") { return "other" }
            if key == "~password" { return "other" }   // Unmasked: never a stored password.
            if ["country", "address-level1", "address-level2"].contains(key) {
                if !e.own.isDisjoint(with: SafariPageAnalysis.documentContexts) || e.own.contains("#issued") { return "document-country" }
                if e.own.contains("#birth") { return "other" }
            }
            if e.own.contains("#kana") {
                if key == "family-name" { key = "kana-family-name" } else if ["given-name", "~given"].contains(key) { key = "kana-given-name" }
                else if ["name", "~family"].contains(key) { key = "kana-name" }
            }
            // Numbers are typed, not chosen: a dropdown or a date box never takes one.
            if field.tag == "select" || ["email", "date", "month", "time", "datetime-local"].contains(field.type) {
                let typed = SafariPageAnalysis.nationalSet.union(["cc-number", "cc-csc", "bank-account", "bank-iban", "~number", "~account"])
                if typed.contains(key) && !(key == "license-number" && field.tag == "select") { return nil }
            }
            return key
        }

        /// A masked box: one of the secrets that are typed hidden, or a password (settled by `passwords`).
        private func secret(_ i: Int) -> String? {
            let e = evidence[i], field = fields[i]
            let secrets = SafariPageAnalysis.nationalSet.union(["cc-csc", "cc-number", "one-time-code", "kr-license-serial", "national-ambiguous", "~security-code"])
            if let token = e.token { return secrets.contains(token) ? token : "~password" }
            if e.own.contains("#pin") { return "other" }
            if let best = e.scores.filter({ secrets.contains($0.key) }).max(by: { ($0.value, $1.key) < ($1.value, $0.key) }),
               best.value >= SafariPageAnalysis.threshold, best.value > e.scores["~password"] ?? 0 {
                return best.key == "ssn" && (e.own.contains("#last-four") || (field.maxLength == 4 && !hasNeighbour(i, "ssn"))) ? "ssn-last4" : best.key
            }
            if e.best?.key == "other" { return "other" }
            return "~password"
        }

        private func hasNeighbour(_ i: Int, _ key: String) -> Bool {
            [i - 1, i + 1].contains { fields.indices.contains($0) && evidence[$0].scores[key] != nil }
        }

        // MARK: Neighbours

        private func sameRow(_ a: Int, _ b: Int) -> Bool {
            let (p, q) = (fields[a].rect, fields[b].rect)
            return abs((p.y + p.height / 2) - (q.y + q.height / 2)) <= max(p.height, q.height, 12) * 0.75
        }

        private func isPart(_ role: String?) -> String? {
            guard let role else { return nil }
            return ["month", "year", "day"].first { role == "~" + $0 || (role.hasSuffix("-" + $0)) }
        }

        /// Four to eight one-character boxes in a row are a one-time code, unless the form says
        /// they are a PIN or part of a number.
        private mutating func oneDigitBoxes() {
            var i = 0
            while i < fields.count {
                var j = i
                while j < fields.count, fields[j].tag == "input", fields[j].maxLength == 1, j == i || sameRow(j - 1, j) { j += 1 }
                if (4...8).contains(j - i) {
                    let run = i..<j
                    let contexts = run.reduce(into: Set<String>()) { $0.formUnion(evidence[$1].own.union(evidence[$1].near)) }
                    let known = run.compactMap { evidence[$0].best?.key }.first { SafariPageAnalysis.splitLimit[$0] != nil && $0 != "one-time-code" }
                    for k in run { roles[k] = contexts.contains("#pin") ? "other" : known ?? "one-time-code" }
                }
                i = max(j, i + 1)
            }
        }

        /// "Month", "Year", "Day": of birth, or of a card's or document's expiry or issue.
        private mutating func dateParts(_ i: Int) {
            guard let role = roles[i], role.hasPrefix("~"), let part = isPart(role), !role.hasPrefix("~expiry") else { return }
            let e = evidence[i]
            func base(_ contexts: Set<String>) -> String? {
                contexts.contains("#birth") ? "bday" : contexts.contains("#issued") ? "document-issued" : contexts.contains("#expiry") ? "~expiry" : nil
            }
            var found = base(e.own) ?? base(e.near)
            if found == nil, i > 0, let before = roles[i - 1], let other = isPart(before), other != part, i < 2 || isPart(roles[i - 2]) != part, before.hasSuffix("-" + other) {
                found = ["cc-exp", "document-expiry"].contains { before.hasPrefix($0) } ? "~expiry" : String(before.dropLast(other.count + 1))
            }
            // The first box may say nothing while a later one ("Year of birth") does.
            if found == nil {
                for next in (i + 1)..<max(i + 1, min(i + 3, fields.count)) where isPart(roles[next]) != nil { found = found ?? base(evidence[next].own) }
            }
            if found == nil { found = base(e.section) ?? (cardNear(i) && part != "day" ? "~expiry" : nil) }
            roles[i] = found.map { $0 + "-" + part }
        }

        /// Whether the nearest number in the form is a card's (true) or a document's (false).
        private func nearestNumber(_ i: Int) -> Bool? {
            for distance in 1..<max(2, fields.count) {
                for j in [i - distance, i + distance] where fields.indices.contains(j) {
                    guard let role = roles[j] else { continue }
                    if ["cc-number", "cc-csc"].contains(role) { return true }
                    if SafariPageAnalysis.nationalSet.contains(role) || role == "national-ambiguous" { return false }
                }
            }
            return nil
        }
        private func cardNear(_ i: Int) -> Bool { evidence[i].context("#payment") || nearestNumber(i) == true }

        private func isCardExpiry(_ i: Int) -> Bool? {
            let e = evidence[i]
            func says(_ contexts: Set<String>) -> Bool? {
                let document = !contexts.isDisjoint(with: SafariPageAnalysis.documentContexts), card = contexts.contains("#payment")
                return document == card ? nil : card
            }
            return says(e.own) ?? says(e.near) ?? says(e.section) ?? nearestNumber(i)
        }

        private mutating func generic(_ i: Int) {
            guard let role = roles[i], role.hasPrefix("~") else { return }
            let e = evidence[i], field = fields[i]
            switch role {
            case "~expiry":
                let short = e.dateFormat.map { !$0.hasDay } ?? false
                roles[i] = isCardExpiry(i) ?? (short || field.type == "month") ? "cc-exp" : "document-expiry"
            case "~expiry-month", "~expiry-year":
                roles[i] = (isCardExpiry(i) ?? true ? "cc-exp" : "document-expiry") + role.dropFirst("~expiry".count)
            case "~expiry-day": roles[i] = "document-expiry-day"
            case "~security-code":
                let code = e.context("#otp") || (field.maxLength ?? 3) > 4 || (!cardNear(i) && e.context("#login"))
                roles[i] = code ? "one-time-code" : "cc-csc"
            case "~code":
                let sized = field.maxLength.map { (4...8).contains($0) } ?? (field.inputMode == "numeric" || e.context("#otp") || e.context("#login"))
                roles[i] = sized ? "one-time-code" : nil
            case "~account":
                let bank = e.context("#bank") || roles.contains { $0?.hasPrefix("bank-") == true }
                roles[i] = bank ? "bank-account" : "other"
            case "~number": roles[i] = number(i)
            case "~id": roles[i] = fields.contains { $0.type == "password" } ? "username" : nil
            case "~given", "~family", "~password": break   // Settled by `names` and `passwords`.
            default: roles[i] = nil
            }
        }

        /// A box that only says "Number": the section must name exactly one kind of number, and
        /// no other box may already be it.
        private func number(_ i: Int) -> String? {
            let e = evidence[i]
            for contexts in [e.own, e.near, e.section] {
                let kinds = [("#passport", "passport-number"), ("#license", "license-number"), ("#id", "national-ambiguous"), ("#bank", "bank-account"), ("#payment", "cc-number")]
                    .filter { contexts.contains($0.0) }.map(\.1)
                guard !kinds.isEmpty else { continue }
                guard kinds.count == 1, let kind = kinds.first, !roles.contains(kind) else { return nil }
                if kind == "cc-number" && !roles.contains(where: { ["cc-csc", "cc-exp", "cc-exp-month", "~expiry", "~security-code"].contains($0 ?? "") }) { return nil }
                return kind
            }
            return nil
        }

        /// Further boxes of a number split over several: same row, small, with no name of their own.
        private mutating func splitNumbers() {
            for i in fields.indices.dropFirst() {
                let field = fields[i], e = evidence[i]
                guard let role = roles[i - 1], let limit = SafariPageAnalysis.splitLimit[role], field.tag == "input" else { continue }
                let masked = field.type == "password" && e.scores["~password"] == nil
                guard roles[i] == nil || (masked && roles[i] == "~password") || (roles[i]?.hasPrefix("~") == true && roles[i] != "~password") else { continue }
                guard let size = field.maxLength, size <= 8, !e.described || e.scores.isEmpty, sameRow(i - 1, i) else { continue }
                guard fields[i - 1].tag == "select" || (fields[i - 1].maxLength ?? 99) <= 8 else { continue }
                var start = i - 1
                while start > 0, roles[start - 1] == role { start -= 1 }
                if i - start < limit { roles[i] = role }
            }
            // Boxes too small for the whole number ask for a part of it VaultPass does not guess.
            for (key, length) in [("kr-rrn", 13), ("ssn", 9), ("jp-my-number", 12)] {
                var i = 0
                while i < fields.count {
                    var j = i
                    while j < fields.count, roles[j] == key { j += 1 }
                    let sizes = (i..<j).compactMap { fields[$0].maxLength }
                    // A lone seven-character field is often the *back* half. Only
                    // accept one that explicitly requests the front six plus one.
                    let singlePartial = key == "kr-rrn" && j == i + 1 && sizes == [7]
                        && [fields[i].label, fields[i].ariaLabel, fields[i].placeholder].contains { label in
                            let text = label.filter { !$0.isWhitespace }
                            return (text.contains("주민번호") || text.contains("주민등록번호"))
                                && text.contains("앞6자리") && (text.contains("뒤1자리") || text.contains("뒷1자리"))
                        }
                    let partialKorean = singlePartial || (key == "kr-rrn" && j == i + 2 && sizes == [6, 1])
                    if !partialKorean, j > i, sizes.count == j - i, sizes.reduce(0, +) < length { for k in i..<j { roles[k] = "other" } }
                    i = max(j, i + 1)
                }
            }
            // A masked four-digit "password" in a card form is the card's PIN.
            for i in fields.indices where roles[i] == "~password" && fields[i].maxLength ?? 99 <= 4 && cardNear(i) { roles[i] = "other" }
        }

        // MARK: Passwords and sign-in

        private lazy var formContexts: Set<String> = {
            var reading = Evidence()
            SafariPageAnalysis.readContexts(hint, into: &reading)
            return reading.own
        }()

        /// Current, new or confirmation. The stored password goes only to a current one, so a
        /// form that looks like a sign-up gets none. Formless pages are split by heading.
        private mutating func passwords() {
            let all = fields.indices.filter { roles[$0] == "~password" }
            let sections = Dictionary(grouping: all) { fields[$0].form == nil ? fields[$0].heading : "" }
            for members in sections.values {
                var found = members.map { SafariPageAnalysis.passwordRole(autocomplete: fields[$0].autocomplete, hint: fields[$0].hint + " " + fields[$0].before) }
                let contexts = formContexts.union(members.reduce(into: Set<String>()) { $0.formUnion(evidence[$1].section) })
                let signUp = contexts.contains("#signup") && !contexts.contains("#login")
                let open = found.indices.filter { found[$0] == nil }
                // A lone password among somebody's name and company is being chosen, not asked for.
                let personal = !contexts.contains("#login") && fields.indices.contains { index in
                    ["given-name", "family-name", "organization", "bday", "postal-code"].contains(roles[index] ?? "")
                        && (fields[index].form != nil || members.contains { fields[$0].heading == fields[index].heading })
                }
                if open.count == found.count {
                    switch found.count {
                    case 1: found = [signUp || personal ? .new : .current]
                    case 2: found = [.new, .confirm]
                    default: for (index, role) in [PasswordRole.current, .new, .confirm].enumerated() { found[index] = role }
                    }
                } else {
                    for index in open {
                        if !found.contains(.new) { found[index] = .new }
                        else if !found.contains(.current) && found[..<index].allSatisfy({ $0 == nil }) { found[index] = .current }
                        else if !found.contains(.confirm) { found[index] = .confirm }
                    }
                }
                for (index, role) in zip(members, found) {
                    roles[index] = switch role {
                    case .current: "current-password"
                    case .new: "new-password"
                    case .confirm: "confirm-password"
                    case nil: "other"
                    }
                }
            }
        }

        /// In a sign-in form the box before the password is the account name, whatever it asks
        /// for ("Email", "Phone", nothing at all).
        private mutating func signIn() {
            let contact: Set<String> = ["email", "tel", "~id"]
            func takes(_ i: Int) -> Bool { fields[i].tag == "input" && ["text", "email", "tel", "number", ""].contains(fields[i].type) }
            for i in fields.indices where roles[i] == "current-password" {
                let section = fields[i].form == nil ? fields[i].heading : nil
                func inside(_ j: Int) -> Bool { section == nil || fields[j].heading == section }
                if fields.indices.contains(where: { roles[$0] == "username" && inside($0) }) { continue }
                for j in stride(from: i - 1, through: max(0, i - 3), by: -1) where inside(j) && takes(j) {
                    if roles[j] == nil || contact.contains(roles[j] ?? "") {
                        // A form that also asks for other personal data is no sign-in form.
                        if roles.indices.contains(where: { inside($0) && ["given-name", "family-name", "postal-code", "bday"].contains(roles[$0] ?? "") }) { break }
                        alternates[j] = roles[j]; roles[j] = "username"
                    }
                    break
                }
            }
            // The first step of a two-step sign-in: one box and a "Sign in" button or heading.
            let typed = fields.indices.filter { takes($0) && roles[$0] != "other" }
            if typed.count == 1, let only = typed.first, !fields.contains(where: { $0.type == "password" }) {
                let contexts = formContexts.union(evidence[only].section)
                let mailing = formContexts.contains("#newsletter") || evidence[only].own.contains("#newsletter")
                if contexts.contains("#login") && !contexts.contains("#signup") && !contexts.contains("#otp") && !mailing,
                   roles[only] == nil || contact.contains(roles[only] ?? "") {
                    alternates[only] = roles[only]; roles[only] = "username"
                }
            }
            for i in fields.indices where roles[i] == "~id" { roles[i] = nil }
        }

        // MARK: Names and addresses

        private mutating func names() {
            for i in fields.indices {
                guard let role = roles[i], ["name", "~given", "~family"].contains(role) else { continue }
                let around = fields.indices.filter { $0 != i && abs($0 - i) <= 3 && evidence[$0].person == evidence[i].person }
                let given = around.contains { ["given-name", "~given"].contains(roles[$0] ?? "") && evidence[$0].token == nil }
                    || around.contains { roles[$0] == "given-name" }
                let family = around.contains { ["family-name", "~family"].contains(roles[$0] ?? "") }
                switch role {
                case "~given": roles[i] = family || around.contains { roles[$0] == "name" } ? "given-name" : "name"
                case "~family": roles[i] = given || around.contains { roles[$0] == "name" } ? "family-name" : "name"
                // "Name" beside "Vorname" is the family name; beside "Last name", the given one.
                default: if evidence[i].token == nil, given != family { roles[i] = given ? "family-name" : "given-name" }
                }
                // "Name" in a card section is the cardholder's, unless the person's own name is asked there too.
                if roles[i] == "name", evidence[i].token == nil, evidence[i].near.contains("#payment") || evidence[i].section.contains("#payment"),
                   !roles.contains("cc-name"), around.contains(where: { ["cc-number", "cc-csc", "cc-exp", "cc-exp-month"].contains(roles[$0] ?? "") }) { roles[i] = "cc-name" }
            }
        }

        private mutating func addresses() {
            // "ann @ [example.com ▾]": the box after the "@" takes the domain.
            for i in fields.indices.dropFirst() where fields[i - 1].after.hasPrefix("@") && roles[i - 1] == "email" && sameRow(i - 1, i) {
                roles[i] = "email-domain"
            }
            // 주소 [12345] [도로명] [상세]: one label over three boxes, the first for the postcode.
            for i in fields.indices.dropLast() where roles[i] == "street-address" && roles[i + 1] == "address-line1" && evidence[i].scores["postal-code"] != nil {
                roles[i] = "postal-code"
            }
            for i in fields.indices where roles[i] == "street-address" && fields[i].tag != "textarea" && evidence[i].token == nil {
                // With a box for the second line, the first takes only the first line.
                if fields.indices.contains(where: { $0 > i && $0 <= i + 4 && roles[$0] == "address-line2" }) { roles[i] = "address-line1" }
            }
        }

        // MARK: People

        /// One person's data goes to one person's boxes: those the focus is in, else the first.
        private func people() -> [Match] {
            let persons = Set(evidence.compactMap(\.person))
            let focusedPerson = fields.firstIndex { $0.element == focused }.flatMap { evidence[$0].person }
            let chosen = focusedPerson ?? persons.min()
            return fields.indices.map { i in
                let other = evidence[i].own.contains("#other-person") || evidence[i].near.contains("#other-person") || evidence[i].section.contains("#other-person")
                let person = persons.count > 1 ? evidence[i].person : nil
                return Match(field: fields[i], role: roles[i], alternate: alternates[i], person: person, foreign: other || (person != nil && person != chosen))
            }
        }
    }

    private static func readContexts(_ text: String, into evidence: inout Evidence) {
        for hit in contextLexicon.hits(SafariFieldWords(text, identifier: true)) { evidence.own.insert(hit.key) }
    }
}
