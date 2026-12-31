import SwiftUI

// MARK: - IdentityDetailView

/// Detail view for Identity items (FR-030, FR-046).
///
/// The 17+ identity fields are grouped into six labelled card sections to reduce
/// cognitive load: Personal Info, ID Numbers, Contact, Address, Notes, Custom Fields.
/// Each section is hidden entirely when all of its fields are nil/empty.
struct IdentityDetailView: View {

    let item:     VaultItem
    let identity: IdentityContent
    let onCopy:   (String) -> Void
    /// The sections to show: `ItemDetailView` asks for one at a time, between its own sections.
    var parts: [DetailPart]? = nil

    // MARK: - Section presence helpers

    /// An empty string from an import or another client counts as absent: it would show a
    /// label over a blank value.
    private func present(_ value: String?) -> Bool { value?.isEmpty == false }

    private var hasPersonalInfo: Bool {
        present(identity.title) || present(identity.firstName) ||
        present(identity.middleName) || present(identity.lastName) || present(identity.company)
    }

    private var hasIDNumbers: Bool {
        present(identity.ssn) || present(identity.passportNumber) || present(identity.licenseNumber)
    }

    private var hasContact: Bool {
        present(identity.email) || present(identity.phone) || present(identity.username)
    }

    private var hasAddress: Bool {
        present(identity.address1) || present(identity.address2) || present(identity.address3) ||
        present(identity.city) || present(identity.state) ||
        present(identity.postalCode) || present(identity.country)
    }

    private var mapsURL: URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "maps.apple.com"
        components.path = "/"
        // In the country's own order (KR postcode first, JP 〒, US "City, ST ZIP").
        components.queryItems = [URLQueryItem(name: "q", value: identity.postalAddress.mapsQuery())]
        return components.url
    }

    var body: some View {
        ForEach(parts ?? DetailLayout.parts(for: .identity, in: ItemArrangement.shared.orders), id: \.self) { part in
            switch part {
            case .template:
                if let template = item.template {
                    TemplateDetailSection(template: template, fields: identity.customFields, itemID: item.id, onCopy: onCopy,
                                          revision: item.revisionDate)
                }
            case .main:
                if hasPersonalInfo {
                    ItemDetailSection("Name") {
                        fieldRows(.main, [
                            ("Title",       identity.title),
                            ("First Name",  identity.firstName),
                            ("Middle Name", identity.middleName),
                            ("Last Name",   identity.lastName),
                            ("Company",     identity.company),
                        ])
                    }
                }
            case .identification:
                if hasIDNumbers {
                    ItemDetailSection("Identification") {
                        fieldRows(.identification, [
                            ("SSN",             identity.ssn),
                            ("Passport Number", identity.passportNumber),
                            ("License Number",  identity.licenseNumber),
                        ])
                    }
                }
            case .contact:
                if hasContact {
                    ItemDetailSection("Contact") {
                        fieldRows(.contact, [
                            ("Email",    identity.email),
                            ("Phone",    identity.phone),
                            ("Username", identity.username),
                        ])
                    }
                }
            case .address:
                if hasAddress {
                    ItemDetailSection("Address") {
                        FieldRowView(label: "Formatted Address", value: identity.formattedAddress, itemId: item.id, isMultiLine: true, url: mapsURL, onCopy: onCopy)
                        // Looked up only once this section is on screen (privacy note in AddressMapView).
                        AddressMapView(address: identity.postalAddress.mapsQuery(),
                                       queries: identity.postalAddress.mapLookupQueries(),
                                       title: item.name.isEmpty ? "Address" : item.name,
                                       cacheKey: AddressLocationCache.key(itemID: item.id, revision: item.revisionDate,
                                                                          field: "identityAddress",
                                                                          address: identity.postalAddress.mapsQuery()))
                        fieldRows(.address, [
                            ("Address 1",    identity.address1),
                            ("Address 2",    identity.address2),
                            ("Address 3",    identity.address3),
                            ("City",         identity.city),
                            ("State",        identity.state),
                            ("Postal Code",  identity.postalCode),
                            ("Country",      identity.country),
                        ])
                    }
                }
            case .notes:
                if let notes = identity.notes, !notes.isEmpty {
                    ItemDetailSection("Notes") {
                        FieldRowView(label: "Notes", value: notes, itemId: item.id, isMultiLine: true, showsLabel: false, isSecret: true, onCopy: onCopy)
                    }
                }
            case .wifi:
                // Wi-Fi details kept in custom fields (the Router / Wi-Fi template shows its own).
                if item.template != .router, let network = WiFiNetwork(customFields: identity.customFields) {
                    WiFiNetworkSection(network: network, itemID: item.id, onCopy: onCopy)
                }
            case .custom:
                // Ungrouped fields, then one section per custom field section.
                CustomFieldGroupSections(fields: identity.customFields, itemId: item.id, content: item.content,
                                         hiding: item.template == .router ? [] : WiFiNetwork.fieldIndices(in: identity.customFields), onCopy: onCopy)
            default: EmptyView()
            }
        }
    }

    // MARK: - Private helpers

    /// Renders a sequence of optional field rows with dividers between present fields.
    @ViewBuilder
    private func fieldRows(_ part: DetailPart, _ pairs: [(String, String?)]) -> some View {
        // Filter to only present values first so dividers are placed correctly.
        let order = DetailLayout.fields(for: .identity, in: part, orders: ItemArrangement.shared.orders)
        let present = order.compactMap { name in pairs.first { $0.0 == name && $0.1?.isEmpty == false } }
        ForEach(present.indices, id: \.self) { index in
            let (label, value) = present[index]
            if label == "Country", let raw = value {
                // Flag and localized name for a stored code; Copy copies the name.
                let country = CountryRegion.display(raw)
                FieldRowView(label: label, value: country.text, itemId: item.id, onCopy: { _ in onCopy(country.name) })
            } else if label == "Email", let raw = value {
                FieldRowView(label: label, value: raw, itemId: item.id,
                             url: CustomFieldKind.email.actionURL(raw), onCopy: onCopy)
            } else if label == "Phone", let raw = value {
                FieldRowView(label: label, value: PhoneDisplay.text(raw), itemId: item.id,
                             url: PhoneDisplay.telURL(raw), onCopy: { _ in onCopy(raw) })
            } else {
                FieldRowView(label: label, value: value!, itemId: item.id, isMasked: ["SSN", "Passport Number", "License Number"].contains(label), onCopy: onCopy)
            }
        }
    }
}

#if DEBUG
#Preview("Identity", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(data.items[3])
    }
}
#endif
