import SwiftUI

/// User-defined fields as one native row each: name, value, a section menu and a remove
/// button, under "Custom Fields" (ungrouped) and one form section per custom field section
/// (`CustomFieldSections`). Order changes by dragging a row onto another, through the row's
/// context menu or the VoiceOver actions (Move Up/Down); sections are added, renamed,
/// reordered (menu, VoiceOver actions or drag and drop of the section header) and deleted here. Reserved metadata, template fields
/// and the Tags field (edited in Item Metadata) are never shown or moved.
struct CustomFieldsEditSection: View {
    @Binding var fields: [DraftCustomField]
    /// The item's own fields a Linked field can mirror (`LinkedFieldChoices`); empty hides
    /// "Linked" in the Add Field menu (notes and SSH keys have none).
    var linkTargets: [LinkedFieldId] = []
    var offersDirectory = false
    /// Fields another control of the form edits.
    var managedElsewhere: Set<Int> = []
    @State private var pendingDeletion: Int?
    @State private var bindingRevision = UUID()
    /// Why the last change was refused (the layout would be too large to read back).
    @State private var refusal: String?
    @FocusState private var focusedSection: Int?

    private var visibleIndices: [Int] {
        // One read per render: the configuration sits behind a lock.
        let configuration = FieldIntegrations.current
        let template = ItemTemplate.parse(fields.map(\.customField), configuration: configuration)
        // Only the field each feature reads is hidden; a hidden, Boolean or linked field, or a
        // second copy under an earlier name, is not read and stays visible and editable.
        var reserved = ItemMetadata.reservedIndices(in: fields, configuration: configuration)
            .union(Self.tagIndices(fields))
            .union(managedElsewhere)
        // Imported "sign in with" fields edit through the Sign in with control (Item Metadata).
        if configuration[.signIn].isEnabled {
            reserved.formUnion(SignInWithFields.managedIndices(in: fields.map(\.customField)))
        }
        return fields.indices.filter {
            !reserved.contains($0)
                && !(template?.hides(fields[$0].name, configuration: configuration) ?? false)
        }
    }

    /// What the editor can tell about a valid value without changing it: the API key's likely
    /// provider, the IP version, or how a date will read in the detail view.
    nonisolated static func valueNote(kind: CustomFieldKind?, value: String, locale: Locale = .current) -> String? {
        guard let kind, !value.isEmpty, kind.validationMessage(value) == nil else { return nil }
        if kind == .apiKey { return CustomFieldFormat.apiKeyProvider(value).map { "Recognized as \($0)" } }
        if let badge = kind.valueBadge(value) { return badge }
        guard kind == .japaneseDate || kind == .unixTimestamp else { return nil }
        let shown = kind.formatted(value, locale: locale)
        return shown == value ? nil : "Shows as \(shown)"
    }

    /// Positions of the fields `ItemTags` stores tags in; the tags edit in Item Metadata.
    static func tagIndices(_ fields: [DraftCustomField]) -> Set<Int> {
        Set(fields.indices.filter { ItemTags.isTagField(fields[$0].customField) })
    }

    private var signInManaged: Set<Int> {
        FieldIntegrations.current[.signIn].isEnabled ? SignInWithFields.managedIndices(in: fields.map(\.customField)) : []
    }

