import Foundation

/// One value in which a received item differs from the VaultPass item it may overwrite.
nonisolated struct CredentialImportField: Identifiable, Equatable, Sendable {
    nonisolated enum Key: Hashable, Sendable {
        case name
        /// A fixed field of the item's kind, for example "password".
        case builtIn(String)
        /// By normalized address.
        case website(String, occurrence: Int = 0)
        /// By exact name and 0-based position among the comparable fields with that name.
        case custom(name: String, occurrence: Int)
        case links, attachments, passkeys, icon, tags
    }

    nonisolated enum Change: Equatable, Sendable {
        /// VaultPass has no value.
        case added
        /// Both have a value and they differ.
        case changed
        /// Only VaultPass has a value; choosing this field removes it.
        case removed
    }

    let key: Key
    let label: String
    let current: String?
    let received: String?
    let isSecret: Bool
    var id: Key { key }

    var change: Change { current == nil ? .added : received == nil ? .removed : .changed }
}

/// The fields of one entry to write, as chosen in the preview.
nonisolated struct CredentialImportFieldChoice: Equatable, Sendable {
    var keys: Set<CredentialImportField.Key>
    /// False when a difference was left alone. The item then does not count as a copy of the source
    /// item: the next import must not take it for one and overwrite what was kept here.
    var isComplete: Bool
}

