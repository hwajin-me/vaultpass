import Foundation

/// RFC 4180 CSV records from UTF-8 bytes: quoted fields, doubled quotes, commas and line breaks
/// inside quotes, CRLF or LF line ends, a leading byte-order mark and blank lines.
///
/// Lenient where exporters are sloppy: a quote inside an unquoted field is kept as text. Works on
/// bytes because `"`, `,`, CR and LF never occur inside a multi-byte UTF-8 sequence.
nonisolated enum CSVRecordParser {
    nonisolated struct Record: Equatable {
        var fields: [String]
        /// The file line the record starts on (1-based), for messages.
        var line: Int
        /// The file ended inside a quoted value; the record holds the rest of the file.
        var unterminated = false
    }

    private static let quote = UInt8(ascii: "\"")
    private static let comma = UInt8(ascii: ",")
    private static let carriageReturn = UInt8(ascii: "\r")
    private static let lineFeed = UInt8(ascii: "\n")

    static func parse(_ input: [UInt8]) -> [Record] {
        var bytes = input[...]
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        var records: [Record] = []
        var fields: [String] = []
        var field: [UInt8] = []
        var inQuotes = false
        var quoted = false
        var hasContent = false
        var line = 1
        var recordLine = 1
        var index = bytes.startIndex

        func finishField() {
            fields.append(String(decoding: field, as: UTF8.self))
            field.removeAll(keepingCapacity: true)
            quoted = false
        }

        while index < bytes.endIndex {
            let byte = bytes[index]
            index += 1
            if inQuotes {
                if byte == quote {
                    if index < bytes.endIndex, bytes[index] == quote {
                        field.append(quote)
                        index += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    if byte == lineFeed || (byte == carriageReturn && !(index < bytes.endIndex && bytes[index] == lineFeed)) {
                        line += 1
                    }
                    field.append(byte)
                }
                continue
            }
            switch byte {
            case quote:
                hasContent = true
                if field.isEmpty && !quoted {
                    inQuotes = true
                    quoted = true
                } else {
                    field.append(byte)
                }
            case comma:
                hasContent = true
                finishField()
            case carriageReturn, lineFeed:
                if byte == carriageReturn, index < bytes.endIndex, bytes[index] == lineFeed { index += 1 }
                finishField()
                if hasContent { records.append(Record(fields: fields, line: recordLine)) }
                fields.removeAll()
                hasContent = false
                line += 1
                recordLine = line
            default:
                hasContent = true
                field.append(byte)
            }
        }
        if hasContent || inQuotes {
            finishField()
            records.append(Record(fields: fields, line: recordLine, unterminated: inQuotes))
        }
        // The field buffer held plaintext; clear it before it is released.
        field.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress, buffer.count > 0 { _ = memset_s(base, buffer.count, 0, buffer.count) }
        }
        return records
    }
}