    var body: some View {
        let indices = visibleIndices
        let draft = CustomFieldSectionDraft(fields)
        Group {
            Section {
                rows(nil, draft: draft, indices: indices)
                #if os(macOS)
                HStack(spacing: Spacing.headerGap) {
                    addFieldMenu(section: nil)
                    addSectionButton(draft)
                }
                #else
                addFieldMenu(section: nil)
                addSectionButton(draft)
                #endif
                if let refusal {
                    InlineNotice(message: refusal, isError: true)
                }
                if draft.problem != nil {
                    InlineNotice(message: "VaultPass could not read this item’s sections, so every field shows here. Adding or changing a section replaces them.",
                                 isError: true)
                }
            } header: {
                NativeSectionHeader(title: "Custom Fields")
            }
            ForEach(draft.sections.indices, id: \.self) { section in
                // A section left with only the "sign in with" fields that Item Metadata edits
                // would be an empty card; any other section keeps its rename and delete controls.
                let members = fields.indices.filter { draft.section(of: $0) == section }
                if members.isEmpty || !members.allSatisfy(signInManaged.contains) {
                Section {
                    rows(section, draft: draft, indices: indices)
                    addFieldMenu(section: section)
                } header: {
                    sectionHeader(section, draft: draft)
                }
                }
            }
        }
        .confirmationDialog(deletionTitle(draft), isPresented: Binding(get: { pendingDeletion != nil },
                                                                       set: { if !$0 { pendingDeletion = nil } }),
                            presenting: pendingDeletion) { section in
            Button("Delete Section", role: .destructive) {
                edit { $0.deleteSection(section) }
                pendingDeletion = nil
            }
            Button("Cancel", role: .cancel) { pendingDeletion = nil }
        } message: { _ in
            Text("This removes the section and all its custom fields and values from this item when you save. Template fields, tags and item metadata are kept.")
        }
    }

    // MARK: Rows

    @ViewBuilder
    private func rows(_ section: Int?, draft: CustomFieldSectionDraft, indices: [Int]) -> some View {
        let positions = indices.filter { draft.section(of: $0) == section }
        ForEach(Array(positions.enumerated()), id: \.element) { position, index in
            CustomFieldEditRow(field: fieldBinding(index),
                               position: position + 1, fieldIndex: index,
                               canMoveUp: position > 0, canMoveDown: position < positions.count - 1,
                               sections: draft.sections, section: section,
                               move: { offset in
                                   let target = position + offset
                                   guard positions.indices.contains(target) else { return }
                                   edit { $0.swapFields(index, positions[target]) }
                               },
                               assign: { target in edit { $0.assign(index, to: target) } },
                               assignToNewSection: {
                                   var added: Int?
                                   edit { draft in
                                       added = draft.addSection()
                                       if let added { draft.assign(index, to: added) }
                                   }
                                   focusedSection = added
                               },
                               remove: { edit { $0.removeField(index) } },
                               dropField: { dragged in
                                   edit { draft in
                                       // Across sections the field joins the target's section first.
                                       if draft.section(of: dragged) != section { draft.assign(dragged, to: section) }
                                       let order = indices.filter { draft.section(of: $0) == section }
                                       for swap in Self.reorderSwaps(moving: dragged, onto: index, order: order) {
                                           draft.swapFields(swap.from, swap.to)
                                       }
                                   }
                               })
        }
    }

    /// Adjacent swaps that carry the field at `moving` to the place of `target` within `order`
    /// (the section's field positions, top to bottom). `swapFields` exchanges whole entries,
    /// so each swap moves the dragged field one place and the others shift by one.
    nonisolated static func reorderSwaps(moving: Int, onto target: Int, order: [Int]) -> [FieldSwap] {
        guard moving != target, let from = order.firstIndex(of: moving),
              let to = order.firstIndex(of: target) else { return [] }
        if from < to {
            return (from..<to).map { FieldSwap(from: order[$0], to: order[$0 + 1]) }
        }
        return stride(from: from, to: to, by: -1).map { FieldSwap(from: order[$0], to: order[$0 - 1]) }
    }

    nonisolated struct FieldSwap: Equatable {
        let from: Int
        let to: Int
    }

    /// Drag payload of a field row: its position, as text, behind a fixed prefix (distinct
    /// from a section header's, so a field dropped on a header is not taken for a section).
    static let fieldDragPrefix = "vaultpass-custom-field:"

    static func draggedField(_ payload: String) -> Int? {
        guard payload.hasPrefix(fieldDragPrefix) else { return nil }
        return Int(payload.dropFirst(fieldDragPrefix.count))
    }

    /// Name changes go through the sections draft, so the field keeps its section; value
    /// changes write the field directly.
    private func fieldBinding(_ index: Int) -> Binding<DraftCustomField> {
        let fallback = DraftCustomField(name: "", type: .text)
        let revision = bindingRevision
        return Binding(
            get: { revision == bindingRevision && fields.indices.contains(index) ? CustomFieldSectionDraft(fields).entries[index].field : fallback },
            set: { updated in
                guard revision == bindingRevision, fields.indices.contains(index) else { return }
                edit { $0.setField(index, updated) }
            })
    }

