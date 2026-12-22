import SwiftUI

// MARK: - Setup key and website rules

/// Inline check of a login's setup key, shared by the form and the Save rule.
nonisolated enum SetupKeyValidation {
    static let message = "Enter a valid Base32 secret or otpauth://totp URI."

    /// Nil when the key is empty or parses; otherwise what to tell the user.
    static func error(_ seed: String?) -> String? {
        guard let seed, !seed.isEmpty else { return nil }
        do {
            _ = try TOTPSeedParser.parse(seed)
            return nil
        } catch {
            // Surfaced as the message above; the parser's detail could quote the key.
            return message
        }
    }
}

/// "Add Website" starts a row with "https://". A row left at just that is an empty row: it is
/// not flagged as invalid, does not block Save, and is dropped like any empty row on save.
nonisolated enum LoginURIPrefill {
    static let scheme = "https://"

    static func isUntouched(_ uri: String) -> Bool {
        uri.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == scheme
    }

    /// The draft with untouched prefixes blanked, so the save path drops them.
    static func cleaned(_ item: DraftVaultItem) -> DraftVaultItem {
        guard case .login(var login) = item.content,
              login.uris.contains(where: { isUntouched($0.uri) }) else { return item }
        for index in login.uris.indices where isUntouched(login.uris[index].uri) {
            login.uris[index].uri = ""
        }
        var cleaned = item
        cleaned.content = .login(login)
        return cleaned
    }
}

// MARK: - LoginPreference

/// "Prefer on this site": the login's ranking priority (Settings > Custom Fields > Priority),
/// stored as an ordinary text field so other Bitwarden clients keep it. Read like
/// `LoginMatchRanking.priority`: the first whole number under the configured, earlier or
/// default name. On writes `1` (a positive number set by hand is kept); off removes every
/// text priority field, so no fallback name can keep the login preferred.
enum LoginPreference {
    static let help = "Suggest this login first when several logins match the same website."

    static func priority(_ fields: [DraftCustomField], configuration: FieldIntegrationSettings) -> Int {
        for name in configuration.readNames(.priority) {
            if let value = fields.lazy.filter({ $0.name == name && $0.type == .text })
                .compactMap({ $0.value.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }).first {
                return value
            }
        }
        return 0
    }

    /// The field "Prefer on this site" stands for, so the form does not show it a second time
    /// under Custom Fields. A number set by hand (10, -5) says more than the switch can: that
    /// field stays visible, as "Login Priority".
    static func managedIndex(_ fields: [DraftCustomField], configuration: FieldIntegrationSettings) -> Int? {
        guard configuration.priority.isEnabled,
              let found = LoginMatchRanking.priorityField(in: fields.map(\.customField),
                                                          fieldNames: configuration.readNames(.priority)),
              found.priority == 1 else { return nil }
        return found.index
    }

    static func isPreferred(_ fields: [DraftCustomField], configuration: FieldIntegrationSettings) -> Bool {
        priority(fields, configuration: configuration) > 0
    }

    static func setPreferred(_ preferred: Bool, in fields: inout [DraftCustomField],
                             configuration: FieldIntegrationSettings) {
        guard preferred != isPreferred(fields, configuration: configuration) else { return }
        if preferred {
            // Writes the field ranking reads first, moving it to the configured name.
            ItemMetadata.set(configuration.priority.fieldName, value: "1", in: &fields, configuration: configuration)
        } else {
            // Off wins: any alias left holding a positive number would be read next.
            let names = Set(configuration.ownedNames(.priority))
            fields.removeAll { $0.type == .text && names.contains($0.name) }
        }
    }

    /// Nil when the priority feature is switched off: the control is not shown.
    static func binding(for fields: Binding<[DraftCustomField]>,
                        configuration: FieldIntegrationSettings) -> Binding<Bool>? {
        guard configuration.priority.isEnabled else { return nil }
        return Binding(get: { isPreferred(fields.wrappedValue, configuration: configuration) },
                       set: { setPreferred($0, in: &fields.wrappedValue, configuration: configuration) })
    }
}
