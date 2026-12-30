import SwiftUI

// MARK: - IdentityEditForm

/// Edit form for Identity vault items.
///
/// Groups the 17+ identity fields into the same six card sections as `IdentityDetailView`
/// so the edit layout is consistent with the read-only view: Personal Info, ID Numbers,
/// Contact, Address, Notes, Custom Fields.
struct IdentityEditForm: View {

    @Binding var draft: DraftIdentityContent

    /// Person and identity-document templates; nil for a plain identity.
    private var template: ItemTemplate? {
        ItemTemplate.parse(draft.customFields.map { CustomField(name: $0.name, value: $0.value, type: $0.type, linkedId: $0.linkedId) })
            .flatMap { $0.isIdentity ? $0 : nil }
    }

    /// Documents show only the native fields printed on them; plain identities show all. A
    /// field that already holds a value always stays editable, so nothing becomes unreachable.
    private func shows(_ field: ItemTemplate.NativeIdentityField) -> Bool {
        guard let template, template != .person else { return true }
        return template.nativeIdentityFields.contains(field) || hasValue(field)
    }

    private func hasValue(_ field: ItemTemplate.NativeIdentityField) -> Bool {
        let values: [String?] = switch field {
        case .name: [draft.title, draft.firstName, draft.middleName, draft.lastName]
        case .address: [draft.address1, draft.address2, draft.address3, draft.city, draft.state, draft.postalCode, draft.country]
        case .email: [draft.email]
        case .phone: [draft.phone]
        case .company: [draft.company]
        case .username: [draft.username]
        case .ssn: [draft.ssn]
        case .passportNumber: [draft.passportNumber]
        case .licenseNumber: [draft.licenseNumber]
        }
        return values.contains { !($0 ?? "").isEmpty }
    }

    private func label(_ base: String, _ field: ItemTemplate.NativeIdentityField) -> String {
        DocumentLabels.label(base, template: template, field: field)
    }

    var body: some View {
        Group {
            // Documents lead with their own card (number, dates, issuer), like the detail view.
            if let template, template != .person {
                TemplateEditSection(template: template, fields: $draft.customFields)
            }

            if shows(.name) || shows(.company) {
                Section(label("Name", .name)) {
                    if shows(.name) {
                        OptionalEditFieldRow(label: "Title",       value: $draft.title)
                        OptionalEditFieldRow(label: "First Name",  value: $draft.firstName)
                        OptionalEditFieldRow(label: "Middle Name", value: $draft.middleName)
                        OptionalEditFieldRow(label: "Last Name",   value: $draft.lastName)
                    }
                    if shows(.company) {
                        OptionalEditFieldRow(label: "Company",     value: $draft.company)
                    }
                }
            }

            if shows(.ssn) || shows(.passportNumber) || shows(.licenseNumber) {
                Section("Identification") {
                    if shows(.ssn) {
                        MaskedEditFieldRow(label: "SSN", value: $draft.ssn)
                    }
                    if shows(.passportNumber) {
                        MaskedEditFieldRow(label: documentLabel("Passport Number", storage: .passportNumber),
                                           value: $draft.passportNumber)
                    }
                    if shows(.licenseNumber) {
                        MaskedEditFieldRow(label: documentLabel("License Number", storage: .licenseNumber),
                                           value: $draft.licenseNumber)
                    }
                    if let warning = documentNumberWarning {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(Typography.fieldLabel)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if shows(.email) || shows(.phone) || shows(.username) {
                Section("Contact") {
                    if shows(.email) { OptionalEditFieldRow(label: "Email", value: $draft.email) }
                    if shows(.phone) { PhoneNumberField(title: "Phone", value: $draft.phone) }
                    if shows(.username) { OptionalEditFieldRow(label: "Username", value: $draft.username) }
                }
            }

            if shows(.address) {
                Section(label("Address", .address)) {
                    OptionalEditFieldRow(label: "Address Line 1", value: $draft.address1)
                    OptionalEditFieldRow(label: "Address Line 2", value: $draft.address2)
                    OptionalEditFieldRow(label: "Address Line 3", value: $draft.address3)
                    OptionalEditFieldRow(label: "City",         value: $draft.city)
                    OptionalEditFieldRow(label: "State",        value: $draft.state)
                    OptionalEditFieldRow(label: "Postal Code",  value: $draft.postalCode)
                    // Bitwarden keeps free text here: a chosen country is stored as its ISO code,
                    // text typed elsewhere stays until another country is chosen.
                    CountryField(label: "Country", value: Binding(get: { draft.country ?? "" },
                                                                  set: { draft.country = $0.isEmpty ? nil : $0 }))
                }
            }

            Section("Notes") {
                OptionalEditFieldRow(label: "Notes", value: $draft.notes)
            }

            if template == .person, let template {
                TemplateEditSection(template: template, fields: $draft.customFields)
            }
            CustomFieldsEditSection(fields: $draft.customFields, linkTargets: LinkedFieldChoices.targets(for: .identity))
        }
    }

    /// "Passport Number (여권번호 / 旅券番号)" when the document keeps its number natively.
    private func documentLabel(_ base: String, storage: ItemTemplate.NativeIdentityField) -> String {
        guard let template, template.documentNumberStorage == storage, let field = template.documentNumber else { return base }
        return DocumentLabels.label(for: field)
    }

    /// Warn-only check of the natively stored document number; saving is never blocked.
    private var documentNumberWarning: String? {
        guard let template, let field = template.documentNumber else { return nil }
        let value = template.documentNumberStorage == .passportNumber ? draft.passportNumber : draft.licenseNumber
        guard let value, !value.isEmpty else { return nil }
        return field.warning(for: value)
    }
}

#if DEBUG
#Preview("Identity", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[3]), isPresented: .constant(true))
    }
}
#endif