    private func addSectionButton(_ draft: CustomFieldSectionDraft) -> some View {
        Button(action: addSection) {
            Label("Add Section", systemImage: "rectangle.stack.badge.plus").detailActionTarget()
        }
            .buttonStyle(.borderless)
            .disabled(draft.sections.count >= CustomFieldSections.maximumSections)
            .help("Group custom fields under a name of your own")
    }

    private func addFieldMenu(section: Int?) -> some View {
        Menu {
            if offersDirectory && section == nil {
                Button("Active Directory (LDAP)", systemImage: "server.rack") {
                    edit { $0.addActiveDirectory() }
                }
                .disabled(!CustomFieldSectionDraft(fields).canAddActiveDirectory)
                Divider()
            }
            CustomFieldKindMenuItems { kind in
                var field = DraftCustomField(name: CustomFieldNaming.nextName(for: kind.storageType, existing: fields.map(\.name)), type: kind.storageType)
                field.kind = kind
                edit { $0.appendField(field, section: section) }
            }
            if !linkTargets.isEmpty {
                // A Linked field shows another field of this item under its own name (Bitwarden
                // stores only which field; the value is never copied).
                Menu("Linked", systemImage: "link") {
                    ForEach(linkTargets, id: \.self) { target in
                        Button(target.displayName) { addLinked(target, section: section) }
                    }
                }
            }
        } label: {
            Label("Add Field", systemImage: "plus").detailActionTarget()
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .fixedSize()
        #endif
        .accessibilityLabel(section == nil ? "Add Field" : "Add Field to this section")
    }

    private func add(_ type: CustomFieldType, section: Int?) {
        let field = DraftCustomField(name: CustomFieldNaming.nextName(for: type, existing: fields.map(\.name)), type: type)
        edit { $0.appendField(field, section: section) }
    }

    private func addLinked(_ target: LinkedFieldId, section: Int?) {
        let field = DraftCustomField(CustomField(name: LinkedFieldChoices.name(for: target, existing: fields.map(\.name)),
                                                 value: nil, type: .linked, linkedId: target))
        edit { $0.appendField(field, section: section) }
    }

    // MARK: Sections

    private func sectionHeader(_ section: Int, draft: CustomFieldSectionDraft) -> some View {
        let name = draft.sections.indices.contains(section) ? draft.sections[section] : ""
        let title = Self.title(name)
        let count = draft.sections.count
        let revision = bindingRevision
        return HStack(spacing: Spacing.headerGap) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .help("Drag to reorder sections")
                .accessibilityHidden(true)
            TextField("Section name", text: Binding(get: { name }, set: { new in
                guard revision == bindingRevision else { return }
                edit { $0.renameSection(section, to: new) }
            }),
                      prompt: Text(CustomFieldSections.untitledName))
                .textFieldStyle(.plain)
                .font(Typography.sectionHeader)
                .labelsHidden()
                .focused($focusedSection, equals: section)
                #if os(iOS)
                .detailActionTarget()
                .onTapGesture { focusedSection = section }
                #endif
                .accessibilityLabel("Name of section \(section + 1)")
            #if os(macOS)
            Spacer()
            #endif
            Menu {
                Button("Move Up", systemImage: "arrow.up") { moveSection(section, by: -1) }.disabled(section == 0)
                Button("Move Down", systemImage: "arrow.down") { moveSection(section, by: 1) }.disabled(section >= count - 1)
                Button("Duplicate Section", systemImage: "plus.square.on.square") { edit { $0.duplicateSection(section) } }
                Divider()
                Button("Delete Section…", systemImage: "trash", role: .destructive) { pendingDeletion = section }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Actions for \(title)")
            .accessibilityLabel("Actions for section \(title)")
        }
        .contentShape(Rectangle())
        .draggable(Self.dragPrefix + String(section))
        .dropDestination(for: String.self) { items, _ in
            guard let from = items.first.flatMap(Self.draggedSection), from != section else { return false }
            edit { $0.moveSection(from, to: section) }
            return true
        }
        .accessibilityAction(named: "Move Section Up") { moveSection(section, by: -1) }
        .accessibilityAction(named: "Move Section Down") { moveSection(section, by: 1) }
        .accessibilityAction(named: "Delete Section") { pendingDeletion = section }
    }

    /// Drag payload of a section header: its position, as text, behind a fixed prefix.
    private static let dragPrefix = "vaultpass-custom-field-section:"

    static func draggedSection(_ payload: String) -> Int? {
        guard payload.hasPrefix(dragPrefix) else { return nil }
        return Int(payload.dropFirst(dragPrefix.count))
    }

    static func title(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? CustomFieldSections.untitledName : trimmed
    }

    private func deletionTitle(_ draft: CustomFieldSectionDraft) -> String {
        guard let section = pendingDeletion, draft.sections.indices.contains(section) else { return "Delete Section?" }
        return "Delete the section “\(Self.title(draft.sections[section]))”?"
    }

    private func addSection() {
        var added: Int?
        edit { added = $0.addSection() }
        focusedSection = added
    }

    private func moveSection(_ section: Int, by offset: Int) {
        edit { $0.moveSection(section, to: section + offset) }
        focusedSection = nil
    }

    /// Every change that can affect sections: read, change, write the fields back.
    private func edit(_ change: (inout CustomFieldSectionDraft) -> Void) {
        var draft = CustomFieldSectionDraft(fields)
        let original = draft
        change(&draft)
        if case .unsupportedVersion = original.problem,
           draft.sections != original.sections || draft.entries.map(\.section) != original.entries.map(\.section) {
            refusal = "Sections use a newer VaultPass format. Section changes are unavailable; other field edits can still be saved."
            return
        }
        // Refused, not saved: a layout over the limit would reopen with every field ungrouped.
        guard draft.fitsStorage else {
            refusal = "This change was not made: the sections would be too large to save. Use fewer or shorter section and field names."
            return
        }
        refusal = nil
        let updated = draft.fields()
        if updated != fields {
            if updated.count != fields.count || draft.sections.count != original.sections.count {
                bindingRevision = UUID()
                focusedSection = nil
                pendingDeletion = nil
            }
            fields = updated
        }
    }
}

/// One custom field. The name is an inline text field in the label position, so it is never
/// repeated as a second label beside the value.
private struct CustomFieldEditRow: View {
    @FocusState private var nameFocused: Bool
    @FocusState private var valueFocused: Bool
    @Binding var field: DraftCustomField
    let position: Int
    /// Position in the item's field list; the drag payload.
    let fieldIndex: Int
    let canMoveUp: Bool
    let canMoveDown: Bool
    /// Every section's name, and the one this field is in (nil: ungrouped).
    let sections: [String]
    let section: Int?
    let move: (Int) -> Void
    let assign: (Int?) -> Void
    let assignToNewSection: () -> Void
    let remove: () -> Void
    /// Another field (its position) was dropped on this row: move it here.
    let dropField: (Int) -> Void