/// Compares a received item with an existing one field by field and writes only chosen fields.
/// Pure functions: the preview and the import use the same ones, so what is shown is what happens.
///
/// Never offered as a difference, and never touched: VaultPass's own data in the existing item (icon,
/// field sections, login priority, tags), its folder, organization, favorite and re-prompt.
nonisolated enum CredentialImportMerge {
    /// What the source item's links resolve to.
    struct Links: Equatable, Sendable {
        /// VaultPass IDs by source ID.
        var imported: [String: String] = [:]
        /// Source IDs this import creates.
        var new: Set<String> = []
    }

    static func differences(existing: VaultItem, entry: CredentialImportEntry, configuration: FieldIntegrationSettings,
                            links: Links) -> [CredentialImportField] {
        let mine = DraftVaultItem(existing), theirs = entry.draft
        var result: [CredentialImportField] = []
        func compare(_ key: CredentialImportField.Key, _ label: String, _ current: String?, _ received: String?, secret: Bool) {
            let current = filled(current), received = filled(received)
            guard current != received else { return }
            result.append(.init(key: key, label: label, current: current, received: received, isSecret: secret))
        }

        // A nameless source item says nothing about the name.
        if filled(theirs.name) != nil { compare(.name, "Name", mine.name, theirs.name, secret: false) }
        for slot in slots(mine.content) {
            let current = slot.read(mine.content), received = slot.read(theirs.content)
            if slot.id == "totp",
               CredentialImportIdentity.normalizedTOTP(current) == CredentialImportIdentity.normalizedTOTP(received) {
                continue
            }
            compare(.builtIn(slot.id), slot.label, current, received, secret: slot.isSecret)
        }
        result += websites(mine, theirs)
        result += customFields(mine, entry: entry, existing: existing, configuration: configuration)
        if let link = linkDifference(existing, origin: entry.origin, configuration: configuration, links: links) { result.append(link) }
        let existingTags = Set(ItemTags.tags(of: existing).map { $0.lowercased() })
        let missingTags = ItemTags.normalized(entry.origin.tags).filter { !existingTags.contains($0.lowercased()) }
        if !missingTags.isEmpty {
            result.append(.init(key: .tags, label: "Tags", current: nil,
                                received: missingTags.joined(separator: ", "), isSecret: false))
        }

        let files = CredentialImportAttachment.missing(entry.origin.attachments, from: existing.attachments)
        if !files.isEmpty {
            result.append(.init(key: .attachments, label: "Attached files", current: nil,
                                received: files.map(\.fileName).joined(separator: "\n"), isSecret: false))
        }
        // Only for an item without one: an icon chosen in VaultPass is never replaced.
        if entry.origin.icon != nil, !hasIcon(existing, configuration: configuration) {
            result.append(.init(key: .icon, label: "Custom icon", current: nil, received: "From the import", isSecret: false))
        }
        if entry.origin.passkeyCount > 0 {
            result.append(.init(key: .passkeys, label: "Passkeys", current: nil,
                                received: "\(entry.origin.passkeyCount) to add", isSecret: false))
        }
        return result
    }

    /// Everything a new item would contain, for its preview.
    static func contents(of entry: CredentialImportEntry) -> [CredentialImportField] {
        let draft = entry.draft
        var result: [CredentialImportField] = []
        func add(_ key: CredentialImportField.Key, _ label: String, _ value: String?, secret: Bool = false) {
            guard let value = filled(value) else { return }
            result.append(.init(key: key, label: label, current: nil, received: value, isSecret: secret))
        }
        add(.name, "Name", draft.name)
        for slot in slots(draft.content) { add(.builtIn(slot.id), slot.label, slot.read(draft.content), secret: slot.isSecret) }
        if case .login(let login) = draft.content {
            // Creation preserves every source URI. Only the merge comparison groups by address.
            var occurrences: [String: Int] = [:]
            for uri in login.uris {
                let key = address(uri.uri)
                add(.website(key, occurrence: occurrences[key, default: 0]), "Website", uri.uri)
                occurrences[key, default: 0] += 1
            }
        }
        for field in numbered(draft.metadataFields) where !isLayout(field.field) {
            add(field.key, label(field.field), field.field.value, secret: isSecret(field.field))
        }
        let existingTags = Set(ItemTags.tags(in: draft.metadataFields.map(\.customField)).map { $0.lowercased() })
        let extraTags = ItemTags.normalized(entry.origin.tags).filter { !existingTags.contains($0.lowercased()) }
        if !extraTags.isEmpty { add(.tags, "Tags", extraTags.joined(separator: ", ")) }
        add(.attachments, "Attached files", entry.origin.attachments.map(\.fileName).joined(separator: "\n"))
        if entry.origin.icon != nil { add(.icon, "Custom icon", "From the import") }
        if entry.origin.passkeyCount > 0 { add(.passkeys, "Passkeys", "\(entry.origin.passkeyCount)") }
        return result
    }

    /// The fields written unless the user chooses others.
    ///
    /// Overwriting a duplicate is a guess about two items that merely look alike, so it never
    /// removes anything, keeps the item's name, and keeps a link it already has. An item received
    /// before from the same source follows its source in everything.
    static func defaults(_ fields: [CredentialImportField], action: CredentialImportAction) -> Set<CredentialImportField.Key> {
        guard case .overwrite = action else { return Set(fields.map(\.key)) }
        return Set(fields.filter { field in
            switch field.key {
            case .name: false
            case .links: field.change == .added
            default: field.change != .removed
            }
        }.map(\.key))
    }

    /// The existing item with the chosen differences written into it; everything else, including
    /// passkeys and encrypted history in the update context, stays. Nil when the kinds differ.
    /// Links to other items, files and passkeys are written by the import, not here.
    static func applying(_ keys: Set<CredentialImportField.Key>, of fields: [CredentialImportField],
                         from entry: CredentialImportEntry, to existing: VaultItem,
                         configuration: FieldIntegrationSettings) -> DraftVaultItem? {
        var draft = DraftVaultItem(existing)
        let theirs = entry.draft
        guard CredentialImportApplier.kind(existing.content) == CredentialImportApplier.kind(VaultItem(theirs).content) else { return nil }
        let chosen = fields.filter { keys.contains($0.key) }
        let slots = Dictionary(slots(draft.content).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for field in chosen {
            switch field.key {
            case .name: draft.name = theirs.name
            case .builtIn(let id): slots[id]?.copy(theirs.content, &draft.content)
            case .website(let key, _): writeWebsite(key, change: field.change, from: theirs, to: &draft)
            case .tags:
                let currentFields = draft.metadataFields.map(\.customField)
                let merged = ItemTags.setting(ItemTags.tags(in: currentFields) + entry.origin.tags, in: currentFields)
                draft.metadataFields = DraftCustomField.rebuilding(merged, preserving: draft.metadataFields)
            case .custom, .links, .attachments, .passkeys, .icon: break
            }
        }
        writeCustomFields(chosen, from: theirs, except: ownNames(configuration, existing: existing, origin: entry.origin), to: &draft)
        return draft
    }

    static func hasIcon(_ item: VaultItem, configuration: FieldIntegrationSettings) -> Bool {
        let names = Set(configuration.ownedNames(.icon))
        return item.metadataFields.contains { names.contains($0.name) && filled($0.value) != nil }
    }

    // MARK: Built-in fields

    private struct Slot {
        let id: String
        let label: String
        let isSecret: Bool
        let read: (DraftItemContent) -> String?
        let copy: (_ source: DraftItemContent, _ target: inout DraftItemContent) -> Void
    }

    private static func slots(_ content: DraftItemContent) -> [Slot] {
        switch content {
        case .login:
            func slot(_ id: String, _ label: String, _ path: WritableKeyPath<DraftLoginContent, String?>, secret: Bool = false) -> Slot {
                Slot(id: id, label: label, isSecret: secret,
                     read: { if case .login(let value) = $0 { value[keyPath: path] } else { nil } },
                     copy: { source, target in
                         guard case .login(let from) = source, case .login(var to) = target else { return }
                         to[keyPath: path] = from[keyPath: path]; target = .login(to)
                     })
            }
            return [slot("username", "Username", \.username), slot("password", "Password", \.password, secret: true),
                    slot("totp", "Verification code", \.totp, secret: true), slot("notes", "Notes", \.notes, secret: true)]
        case .card:
            func slot(_ id: String, _ label: String, _ path: WritableKeyPath<DraftCardContent, String?>, secret: Bool = false) -> Slot {
                Slot(id: id, label: label, isSecret: secret,
                     read: { if case .card(let value) = $0 { value[keyPath: path] } else { nil } },
                     copy: { source, target in
                         guard case .card(let from) = source, case .card(var to) = target else { return }
                         to[keyPath: path] = from[keyPath: path]; target = .card(to)
                     })
            }
            // One field: a month from one card with the year of another is no expiry date.
            let expiry = Slot(id: "expiry", label: "Expires", isSecret: false, read: {
                guard case .card(let card) = $0 else { return nil }
                let parts = [filled(card.expMonth), filled(card.expYear)]
                return parts.allSatisfy { $0 == nil } ? nil : parts.map { $0 ?? "–" }.joined(separator: " / ")
            }, copy: { source, target in
                guard case .card(let from) = source, case .card(var to) = target else { return }
                to.expMonth = from.expMonth; to.expYear = from.expYear; target = .card(to)
            })
            return [slot("cardholder", "Cardholder name", \.cardholderName), slot("brand", "Brand", \.brand),
                    slot("number", "Card number", \.number, secret: true), expiry,
                    slot("code", "Security code", \.code, secret: true), slot("notes", "Notes", \.notes, secret: true)]
        case .identity:
            func slot(_ id: String, _ label: String, _ path: WritableKeyPath<DraftIdentityContent, String?>, secret: Bool = false) -> Slot {
                Slot(id: id, label: label, isSecret: secret,
                     read: { if case .identity(let value) = $0 { value[keyPath: path] } else { nil } },
                     copy: { source, target in
                         guard case .identity(let from) = source, case .identity(var to) = target else { return }
                         to[keyPath: path] = from[keyPath: path]; target = .identity(to)
                     })
            }
            return [slot("title", "Title", \.title), slot("firstName", "First name", \.firstName),
                    slot("middleName", "Middle name", \.middleName), slot("lastName", "Last name", \.lastName),
                    slot("company", "Company", \.company), slot("email", "Email", \.email), slot("phone", "Phone", \.phone),
                    slot("address1", "Address line 1", \.address1), slot("address2", "Address line 2", \.address2),
                    slot("address3", "Address line 3", \.address3), slot("city", "City", \.city), slot("state", "State", \.state),
                    slot("postalCode", "Postal code", \.postalCode), slot("country", "Country", \.country),
                    slot("username", "Username", \.username), slot("ssn", "National ID number", \.ssn, secret: true),
                    slot("passport", "Passport number", \.passportNumber, secret: true),
                    slot("license", "License number", \.licenseNumber, secret: true), slot("notes", "Notes", \.notes, secret: true)]
        case .secureNote:
            return [Slot(id: "notes", label: "Notes", isSecret: true,
                         read: { if case .secureNote(let value) = $0 { value.notes } else { nil } },
                         copy: { source, target in
                             guard case .secureNote(let from) = source, case .secureNote(var to) = target else { return }
                             to.notes = from.notes; target = .secureNote(to)
                         })]
        case .sshKey:
            // One field: a private key with the public key of another pair is useless.
            let pair = Slot(id: "key", label: "SSH key", isSecret: true,
                            read: {
                guard case .sshKey(let value) = $0 else { return nil }
                return [value.privateKey, value.publicKey].compactMap { filled($0) }.joined(separator: "\n")
            },
                            copy: { source, target in
                guard case .sshKey(let from) = source, case .sshKey(let to) = target else { return }
                // The same private key without its public part says nothing against the stored one.
                let isSame = from.privateKey == to.privateKey
                var key = DraftSSHKeyContent(SSHKeyContent(privateKey: from.privateKey,
                    publicKey: filled(from.publicKey) ?? (isSame ? to.publicKey : nil),
                    keyFingerprint: filled(from.keyFingerprint) ?? (isSame ? to.keyFingerprint : nil), notes: to.notes, customFields: []))
                key.customFields = to.customFields
                target = .sshKey(key)
            })
            let notes = Slot(id: "notes", label: "Notes", isSecret: true,
                             read: { if case .sshKey(let value) = $0 { value.notes } else { nil } },
                             copy: { source, target in
                guard case .sshKey(let from) = source, case .sshKey(var to) = target else { return }
                to.notes = from.notes; target = .sshKey(to)
            })
            return [pair, notes]
        }
    }

    // MARK: Websites

    private static func address(_ uri: String) -> String { ItemMerge.normalizedURI(uri) }

    private static func websites(_ mine: DraftVaultItem, _ theirs: DraftVaultItem) -> [CredentialImportField] {
        guard case .login(let current) = mine.content, case .login(let received) = theirs.content else { return [] }
        func byAddress(_ uris: [DraftLoginURI]) -> [(key: String, uri: String)] {
            var seen = Set<String>()
            return uris.compactMap { uri in
                let key = address(uri.uri)
                return !key.isEmpty && seen.insert(key).inserted ? (key, uri.uri) : nil
            }
        }
        // The match rule is VaultPass's own setting for the address, so a difference there is none here.
        let old = byAddress(current.uris), new = byAddress(received.uris)
        let oldKeys = Set(old.map(\.key)), newKeys = Set(new.map(\.key))
        return new.filter { !oldKeys.contains($0.key) }
            .map { .init(key: .website($0.key), label: "Website", current: nil, received: $0.uri, isSecret: false) }
            + old.filter { !newKeys.contains($0.key) }
            .map { .init(key: .website($0.key), label: "Website", current: $0.uri, received: nil, isSecret: false) }
    }

    private static func writeWebsite(_ key: String, change: CredentialImportField.Change, from theirs: DraftVaultItem,
                                     to draft: inout DraftVaultItem) {
        guard case .login(var login) = draft.content, case .login(let received) = theirs.content else { return }
        if change == .removed {
            login.uris.removeAll { address($0.uri) == key }
        } else if let uri = received.uris.first(where: { address($0.uri) == key }) {
            login.uris.append(DraftLoginURI(uri: uri.uri, matchType: uri.matchType))
        }
        draft.content = .login(login)
    }

    // MARK: Custom fields

    private struct Numbered {
        let position: Int
        let key: CredentialImportField.Key
        let field: DraftCustomField
    }

    private static func numbered(_ fields: [DraftCustomField], where isIncluded: (DraftCustomField) -> Bool = { _ in true }) -> [Numbered] {
        var seen: [String: Int] = [:]
        return fields.enumerated().filter { isIncluded($0.element) }.map { position, field in
            let occurrence = seen[field.name, default: 0]
            seen[field.name] = occurrence + 1
            return Numbered(position: position, key: .custom(name: field.name, occurrence: occurrence), field: field)
        }
    }

    private static func isLayout(_ field: DraftCustomField) -> Bool { field.name == CustomFieldSections.fieldName }

    private static func isSecret(_ field: DraftCustomField) -> Bool {
        if field.type == .hidden { return true }
        switch field.kind {
        case .password, .oneTimePassword, .pin, .creditCard, .nationalID, .apiKey, .jwt: return true
        default: return false
        }
    }

    private static func label(_ field: DraftCustomField) -> String {
        field.name.isEmpty ? "Field" : InternalFieldName.label(CustomFieldSections.displayLabel(field.name),
                                                               configuration: FieldIntegrationSettings())
    }

    /// The fields that are compared and written, numbered among themselves. Both steps use this
    /// list: numbered over all fields, an addition could land on a field the preview left out.
    /// A linked field stores which other field it copies, never a value of its own.
    private static func comparable(_ fields: [DraftCustomField], except own: Set<String>) -> [Numbered] {
        numbered(fields) { !own.contains($0.name) && $0.type != .linked && !$0.customField.isItemTagStorage }
    }

    /// Names VaultPass uses for its own data, which another app's item cannot speak for. "Sign in
    /// with" is among them only while it links an item: a provider's name is ordinary text that
    /// the source has too.
    private static func ownNames(_ configuration: FieldIntegrationSettings, existing: VaultItem,
                                 origin: CredentialImportOrigin) -> Set<String> {
        let includingSignIn = existing.itemMetadata(configuration: configuration).signInItemID != nil || origin.signInSourceID != nil
        var names: Set<String> = [CustomFieldSections.fieldName]
        for feature in FieldIntegrationSettings.Feature.allCases where includingSignIn || feature != .signIn {
            names.formUnion(configuration.ownedNames(feature))
        }
        return names
    }

    private static func customFields(_ mine: DraftVaultItem, entry: CredentialImportEntry, existing: VaultItem,
                                     configuration: FieldIntegrationSettings) -> [CredentialImportField] {
        let own = ownNames(configuration, existing: existing, origin: entry.origin)
        let current = comparable(mine.metadataFields, except: own), received = comparable(entry.draft.metadataFields, except: own)
        let currentByKey = Dictionary(current.map { ($0.key, $0.field) }, uniquingKeysWith: { first, _ in first })
        let receivedKeys = Set(received.filter { filled($0.field.value) != nil }.map(\.key))
        var result: [CredentialImportField] = []
        for item in received {
            guard let value = filled(item.field.canonicalValue) else { continue }
            let old = currentByKey[item.key]
            let oldValue = filled(old?.canonicalValue)
            // The same text that the source hides and VaultPass shows is a difference too.
            let becomesHidden = oldValue == value && item.field.type == .hidden && old?.type == .text
            guard oldValue != value || becomesHidden else { continue }
            result.append(.init(key: item.key, label: label(item.field) + (becomesHidden ? " (will be hidden)" : ""), current: oldValue, received: value,
                                isSecret: isSecret(item.field) || old.map(isSecret) == true))
        }
        for item in current where !receivedKeys.contains(item.key) {
            guard let value = filled(item.field.canonicalValue) else { continue }
            result.append(.init(key: item.key, label: label(item.field), current: value, received: nil, isSecret: isSecret(item.field)))
        }
        return result
    }

    private static func writeCustomFields(_ chosen: [CredentialImportField], from theirs: DraftVaultItem, except own: Set<String>,
                                          to draft: inout DraftVaultItem) {
        let custom = chosen.filter { if case .custom = $0.key { true } else { false } }
        guard !custom.isEmpty else { return }
        let positions = Dictionary(comparable(draft.metadataFields, except: own).map { ($0.key, $0.position) }, uniquingKeysWith: { first, _ in first })
        let sources = Dictionary(comparable(theirs.metadataFields, except: own).map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let sourceLayout = CustomFieldSectionDraft(theirs.metadataFields)
        var layout = CustomFieldSectionDraft(draft.metadataFields)
        // A layout this version cannot read (damaged, or from a newer one) is kept as stored:
        // changing a field through `layout` would replace it.
        var plain = draft.metadataFields
        let isReadable = layout.problem == nil
        var removed: [Int] = []
        for field in custom {
            let position = positions[field.key]
            guard field.change != .removed, let source = sources[field.key] else {
                if let position { removed.append(position) }
                continue
            }
            if let position {
                // Keeps the stored field's identity, so the server's extra data on it survives.
                var updated = layout.entries[position].field
                // Many files do not say which fields are secret: a hidden field never becomes visible.
                if updated.type != .hidden || source.field.type == .hidden {
                    updated.type = source.field.type
                    updated.kind = source.field.kind
                    updated.choices = source.field.choices
                    updated.country = source.field.country
                }
                updated.value = source.field.value
                if isReadable { layout.setField(position, updated) } else { plain[position] = updated }
            } else if !isReadable {
                plain.append(DraftCustomField(source.field.customField))
            } else {
                append(source.field, section: sourceLayout.section(of: source.position).map { sourceLayout.sections[$0] }, to: &layout)
            }
        }
        for position in removed.sorted(by: >) {
            if isReadable { layout.removeField(position) } else { plain.remove(at: position) }
        }
        draft.metadataFields = isReadable ? layout.fields() : plain
    }

    /// Adds a field in the section it has in the source, or without one when the item's layout
    /// has no room left for it.
    private static func append(_ source: DraftCustomField, section name: String?, to layout: inout CustomFieldSectionDraft) {
        var field = DraftCustomField(source.customField)
        field.kind = source.kind
        field.choices = source.choices
        field.country = source.country
        var grouped = layout
        if let name {
            let index = grouped.sections.firstIndex { $0 == name } ?? grouped.addSection(named: name)
            grouped.appendField(field, section: index)
        } else {
            grouped.appendField(field, section: nil)
        }
        if grouped.fitsStorage { layout = grouped; return }
        field.kind = nil
        layout.appendField(field, section: nil)
    }

    // MARK: Links

    private static func linkDifference(_ existing: VaultItem, origin: CredentialImportOrigin,
                                       configuration: FieldIntegrationSettings, links: Links) -> CredentialImportField? {
        let metadata = existing.itemMetadata(configuration: configuration)
        guard CredentialImportIdentity.linksChanged(origin, itemID: existing.id, signIn: metadata.signInItemID,
                                                    related: Set(metadata.relatedIDs), imported: links.imported,
                                                    new: links.new) else { return nil }
        let count = (origin.signInSourceID == nil ? 0 : 1) + origin.relatedSourceIDs.count
        // Related items are only ever added. "Sign in with" has one value, a link or a provider's name.
        let names = Set(configuration.ownedNames(.signIn))
        let hasSignIn = existing.metadataFields.contains { names.contains($0.name) && filled($0.value) != nil }
        let replaces = hasSignIn && (origin.signInSourceID != nil || count == 0)
        return .init(key: .links, label: "Links to other items", current: replaces ? "Sign in with" : nil,
                     received: count == 0 ? nil : "\(count) in the import", isSecret: false)
    }

    private static func filled(_ value: String?) -> String? { value.flatMap { $0.isEmpty ? nil : $0 } }
}
