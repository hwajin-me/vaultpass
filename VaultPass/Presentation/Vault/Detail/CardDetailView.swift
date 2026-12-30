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

    /// An empty string from an import or another client counts as absent: it would show a
    /// label over a blank value.
    private static func shown(_ value: String?) -> String? { value?.isEmpty == false ? value : nil }

    var body: some View {
        ForEach(parts ?? DetailLayout.parts(for: .card, in: ItemArrangement.shared.orders), id: \.self) { part in
            switch part {
            case .main:
                ItemDetailSection("Card Details") {
                        ForEach(DetailLayout.fields(for: .card, in: .main, orders: ItemArrangement.shared.orders), id: \.self) { field in
                            switch field {
                            case "Cardholder Name":
                    if let name = Self.shown(card.cardholderName) {
                        FieldRowView(label: "Cardholder Name", value: name, itemId: item.id, onCopy: onCopy)
                    }
                            case "Brand":
                    if let brand = Self.shown(card.brand) {
                        FieldRowView(label: "Brand", value: brand, itemId: item.id, onCopy: onCopy)
                    }
                            case "Card Number":
                    if let number = Self.shown(card.number) {
                        FieldRowView(
                            label: "Card Number", value: number,
                            itemId: item.id, isMasked: true, onCopy: onCopy
                        )
                    }
                            case "Expiration":
                    if Self.shown(card.expMonth) != nil || Self.shown(card.expYear) != nil {
                        let expiry = [card.expMonth, card.expYear]
                            .compactMap(Self.shown)
                            .joined(separator: "/")
                        FieldRowView(label: "Expiration", value: expiry, itemId: item.id, onCopy: onCopy)
                    }
                            case "Security Code":
                    if let code = Self.shown(card.code) {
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

#if DEBUG
#Preview("Card", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(data.items[2])
    }
}
#endif
