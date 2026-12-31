import SwiftUI
import os

// MARK: - CustomFieldsSection

/// Renders a list of custom fields for any item type (FR-029).
///
/// - `text` fields: visible, copyable.
/// - `hidden` fields: masked, revealable.
/// - `boolean` fields: checkbox icon (read-only in v1).
/// - `linked` fields: show the value of the item field they point to, masked and gated like
///   that field (re-prompt, "hide passwords" collections).
struct CustomFieldsSection: View {

    @Environment(\.oneTimeCodeGenerator) private var codeGenerator
    @Environment(\.secretGate) private var codeGate
    let fields: [CustomField]
    let itemId: String
    /// The item's content, to resolve linked fields. Nil shows only the link target's name.
    var content: ItemContent? = nil
    /// The fields to render (one section's); nil renders every visible field of `fields`.
    var shown: [CustomField]? = nil
    var shownPositions: [Int]? = nil
    var preparedFields: [DraftCustomField]? = nil
    var inferredLabels: Bool? = nil
    let onCopy: (String) -> Void

    /// Positions of the fields the custom field list shows: not read by an enabled feature
    /// (Settings > Custom Fields), not the sections field, and not shown by the item's
    /// template section. Parses once, not per field.
    /// - Parameter hiding: fields another section of the item already shows (Wi-Fi).
    static func visibleIndices(_ fields: [CustomField], hiding: Set<Int> = [],
                               configuration: FieldIntegrationSettings = FieldIntegrations.current) -> [Int] {
        let template = ItemTemplate.parse(fields, configuration: configuration)
        let reserved = ItemMetadata.reservedIndices(in: fields, configuration: configuration)
        return fields.indices.filter {
            // Tags show as labels in the header, not as a field.
            !fields[$0].name.hasPrefix(CertificateFile.partPrefix)
                && !reserved.contains($0) && !hiding.contains($0) && !ItemTags.isTagField(fields[$0])
                && !(template?.hides(fields[$0].name, configuration: configuration) ?? false)
        }
    }

    static func visibleFields(_ fields: [CustomField],
                              configuration: FieldIntegrationSettings = FieldIntegrations.current) -> [CustomField] {
        visibleIndices(fields, configuration: configuration).map { fields[$0] }
    }

    /// One detail section of custom fields.
    struct FieldGroup: Identifiable, Equatable {
        /// Nil for the ungrouped "Custom Fields" section, else the section's saved position.
        let section: Int?
        let title: String
        let fields: [CustomField]
        let positions: [Int]
        let inferredLabels: Bool
        var id: String { section.map { "section-\($0)" } ?? "ungrouped" }
    }

    /// Ungrouped fields under "Custom Fields" first, then each section that has a visible
    /// field, in saved order (`CustomFieldSections`). Unreadable sections leave every field
    /// ungrouped; `problem` says why.
    static func groups(_ fields: [CustomField], hiding: Set<Int> = [],
                       configuration: FieldIntegrationSettings = FieldIntegrations.current)
        -> (groups: [FieldGroup], problem: CustomFieldSections.ReadProblem?) {
        let visible = visibleIndices(fields, hiding: hiding, configuration: configuration)
        let layout = CustomFieldSections.layout(fields)
        var result: [FieldGroup] = []
        let bySection = Dictionary(grouping: visible) { layout.member[$0] }
        let ungrouped = bySection[nil] ?? []
        if !ungrouped.isEmpty { result.append(FieldGroup(section: nil, title: "Custom Fields", fields: ungrouped.map { fields[$0] }, positions: ungrouped, inferredLabels: false)) }
        for (index, name) in layout.names.enumerated() {
            let members = bySection[index] ?? []
            guard !members.isEmpty else { continue }
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(FieldGroup(section: index, title: title.isEmpty ? CustomFieldSections.untitledName : title,
                                fields: members.map { fields[$0] }, positions: members, inferredLabels: layout.usedFallback))
        }
        return (result, layout.problem)
    }