    @State private var isHovered = false
    @State private var isDropTarget = false
    @Environment(\.colorSchemeContrast) private var contrast

    private var displayName: String { field.name.isEmpty ? "Field \(position)" : InternalFieldName.label(field.name) }
    /// VaultPass's own field: its name is fixed, since renaming would disconnect it. While a
    /// name is being typed the text field stays, even if it happens to spell one.
    private var hasFixedName: Bool { InternalFieldName.isInternal(field.name) && !nameFocused }

    var body: some View {
        LabeledContent {
            HStack(spacing: Spacing.headerGap) {
                VStack(alignment: .leading, spacing: Spacing.compact) {
                    value
                    // Keys, encodings and identifiers are not words: no autocorrect, fixed width.
                    .autocorrectionDisabled(field.kind?.prefersMonospaced == true)
                    .fontDesign(field.kind?.prefersMonospaced == true ? .monospaced : nil)
                    #if os(iOS)
                    .frame(minHeight: MobileMetrics.touchTarget)
                    .keyboardType(field.kind == .email ? .emailAddress : field.kind == .phone ? .phonePad : field.kind.map { [.number, .percentage, .currency, .unixTimestamp].contains($0) } == true ? .numbersAndPunctuation : .default)
                    .textInputAutocapitalization(.never)
                    .textContentType(field.kind == .email ? .emailAddress : field.kind == .phone ? .telephoneNumber : nil)
                    #endif
                    if field.kind.map { [.address, .postalCode, .nationalID].contains($0) } == true {
                        CountryField(label: "Country for " + displayName, value: Binding(get: { field.country ?? "" }, set: { new in
                            if field.kind == .address {
                                var lines = (field.value ?? "").components(separatedBy: "\n")
                                if let old = field.country, lines.last == old { lines.removeLast() }
                                if !new.isEmpty { lines.append(new) }
                                field.value = lines.joined(separator: "\n")
                            }
                            field.country = new.isEmpty ? nil : new
                        }))
                    }
                    // Advice only: an invalid value is still saved exactly as typed.
                    if let message = field.kind?.validationMessage(field.value ?? "", country: field.country) {
                        InlineNotice(message: message, isError: true)
                    } else if let note = CustomFieldsEditSection.valueNote(kind: field.kind, value: field.value ?? "") {
                        InlineNotice(message: note)
                    }
                }
                Spacer(minLength: Spacing.none)
                Menu {
                    sectionChoices
                    if field.type != .linked {
                        Menu("Field Type") {
                            CustomFieldKindMenuItems { kind in
                                field.kind = kind; field.type = kind.storageType
                            }
                        }
                    }
                } label: {
                    Image(systemName: "rectangle.stack")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Move \(displayName) to a section")
                .accessibilityLabel("Section for \(displayName)")
                .opacity(isHovered ? 1 : RowActionOpacity.resting(contrast))
                // Faint until the row is hovered or focused, like the detail pane's row actions;
                // never hidden, so keyboard and VoiceOver users always reach it.
                RowActionButton(symbol: "minus.circle", label: "Remove \(displayName)", emphasized: isHovered,
                                action: remove)
                    .foregroundStyle(.red)
            }
        } label: {
            HStack(spacing: Spacing.headerGap) {
                // Drag handle: the row itself is the drag source, the handle says so.
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.secondary)
                    .help("Drag to reorder")
                    .accessibilityHidden(true)
                if hasFixedName {
                    Text(displayName)
                } else {
                    TextField("Name", text: $field.name, prompt: Text("Field name"))
                        .labelsHidden()
                        .accessibilityLabel("Name of custom field \(position)")
                        .focused($nameFocused)
                }
            }
            #if os(iOS)
            .editorFocusArea($nameFocused)
            #endif
        }
        #if os(iOS)
        .labeledContentStyle(.vertical)
        .listRowInsets(.vertical, 2)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        #endif
        .onHover { isHovered = $0 }
        .contentShape(Rectangle())
        .draggable(CustomFieldsEditSection.fieldDragPrefix + String(fieldIndex))
        .dropDestination(for: String.self) { items, _ in
            guard let dragged = items.first.flatMap(CustomFieldsEditSection.draggedField),
                  dragged != fieldIndex else { return false }
            dropField(dragged)
            return true
        } isTargeted: { isDropTarget = $0 }
        .overlay(alignment: .top) {
            // Where the dropped field will land.
            if isDropTarget {
                Rectangle().fill(Color.accentColor).frame(height: ControlMetrics.focusRingWidth)
                    .accessibilityHidden(true)
            }
        }
        .contextMenu {
            Button("Move Up", systemImage: "arrow.up") { move(-1) }.disabled(!canMoveUp)
            Button("Move Down", systemImage: "arrow.down") { move(1) }.disabled(!canMoveDown)
            Menu("Move to Section") { sectionChoices }
            Divider()
            Button("Remove Field", systemImage: "trash", role: .destructive, action: remove)
        }
        .accessibilityAction(named: "Move Up") { if canMoveUp { move(-1) } }
        .accessibilityAction(named: "Move Down") { if canMoveDown { move(1) } }
    }

