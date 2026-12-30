import SwiftUI

// MARK: - SecureNoteDetailView

/// Detail view for Secure Note items.
///
/// Displays the note body in a "Note" card and any custom fields in a
/// "Custom Fields" card. Both sections are hidden when their content is empty.
struct SecureNoteDetailView: View {

    let item:       VaultItem
    let secureNote: SecureNoteContent
    let onCopy:     (String) -> Void
    /// The sections to show: `ItemDetailView` asks for one at a time, between its own sections.
    var parts: [DetailPart]? = nil

    var body: some View {
        ForEach(parts ?? DetailLayout.parts(for: .secureNote, in: ItemArrangement.shared.orders), id: \.self) { part in
            switch part {
            case .template:
                if item.isCertificate && !CertificateFile.intact(secureNote.customFields) {
                    Label("Certificate data is incomplete or damaged.", systemImage: "exclamationmark.triangle")
                } else if let template = item.template {
                    TemplateDetailSection(template: template, fields: secureNote.customFields, itemID: item.id, onCopy: onCopy)
                    if item.isCertificate {
                        ItemDetailSection("File") {
                            KeyFileExportMenu(source: .certificate(secureNote.customFields), itemName: item.name)
                                .padding(.horizontal, Spacing.rowHorizontal)
                                .padding(.vertical, Spacing.rowVertical)
                        }
                    }
                }
            case .wifi:
                if item.template != .router,
                   let network = WiFiNetwork(customFields: secureNote.customFields, itemName: item.name, isSecureNote: true) {
                    WiFiNetworkSection(network: network, itemID: item.id, onCopy: onCopy)
                }
            case .notes:
                if let notes = secureNote.notes, !notes.isEmpty {
                    ItemDetailSection("Note") {
                        FieldRowView(label: "Note", value: notes, itemId: item.id, isMultiLine: true, showsLabel: false, isSecret: true, onCopy: onCopy)
                    }
                }
            case .custom:
                // Ungrouped fields, then one section per custom field section.
                CustomFieldGroupSections(fields: secureNote.customFields, itemId: item.id, content: item.content,
                                         hiding: item.template == .router ? [] : WiFiNetwork.fieldIndices(in: secureNote.customFields, itemName: item.name, isSecureNote: true), onCopy: onCopy)
            default: EmptyView()
            }
        }
    }
}

#if DEBUG
#Preview("SecureNote", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(data.items[4])
    }
}
#endif
