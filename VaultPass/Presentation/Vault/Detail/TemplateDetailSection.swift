import SwiftUI

struct TemplateDetailSection: View {
    let template: ItemTemplate
    let fields: [CustomField]
    let itemID: String
    let onCopy: (String) -> Void
    /// The item's revision, so a map lookup is cached per revision (`AddressLocationCache`).
    var revision: Date? = nil

    var body: some View {
        if !template.fields.isEmpty {
        ItemDetailSection(template.titleHint.map { "\(template.title) · \($0)" } ?? template.title) {
            if let expiry = DocumentExpiry.status(template: template, fields: fields) {
                DocumentExpiryRow(expiry: expiry)
            }
            if template == .router {
                if template.value("adminURL", in: fields)?.lowercased().hasPrefix("http:") == true {
                    Label("Unencrypted HTTP connection", systemImage: "exclamationmark.triangle")
                        .font(Typography.fieldLabel).foregroundStyle(.orange)
                        .padding(.vertical, Spacing.formRowVertical)
                }
            }
            if template == .bankAccount, let iban = template.value("iban", in: fields), !ItemTemplate.isValidIBAN(iban) {
                Label("IBAN checksum is invalid", systemImage: "exclamationmark.triangle")
                    .font(Typography.fieldLabel).foregroundStyle(.orange)
                        .padding(.vertical, Spacing.formRowVertical)
            }
            ForEach(template.fields, id: \.key) { field in
                if let value = template.value(field.key, in: fields), !value.isEmpty {
                    let label = DocumentLabels.label(for: field)
                    if field.kind == .masked {
                        // Passwords, PINs and national identification numbers.
                        FieldRowView(label: label, value: display(value, field: field), itemId: itemID,
                                     isMasked: true, onCopy: { _ in onCopy(value) })
                    } else if field.kind == .country {
                        // Flag and localized name for a stored code; free text exactly as stored.
                        let country = CountryRegion.display(value)
                        FieldRowView(label: label, value: country.text, itemId: itemID, onCopy: { _ in onCopy(country.name) })
                    } else if field.kind == .phone || field.key.hasSuffix("Phone") {
                        FieldRowView(label: label, value: PhoneDisplay.text(value), itemId: itemID,
                                     url: PhoneDisplay.telURL(value), onCopy: { _ in onCopy(value) })
                    } else {
                        FieldRowView(label: label, value: display(value, field: field), itemId: itemID,
                                     url: field.url ? safeURL(value) : nil, onCopy: { _ in onCopy(value) })
                    }
                    if field.key == "branchAddress" {
                        let branch = PostalAddress(lines: [value], country: template.value("branchCountry", in: fields))
                        let query = branch.mapsQuery()
                        AddressMapView(address: query, queries: branch.mapLookupQueries(), title: template.value("bankName", in: fields) ?? label,
                                       cacheKey: AddressLocationCache.key(itemID: itemID, revision: revision,
                                                                          field: field.key, address: query))
                    }
                    if let warning = warnings[field.key] {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(Typography.fieldLabel)
                            .secondaryText()
                    }
                }
            }
            if let note = template.note {
                Text(note)
                    .font(Typography.utility)
                    .secondaryText()
                    .padding(.vertical, Spacing.formRowVertical)
            }
        }
        if let network = WiFiNetwork(template: template, fields: fields) {
            WiFiNetworkSection(network: network, itemID: itemID)
        }
        }
    }

    /// Warn-only format messages for document numbers that look unusual.
    private var warnings: [String: String] { template.warnings(in: fields) }

    private func display(_ value: String, field: ItemTemplate.Field) -> String {
        if template == .bankAccount && field.key == "iban" { return ItemTemplate.formattedIBAN(value) }
        return field.date ? ItemTemplate.formattedDate(value) : value
    }
    private func safeURL(_ value: String) -> URL? {
        guard let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
}

#if DEBUG
#Preview("Template Detail Section") {
    TemplateDetailSection(template: .passport, fields: [
        CustomField(name: ItemTemplate.passport.prefix + "passportNumber", value: "SAMPLE123", type: .text, linkedId: nil)
    ], itemID: "sample", onCopy: { _ in })
}
#endif