    @ViewBuilder
    private var sectionChoices: some View {
        Picker("Section", selection: Binding(get: { section }, set: { assign($0) })) {
            Text("Custom Fields").tag(Int?.none)
            ForEach(sections.indices, id: \.self) { index in
                Text(CustomFieldsEditSection.title(sections[index])).tag(Optional(index))
            }
        }
        .pickerStyle(.inline)
        Divider()
        Button("New Section", systemImage: "rectangle.stack.badge.plus", action: assignToNewSection)
            .disabled(sections.count >= CustomFieldSections.maximumSections)
    }

    @ViewBuilder
    private var value: some View {
        switch field.type {
        case .hidden:
            if field.kind == .securityQuestion {
                VStack(alignment: .leading, spacing: Spacing.compact) {
                    TextField("Question", text: structuredPart(0)).accessibilityLabel("Question for \(displayName)")
                    ConcealedValueField(label: "Answer for " + displayName, value: Binding(get: { structuredPart(1).wrappedValue }, set: { structuredPart(1).wrappedValue = $0 ?? "" }))
                }
            } else {
                ConcealedValueField(label: displayName, value: $field.value)
            }
        case .boolean:
            let isOn = Binding(get: { field.value == "true" }, set: { field.value = $0 ? "true" : "false" })
            #if os(iOS)
            // The value in words leading, the switch trailing, as every other switch row.
            Toggle(isOn: isOn) { Text(isOn.wrappedValue ? "On" : "Off").foregroundStyle(.secondary) }
                .accessibilityLabel(displayName)
            #else
            Toggle(displayName, isOn: isOn).toggleStyle(.checkbox).labelsHidden()
            #endif
        case .linked:
            Text(field.linkedId.map { "Linked to \($0.displayName)" } ?? "Linked field")
                .foregroundStyle(.secondary)
                .accessibilityLabel("\(displayName), linked to \(field.linkedId?.displayName ?? "another field")")
        default:
            if field.kind == .country {
                CountryField(label: displayName, value: rawText)
            } else if field.kind == .choice {
                VStack(alignment: .leading, spacing: Spacing.compact) {
                    TextField("Value", text: rawText).accessibilityLabel(displayName)
                    TextField("Choices, one per line", text: Binding(get: { field.choices.joined(separator: "\n") }, set: { field.choices = $0.components(separatedBy: "\n") }), axis: .vertical)
                        .accessibilityLabel("Choices for \(displayName)")
                    Menu("Choose Value") {
                        ForEach(Array(field.choices.enumerated()), id: \.offset) { _, option in
                            Button(option) { field.value = option }
                        }
                    }
                    if let value = field.value, !value.isEmpty, !field.choices.contains(value) {
                        InlineNotice(message: "Value is not in the choices. It will be saved as typed.", isError: true)
                    }
                }
            } else if field.kind == .gender {
                // Suggestions only: the value stays free text.
                HStack {
                    TextField("Gender", text: rawText).accessibilityLabel(displayName)
                    Menu("Choose") {
                        ForEach(["Female", "Male", "Non-binary", "Prefer not to say"], id: \.self) { option in
                            Button(option) { field.value = option }
                        }
                    }
                    .fixedSize()
                    .accessibilityLabel("Choose \(displayName)")
                }
            } else if field.kind == .phone {
                PhoneNumberInput(title: displayName, value: $field.value, focus: $valueFocused)
            } else if field.kind == .date {
                OptionalDateInput(title: displayName, text: rawText)
            } else if field.kind == .monthYear || field.kind == .japaneseDate {
                VStack(alignment: .leading, spacing: Spacing.compact) {
                    TextField(field.kind == .monthYear ? "YYYY-MM" : field.kind == .japaneseDate ? "YYYY-MM-DD or R6.5.1" : "YYYY-MM-DD", text: rawText)
                        .accessibilityLabel(displayName)
                    DatePicker("Choose date", selection: Binding(get: {
                        // Era input (R6.5.1) is read through its ISO form, which is what is saved.
                        let stored = field.kind == .japaneseDate ? CustomFieldKind.japaneseDate.canonical(field.value ?? "") : field.value ?? ""
                        return storageDateFormatter.date(from: stored + (field.kind == .monthYear ? "-01" : "")) ?? Date()
                    }, set: {
                        let date = storageDateFormatter.string(from: $0)
                        field.value = field.kind == .monthYear ? String(date.prefix(7)) : date
                    }), displayedComponents: .date)
                }
            } else if field.kind?.isMultiLine == true {
                TextField(displayName, text: rawText, axis: .vertical)
                    .accessibilityLabel(displayName)
            } else if field.kind == .currency {
                CurrencyCustomFieldInput(value: rawText, label: displayName)
            } else if field.kind == .uuid {
                HStack(spacing: Spacing.headerGap) {
                    plainValueField
                    Button("Generate") { field.value = CustomFieldFormat.newUUID() }
                        .help("Replace the value with a new random UUID")
                        .accessibilityLabel("Generate UUID for \(displayName)")
                }
            } else {
                plainValueField
            }
        }
    }

