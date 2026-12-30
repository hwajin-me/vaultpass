import SwiftUI

// MARK: - SecureNoteEditForm

/// Edit form for Secure Note vault items.
///
/// Shows an editable Note text field and the existing custom fields section.
struct SecureNoteEditForm: View {

    @Binding var draft: DraftSecureNoteContent

    var body: some View {
        Group {
            Group {

                Section("Note") {
                    OptionalEditFieldRow(label: "Note", value: $draft.notes)
                }

                if let template = ItemTemplate.parse(draft.customFields.map { CustomField(name: $0.name, value: $0.value, type: $0.type, linkedId: $0.linkedId) }), !template.isIdentity {
                    TemplateEditSection(template: template, fields: $draft.customFields)
                }
                CustomFieldsEditSection(fields: $draft.customFields)
            }
        }

    }
}

#if DEBUG
#Preview("SecureNote", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[4]), isPresented: .constant(true))
    }
}
#endif
