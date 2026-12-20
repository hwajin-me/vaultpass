import SwiftUI

// MARK: - CardDetailView

/// Detail view for Card items.
///
/// Payment card fields are grouped into a "Card Details" section.
/// Notes and Custom Fields sections are hidden when empty.
struct CardDetailView: View {

    let item:   VaultItem
    let card:   CardContent
    let onCopy: (String) -> Void
    /// The sections to show: `ItemDetailView` asks for one at a time, between its own sections.
    var parts: [DetailPart]? = nil

    var body: some View {
        ForEach(parts ?? DetailLayout.parts(for: .card, in: ItemArrangement.shared.orders), id: \.self) { part in
            switch part {
            case .main:
                ItemDetailSection("Card Details") {
                        ForEach(DetailLayout.fields(for: .card, in: .main, orders: ItemArrangement.shared.orders), id: \.self) { field in
                            switch field {
                            case "Cardholder Name":
                    if let name = card.cardholderName {
                        FieldRowView(label: "Cardholder Name", value: name, itemId: item.id, onCopy: onCopy)
                    }
                            case "Brand":
                    if let brand = card.brand {
                        FieldRowView(label: "Brand", value: brand, itemId: item.id, onCopy: onCopy)
                    }
                            case "Card Number":
                    if let number = card.number {
                        FieldRowView(
                            label: "Card Number", value: number,
                            itemId: item.id, isMasked: true, onCopy: onCopy
                        )
                    }
                            case "Expiration":
                    if card.expMonth != nil || card.expYear != nil {
                        let expiry = [card.expMonth, card.expYear]
                            .compactMap { $0 }
                            .joined(separator: "/")
                        FieldRowView(label: "Expiration", value: expiry, itemId: item.id, onCopy: onCopy)
                    }
                            case "Security Code":
                    if let code = card.code {
                        FieldRowView(
                            label: "Security Code", value: code,
                            itemId: item.id, isMasked: true, onCopy: onCopy
                        )
                    }
                            default: EmptyView()
                            }
                        }
                }
            case .notes:
                if let notes = card.notes, !notes.isEmpty {
                    ItemDetailSection("Notes") {
                        FieldRowView(label: "Notes", value: notes, itemId: item.id, isMultiLine: true, showsLabel: false, isSecret: true, onCopy: onCopy)
                    }
                }
            case .custom:
                // Ungrouped fields, then one section per custom field section.
                CustomFieldGroupSections(fields: card.customFields, itemId: item.id, content: item.content, onCopy: onCopy)
            default: EmptyView()
            }
        }
    }
}