    var body: some View {
        let positions = shownPositions ?? Self.visibleIndices(fields)
        let entries = preparedFields ?? CustomFieldSectionDraft(fields.map(DraftCustomField.init)).entries.map(\.field)
        let layout = inferredLabels == nil ? CustomFieldSections.layout(fields) : nil
        ForEach(positions, id: \.self) { index in
            customFieldRow(fields[index], draftField: entries[index], isSectionMember: inferredLabels ?? (layout?.usedFallback == true && layout?.member[index] != nil))
        }
    }

    private var identityCountry: String? {
        if case .identity(let identity) = content { return CountryRegion.code(identity.country) }
        return nil
    }

    @ViewBuilder
    private func customFieldRow(_ field: CustomField, draftField: DraftCustomField, isSectionMember: Bool) -> some View {
        let label = isSectionMember ? InternalFieldName.label(CustomFieldSections.displayLabel(field.name)) : InternalFieldName.label(field.name)
        let normalized = field.type == .text ? LegacyCustomFieldNormalizer.normalize(field.value ?? "") : LegacyCustomFieldNormalizer.Result(value: field.value ?? "", kind: nil)
        let kind = draftField.kind ?? normalized.kind ?? CustomFieldKind.fallback(field.type)
        let country = draftField.country ?? identityCountry
        // JSON shows the stored text itself, even when it looks like importer JSON.
        let raw = kind == .json ? field.value ?? "" : normalized.value
        let useful = kind.canonical(raw)
        // The badge describes the value ("OpenAI", "IPv4"), so a gated value shows none.
        let gated = codeGate.isLocked || codeGate.hiddenReason != nil
        let labelWithBadge = (gated && kind.storageType == .hidden ? nil : kind.valueBadge(raw)).map { label + " (" + $0 + ")" } ?? label
        if kind == .oneTimePassword, let codeGenerator, !codeGate.isLocked, codeGate.hiddenReason == nil {
            OneTimeCodePreview(seed: raw, generator: codeGenerator)
        } else {
        // A kind that is stored hidden (API key, JWT) stays masked even when another client
        // saved the field as plain text: the value is still a secret.
        let shownType: CustomFieldType = field.type == .text && kind.storageType == .hidden ? .hidden : field.type
        switch shownType {
        case .text:
            FieldRowView(
                label:  labelWithBadge,
                value:  kind.formatted(raw, country: country),
                itemId: itemId,
                isMultiLine: kind.isMultiLine,
                url: kind.actionURL(raw),
                monospacedValue: kind.prefersMonospaced,
                onCopy: { _ in onCopy(useful) }
            )
            // Only kinds with a decoded form get the row: in an iOS list even an empty view is
            // a row of its own, which showed as a blank band with a separator under each field.
            if let decoded = DecodedValueDisclosure.decode(kind, raw) {
                DecodedValueDisclosure(kind: kind, decoded: decoded)
            }

        case .hidden:
            FieldRowView(
                label:    labelWithBadge,
                value:    kind.formatted(raw, country: country),
                itemId:   itemId,
                isMasked: true,
                monospacedValue: kind.prefersMonospaced,
                onCopy:   { _ in onCopy(useful) }
            )
            // A concealed value's decoded form is as secret as the value: re-prompt and
            // "hide passwords" collections withhold it the same way.
            if !codeGate.isLocked, codeGate.hiddenReason == nil, let decoded = DecodedValueDisclosure.decode(kind, raw) {
                DecodedValueDisclosure(kind: kind, decoded: decoded)
            }

        case .boolean:
            // Read-only: a value with a symbol, not a control that does nothing when clicked.
            // Label above the value, as `FieldRowView` lays out every other row.
            HStack {
                VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) {
                    Text(label)
                        .font(Typography.fieldLabel)
                        .secondaryText()
                    Label(field.value == "true" ? "Yes" : "No",
                          systemImage: field.value == "true" ? "checkmark.square.fill" : "square")
                        .font(Typography.fieldValue)
                }
                Spacer()
            }
            .padding(.vertical, Spacing.formRowVertical)
            .accessibilityElement(children: .combine)

        case .linked:
            if let content, let linked = field.linkedId {
                // FieldRowView applies the secret gate: a concealed target is masked, hidden
                // by a "hide passwords" collection and locked behind re-prompt.
                FieldRowView(label: label, value: LinkedFieldValue.value(linked, in: content), itemId: itemId,
                             isMasked: LinkedFieldValue.isConcealed(linked), onCopy: onCopy)
                    .help("Linked to \(linked.displayName)")
                    .accessibilityHint("Linked to \(linked.displayName)")
            } else {
                linkedPlaceholder(field, label: label)
            }
        }
    }

    }

    private func linkedPlaceholder(_ field: CustomField, label: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) {
                Text(label)
                    .font(Typography.fieldLabel)
                    .secondaryText()
                Text("→ \(field.linkedId?.displayName ?? "Unknown Field")")
                    .font(Typography.fieldValue)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, Spacing.formRowVertical)
    }
}

