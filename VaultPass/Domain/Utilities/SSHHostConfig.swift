import Foundation

/// The `ssh_config(5)` settings that connect one SSH key to a host.
///
/// Stored as ordinary text custom fields of the SSH key item, so every Bitwarden client can read
/// and edit them.
///
/// - Security goal: values can come from a shared item or an imported file, so nothing in them may
///   add a directive (`ProxyCommand` and `LocalCommand` run programs). `rendered` refuses
///   line breaks, control characters, quotes and backslashes instead of escaping them, because
///   ssh_config has no escape syntax that all OpenSSH versions agree on.
nonisolated struct SSHHostConfig: Equatable, Sendable {
    nonisolated enum Field: String, CaseIterable, Sendable {
        case host = "SSH Host"
        case hostName = "SSH HostName"
        case user = "SSH User"
        case port = "SSH Port"
        case identityFile = "SSH IdentityFile"

        var keyword: String { String(rawValue.dropFirst("SSH ".count)) }
    }

    private(set) var values: [Field: String] = [:]

    init(_ values: [Field: String] = [:]) {
        for (field, value) in values { self[field] = value }
    }

    subscript(field: Field) -> String {
        get { values[field] ?? "" }
        set {
            values[field] = newValue.isEmpty ? nil : newValue
        }
    }

    /// Without the spaces around values. The stored text keeps them, so an editor bound to it
    /// can type the space between two host patterns.
    var trimmed: SSHHostConfig { SSHHostConfig(values.mapValues { $0.trimmingCharacters(in: .whitespaces) }) }

    var isEmpty: Bool { trimmed.values.isEmpty }

    // MARK: - Custom fields

    /// The first text field with the name is the one read; other copies stay ordinary fields. A
    /// field whose kind is stored hidden (a password, say) is a secret: it is never read, so the
    /// Host entry cannot show or save it past the item's re-prompt.
    static func index(of field: Field, in fields: [CustomField]) -> Int? {
        index(of: field, in: fields, concealed: concealed(fields))
    }

    static func indices(in fields: [CustomField]) -> Set<Int> {
        let concealed = concealed(fields)
        return Set(Field.allCases.compactMap { index(of: $0, in: fields, concealed: concealed) })
    }

    init(customFields: [CustomField]) {
        let concealed = Self.concealed(customFields)
        for field in Field.allCases {
            if let index = Self.index(of: field, in: customFields, concealed: concealed) {
                self[field] = customFields[index].value ?? ""
            }
        }
    }

    private static func index(of field: Field, in fields: [CustomField], concealed: Set<Int>) -> Int? {
        fields.indices.first { !concealed.contains($0) && fields[$0].name == field.rawValue && fields[$0].type == .text }
    }

    private static func concealed(_ fields: [CustomField]) -> Set<Int> {
        let drafts = fields.enumerated().map { DraftCustomField($0.element, sourceIndex: $0.offset) }
        return Set(CustomFieldSectionDraft(drafts).entries.compactMap {
            $0.field.kind?.storageType == .hidden ? $0.field.sourceIndex : nil
        })
    }

    // MARK: - Validation

    /// Why a value cannot be written to an SSH config file; nil when it can (or is empty).
    static func problem(_ field: Field, _ value: String) -> String? {
        guard !value.isEmpty else { return nil }
        let refused = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "\"'\\"))
        guard value.rangeOfCharacter(from: refused) == nil else {
            return "\(field.keyword) cannot contain quotes, backslashes or line breaks."
        }
        guard !value.hasPrefix("-") else { return "\(field.keyword) cannot start with a hyphen." }
        switch field {
        case .host where value.contains("#"):
            return "Host cannot contain #."
        case .hostName where value.contains(where: \.isWhitespace), .user where value.contains(where: \.isWhitespace):
            return "\(field.keyword) cannot contain spaces."
        case .port:
            guard value.allSatisfy({ $0.isASCII && $0.isNumber }), let port = Int(value), (1...65535).contains(port) else {
                return "Port must be a number from 1 to 65535."
            }
        default: break
        }
        return nil
    }

    var problems: [String] { 
        let config = trimmed
        return Field.allCases.compactMap { Self.problem($0, config[$0]) }
    }

    // MARK: - Writing

    /// A `Host` block, or nil without a host or with a value that is not safe to write.
    /// `IdentitiesOnly` makes ssh offer this key rather than every key in the agent.
    func rendered(defaultIdentityFile: String) -> String? {
        var config = trimmed
        if config[.host].isEmpty { config[.host] = config[.hostName] }
        if config[.identityFile].isEmpty { config[.identityFile] = defaultIdentityFile }
        guard !config[.host].isEmpty, config.problems.isEmpty else { return nil }
        var lines = ["Host " + config[.host]]
        for field in Field.allCases where field != .host && !config[field].isEmpty {
            let value = config[field]
            let quoted = value.contains(where: { $0.isWhitespace || $0 == "#" }) ? "\"\(value)\"" : value
            lines.append("    \(field.keyword) \(quoted)")
        }
        lines.append("    IdentitiesOnly yes")
        return lines.joined(separator: "\n") + "\n"
    }

    /// The item's name as a file name ssh and a shell accept without quoting.
    static func fileName(for itemName: String) -> String {
        let mapped = itemName.lowercased().map { character -> Character in
            character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == ".") ? character : "-"
        }
        let name = String(mapped).split(separator: "-").joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        return name.isEmpty ? "id_vaultpass" : String(name.prefix(64))
    }

    // MARK: - Reading

    /// Host blocks in file order. As in ssh, the first value of a keyword wins. `Match` blocks,
    /// `Include` and other keywords are skipped; nothing in the file is run or followed.
    static func parse(_ text: String) -> [SSHHostConfig] {
        var result: [SSHHostConfig] = []
        var current: SSHHostConfig?
        func finish() { if let current { result.append(current) } }
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let end = line.firstIndex(where: { $0.isWhitespace || $0 == "=" }) else { continue }
            let keyword = line[..<end].lowercased()
            var value = line[end...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("=") { value = value.dropFirst().trimmingCharacters(in: .whitespaces) }
            value = unquoted(value)
            if keyword == "host" {
                finish()
                current = SSHHostConfig([.host: value])
            } else if keyword == "match" {
                finish()
                current = nil
            } else if let field = Field.allCases.first(where: { $0.keyword.lowercased() == keyword }),
                      current?[field].isEmpty == true {
                current?[field] = value
            }
        }
        finish()
        return result.filter { !$0[.host].isEmpty && $0.problems.isEmpty }
    }

    /// Drops a trailing comment and the quotes around one argument.
    private static func unquoted(_ value: String) -> String {
        if value.hasPrefix("\""), let close = value.dropFirst().firstIndex(of: "\"") {
            let rest = value[value.index(after: close)...].trimmingCharacters(in: .whitespaces)
            // Several quoted arguments stay as written; `problem` then refuses them.
            return rest.isEmpty || rest.hasPrefix("#") ? String(value.dropFirst().prefix(upTo: close)) : value
        }
        guard let comment = value.range(of: " #") else { return value }
        return value[..<comment.lowerBound].trimmingCharacters(in: .whitespaces)
    }
}

nonisolated extension Array where Element == DraftCustomField {
    /// The SSH settings among an item's custom fields. Writing changes only the fields that differ
    /// and removes the ones that were emptied.
    var sshHostConfig: SSHHostConfig {
        get { SSHHostConfig(customFields: map(\.customField)) }
        set {
            for field in SSHHostConfig.Field.allCases {
                let value = newValue[field]
                if let index = SSHHostConfig.index(of: field, in: map(\.customField)) {
                    if value.isEmpty { remove(at: index) } else if self[index].value != value { self[index].value = value }
                } else if !value.isEmpty {
                    append(DraftCustomField(CustomField(name: field.rawValue, value: value, type: .text, linkedId: nil)))
                }
            }
        }
    }
}
