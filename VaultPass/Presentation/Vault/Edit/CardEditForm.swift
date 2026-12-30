import SwiftUI

// MARK: - CardEditForm

/// Edit form for Card vault items.
///
/// Mirrors the layout of `CardDetailView`. All card fields are editable text fields.
struct CardEditForm: View {

    @Binding var draft: DraftCardContent

    var body: some View {
        Group {
            Group {

                Section("Card Details") {
                    OptionalEditFieldRow(label: "Cardholder Name", value: $draft.cardholderName)

                    OptionalEditFieldRow(label: "Brand", value: $draft.brand)

                    MaskedEditFieldRow(label: "Number", value: $draft.number)

                    OptionalEditFieldRow(label: "Expiry Month", value: $draft.expMonth)

                    OptionalEditFieldRow(label: "Expiry Year", value: $draft.expYear)

                    MaskedEditFieldRow(label: "Security Code", value: $draft.code)
                }

                Section("Notes") {
                    OptionalEditFieldRow(label: "Notes", value: $draft.notes)
                }

                CustomFieldsEditSection(fields: $draft.customFields, linkTargets: LinkedFieldChoices.targets(for: .card))
            }
        }

    }
}

#if DEBUG
#Preview("Card", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[2]), isPresented: .constant(true))
    }
}
#endif