/// The item's custom fields as detail sections: "Custom Fields" for the ungrouped ones, then
/// one section per custom field section, titled with its name, in saved order. Emits nothing
/// when no custom field is visible.
struct CustomFieldGroupSections: View {
    let fields: [CustomField]
    let itemId: String
    var content: ItemContent? = nil
    /// Fields another section of the item shows already (see `WiFiNetwork.fieldIndices`).
    let hiding: Set<Int>
    let onCopy: (String) -> Void

    private static let logger = Logger(subsystem: "com.vaultpass", category: "CustomFieldSections")
    /// Items whose unreadable sections were already logged in this run (no log per render).
    @MainActor private static var reported: Set<String> = []

    init(fields: [CustomField], itemId: String, content: ItemContent? = nil, hiding: Set<Int> = [],
         onCopy: @escaping (String) -> Void) {
        self.hiding = hiding
        self.fields = fields
        self.itemId = itemId
        self.content = content
        self.onCopy = onCopy
        // Restore before Form measures its rows, rather than shrinking visible content on appear.
        _collapsed = State(initialValue: Set(AppDefaults.store.stringArray(forKey: "customFieldSections.collapsed." + itemId) ?? []))
    }

    @State private var collapsed: Set<String> = []
    @Environment(\.demoPreferences) private var demoPreferences

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Collapses or expands a section, from its chevron or its title; remembered per item.
    private func toggle(_ id: String) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            if collapsed.contains(id) { collapsed.remove(id) } else { collapsed.insert(id) }
        }
        (demoPreferences ?? AppDefaults.store).set(Array(collapsed), forKey: "customFieldSections.collapsed." + itemId)
    }
    @Environment(\.secretGate) private var sectionGate

    var body: some View {
        let grouped = CustomFieldsSection.groups(fields, hiding: hiding)
        // Resolve rich kinds once, even when there are many small sections.
        let prepared = CustomFieldSectionDraft(fields.map(DraftCustomField.init)).entries.map(\.field)
        ForEach(grouped.groups) { group in
            ItemDetailSection(headerTitle(group), onTitleTap: { toggle(group.id) }, headerActions: {
                HStack(spacing: Spacing.headerGap) {
                    Button {
                        toggle(group.id)
                    } label: {
                        Image(systemName: "chevron.right")
                            .rotationEffect(.degrees(collapsed.contains(group.id) ? 0 : 90))
                            .headerActionTarget()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(collapsed.contains(group.id) ? "Expand section" : "Collapse section")
                    .accessibilityLabel("\(collapsed.contains(group.id) ? "Expand" : "Collapse") \(group.title)")
                    Group {
                        Button {
                            let positions = group.positions
                            let lines = positions.compactMap { position -> String? in
                                let field = fields[position]
                                let kind = prepared[position].kind ?? CustomFieldKind.fallback(field.type)
                                guard field.type != .hidden, field.type != .linked, kind.storageType != .hidden else { return nil }
                                let value = kind == .json ? field.value ?? "" : LegacyCustomFieldNormalizer.normalize(field.value ?? "").value
                                return "\(group.inferredLabels ? InternalFieldName.label(CustomFieldSections.displayLabel(field.name)) : InternalFieldName.label(field.name)): \(value)"
                            }
                            onCopy(lines.joined(separator: "\n"))
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .headerActionTarget()
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Copy non-hidden fields in this section")
                        .disabled(sectionGate.isLocked)
                        .accessibilityLabel("Copy non-hidden fields in \(group.title)")
                    }
                }
            }) {
                if !collapsed.contains(group.id) {
                    CustomFieldsSection(fields: fields, itemId: itemId, content: content, shown: group.fields, shownPositions: group.positions,
                                        preparedFields: prepared, inferredLabels: group.inferredLabels, onCopy: onCopy)
                }
            }
        }
        .onChange(of: itemId, initial: true) { _, id in
            let saved = (demoPreferences ?? AppDefaults.store).stringArray(forKey: "customFieldSections.collapsed." + id) ?? []
            collapsed = Set(saved)
            Self.report(grouped.problem, itemId: id)
        }
    }

    private func headerTitle(_ group: CustomFieldsSection.FieldGroup) -> String {
        #if os(macOS)
        "\(group.title) (\(group.fields.count))"
        #else
        group.title
        #endif
    }

    private static func report(_ problem: CustomFieldSections.ReadProblem?, itemId: String) {
        guard let problem else { return }
        if reported.count > 500 { reported.removeAll() }
        guard reported.insert(itemId).inserted else { return }
        // The reason only: neither the field's value nor the item's name is logged.
        logger.error("Custom field sections unreadable, showing fields ungrouped: \(String(describing: problem), privacy: .public)")
    }
}

/// The read-only decoded form of an encoded value: Base64 as UTF-8 text, a JWT's header and
/// claims. Collapsed until asked for, so a long payload does not push other fields away and
/// a concealed token's claims never show without a deliberate click.
private struct DecodedValueDisclosure: View {
    let kind: CustomFieldKind
    @State private var expanded = false
    @Environment(\.scenePhase) private var phase
    /// From `decode`, made by the parent once per render: no empty first frame, no second decode.
    let decoded: Decoded

    struct Decoded { var text: String; var issued: Date?; var expiry: Date? }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            // Dates stay dates, so "Expired" is decided when the text is shown.
            Text(Self.text(decoded, now: Date()))
                .font(Typography.fieldValue.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(title)
                .font(Typography.fieldLabel)
                .secondaryText()
        }
        .onChange(of: phase) { if phase != .active { expanded = false } }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in expanded = false }
    }

    // The signature is never checked (see `CustomFieldFormat.jwt`); the title says so.
    private var title: String { kind == .jwt ? "Decoded Token (signature not verified)" : "Decoded Text" }

    /// The decoded form, or nil when there is none (only Base64 text and JWTs have one).
    static func decode(_ kind: CustomFieldKind, _ value: String) -> Decoded? {
        switch kind {
        case .base64:
            return CustomFieldFormat.base64Text(value).map { Decoded(text: $0) }
        case .jwt:
            guard let token = CustomFieldFormat.jwt(value) else { return nil }
            let text = ["Header", token.header, "", "Payload", token.payload].joined(separator: "\n")
            return Decoded(text: text, issued: token.issuedAt, expiry: token.expiry)
        default:
            return nil
        }
    }

    private static func text(_ decoded: Decoded, now: Date) -> String {
        var dates: [String] = []
        if let issued = decoded.issued { dates.append("Issued " + issued.formatted(date: .abbreviated, time: .shortened)) }
        if let expiry = decoded.expiry {
            dates.append((expiry < now ? "Expired " : "Expires ") + expiry.formatted(date: .abbreviated, time: .shortened))
        }
        return dates.isEmpty ? decoded.text : decoded.text + "\n\n" + dates.joined(separator: "\n")
    }
}

#if DEBUG
#Preview("Directory fields", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(data.items[1])
    }
}
#endif