    private var plainValueField: some View {
        TextField(displayName, text: Binding(get: { field.value ?? "" }, set: { field.value = $0.isEmpty ? nil : $0 }),
                  prompt: Text("Value"))
            .labelsHidden()
            .accessibilityLabel("Value of \(displayName)")
            #if os(iOS)
            .focused($valueFocused)
            .editorFocusArea($valueFocused)
            #endif
    }
    private func structuredPart(_ index: Int) -> Binding<String> {
        Binding(get: {
            let parts = (field.value ?? "").split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.indices.contains(index) ? String(parts[index]) : ""
        }, set: { new in
            let parts = (field.value ?? "").split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            field.value = index == 0 ? new + "\n" + (parts.count > 1 ? parts[1] : "") : (parts.first ?? "") + "\n" + new
        })
    }
    private var rawText: Binding<String> { Binding(get: { field.value ?? "" }, set: { field.value = $0.isEmpty ? nil : $0 }) }
    private var storageDateFormatter: DateFormatter {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }
}

/// Secure text with a reveal toggle and no label of its own (the row supplies it).
private struct ConcealedValueField: View {
    @FocusState private var valueFocused: Bool
    let label: String
    @Binding var value: String?
    @State private var revealed = SecretVisibility.initiallyRevealed(
        visibleByDefault: AppDefaults.store.bool(forKey: SecretVisibility.defaultsKey))
    @Environment(\.scenePhase) private var phase
    @Preference("secretRevealTimeoutSeconds") private var timeout = SecretDisplay.revealTimeoutSeconds
    @Preference(SecretVisibility.defaultsKey) private var visibleByDefault = false

