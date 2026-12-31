import Foundation

/// Named groups of custom fields ("sections", as 1Password calls them), stored so that
/// Bitwarden, Vaultwarden and their other clients keep working with the item unchanged.
///
/// ## Format (version 1)
///
/// One ordinary Bitwarden **text** custom field named `vaultpass:sections` (`fieldName`), like the
/// other VaultPass metadata fields (`ItemMetadata`). The grouped fields themselves are never
/// renamed or re-typed, so other clients see and fill them exactly as before, and see this
/// field as one more text field. Its value is JSON:
///
/// ```json
/// {"v":1,"sections":[{"name":"Bank","fields":[{"field":"Account number"},{"field":"PIN","n":1}]}]}
/// ```
///
/// - `sections` is in display order. A section's name may be empty (shown as "Untitled Section").
/// - A field is referenced by its exact name and `n`, its 0-based occurrence among the item's
///   custom fields with that name (omitted when 0). Custom fields have no IDs in Bitwarden;
///   names survive another client reordering, adding or deleting other fields. A field renamed
///   in another client simply becomes ungrouped.
/// - Within a section, fields show in the item's own field order.
/// - Readers ignore unknown keys, references that resolve to no field or to this field, and a
///   field claimed again by a later section. A value that is not valid JSON of this shape, too
///   large, or of a newer version is unreadable: every field shows ungrouped, and the value is
///   kept unchanged until the user edits the sections.
nonisolated struct CustomFieldSections: Equatable, Sendable {
    static let fieldName = "vaultpass:sections"
    static let version = 2
    static let maximumSections = 100
    static let maximumNameLength = 64
    static let maximumBytes = 16 * 1024
    /// Shown for a section saved without a name.
    static let untitledName = "Untitled Section"

    nonisolated enum ReadProblem: Error, Equatable, Sendable {
        case tooLarge, malformed
        case unsupportedVersion(Int)
    }

    nonisolated struct Reference: Equatable, Hashable, Sendable {
        var name: String
        var occurrence: Int
        var kind: CustomFieldKind? = nil
        var choices: [String] = []
        var country: String? = nil
    }

    nonisolated struct Section: Equatable, Sendable {
        var name: String
        var fields: [Reference]
    }

    var sections: [Section] = []
    var ungrouped: [Reference] = []

    // MARK: Encoding

    private nonisolated struct Stored: Codable {
        struct StoredSection: Codable {
            var name: String
            var fields: [StoredReference]?
        }
        struct StoredReference: Codable {
            var field: String
            var n: Int?
            var kind: String?
            var choices: [String]? = nil
            var country: String? = nil
        }
        var v: Int
        var sections: [StoredSection]?
        var fields: [StoredReference]? = nil
    }

    /// Whether a stored value is small enough to be read back (`decode` refuses larger ones).
    static func fits(_ value: String) -> Bool { value.utf8.count <= maximumBytes }

    static func decode(_ value: String) throws(ReadProblem) -> CustomFieldSections {
        guard fits(value) else { throw .tooLarge }
        struct Header: Decodable { let v: Int }
        if let header = try? JSONDecoder().decode(Header.self, from: Data(value.utf8)), header.v > version {
            throw .unsupportedVersion(header.v)
        }
        let stored: Stored
        do { stored = try JSONDecoder().decode(Stored.self, from: Data(value.utf8)) } catch { throw .malformed }
        guard stored.v >= 1 else { throw .malformed }
        guard stored.v <= version else { throw .unsupportedVersion(stored.v) }
        let sections = (stored.sections ?? []).prefix(maximumSections).map { section in
            Section(name: String(section.name.prefix(maximumNameLength)),
                    fields: (section.fields ?? []).compactMap { reference in
                        let occurrence = reference.n ?? 0
                        return occurrence >= 0 ? Reference(name: reference.field, occurrence: occurrence, kind: reference.kind.map { CustomFieldKind(rawValue: $0) ?? .text }, choices: reference.choices ?? [], country: reference.country) : nil
                    })
        }
        return CustomFieldSections(sections: Array(sections), ungrouped: (stored.fields ?? []).compactMap {
            guard ($0.n ?? 0) >= 0 else { return nil }
            return Reference(name: $0.field, occurrence: $0.n ?? 0, kind: $0.kind.map { CustomFieldKind(rawValue: $0) ?? .text }, choices: $0.choices ?? [], country: $0.country)
        })
    }

    /// Compact JSON with sorted keys, so an unchanged layout never shows as an edit.
    func encoded() -> String {
        let stored = Stored(v: Self.version, sections: sections.map { section in
            Stored.StoredSection(name: section.name, fields: section.fields.map {
                Stored.StoredReference(field: $0.name, n: $0.occurrence == 0 ? nil : $0.occurrence, kind: $0.kind?.rawValue, choices: $0.choices.isEmpty ? nil : $0.choices, country: $0.country)
            })
        }, fields: ungrouped.isEmpty ? nil : ungrouped.map { Stored.StoredReference(field: $0.name, n: $0.occurrence == 0 ? nil : $0.occurrence, kind: $0.kind?.rawValue, choices: $0.choices.isEmpty ? nil : $0.choices, country: $0.country) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Encoding strings and integers cannot fail; an empty layout is the safe fallback.
        guard let data = try? encoder.encode(stored), let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    // MARK: Fields

    /// The field holding the layout: the first text field named `fieldName`. Another copy
    /// is not read, so it stays an ordinary custom field.
    /// Values of the visible fields explicitly given the URL kind.
    static func urlValues(in fields: [CustomField]) -> [String] {
        // Most items have no metadata; skip building a draft for every list row.
        guard storageIndex(in: fields) != nil else { return [] }
        return CustomFieldSectionDraft(fields.enumerated().map { DraftCustomField($0.element, sourceIndex: $0.offset) }).entries
            .filter { $0.field.kind == .url && $0.field.type == .text }.compactMap(\.field.value)
    }

    static func storageIndex(in fields: [CustomField]) -> Int? {
        fields.firstIndex { $0.type == .text && LegacyNames.current($0.name) == fieldName }
    }

    static func storageIndex(in fields: [DraftCustomField]) -> Int? {
        fields.firstIndex { $0.type == .text && LegacyNames.current($0.name) == fieldName }
    }

    /// The item's sections, resolved to field positions.
    nonisolated struct Layout: Equatable, Sendable {
        /// Section names in saved order.
        var names: [String] = []
        /// For each field position, the index into `names` of its section, or nil (ungrouped).
        var member: [Int?] = []
        var usedFallback = false
        var storage: Int?
        /// Why the stored value could not be read; every field is then ungrouped.
        var problem: ReadProblem?

        /// The positions among `candidates` that belong to `section` (nil: ungrouped), in order.
        func positions(in section: Int?, among candidates: [Int]) -> [Int] {
            candidates.filter { member.indices.contains($0) && member[$0] == section }
        }
    }

    /// Imported 1Password paths retain their original storage names for round trips.
    static func displayLabel(_ name: String) -> String {
        guard let separator = name.range(of: " · ", options: .backwards) else { return name }
        return String(name[separator.upperBound...])
    }

    static func layout(_ fields: [CustomField], displayFallback: Bool = true) -> Layout {
        var layout = Layout(member: Array(repeating: nil, count: fields.count))
        guard let storage = storageIndex(in: fields) else {
            guard displayFallback else { return layout }
            layout.usedFallback = true
            let prefixes = fields.compactMap { field -> String? in
                guard let separator = field.name.range(of: " · ", options: .backwards) else { return nil }
                return String(field.name[..<separator.lowerBound])
            }
            let counts = Dictionary(grouping: prefixes, by: { $0 }).mapValues(\.count)
            var sectionIndices: [String: Int] = [:]
            for (index, field) in fields.enumerated() {
                guard let separator = field.name.range(of: " · ", options: .backwards) else { continue }
                let section = String(field.name[..<separator.lowerBound])
                guard !section.isEmpty, counts[section, default: 0] >= 2 else { continue }
                if sectionIndices[section] == nil {
                    sectionIndices[section] = layout.names.count
                    layout.names.append(section)
                }
                layout.member[index] = sectionIndices[section]
            }
            return layout
        }
        layout.storage = storage
        let sections: CustomFieldSections
        do throws(ReadProblem) {
            sections = try decode(fields[storage].value ?? "")
        } catch {
            layout.problem = error
            return layout
        }
        layout.names = sections.sections.map(\.name)
        var positions: [Reference: Int] = [:]
        var seen: [String: Int] = [:]
        for (index, field) in fields.enumerated() {
            let occurrence = seen[field.name, default: 0]
            seen[field.name] = occurrence + 1
            if index != storage { positions[Reference(name: field.name, occurrence: occurrence)] = index }
        }
        for (sectionIndex, section) in sections.sections.enumerated() {
            for reference in section.fields {
                guard let position = positions[Reference(name: reference.name, occurrence: reference.occurrence)], layout.member[position] == nil else { continue }
                layout.member[position] = sectionIndex
            }
        }
        return layout
    }

    /// References for the fields of each section, taken from the fields' current names and order.
    /// - Parameter kinds: each field's kind by position (an importer's type, e.g. 1Password's
    ///   phone or date); a field outside every section is listed as ungrouped to keep it.
    static func references(names: [String], member: [Int?], fields: [CustomField], storage: Int?,
                           kinds: [CustomFieldKind?] = [], choices: [[String]] = []) -> CustomFieldSections {
        var result = CustomFieldSections(sections: names.map { Section(name: $0, fields: []) })
        var seen: [String: Int] = [:]
        for (index, field) in fields.enumerated() {
            let occurrence = seen[field.name, default: 0]
            seen[field.name] = occurrence + 1
            guard index != storage else { continue }
            let kind = kinds.indices.contains(index) ? kinds[index] : nil
            let options = choices.indices.contains(index) ? choices[index] : []
            let reference = Reference(name: field.name, occurrence: occurrence, kind: kind, choices: options)
            if member.indices.contains(index), let section = member[index], result.sections.indices.contains(section) {
                result.sections[section].fields.append(reference)
            } else if kind != nil {
                result.ungrouped.append(reference)
            }
        }
        return result
    }
}

/// The edit sheet's working copy: every custom field paired with its section, so renaming,
/// reordering, adding and deleting fields keep membership; `fields()` writes the layout back.
nonisolated struct CustomFieldSectionDraft: Equatable, Sendable {
    nonisolated struct Entry: Equatable, Sendable {
        var field: DraftCustomField
        var section: Int?
        /// The field that holds the layout (never a member, never moved or removed here).
        var isStorage = false
    }

    private(set) var sections: [String]
    private(set) var entries: [Entry]
    let problem: CustomFieldSections.ReadProblem?
    private var usedFallback = false
        var storage: Int? { entries.firstIndex(where: \.isStorage) }
    /// The user changed sections; only then is an unreadable stored value replaced.
    private var sectionsEdited = false

    init(_ fields: [DraftCustomField]) {
        let layout = CustomFieldSections.layout(fields.map(\.customField), displayFallback: false)
        sections = layout.names
        entries = fields.enumerated().map {
            Entry(field: $0.element, section: layout.member[$0.offset], isStorage: $0.offset == layout.storage)
        }
        if let index = layout.storage, let value = fields[index].value,
           let metadata = try? CustomFieldSections.decode(value) {
            // One lookup table: searching every reference per field is quadratic.
            var references: [FieldKey: CustomFieldSections.Reference] = [:]
            for reference in metadata.sections.flatMap(\.fields) + metadata.ungrouped {
                let key = FieldKey(name: reference.name, occurrence: reference.occurrence)
                if references[key] == nil { references[key] = reference }
            }
            var seen: [String: Int] = [:]
            for index in entries.indices {
                let name = entries[index].field.name
                let occurrence = seen[name, default: 0]; seen[name] = occurrence + 1
                if let reference = references[FieldKey(name: name, occurrence: occurrence)] {
                    entries[index].field.applySavedKind(reference.kind)
                    entries[index].field.choices = reference.choices
                    entries[index].field.country = reference.country
                }
            }
        }
        problem = layout.problem
    }

    private struct FieldKey: Hashable {
        let name: String
        let occurrence: Int
    }

    /// The value `fields()` would store, or nil when it stores none or keeps what is there.
    private func storedValue() -> String? {
        if case .unsupportedVersion = problem { return nil }
        if problem != nil && !sectionsEdited { return nil }
        guard !sections.isEmpty || entries.contains(where: { $0.field.kind != nil && $0.field.untouchedLegacyValue == nil }) else { return nil }
        var metadata = CustomFieldSections.references(names: sections, member: entries.map(\.section), fields: entries.map(\.field.customField), storage: storage)
        var seen: [String: Int] = [:]
        for entry in entries {
            let occurrence = seen[entry.field.name, default: 0]; seen[entry.field.name] = occurrence + 1
            if entry.section == nil, !entry.isStorage, let kind = entry.field.kind {
                metadata.ungrouped.append(.init(name: entry.field.name, occurrence: occurrence, kind: kind, choices: entry.field.choices, country: entry.field.country))
            }
            for section in metadata.sections.indices {
                if let index = metadata.sections[section].fields.firstIndex(where: { $0.name == entry.field.name && $0.occurrence == occurrence }) {
                    metadata.sections[section].fields[index].kind = entry.field.kind
                    metadata.sections[section].fields[index].choices = entry.field.choices
                    metadata.sections[section].fields[index].country = entry.field.country
                }
            }
        }
        return metadata.encoded()
    }

    /// False when the layout would be too large to read back (`CustomFieldSections.fits`).
    /// Editors check this after a change and refuse the change, keeping the previous layout.
    var fitsStorage: Bool { storedValue().map(CustomFieldSections.fits) ?? true }

    /// The fields with the layout stored: the storage field is updated in place, added at the
    /// end, or removed when there are no sections. An unreadable value the user did not
    /// replace is kept as it was. Check `fitsStorage` first: a value too large is still
    /// written, and would read back as unreadable.
    func fields() -> [DraftCustomField] {
        var fields = entries.map(\.field)
        if case .unsupportedVersion = problem { return fields }
        if problem != nil && !sectionsEdited { return fields }
        let storage = self.storage
        let value = storedValue() ?? ""
        if let storage, fields.indices.contains(storage) {
            if value.isEmpty { fields.remove(at: storage) } else { fields[storage].name = CustomFieldSections.fieldName; fields[storage].value = value }
        } else if !value.isEmpty {
            fields.append(DraftCustomField(CustomField(name: CustomFieldSections.fieldName, value: value, type: .text, linkedId: nil)))
        }
        return fields
    }

    // MARK: Sections

    /// "Section", then "Section 2"…, so a new section never shares a name.
    func nextSectionName() -> String {
        let taken = Set(sections.map { $0.lowercased() })
        if !taken.contains("section") { return "Section" }
        var number = 2
        while taken.contains("section \(number)") { number += 1 }
        return "Section \(number)"
    }

    private static let directoryTitle = "Active Directory (LDAP)"

    var canAddActiveDirectory: Bool {
        sections.count < CustomFieldSections.maximumSections &&
            !sections.contains { $0.caseInsensitiveCompare(Self.directoryTitle) == .orderedSame }
    }

    /// Use the login's native username and password for binding. Never duplicate the secret.
    mutating func addActiveDirectory() {
        guard canAddActiveDirectory, let index = addSection(named: Self.directoryTitle) else { return }
        for name in ["Domain", "LDAP Server", "Port", "Base DN", "Bind DN", "User Principal Name", "sAMAccountName"] {
            appendField(DraftCustomField(name: name, type: .text), section: index)
        }
    }

    /// Adds a section at the end and returns its index; nil at the limit.
    @discardableResult
    mutating func addSection(named name: String? = nil) -> Int? {
        guard sections.count < CustomFieldSections.maximumSections else { return nil }
        sections.append(String((name ?? nextSectionName()).prefix(CustomFieldSections.maximumNameLength)))
        sectionsEdited = true
        return sections.count - 1
    }

    mutating func renameSection(_ index: Int, to name: String) {
        guard sections.indices.contains(index) else { return }
        sections[index] = String(name.prefix(CustomFieldSections.maximumNameLength))
        sectionsEdited = true
    }

    /// Moves the section at `index` to `destination` (its index after the move).
    mutating func moveSection(_ index: Int, to destination: Int) {
        guard sections.indices.contains(index), sections.indices.contains(destination), index != destination else { return }
        var order = Array(sections.indices)
        order.insert(order.remove(at: index), at: destination)
        let newIndex = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        sections = order.map { sections[$0] }
        for position in entries.indices { entries[position].section = entries[position].section.flatMap { newIndex[$0] } }
        sectionsEdited = true
    }

    /// Deletes the section and its user fields; feature-owned fields remain ungrouped.
    mutating func deleteSection(_ index: Int, configuration: FieldIntegrationSettings = FieldIntegrations.current) {
        guard sections.indices.contains(index) else { return }
        let fields = entries.map(\.field)
        let reserved = ItemMetadata.reservedIndices(in: fields, configuration: configuration)
        let template = ItemTemplate.parse(fields.map(\.customField), configuration: configuration)
        entries = entries.enumerated().compactMap { position, entry in
            guard entry.section == index else { return entry }
            let protected = entry.isStorage || reserved.contains(position)
                || entry.field.customField.isItemTagStorage
                || (template?.hides(entry.field.name, configuration: configuration) ?? false)
            return protected ? entry : nil
        }
        sections.remove(at: index)
        for position in entries.indices {
            guard let section = entries[position].section else { continue }
            entries[position].section = section == index ? nil : (section > index ? section - 1 : section)
        }
        sectionsEdited = true
    }

    mutating func duplicateSection(_ index: Int) {
        guard sections.indices.contains(index), let destination = addSection(named: sections[index] + " Copy") else { return }
        let copies = entries.filter { $0.section == index && !$0.isStorage }
        for entry in copies { appendField(entry.field, section: destination) }
    }

    // MARK: Fields

    mutating func assign(_ position: Int, to section: Int?) {
        guard entries.indices.contains(position), position != storage,
              section.map(sections.indices.contains) ?? true else { return }
        entries[position].section = section
        sectionsEdited = true
    }

    mutating func renameField(_ position: Int, to name: String) {
        guard entries.indices.contains(position), position != storage else { return }
        entries[position].field.name = name
    }

    /// Replaces a field's name and value in place; it keeps its section and position.
    mutating func setField(_ position: Int, _ field: DraftCustomField) {
        guard entries.indices.contains(position), position != storage else { return }
        entries[position].field = field
        sectionsEdited = true
    }

    /// The section of the field at `position`, nil when ungrouped or out of range.
    func section(of position: Int) -> Int? {
        entries.indices.contains(position) ? entries[position].section : nil
    }

    /// Swaps two fields; each keeps its section.
    mutating func swapFields(_ a: Int, _ b: Int) {
        guard entries.indices.contains(a), entries.indices.contains(b), a != b, a != storage, b != storage else { return }
        entries.swapAt(a, b)
    }

    mutating func removeField(_ position: Int) {
        guard entries.indices.contains(position), position != storage else { return }
        entries.remove(at: position)
    }

    /// Adds a field at the end (before nothing else moves), in `section`.
    mutating func appendField(_ field: DraftCustomField, section: Int?) {
        entries.append(Entry(field: field, section: section.flatMap { sections.indices.contains($0) ? $0 : nil }))
        if section != nil { sectionsEdited = true }
    }
}

nonisolated extension DraftCustomField {
    var canonicalValue: String? {
        if let untouchedLegacyValue { return untouchedLegacyValue }
        guard let value, let kind, kind.validationMessage(value) == nil else { return value }
        return kind.canonical(value)
    }

    var customField: CustomField { CustomField(name: name, value: value, type: type, linkedId: linkedId) }
}

// Shared with extension targets that do not include the tag browser.
extension CustomField {
    nonisolated static let itemTagStorageName = "Tags"

    nonisolated var isItemTagStorage: Bool {
        type == .text && name.trimmingCharacters(in: .whitespaces)
            .caseInsensitiveCompare(Self.itemTagStorageName) == .orderedSame
    }
}
