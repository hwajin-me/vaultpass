import SwiftUI

struct TemplateEditSection: View {
    let template: ItemTemplate
    @Binding var fields: [DraftCustomField]

    var body: some View {
        if !template.fields.isEmpty {
            Section {
                ForEach(template.fields, id: \.key) { field in
                    row(for: field)
                    // Warn-only: an unusual number is saved as typed.
                    if let warning = field.warning(for: binding(field).wrappedValue), !binding(field).wrappedValue.isEmpty {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(Typography.fieldLabel)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(template.titleHint.map { "\(template.title) · \($0)" } ?? template.title)
            } footer: {
                if let note = template.note { Text(note) }
            }
        }
    }

    /// One native row per field kind. Unknown future kinds fall back to a text field, so a
    /// template change in the Domain layer never leaves a field without an editor.
    @ViewBuilder
    private func row(for field: ItemTemplate.Field) -> some View {
        let label = DocumentLabels.label(for: field)
        switch field.kind {
        case .toggle:
            NativeToggle(title: label, isOn: Binding(get: { binding(field).wrappedValue == "true" },
                                                           set: { binding(field).wrappedValue = String($0) }))
        case .choice:
            NativeSelection(title: label, selection: binding(field),
                            options: [(value: "", label: "None")] + field.options.map { (value: $0, label: $0) },
                            radio: (2...4).contains(field.options.count + 1))
        case .date:
            LabeledContent(label) {
                HStack(spacing: Spacing.headerGap) {
                    Toggle("Set \(field.label)", isOn: Binding(
                        get: { !binding(field).wrappedValue.isEmpty },
                        set: { binding(field).wrappedValue = $0 ? ItemTemplate.isoDate(Date()) : "" }
                    ))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .help("Set \(field.label)")
                    if !binding(field).wrappedValue.isEmpty {
                        DatePicker(field.label, selection: Binding(
                            get: { ItemTemplate.date(binding(field).wrappedValue) ?? Date() },
                            set: { binding(field).wrappedValue = ItemTemplate.isoDate($0) }
                        ), displayedComponents: .date)
                        .datePickerStyle(.field)
                        .labelsHidden()
                        .environment(\.calendar, ItemTemplate.dateCalendar)
                        .environment(\.timeZone, ItemTemplate.dateTimeZone)
                    } else {
                        Text("Not set").foregroundStyle(.secondary)
                    }
                }
            }
            #if os(iOS)
            .labeledContentStyle(.vertical)
            #endif
        case .country:
            // Stores an ISO code when one is chosen; text another client stored stays as written.
            CountryField(label: label, value: binding(field))
        case .masked:
            MaskedEditFieldRow(label: label, value: Binding(get: { binding(field).wrappedValue },
                                                                  set: { binding(field).wrappedValue = $0 ?? "" }))
        default:
            if field.kind == .phone || field.key.hasSuffix("Phone") {
                PhoneNumberField(title: label, value: Binding(
                    get: { let value = binding(field).wrappedValue; return value.isEmpty ? nil : value },
                    set: { binding(field).wrappedValue = $0 ?? "" }))
            } else {
                EditFieldRow(label: label, text: binding(field))
            }
        }
    }

    private func binding(_ field: ItemTemplate.Field) -> Binding<String> {
        Binding(get: { fields.first { $0.name == template.prefix + field.key }?.value ?? "" }, set: { value in
            if let index = fields.firstIndex(where: { $0.name == template.prefix + field.key }) {
                fields[index].value = value
            } else if !value.isEmpty {
                fields.append(DraftCustomField(CustomField(name: template.prefix + field.key, value: value,
                                                          type: field.kind == .masked ? .hidden : .text, linkedId: nil)))
            }
        })
    }
}
