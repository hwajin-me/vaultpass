import Foundation

/// Templates remain native Identity/Secure Note ciphers with ordinary custom fields.
///
/// Identity documents (passport, licences, national ID cards) are Identity ciphers: the
/// holder's name and address use the identity's own fields, and a document number is kept in
/// the native `passportNumber`/`licenseNumber` only where it means exactly the same thing.
/// National identification numbers (Japan's Individual Number, Korea's resident registration
/// number) are never written to `ssn`: that field means a US Social Security number to every
/// other Bitwarden client and to AutoFill.
nonisolated enum ItemTemplate: String, CaseIterable {
    case document
    case rewardProgram = "reward-program"
    case medicalRecord = "medical-record"
    case cryptoWallet = "crypto-wallet"
    case certificate
    case person
    case bankAccount = "bank-account"
    case router
    case apiCredential = "api-credential"
    case passport
    case softwareLicense = "software-license"
    case idCard = "id-card"
    case driversLicense = "drivers-license"
    case jpMyNumberCard = "jp-my-number-card"
    case jpResidenceCard = "jp-residence-card"
    case jpDriversLicense = "jp-drivers-license"
    case krDriversLicense = "kr-drivers-license"
    case krResidentRegistrationCard = "kr-resident-registration-card"

    /// How a field is edited. `masked` is the concealed kind and `choice` the menu kind; the
    /// original names stay so existing editors keep compiling.
    enum FieldKind: Equatable { case text, masked, date, url, choice, toggle, phone, country }

    struct Field: Equatable {
        let key: String
        let label: String
        var hidden: Bool = false
        var date: Bool = false
        var url: Bool = false
        var options: [String] = []
        var toggle: Bool = false
        var phone: Bool = false
        /// The term as printed on the document in its own language, e.g. "個人番号". Shown as
        /// a hint beside the English label so the user can match it to the card.
        var hint: String? = nil
        /// Normalisation and warn-only validation for a document number.
        var format: DocumentNumberFormat? = nil
        /// The date ends the document's (or a part of its) validity. Security Check reads
        /// every such field through `expiryDates(in:)`.
        var expiry: Bool = false
        /// A national identification number. Always stored concealed, and never placed in a
        /// list subtitle, a search match or a log line.
        var nationalNumber: Bool = false
        /// A country or region: VaultPass stores an ISO 3166-1 alpha-2 code (`CountryRegion`); text
        /// typed by another client stays valid and is shown as written.
        var country: Bool = false
        /// Derived from the legacy flags so existing editors remain source compatible.
        var kind: FieldKind {
            if hidden || nationalNumber { return .masked }
            if date { return .date }
            if toggle { return .toggle }
            if !options.isEmpty { return .choice }
            if phone { return .phone }
            if country { return .country }
            return url ? .url : .text
        }
        /// The value in its canonical stored form (unchanged when the field has no format).
        func normalized(_ value: String) -> String { format?.normalized(value) ?? value }
        /// A message for a value that does not look right. Never blocks saving.
        func warning(for value: String) -> String? { format?.warning(for: value) }
    }

    /// Identity fields that a document template uses. The editor shows these native rows
    /// (with `nativeHint` as their original-language term) in addition to `fields`.
    enum NativeIdentityField: String, CaseIterable, Sendable {
        case name, address, email, phone, company, username, ssn, passportNumber, licenseNumber
    }

    static let allCreatable = Self.allCases
    /// Identity-document templates, in menu order.
    static let documents: [ItemTemplate] = [.passport, .idCard, .driversLicense, .jpMyNumberCard,
                                            .jpResidenceCard, .jpDriversLicense, .krDriversLicense,
                                            .krResidentRegistrationCard]

    var title: String {
        switch self {
        case .person: "Person"
        case .passport: "Passport"
        case .softwareLicense: "Software License"
        case .bankAccount: "Bank Account"
        case .router: "Router / Wi-Fi"
        case .document: "Document"
        case .rewardProgram: "Reward Program"
        case .medicalRecord: "Medical Record"
        case .cryptoWallet: "Crypto Wallet"
        case .certificate: "Certificate"
        case .apiCredential: "API Credential"
        case .idCard: "ID Card"
        case .driversLicense: "Driver's License"
        case .jpMyNumberCard: "My Number Card (Japan)"
        case .jpResidenceCard: "Residence Card (Japan)"
        case .jpDriversLicense: "Driver's License (Japan)"
        case .krDriversLicense: "Driver's License (Korea)"
        case .krResidentRegistrationCard: "Resident Registration Card (Korea)"
        }
    }
    /// The document's own name in its own language, shown as a hint under `title`.
    var titleHint: String? {
        switch self {
        case .jpMyNumberCard: "マイナンバーカード"
        case .jpResidenceCard: "在留カード"
        case .jpDriversLicense: "運転免許証"
        case .krDriversLicense: "운전면허증"
        case .krResidentRegistrationCard: "주민등록증"
        default: nil
        }
    }
    var symbol: String {
        switch self {
        case .person: "person"
        case .passport: "person.text.rectangle"
        case .softwareLicense: "key"
        case .bankAccount: "building.columns"
        case .router: "wifi.router"
        case .document: "doc"
        case .rewardProgram: "gift"
        case .medicalRecord: "cross.case"
        case .cryptoWallet: "wallet.pass"
        case .certificate: "doc.badge.plus"
        case .apiCredential: "key.horizontal"
        case .idCard, .jpMyNumberCard, .jpResidenceCard, .krResidentRegistrationCard: "person.crop.rectangle"
        case .driversLicense, .jpDriversLicense, .krDriversLicense: "car"
        }
    }
    /// Identity templates are stored as Identity ciphers (wire type 4); the rest as Secure Notes.
    var isIdentity: Bool { self == .person || Self.documents.contains(self) }
    /// Extra fields kept under the template's prefix. Stored keys never change: renaming one
    /// would orphan the values already saved under it.
    var prefix: String { "vaultpass:" + (self == .softwareLicense ? "license" : rawValue) + "." }

    /// The native identity rows the editor shows for this template, in order.
    var nativeIdentityFields: [NativeIdentityField] {
        switch self {
        case .person: NativeIdentityField.allCases
        case .passport: [.name, .passportNumber]
        case .driversLicense, .jpDriversLicense, .krDriversLicense: [.name, .address, .licenseNumber]
        case .idCard, .jpMyNumberCard, .jpResidenceCard, .krResidentRegistrationCard: [.name, .address]
        default: []
        }
    }
    /// Which native identity field holds the document number, if any.
    var documentNumberStorage: NativeIdentityField? {
        switch self {
        case .passport: .passportNumber
        case .driversLicense, .jpDriversLicense, .krDriversLicense: .licenseNumber
        default: nil
        }
    }
    /// Label, original-language hint and format of the native document number.
    var documentNumber: Field? {
        switch self {
        case .passport: Field(key: "passportNumber", label: "Passport Number", hint: "여권번호 / 旅券番号", format: .passportNumber)
        case .driversLicense: Field(key: "licenseNumber", label: "License Number")
        case .jpDriversLicense: Field(key: "licenseNumber", label: "License Number", hint: "免許証番号", format: .jpDriversLicense)
        case .krDriversLicense: Field(key: "licenseNumber", label: "License Number", hint: "면허번호", format: .krDriversLicense)
        default: nil
        }
    }
    /// Original-language term for a native identity row.
    func nativeHint(_ field: NativeIdentityField) -> String? {
        switch (self, field) {
        case (.jpMyNumberCard, .name), (.jpResidenceCard, .name), (.jpDriversLicense, .name): "氏名"
        case (.jpMyNumberCard, .address), (.jpDriversLicense, .address): "住所"
        case (.jpResidenceCard, .address): "住居地"
        case (.krDriversLicense, .name), (.krResidentRegistrationCard, .name): "성명"
        case (.krDriversLicense, .address), (.krResidentRegistrationCard, .address): "주소"
        default: nil
        }
    }
    /// Advice shown under the template's fields.
    var note: String? {
        switch self {
        case .jpMyNumberCard:
            "Storing the card's PINs is your choice. They are kept concealed; leave them empty if you would rather not keep them here."
        case .krResidentRegistrationCard, .krDriversLicense:
            "The resident registration number is kept concealed and is never shown in lists or search."
        default: nil
        }
    }
    /// The country that issues every document of this template, when the template is for one
    /// country only; other documents name it in their `issuingCountry` field.
    var issuingRegion: String? {
        switch self {
        case .jpMyNumberCard, .jpResidenceCard, .jpDriversLicense: "JP"
        case .krDriversLicense, .krResidentRegistrationCard: "KR"
        default: nil
        }
    }

    /// The issuing country as a code: the template's own, or a code stored in `issuingCountry`.
    func issuingCountryCode(in fields: [CustomField]) -> String? {
        issuingRegion ?? CountryRegion.code(value("issuingCountry", in: fields))
    }

    /// Security Check reports the document as "expiring soon" this many months ahead.
    /// Passports get six: many countries require that much validity on entry.
    var expiringSoonMonths: Int { self == .passport ? 6 : 3 }

    var fields: [Field] {
        switch self {
        case .person:
            // A person is a native Identity: names, address, phone and email live in the
            // identity fields, so a template copy would show every value twice.
            return []
        case .bankAccount:
            return [.init(key: "bankName", label: "Bank Name"), .init(key: "accountHolder", label: "Account Holder Name"),
                    .init(key: "accountType", label: "Account Type", options: ["Checking", "Savings", "Other"]),
                    .init(key: "accountNumber", label: "Account Number", hidden: true), .init(key: "routingCode", label: "Routing / Sort Code"),
                    .init(key: "swift", label: "SWIFT / BIC"), .init(key: "iban", label: "IBAN", hidden: true),
                    .init(key: "branchAddress", label: "Branch Address"), .init(key: "branchCountry", label: "Branch Country", country: true),
                    .init(key: "branchPhone", label: "Branch Phone", phone: true), .init(key: "pin", label: "PIN", hidden: true)]
        case .router:
            return [.init(key: "baseStation", label: "Base Station Name"), .init(key: "stationPassword", label: "Station Password", hidden: true), .init(key: "ipAddress", label: "IP Address"), .init(key: "adminURL", label: "Admin URL", url: true),
                    .init(key: "adminUsername", label: "Admin Username"), .init(key: "adminPassword", label: "Admin Password", hidden: true),
                    .init(key: "ssid", label: "Network Name (SSID)"), .init(key: "wifiPassword", label: "Wi-Fi Password", hidden: true),
                    .init(key: "security", label: "Security", options: ["WPA3", "WPA2", "WPA", "WEP", "None"]),
                    .init(key: "hidden", label: "Hidden Network", toggle: true), .init(key: "storagePassword", label: "Attached Storage Password", hidden: true)]
        case .document:
            return [.init(key: "reference", label: "Reference")]
        case .rewardProgram:
            return [.init(key: "program", label: "Program"), .init(key: "member", label: "Member ID", hidden: true)]
        case .medicalRecord:
            return [.init(key: "provider", label: "Provider"), .init(key: "record", label: "Record Number", hidden: true)]
        case .cryptoWallet:
            return [.init(key: "network", label: "Network"), .init(key: "address", label: "Public Address")]
        case .certificate:
            return [.init(key: "file", label: "File"), .init(key: "format", label: "Format"),
                    .init(key: "subject", label: "Subject"), .init(key: "serial", label: "Serial Number"),
                    .init(key: "expires", label: "Valid Until"), .init(key: "size", label: "Bytes"), .init(key: "digest", label: "File SHA-256")]
        case .apiCredential:
            return [.init(key: "username", label: "Username"), .init(key: "key", label: "Credential / API Key", hidden: true),
                    .init(key: "type", label: "Type", options: ["Bearer Token", "API Key", "OAuth Client", "Other"]),
                    .init(key: "filename", label: "Filename"), .init(key: "validFrom", label: "Valid From", date: true),
                    .init(key: "expiry", label: "Expires", date: true, expiry: true), .init(key: "hostname", label: "Hostname", url: true),
                    .init(key: "clientID", label: "Client ID"), .init(key: "clientSecret", label: "Client Secret", hidden: true),
                    .init(key: "scopes", label: "Scopes"), .init(key: "notes", label: "Notes")]
        case .passport:
            // Number and holder name (surname = lastName, given names = firstName) are the
            // identity's own fields. The keys below predate the document templates; keep them.
            return [.init(key: "type", label: "Type", hint: "P = ordinary passport"),
                    .init(key: "issuingCountry", label: "Issuing Country", country: true),
                    .init(key: "nativeName", label: "Name in Native Script", hint: "e.g. 홍길동, 山田 太郎"),
                    .init(key: "sex", label: "Sex"), .init(key: "nationality", label: "Nationality", country: true),
                    .init(key: "dateOfBirth", label: "Date of Birth", date: true), .init(key: "placeOfBirth", label: "Place of Birth"),
                    .init(key: "issuedOn", label: "Issued On", date: true), .init(key: "expiry", label: "Expiry Date", date: true, expiry: true),
                    .init(key: "issuingAuthority", label: "Issuing Authority"),
                    .init(key: "personalNumber", label: "Personal Number", hidden: true,
                          hint: "주민등록번호 뒷자리 (printed on Korean passports issued before 2020)",
                          format: .krPersonalNumberPart, nationalNumber: true),
                    .init(key: "mrz1", label: "Machine-Readable Zone, Line 1", hidden: true, format: .mrzLine),
                    .init(key: "mrz2", label: "Machine-Readable Zone, Line 2", hidden: true, format: .mrzLine)]
        case .softwareLicense:
            return [.init(key: "version", label: "Version"), .init(key: "key", label: "License Key", hidden: true),
                    .init(key: "licensedTo", label: "Licensed To"), .init(key: "email", label: "Registered Email"),
                    .init(key: "company", label: "Company"), .init(key: "downloadPage", label: "Download Page", url: true),
                    .init(key: "publisher", label: "Publisher"), .init(key: "publisherWebsite", label: "Publisher Website", url: true),
                    .init(key: "retailPrice", label: "Retail Price"), .init(key: "supportEmail", label: "Support Email"),
                    .init(key: "purchaseDate", label: "Purchase Date", date: true), .init(key: "orderNumber", label: "Order Number"),
                    .init(key: "orderTotal", label: "Order Total"), .init(key: "expiry", label: "Expiry Date", date: true, expiry: true)]
        case .idCard:
            return [.init(key: "issuingCountry", label: "Issuing Country", country: true),
                    .init(key: "number", label: "ID Number", hidden: true, nationalNumber: true),
                    .init(key: "documentType", label: "Card Type"),
                    .init(key: "nationality", label: "Nationality", country: true),
                    .init(key: "dateOfBirth", label: "Date of Birth", date: true), .init(key: "sex", label: "Sex"),
                    .init(key: "issuedOn", label: "Issued On", date: true), .init(key: "expiry", label: "Expiry Date", date: true, expiry: true),
                    .init(key: "issuingAuthority", label: "Issuing Authority")]
        case .driversLicense:
            return [.init(key: "issuingCountry", label: "Issuing Country", country: true), .init(key: "region", label: "State / Region"),
                    .init(key: "classes", label: "Classes"), .init(key: "conditions", label: "Restrictions / Conditions"),
                    .init(key: "dateOfBirth", label: "Date of Birth", date: true),
                    .init(key: "issuedOn", label: "Issued On", date: true), .init(key: "expiry", label: "Expiry Date", date: true, expiry: true),
                    .init(key: "issuingAuthority", label: "Issuing Authority")]
        case .jpMyNumberCard:
            return [.init(key: "individualNumber", label: "Individual Number", hidden: true, hint: "個人番号",
                          format: .myNumber, nationalNumber: true),
                    .init(key: "nameKana", label: "Name (Kana)", hint: "氏名（フリガナ）"),
                    // Foreign residents hold this card too; the card itself is always issued by Japan.
                    .init(key: "nationality", label: "Nationality / Region", hint: "国籍・地域", country: true),
                    .init(key: "dateOfBirth", label: "Date of Birth", date: true, hint: "生年月日"),
                    .init(key: "sex", label: "Sex", options: ["Male", "Female"], hint: "性別"),
                    .init(key: "expiry", label: "Card Valid Until", date: true, hint: "有効期限", expiry: true),
                    .init(key: "certificateExpiry", label: "Electronic Certificate Valid Until", date: true,
                          hint: "電子証明書の有効期限", expiry: true),
                    .init(key: "securityCode", label: "Security Code", hidden: true, hint: "セキュリティコード"),
                    .init(key: "userPIN", label: "User Certificate PIN (4 digits)", hidden: true,
                          hint: "利用者証明用電子証明書の暗証番号"),
                    .init(key: "signaturePassword", label: "Signature Certificate Password", hidden: true,
                          hint: "署名用電子証明書の暗証番号")]
        case .jpResidenceCard:
            return [.init(key: "cardNumber", label: "Card Number", hidden: true, hint: "在留カード番号",
                          format: .jpResidenceCard, nationalNumber: true),
                    .init(key: "nationality", label: "Nationality / Region", hint: "国籍・地域", country: true),
                    .init(key: "dateOfBirth", label: "Date of Birth", date: true, hint: "生年月日"),
                    .init(key: "sex", label: "Sex", options: ["Male", "Female"], hint: "性別"),
                    .init(key: "statusOfResidence", label: "Status of Residence", hint: "在留資格"),
                    .init(key: "workPermission", label: "Work Permission",
                          options: ["No restriction", "Not permitted", "Only within the status of residence",
                                    "Only as designated"],
                          hint: "就労制限の有無（就労制限なし／就労不可／在留資格に基づく就労活動のみ可／指定書により指定された就労活動のみ可）"),
                    .init(key: "periodOfStay", label: "Period of Stay", hint: "在留期間"),
                    .init(key: "stayExpiry", label: "Period of Stay Ends", date: true, hint: "在留期間（満了日）", expiry: true),
                    .init(key: "permissionType", label: "Type of Permission",
                          options: ["Landing", "Change of status", "Extension of period", "Permanent residence", "Other"],
                          hint: "許可の種類（上陸許可／在留資格変更許可／在留期間更新許可／永住許可）"),
                    .init(key: "permissionDate", label: "Permission Date", date: true, hint: "許可年月日"),
                    .init(key: "issuedOn", label: "Issued On", date: true, hint: "交付年月日"),
                    .init(key: "expiry", label: "Card Valid Until", date: true, hint: "このカードは…まで有効", expiry: true)]
        case .jpDriversLicense:
            return [.init(key: "dateOfBirth", label: "Date of Birth", date: true, hint: "生年月日"),
                    .init(key: "issuedOn", label: "Issued On", date: true, hint: "交付"),
                    .init(key: "expiry", label: "Valid Until", date: true, hint: "有効期間の末日", expiry: true),
                    .init(key: "colorBand", label: "Colour Band", options: ["Gold", "Blue", "Green"], hint: "帯の色（ゴールド／ブルー／グリーン）"),
                    .init(key: "classes", label: "Classes", hint: "種類"),
                    .init(key: "conditions", label: "Conditions", hint: "免許の条件等"),
                    .init(key: "issuingAuthority", label: "Issuing Authority", hint: "公安委員会")]
        case .krDriversLicense:
            return [.init(key: "residentNumber", label: "Resident Registration Number", hidden: true, hint: "주민등록번호",
                          format: .krResidentNumber, nationalNumber: true),
                    .init(key: "classes", label: "Classes", hint: "면허종별 (예: 1종 보통)"),
                    .init(key: "conditions", label: "Conditions", hint: "조건"),
                    .init(key: "renewalStart", label: "Renewal Period Starts", date: true, hint: "적성검사(갱신)기간 시작"),
                    .init(key: "expiry", label: "Renewal Period Ends", date: true, hint: "적성검사(갱신)기간 종료", expiry: true),
                    .init(key: "issuedOn", label: "Issued On", date: true, hint: "발급일"),
                    .init(key: "issuingAuthority", label: "Issuing Authority", hint: "발급기관 (시·도경찰청장)"),
                    .init(key: "serial", label: "Security Serial", hidden: true, hint: "암호일련번호")]
        case .krResidentRegistrationCard:
            return [.init(key: "residentNumber", label: "Resident Registration Number", hidden: true, hint: "주민등록번호",
                          format: .krResidentNumber, nationalNumber: true),
                    .init(key: "hanjaName", label: "Name in Hanja", hint: "한자 성명"),
                    .init(key: "issuedOn", label: "Issued On", date: true, hint: "발급일"),
                    .init(key: "issuingAuthority", label: "Issuing Authority", hint: "발급기관 (시장·군수·구청장)")]
        }
    }

    /// Template names written by other spellings or earlier builds that mean the same template.
    private static let aliases: [String: ItemTemplate] = [
        "license": .softwareLicense, "driver-license": .driversLicense, "drivers-licence": .driversLicense,
        "driving-licence": .driversLicense, "national-id": .idCard, "identity-card": .idCard,
    ]

    /// The item's template, read from the Item Type field under its configured or default name
    /// (Settings > Custom Fields). Nil when the feature is off: the fields then show as ordinary
    /// custom fields. Pass `configuration` in loops so the shared setting is read once per pass.
    static func parse(_ fields: [CustomField],
                      configuration: FieldIntegrationSettings) -> Self? {
        for name in configuration.readNames(.itemType) {
            guard let raw = fields.first(where: { $0.name == name && $0.type == .text })?.value?
                .trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { continue }
            return Self(rawValue: raw) ?? aliases[raw]
        }
        return nil
    }
    func value(_ key: String, in fields: [CustomField]) -> String? {
        fields.first { $0.name == prefix + key }?.value ?? fields.first { $0.name == LegacyNames.field(prefix + key) }?.value
    }
    /// Writes the template marker under the configured Item Type name (`ItemMetadata.templateName`)
    /// and drops copies under every name Item Type owns (earlier and default names): `hides`
    /// keeps them all out of the field list, so a stale copy would be invisible yet still read.
    func serialize(_ values: [String: String], preserving fields: [CustomField] = [],
                   configuration: FieldIntegrationSettings) -> [CustomField] {
        let markerName = configuration.itemType.fieldName
        let markers = Set(configuration.ownedNames(.itemType))
        let names = Set(self.fields.flatMap { [prefix + $0.key, LegacyNames.field(prefix + $0.key)] }).union(markers)
        return fields.filter { !names.contains($0.name) }
            + [CustomField(name: markerName, value: rawValue, type: .text, linkedId: nil)]
            + self.fields.compactMap { field in
                guard let value = values[field.key] ?? self.value(field.key, in: fields), !value.isEmpty else { return nil }
                return CustomField(name: prefix + field.key, value: value,
                                   type: (field.hidden || field.nationalNumber) ? .hidden : .text, linkedId: nil)
            }
    }
    static func date(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = dateCalendar
        formatter.timeZone = dateTimeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else { return nil }
        return date
    }
    static let dateTimeZone = TimeZone(secondsFromGMT: 0)!
    static var dateCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = dateTimeZone
        return calendar
    }

    static func isoDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = dateCalendar
        formatter.timeZone = dateTimeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func formattedDate(_ value: String, locale: Locale = .current) -> String {
        guard let date = date(value) else { return value }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = dateCalendar
        formatter.timeZone = dateTimeZone
        formatter.dateStyle = .medium
        return formatter.string(from: date)
    }

    /// True when any expiry date of the document falls within `expiringSoonMonths`.
    func expiresSoon(in fields: [CustomField], now: Date = Date()) -> Bool {
        guard let limit = Self.dateCalendar.date(byAdding: .month, value: expiringSoonMonths, to: now) else { return false }
        return expiryDates(in: fields).contains { $0.date < limit }
    }

    /// Every filled-in expiry date (`Field.expiry`), earliest first. Security Check uses the
    /// earliest one; the detail view can name which part (card, certificate, stay) ends.
    func expiryDates(in fields: [CustomField]) -> [(field: Field, date: Date)] {
        self.fields.filter(\.expiry).compactMap { field -> (field: Field, date: Date)? in
            guard let raw = value(field.key, in: fields), let date = Self.date(raw) else { return nil }
            return (field: field, date: date)
        }
        .sorted { $0.date < $1.date }
    }

    /// Template values put in canonical form (digits grouped as printed, letters upper-case).
    /// Unformatted fields and values the format does not recognise are left as typed.
    func normalizing(_ fields: [DraftCustomField]) -> [DraftCustomField] {
        fields.map { stored in
            guard let field = self.fields.first(where: { prefix + $0.key == LegacyNames.current(stored.name) }),
                  let value = stored.value, field.format != nil else { return stored }
            var copy = stored
            copy.value = field.normalized(value)
            return copy
        }
    }

    /// Warn-only messages by field key, for values that do not look like the document's format.
    func warnings(in fields: [CustomField]) -> [String: String] {
        var result: [String: String] = [:]
        for field in self.fields {
            if let value = value(field.key, in: fields), let message = field.warning(for: value) { result[field.key] = message }
        }
        return result
    }

    /// True for a stored template field that holds a national identification number.
    static func isNationalNumberField(_ name: String) -> Bool { nationalNumberFieldNames.contains(name) }

    /// Built once: search checks every custom field of every item against it.
    static let nationalNumberFieldNames: Set<String> = Set(allCases.flatMap { template in
        template.fields.filter(\.nationalNumber).flatMap { [template.prefix + $0.key, LegacyNames.field(template.prefix + $0.key)] }
    })
    /// Fields shown by the template section instead of the custom field list.
    func hides(_ name: String, configuration: FieldIntegrationSettings) -> Bool {
        (self == .certificate && name.hasPrefix(CertificateFile.partPrefix)) || configuration.readNames(.itemType).contains(name) || fields.contains { prefix + $0.key == LegacyNames.current(name) }
    }
}