    var body: some View {
        let text = Binding(get: { value ?? "" }, set: { value = $0.isEmpty ? nil : $0 })
        HStack(spacing: Spacing.headerGap) {
            Group {
                if revealed { TextField(label, text: text, prompt: Text("Value")) }
                else { SecureField(label, text: text, prompt: Text("Value")) }
            }
            .labelsHidden()
            .font(Typography.fieldValue.monospaced())
            .accessibilityLabel("Value of \(label)")
            #if os(iOS)
            .focused($valueFocused)
            .editorFocusArea($valueFocused)
            #endif
            Button { revealed.toggle() } label: { Image(systemName: revealed ? "eye.slash" : "eye") }
                .buttonStyle(.inputAccessory)
                .help(revealed ? "Hide" : "Reveal")
                .accessibilityLabel(ControlLabels.action(revealed ? "Hide" : "Reveal", field: label))
        }
        .task(id: revealed) {
            guard revealed, let delay = SecretVisibility.autoHideDelay(visibleByDefault: visibleByDefault, timeout: timeout) else { return }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            revealed = false
        }
        .onChange(of: phase) { if phase != .active { revealed = SecretVisibility.initiallyRevealed(visibleByDefault: visibleByDefault) } }
        .onChange(of: visibleByDefault) { revealed = SecretVisibility.initiallyRevealed(visibleByDefault: visibleByDefault) }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in revealed = false }
        .onDisappear { revealed = false }
    }
}

extension Binding {
    /// A row's text field can still read or commit its binding after the row is removed, and
    /// `$array[index]` traps then. Reads fall back and late writes are dropped.
    func element<Element>(_ index: Int, fallback: Element) -> Binding<Element>
    where Value == [Element], Value: Sendable, Element: Sendable {
        Binding<Element>(
            get: { wrappedValue.indices.contains(index) ? wrappedValue[index] : fallback },
            set: { if wrappedValue.indices.contains(index) { wrappedValue[index] = $0 } })
    }
}