/// Bitwarden CSV and browser password CSV files → VaultPass import batch.
///
/// Bitwarden's CSV (bitwarden/clients `BitwardenCsvImporter`): `folder, favorite, type, name,
/// notes, fields, reprompt, login_uri, login_username, login_password, login_totp`, types
/// `login` and `note`, custom fields as "name: value" lines split at the last ": ", website
/// addresses comma-separated. Browser exports: Chrome `name,url,username,password,note`, Safari
/// `Title,URL,Username,Password,Notes,OTPAuth`, Firefox `url,username,password,httpRealm,…`.
///
/// Every refused row is listed with its line number and the reason; the other rows still import.
/// Never writes files and never logs row contents.
nonisolated enum CSVVaultFileMapper {
    nonisolated enum Flavor: Equatable {
        case bitwarden, chrome, safari, firefox, generic

        var source: CredentialExchangeSource {
            // `Kind.onePasswordFile` is the file-import kind; `displayName` and `identifier` say which file.
            switch self {
            case .bitwarden: .init(kind: .onePasswordFile, displayName: "Bitwarden CSV file", identifier: "bitwarden-csv")
            case .chrome: .init(kind: .onePasswordFile, displayName: "Chrome passwords file", identifier: "csv-chrome")
            case .safari: .init(kind: .onePasswordFile, displayName: "Safari passwords file", identifier: "csv-safari")
            case .firefox: .init(kind: .onePasswordFile, displayName: "Firefox passwords file", identifier: "csv-firefox")
            case .generic: .init(kind: .onePasswordFile, displayName: "passwords file (CSV)", identifier: "csv")
            }
        }
    }

    private nonisolated struct Columns {
        let names: [String]
        func index(_ candidates: String...) -> Int? {
            for candidate in candidates { if let index = names.firstIndex(of: candidate) { return index } }
            return nil
        }
    }

    static func batch(data: Data) throws -> CredentialImportBatch {
        guard String(data: data, encoding: .utf8) != nil else { throw VaultFileImportError.unreadableFile }
        var bytes = [UInt8](data)
        defer {
            bytes.withUnsafeMutableBytes { buffer in
                if let base = buffer.baseAddress, buffer.count > 0 { _ = memset_s(base, buffer.count, 0, buffer.count) }
            }
        }
        var records = CSVRecordParser.parse(bytes)
        guard !records.isEmpty else { throw VaultFileImportError.unsupportedFormat }
        let header = records.removeFirst()
        guard !header.unterminated else { throw VaultFileImportError.malformedData }
        let columns = Columns(names: header.fields.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))).lowercased()
        })
        let headers = header.fields.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}")) }
        guard let flavor = flavor(columns) ?? (isPasswordFile(headers) ? .generic : nil) else { throw VaultFileImportError.unsupportedFormat }
        guard records.count <= CredentialExchangeLimits.maximumImportItems else {
            throw CredentialExchangeError.limitExceeded(CredentialExchangeLimits.maximumImportItems)
        }
        var batch = CredentialImportBatch(drafts: [], pending: [])
        batch.source = flavor.source
        let nameColumn = flavor == .bitwarden ? columns.index("name") : headers.firstIndex { Column.matching($0) == .name }
        for record in records {
            let name = nameColumn.flatMap { $0 < record.fields.count ? trimmed(record.fields[$0]) : nil }
            let label = "Line \(record.line)" + (name.map { ": \($0)" } ?? "")
            if record.unterminated {
                batch.pending.append(.init(title: label,
                    reason: "A quoted value is not closed, so this line and the rest of the file could not be read. Not imported"))
                continue
            }
            guard record.fields.count == columns.names.count else {
                batch.pending.append(.init(title: label,
                    reason: "Has \(record.fields.count) columns; the header has \(columns.names.count). Not imported"))
                continue
            }
            let row = Row(fields: record.fields, columns: columns)
            switch flavor == .bitwarden ? bitwardenRow(row) : browserRow(row, headers: headers) {
            case .success(let mapped):
                batch.origins[mapped.draft.id] = mapped.origin
                batch.drafts.append(mapped.draft)
            case .failure(let problem):
                batch.pending.append(.init(title: label, reason: problem.reason))
            }
        }
        return batch
    }

    /// A file with other headers than the known ones ("비밀번호", "Login URL"…) that still has logins.
    private static func isPasswordFile(_ headers: [String]) -> Bool {
        let found = Set(headers.compactMap(Column.matching))
        // Title and note alone are an export of secure notes.
        return found.contains(.password) || found.isSuperset(of: [.name, .notes]) || (found.contains(.url) && !found.isDisjoint(with: [.username, .email]))
    }

    private static func flavor(_ columns: Columns) -> Flavor? {
        let names = Set(columns.names)
        if names.contains("type"), names.contains("login_password") || names.contains("login_uri") { return .bitwarden }
        let hasSecret = columns.index("password", "login_password") != nil
        let hasUser = columns.index("username", "login_username", "user name", "login") != nil
        let hasSite = columns.index("url", "login_uri", "website", "uri") != nil
        guard hasSecret || (hasUser && hasSite) else { return nil }
        if names.contains("httprealm") || names.contains("formactionorigin") { return .firefox }
        if names.contains("otpauth") || (names.contains("title") && names.contains("url")) { return .safari }
        if names == ["name", "url", "username", "password", "note"] || names == ["name", "url", "username", "password"] {
            return .chrome
        }
        return .generic
    }

    // MARK: - Rows

    private nonisolated struct Row {
        let fields: [String]
        let columns: Columns
        func value(_ candidates: String...) -> String? {
            for candidate in candidates {
                if let index = columns.names.firstIndex(of: candidate), index < fields.count, let text = trimmed(fields[index]) {
                    return text
                }
            }
            return nil
        }
        /// Untrimmed, for secrets, usernames, notes and multi-line values: a username or password
        /// may begin or end with spaces, and trimming would change the credential itself.
        func raw(_ candidates: String...) -> String? {
            for candidate in candidates {
                if let index = columns.names.firstIndex(of: candidate), index < fields.count, !fields[index].isEmpty {
                    return fields[index]
                }
            }
            return nil
        }
    }

    private nonisolated enum RowProblem: Error {
        case unsupportedType(String)
        case nothingToImport

        var reason: String {
            switch self {
            case .unsupportedType(let type):
                "Bitwarden CSV files hold only logins and notes; type “\(type)” was not imported"
            case .nothingToImport: "Has nothing to import"
            }
        }
    }

    private static func bitwardenRow(_ row: Row) -> Result<MappedRow, RowProblem> {
        let type = row.value("type")?.lowercased() ?? "login"
        let name = row.value("name")
        let notes = row.raw("notes")
        let fields = customFields(row.raw("fields"))
        let reprompt = row.value("reprompt") == "1" ? 1 : 0
        let favorite = ["1", "true"].contains(row.value("favorite")?.lowercased() ?? "")
        let content: ItemContent
        switch type {
        case "login":
            let uris = (row.raw("login_uri") ?? "").split(whereSeparator: { $0 == "," || $0.isNewline })
                .compactMap { trimmed(String($0)) }.map { LoginURI(uri: $0, matchType: nil) }
            let username = row.raw("login_username")
            let password = row.raw("login_password")
            let totp = row.value("login_totp")
            guard name != nil || notes != nil || !fields.isEmpty || !uris.isEmpty || username != nil
                    || password != nil || totp != nil else { return .failure(.nothingToImport) }
            content = .login(LoginContent(username: username, password: password, uris: uris, totp: totp,
                                          notes: notes, customFields: fields))
        case "note":
            guard name != nil || notes != nil || !fields.isEmpty else { return .failure(.nothingToImport) }
            content = .secureNote(SecureNoteContent(notes: notes, customFields: fields))
        default:
            return .failure(.unsupportedType(type))
        }
        return .success(MappedRow(draft: draft(name: name ?? "Untitled", content: content, favorite: favorite, reprompt: reprompt),
                                  origin: CredentialImportOrigin(folderPath: row.value("folder").map { String($0.prefix(256)) })))
    }

    /// What a column of another app's file means, by header without spaces and punctuation.
    private nonisolated enum Column: CaseIterable {
        case name, url, username, password, notes, totp, folder, tags, favorite, archived, email
        case cardholder, cardNumber, cardCode, cardExpiry
        /// Bookkeeping of the exporting app that says nothing about the login.
        case ignored

        var headers: Set<String> {
            switch self {
            case .name: ["name", "title", "itemname", "account", "이름", "제목", "タイトル", "名前"]
            case .url: ["url", "loginuri", "website", "uri", "loginurl", "websiteurl", "webaddress", "urls", "웹사이트", "주소", "サイト"]
            case .username: ["username", "loginusername", "loginname", "login", "user", "userid", "사용자이름", "아이디", "ユーザー名"]
            case .password: ["password", "loginpassword", "pwd", "비밀번호", "암호", "パスワード"]
            case .notes: ["note", "notes", "comments", "comment", "extra", "메모", "メモ"]
            case .totp: ["otpauth", "totp", "logintotp", "otp", "otpsecret", "otpurl", "onetimepassword", "twofactorsecret", "authenticatorkey"]
            case .folder: ["folder", "group", "grouping", "category", "vault", "폴더"]
            case .tags: ["tags", "tag", "태그"]
            case .favorite: ["favorite", "favourite", "fav", "즐겨찾기"]
            case .archived: ["archived"]
            case .email: ["email", "emailaddress", "이메일"]
            case .cardholder: ["cardholdername"]
            case .cardNumber: ["cardnumber"]
            case .cardCode: ["cvc", "cvv"]
            case .cardExpiry: ["expirydate"]
            case .ignored: ["type", "guid", "id", "uuid", "timecreated", "timelastused", "timepasswordchanged", "createtime", "modifytime",
                            "created", "modified", "lastmodified", "lastupdated", "icon", "formactionorigin", "passwordstrength"]
            }
        }

        var isSecret: Bool { [.password, .totp, .cardNumber, .cardCode].contains(self) }

        static func normalized(_ header: String) -> String { String(header.lowercased().filter { $0.isLetter || $0.isNumber }) }

        static func matching(_ header: String) -> Self? {
            let key = normalized(header)
            return allCases.first { $0.headers.contains(key) }
        }
    }

    /// A browser's or another password manager's row. Columns are recognised by their header; one
    /// that is not becomes a custom field under its header, so no value is dropped.
    private static func browserRow(_ row: Row, headers: [String]) -> Result<MappedRow, RowProblem> {
        var values: [Column: String] = [:]
        var extra: [CustomField] = []
        for (index, header) in headers.enumerated() where index < row.fields.count {
            // Untrimmed: a password may begin or end with spaces.
            let value = row.fields[index]
            // KeePass 2 calls the title "Account"; beside a real title it is something else.
            let isOtherAccount = Column.normalized(header) == "account" && headers.contains { $0 != header && Column.matching($0) == .name }
            let column = isOtherAccount ? nil : Column.matching(header)
            // Spaces alone are a value only where the text is used exactly as written.
            guard column == .username || column == .password ? !value.isEmpty : trimmed(value) != nil, column != .ignored else { continue }
            // A second column of one meaning ("username2", or both "url" and "website") is kept too.
            if let column, values[column] == nil { values[column] = value; continue }
            let name = trimmed(header) ?? "Column \(index + 1)"
            extra.append(CustomField(name: name, value: value, type: isSecret(header) || column?.isSecret == true ? .hidden : .text, linkedId: nil))
        }
        func text(_ column: Column) -> String? { values[column].flatMap(trimmed) }
        func keep(_ column: Column, _ name: String, _ type: CustomFieldType = .text) {
            if let value = values[column] { extra.append(CustomField(name: name, value: value, type: type, linkedId: nil)) }
        }
        let isOn = { (value: String?) in ["1", "true", "yes"].contains(value?.lowercased() ?? "") }
        var username = values[.username]
        if username == nil { username = text(.email) } else if text(.email) != trimmed(username ?? "") { keep(.email, "Email") }
        // LastPass writes this address for a secure note.
        let isNote = text(.url) == "http://sn"
        let uris = isNote ? [] : addresses(text(.url))
        let content: ItemContent
        let hasLogin = username != nil || values[.password] != nil || !uris.isEmpty || text(.totp) != nil
        if text(.cardNumber) != nil, values[.password] == nil {
            let expiry = text(.cardExpiry).flatMap(OnePasswordExportMapper.monthYear)
            if expiry == nil { keep(.cardExpiry, "Expires") }
            if let username { extra.append(CustomField(name: "Username", value: username, type: .text, linkedId: nil)) }
            for uri in uris { extra.append(CustomField(name: "Website", value: uri.uri, type: .text, linkedId: nil)) }
            if let code = text(.totp) { extra.append(CustomField(name: "Verification code", value: code, type: .hidden, linkedId: nil)) }
            content = .card(CardContent(cardholderName: text(.cardholder), brand: nil, number: text(.cardNumber), expMonth: expiry?.month,
                                        expYear: expiry?.year, code: text(.cardCode), notes: values[.notes], customFields: extra))
        } else {
            keep(.cardholder, "Cardholder name"); keep(.cardNumber, "Card number", .hidden)
            keep(.cardCode, "Security code", .hidden); keep(.cardExpiry, "Expires")
            guard hasLogin || values[.notes] != nil || !extra.isEmpty else { return .failure(.nothingToImport) }
            content = !hasLogin
                ? .secureNote(SecureNoteContent(notes: values[.notes], customFields: extra))
                : .login(LoginContent(username: username, password: values[.password], uris: uris, totp: text(.totp),
                                      notes: values[.notes], customFields: extra))
        }
        let name = text(.name) ?? uris.first.flatMap { host($0.uri) } ?? username.flatMap(trimmed) ?? "Untitled"
        let tags = (text(.tags) ?? "").split(whereSeparator: { $0 == "," || $0 == ";" }).compactMap { trimmed(String($0)) }
        // LastPass and KeePass nest groups with a backslash, Bitwarden folders with a slash.
        let folder = text(.folder)?.replacingOccurrences(of: "\\", with: "/")
        return .success(MappedRow(draft: draft(name: name, content: content, favorite: isOn(text(.favorite)), reprompt: 0),
            origin: CredentialImportOrigin(folderPath: folder.map { String($0.prefix(256)) }, tags: tags, isArchived: isOn(text(.archived)))))
    }

    private nonisolated struct MappedRow {
        let draft: DraftVaultItem
        let origin: CredentialImportOrigin
    }

    /// One address, or a list when every part is an address of its own: a comma may also be part of one.
    private static func addresses(_ text: String?) -> [LoginURI] {
        guard let text else { return [] }
        let parts = text.split(whereSeparator: { $0 == "," || $0.isNewline }).compactMap { trimmed(String($0)) }
        let list = parts.count > 1 && parts.allSatisfy { $0.contains("://") } ? parts : [text]
        return list.map { LoginURI(uri: $0, matchType: nil) }
    }

    private static func isSecret(_ header: String) -> Bool {
        let key = Column.normalized(header)
        return ["password", "pwd", "secret", "pin", "cvc", "cvv", "ssn", "privatekey", "token", "apikey", "recovery", "otp", "2fa", "seed", "cardnumber", "비밀번호", "암호"].contains { key.contains($0) }
    }

    /// Bitwarden writes one "name: value" per line and splits at the last ": " when reading.
    /// A line without ": " is kept as a field name with no value rather than dropped.
    private static func customFields(_ text: String?) -> [CustomField] {
        guard let text else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let separator = line.range(of: ": ", options: .backwards) else {
                let name = String(line).trimmingCharacters(in: .whitespaces)
                return name.isEmpty ? nil : CustomField(name: name, value: nil, type: .text, linkedId: nil)
            }
            return CustomField(name: String(line[..<separator.lowerBound]), value: String(line[separator.upperBound...]),
                               type: .text, linkedId: nil)
        }
    }

    private static func draft(name: String, content: ItemContent, favorite: Bool, reprompt: Int) -> DraftVaultItem {
        let now = Date()
        return DraftVaultItem(VaultItem(id: UUID().uuidString, name: name, isFavorite: favorite, isDeleted: false,
                                        creationDate: now, revisionDate: now, content: content, reprompt: reprompt))
    }

    /// Names an item that has no title column (Firefox): the website's host without "www.".
    private static func host(_ url: String) -> String? {
        guard let host = URLComponents(string: url.contains("://") ? url : "https://" + url)?.host, !host.isEmpty else {
            return nil
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

nonisolated private func trimmed(_ text: String) -> String? {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
}