/// Names of the custom fields VaultPass keeps its own data in ("vaultpass:priority"), as people
/// should read them. The stored name is an implementation detail and is never shown.
nonisolated enum InternalFieldName {
    static func isInternal(_ name: String) -> Bool { LegacyNames.current(name).hasPrefix("vaultpass:") }

    /// Any other name is returned unchanged.
    static func label(_ name: String, configuration: FieldIntegrationSettings) -> String {
        guard isInternal(name) else { return name }
        if let feature = FieldIntegrationSettings.Feature.allCases.first(where: { configuration.ownedNames($0).contains(name) }) {
            return feature.title
        }
        let current = LegacyNames.current(name)
        for template in ItemTemplate.allCases {
            if let field = template.fields.first(where: { template.prefix + $0.key == current }) { return field.label }
        }
        // A field of a newer version: its own words, without the prefix.
        let words = current.dropFirst("vaultpass:".count).split { "-_.: ".contains($0) }
        return words.isEmpty ? "VaultPass Field" : words.map(\.capitalized).joined(separator: " ")
    }
}

nonisolated extension VaultItem {
    func template(configuration: FieldIntegrationSettings) -> ItemTemplate? {
        if isCertificate { return .certificate }
        guard let template = ItemTemplate.parse(metadataFields, configuration: configuration) else { return nil }
        switch content {
        case .identity: return template.isIdentity ? template : nil
        case .secureNote: return template.isIdentity ? nil : template
        default: return nil
        }
    }
    func richSubtitle(configuration: FieldIntegrationSettings) -> String? {
        if let template = template(configuration: configuration) {
            if template == .bankAccount {
                return [template.value("bankName", in: metadataFields) ?? "Bank", template.value("accountNumber", in: metadataFields).map { "••" + $0.suffix(4) }].compactMap { $0 }.joined(separator: " · ")
            }
            if template == .certificate { return template.value("format", in: metadataFields) }
            if template == .apiCredential { return "API · " + (template.value("hostname", in: metadataFields) ?? "") }
            if template == .router { return template.value("ssid", in: metadataFields) }
            if template == .softwareLicense { return template.value("version", in: metadataFields) }
            guard case .identity(let identity) = content else { return nil }
            return documentSubtitle(template, identity: identity)
        }
        guard case .identity(let identity) = content else { return nil }
        return [identity.email, identity.company].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Passport and licence numbers show only their last four characters. National numbers
    /// (and documents that are themselves a national ID) show no number at all.
    private func documentSubtitle(_ template: ItemTemplate, identity: IdentityContent) -> String? {
        let fields = metadataFields
        let number: String?
        switch template.documentNumberStorage {
        case .passportNumber: number = identity.passportNumber
        case .licenseNumber: number = identity.licenseNumber
        default: number = nil
        }
        let context: String?
        switch template {
        case .idCard, .driversLicense: context = template.value("issuingCountry", in: fields).map { CountryRegion.display($0).name }
        case .jpResidenceCard: context = template.value("statusOfResidence", in: fields)
        default: context = nil
        }
        let expiry = template.expiryDates(in: fields).first.map { ItemTemplate.isoDate($0.date) }
        let parts = [number.flatMap { $0.isEmpty ? nil : "••••" + $0.suffix(4) }, context, expiry]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

nonisolated extension IdentityContent {
    /// The address in its country's order (`PostalAddress`), with a stored country code shown
    /// as the country's name.
    var formattedAddress: String { postalAddress.formatted() }
}

nonisolated extension DraftVaultItem {
    /// Factory for new-item menu integrations; wire cipher types remain 4 and 2.
    static func blank(template: ItemTemplate, configuration: FieldIntegrationSettings) -> DraftVaultItem {
        var draft = blank(type: template.isIdentity ? .identity : .secureNote)
        let fields = template.serialize([:], configuration: configuration).map(DraftCustomField.init)
        switch draft.content {
        case .identity(var identity):
            identity.customFields = fields
            draft.content = .identity(identity)
        case .secureNote(var note):
            note.customFields = fields
            draft.content = .secureNote(note)
        default: break
        }
        return draft
    }
}

nonisolated extension ItemTemplate {
    static func formattedIBAN(_ value: String) -> String {
        let chars = Array(value.filter { !$0.isWhitespace }.uppercased())
        return stride(from: 0, to: chars.count, by: 4).map { String(chars[$0..<min($0 + 4, chars.count)]) }.joined(separator: " ")
    }

    static func isValidIBAN(_ value: String) -> Bool {
        let bytes = Array(value.filter { !$0.isWhitespace }.uppercased().utf8)
        guard (15...34).contains(bytes.count), bytes.prefix(2).allSatisfy({ (65...90).contains($0) }),
              bytes[2...3].allSatisfy({ (48...57).contains($0) }) else { return false }
        var remainder = 0
        for byte in bytes.dropFirst(4) + bytes.prefix(4) {
            switch byte {
            case 48...57: remainder = (remainder * 10 + Int(byte - 48)) % 97
            case 65...90: remainder = (remainder * 100 + Int(byte - 55)) % 97
            default: return false
            }
        }
        return remainder == 1
    }

    static func wifiPayload(ssid: String, password: String, security: String, hidden: Bool) -> String {
        func escape(_ value: String) -> String {
            value.reduce(into: "") { result, character in
                if "\\;,:\"".contains(character) { result.append("\\") }
                result.append(character)
            }
        }
        let type: String
        switch security.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "NONE", "OPEN", "NOPASS", "": type = "nopass"
        case "WEP": type = "WEP"
        case "WPA3", "SAE": type = "SAE"
        default: type = "WPA"
        }
        return "WIFI:T:\(type);S:\(escape(ssid));P:\(type == "nopass" ? "" : escape(password));\(hidden ? "H:true;" : "");"
    }
}

/// Canonical forms and warn-only checks for identity-document numbers.
///
/// Nothing here ever blocks saving: printed cards have variants and errata, and a person must
/// always be able to store exactly what is on their card. Values are converted from
/// full-width (common with Japanese input methods) before checking.
nonisolated enum DocumentNumberFormat: String, Equatable, Hashable, Sendable, CaseIterable {
    case passportNumber
    /// One line of a passport's machine-readable zone (ICAO Doc 9303 TD3, 44 characters).
    case mrzLine
    /// The 7-digit second half of a Korean resident registration number.
    case krPersonalNumberPart
    /// Japan's 12-digit Individual Number (マイナンバー).
    case myNumber
    /// Japan residence card number: 2 letters, 8 digits, 2 letters.
    case jpResidenceCard
    /// Japan driver's licence number: 12 digits.
    case jpDriversLicense
    /// Korea driver's licence: `11-22-333333-44`, or the older `서울-22-333333-44` form.
    case krDriversLicense
    /// Korea resident registration number `YYMMDD-NNNNNNN`.
    case krResidentNumber

    /// Korean licence region names used before numeric region codes (2016 onwards).
    static let krLicenseRegions: Set<String> = [
        "서울", "부산", "경기", "강원", "충북", "충남", "전북", "전남", "경북", "경남", "제주",
        "대구", "인천", "광주", "대전", "울산", "경기북부", "경기남부", "세종", "전북특별자치도", "강원특별자치도",
    ]

    /// Folds full-width characters and removes only spaces and hyphens, the separators
    /// printed or typed in these numbers. A value with any other character is returned exactly
    /// as typed, so `warning(for:)` flags it instead of a cleaned-up copy passing.
    func normalized(_ value: String) -> String {
        let text = Self.halfWidth(value).trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = String(text.filter { !$0.isWhitespace && $0 != "-" })
        let allDigits = !compact.isEmpty && compact.allSatisfy(\.isASCIIDigit)
        switch self {
        case .passportNumber, .jpResidenceCard:
            return compact.uppercased()
        case .mrzLine:
            return String(text.filter { !$0.isWhitespace }).uppercased()
        case .krPersonalNumberPart, .myNumber, .jpDriversLicense:
            return allDigits ? compact : value
        case .krResidentNumber:
            return allDigits && compact.count == 13 ? String(compact.prefix(6)) + "-" + String(compact.suffix(7)) : value
        case .krDriversLicense:
            if allDigits, compact.count == 12 {
                let d = Array(compact)
                return String(d[0..<2]) + "-" + String(d[2..<4]) + "-" + String(d[4..<10]) + "-" + String(d[10..<12])
            }
            let region = String(compact.prefix { !$0.isASCII })
            let rest = compact.dropFirst(region.count)
            if Self.krLicenseRegions.contains(region), rest.count == 10, rest.allSatisfy(\.isASCIIDigit) {
                let d = Array(rest)
                return region + "-" + String(d[0..<2]) + "-" + String(d[2..<8]) + "-" + String(d[8..<10])
            }
            return value
        }
    }

    func warning(for value: String) -> String? {
        let text = normalized(value)
        guard !text.isEmpty else { return nil }
        switch self {
        case .passportNumber:
            guard (5...12).contains(text.count), text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
                return "Passport numbers are usually 6 to 9 letters and digits."
            }
        case .mrzLine:
            guard text.count == 44, text.allSatisfy({ $0 == "<" || ($0.isASCII && ($0.isUppercase || $0.isNumber)) }) else {
                return "Each machine-readable line has 44 characters: capital letters, digits and <."
            }
            if !text.hasPrefix("P"), !Self.mrzLine2ChecksPass(Array(text)) {
                return "The check digits in this line don't match. Look for a mistyped character."
            }
        case .krPersonalNumberPart:
            if text.count != 7 || !text.allSatisfy(\.isASCIIDigit) { return "This part has 7 digits." }
        case .myNumber:
            guard text.count == 12, text.allSatisfy(\.isASCIIDigit) else { return "The Individual Number has 12 digits." }
            if !Self.myNumberCheckDigitPasses(text) { return "The last digit doesn't match. Look for a mistyped digit." }
        case .jpResidenceCard:
            let c = Array(text)
            guard c.count == 12, c[0..<2].allSatisfy(\.isASCIIUppercaseLetter), c[2..<10].allSatisfy(\.isASCIIDigit),
                  c[10..<12].allSatisfy(\.isASCIIUppercaseLetter) else {
                return "Residence card numbers have 2 letters, 8 digits and 2 letters, like AB12345678CD."
            }
        case .jpDriversLicense:
            if text.count != 12 || !text.allSatisfy(\.isASCIIDigit) { return "Licence numbers have 12 digits." }
        case .krDriversLicense:
            let parts = text.split(separator: "-").map(String.init)
            let lengths = parts.map(\.count)
            let numeric = parts.count == 4 && lengths == [2, 2, 6, 2] && parts.allSatisfy { $0.allSatisfy(\.isASCIIDigit) }
            let regional = parts.count == 4 && Self.krLicenseRegions.contains(parts[0]) && Array(lengths.dropFirst()) == [2, 6, 2]
                && parts.dropFirst().allSatisfy { $0.allSatisfy(\.isASCIIDigit) }
            if !numeric && !regional { return "Licence numbers look like 11-22-333333-44 or 서울-22-333333-44." }
        case .krResidentNumber:
            // Only the shape and the birth date are checked. The final check digit is NOT
            // validated: numbers issued from October 2020 no longer follow it, so a correct
            // number would be flagged.
            let characters = Array(text)
            guard characters.count == 14, characters[6] == "-",
                  characters.enumerated().allSatisfy({ $0.offset == 6 || $0.element.isASCIIDigit }) else {
                return "Resident registration numbers have 13 digits (6-7)."
            }
            let digits = characters.filter(\.isASCIIDigit)
            let month = Int(String(digits[2...3])) ?? 0, day = Int(String(digits[4...5])) ?? 0
            if !(1...12).contains(month) || !(1...31).contains(day) {
                return "The first 6 digits should be a birth date (YYMMDD)."
            }
        }
        return nil
    }

    private static func halfWidth(_ value: String) -> String {
        value.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? value
    }

    /// Check digit of the Individual Number (行政手続における特定の個人を識別するための番号の
    /// 利用等に関する法律施行令 第8条): weights 2–7 then 2–6 from the right, mod 11.
    static func myNumberCheckDigitPasses(_ number: String) -> Bool {
        let digits = number.compactMap(\.wholeNumberValue)
        guard digits.count == 12 else { return false }
        var sum = 0
        for n in 1...11 {
            let p = digits[11 - n]
            let q = n <= 6 ? n + 1 : n - 5
            sum += p * q
        }
        let remainder = sum % 11
        return digits[11] == (remainder <= 1 ? 0 : 11 - remainder)
    }

    /// ICAO Doc 9303 Part 3 §4.9 check digit: weights 7-3-1, `<` = 0, A–Z = 10–35.
    static func mrzCheckDigit(_ characters: ArraySlice<Character>) -> Int? {
        let weights = [7, 3, 1]
        var sum = 0
        for (index, character) in characters.enumerated() {
            let value: Int
            if character == "<" { value = 0 }
            else if let digit = character.wholeNumberValue, character.isASCII { value = digit }
            else if character.isASCIIUppercaseLetter, let ascii = character.asciiValue { value = Int(ascii) - 55 }
            else { return nil }
            sum += value * weights[index % 3]
        }
        return sum % 10
    }

    /// TD3 line 2: document number, birth date, expiry and the composite check (Part 4 §4.2.2).
    static func mrzLine2ChecksPass(_ line: [Character]) -> Bool {
        guard line.count == 44 else { return false }
        func check(_ range: Range<Int>, _ at: Int) -> Bool {
            guard let expected = line[at].wholeNumberValue ?? (line[at] == "<" ? 0 : nil),
                  let actual = mrzCheckDigit(line[range]) else { return false }
            return expected == actual
        }
        let composite = line[0..<10] + line[13..<20] + line[21..<43]
        guard let compositeExpected = line[43].wholeNumberValue ?? (line[43] == "<" ? 0 : nil),
              let compositeActual = mrzCheckDigit(ArraySlice(composite)) else { return false }
        return check(0..<9, 9) && check(13..<19, 19) && check(21..<27, 27) && compositeExpected == compositeActual
    }
}

nonisolated fileprivate extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
    var isASCIIUppercaseLetter: Bool { isASCII && isUppercase }
}