// MARK: - Linked fields

/// Which of an item's own fields a Linked custom field can mirror. Raw values follow the
/// Bitwarden API (`LinkedFieldId`); other item types have none.
nonisolated enum LinkedFieldChoices {
    static func targets(for type: ItemType) -> [LinkedFieldId] {
        switch type {
        case .login:
            [.loginUsername, .loginPassword]
        case .card:
            [.cardCardholderName, .cardNumber, .cardBrand, .cardExpMonth, .cardExpYear, .cardCode]
        case .identity:
            [.identityTitle, .identityFirstName, .identityMiddleName, .identityLastName, .identityFullName,
             .identityUsername, .identityCompany, .identityEmail, .identityPhone,
             .identityAddress1, .identityAddress2, .identityAddress3, .identityCity, .identityState,
             .identityPostalCode, .identityCountry, .identitySsn, .identityPassportNumber,
             .identityLicenseNumber]
        case .secureNote, .sshKey:
            []
        }
    }

    /// The target's name ("Password"), numbered when taken, so the new row says what it mirrors.
    static func name(for target: LinkedFieldId, existing: [String]) -> String {
        let base = target.displayName
        let taken = Set(existing)
        guard taken.contains(base) else { return base }
        var number = 2
        while taken.contains("\(base) \(number)") { number += 1 }
        return "\(base) \(number)"
    }
}

/// "12.50 USD": the amount as typed and a searchable currency list.
private struct CurrencyCustomFieldInput: View {
    @Binding var value: String
    let label: String
    @State private var showsPicker = false

    /// The trailing ISO 4217 code, when the value ends with one.
    private var code: String? {
        value.split(separator: " ").last.map(String.init).flatMap { Self.codes.contains($0) ? $0 : nil }
    }
    private static let codes = Set(Locale.commonISOCurrencyCodes)

    var body: some View {
        HStack(spacing: Spacing.itemRowGap) {
            TextField("Amount", text: $value, prompt: Text(verbatim: "12.50 USD")).labelsHidden()
                .accessibilityLabel("Amount and currency of \(label)")
            Button { showsPicker = true } label: {
                HStack(spacing: Spacing.small) { Text(code ?? "Currency"); PickerChevron() }
                    #if os(iOS)
                    .frame(minHeight: MobileMetrics.touchTarget)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Currency of \(label)")
            .accessibilityValue(code ?? "None")
        }
        .pickerPresentation(isPresented: $showsPicker, title: "Currency") {
            OptionPickerList(prompt: "Search currencies", selected: Set([code].compactMap { $0 }), load: {
                let options = Self.codes.map { PickerOption(id: $0, title: Locale.current.localizedString(forCurrencyCode: $0) ?? $0, detail: $0) }
                return [PickerOptionSection(id: "all", options: options.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending })]
            }, choose: { chosen in
                // Only a recognizable code is replaced; any other text stays as typed.
                let amount = code == nil ? value : value.split(separator: " ").dropLast().joined(separator: " ")
                value = amount.isEmpty ? chosen : amount + " " + chosen
                showsPicker = false
            }) { PickerOptionRow(option: $0) }
        }
    }
}

/// The field types as menu items, grouped by `CustomFieldKind.menuGroups`.
private struct CustomFieldKindMenuItems: View {
    let choose: (CustomFieldKind) -> Void

    var body: some View {
        ForEach(CustomFieldKind.menuGroups.indices, id: \.self) { index in
            let group = CustomFieldKind.menuGroups[index]
            if let title = group.title {
                Menu(title) { buttons(group.kinds) }
            } else {
                buttons(group.kinds)
            }
        }
    }

    private func buttons(_ kinds: [CustomFieldKind]) -> some View {
        ForEach(kinds, id: \.self) { kind in
            Button(kind.displayName, systemImage: kind.symbol) { choose(kind) }
        }
    }
}

#if DEBUG
#Preview("Custom Fields Edit Section", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[1]), isPresented: .constant(true))
    }
}
#endif
