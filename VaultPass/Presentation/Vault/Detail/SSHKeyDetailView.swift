import SwiftUI

// MARK: - SSHKeyDetailView

/// Detail view for SSH Key items (FR-047).
///
/// Public key and fingerprint are displayed as visible text.
/// Private key is masked by default and revealable on explicit user action.
/// "[No fingerprint]" placeholder is shown when the fingerprint field is absent or empty.
///
/// Fields are grouped into a "Key" card. Notes and Custom Fields sections
/// are hidden when empty.
struct SSHKeyDetailView: View {

    let item:   VaultItem
    let sshKey: SSHKeyContent
    let onCopy: (String) -> Void
    /// The sections to show: `ItemDetailView` asks for one at a time, between its own sections.
    var parts: [DetailPart]? = nil

    var body: some View {
        ForEach(parts ?? DetailLayout.parts(for: .sshKey, in: ItemArrangement.shared.orders), id: \.self) { part in
            switch part {
            case .main:
                ItemDetailSection("Key", headerActions: {
                    KeyFileExportMenu(source: .sshKey(sshKey), itemName: item.name)
                }) {
                        ForEach(DetailLayout.fields(for: .sshKey, in: .main, orders: ItemArrangement.shared.orders), id: \.self) { field in
                            switch field {
                            case "Public Key":
                    // Public key — visible
                    if let publicKey = sshKey.publicKey {
                        FieldRowView(
                            label:  "Public Key",
                            value:  publicKey,
                            itemId: item.id,
                            isMultiLine: true,
                            onCopy: onCopy
                        )
                    }

                            case "Fingerprint":
                    // Fingerprint — visible; "[No fingerprint]" placeholder (FR-047)
                    let hasFingerprint = sshKey.keyFingerprint?.isEmpty == false
                    let fingerprint = hasFingerprint ? sshKey.keyFingerprint! : "[No fingerprint]"
                    FieldRowView(
                        label:  "Fingerprint",
                        value:  fingerprint,
                        itemId: item.id,
                        onCopy: hasFingerprint ? onCopy : nil
                    )

                            case "Private Key":
                    // Private key — masked by default.
                    // Security goal: the SSH private key is long-lived credentials material;
                    // masking prevents accidental shoulder-surfing and screen-capture exposure.
                    // The user must explicitly tap the reveal button to view the raw key.
                    if let privateKey = sshKey.privateKey {
                        FieldRowView(
                            label:    "Private Key",
                            value:    privateKey,
                            itemId:   item.id,
                            isMasked: true,
                            onCopy:   onCopy
                        )
                    }
                            default: EmptyView()
                            }
                        }
                }
                SSHConfigDetailSection(config: SSHHostConfig(customFields: sshKey.customFields), item: item, onCopy: onCopy)
            case .notes:
                if let notes = sshKey.notes, !notes.isEmpty {
                    ItemDetailSection("Notes") {
                        FieldRowView(label: "Notes", value: notes, itemId: item.id, isMultiLine: true, showsLabel: false, isSecret: true, onCopy: onCopy)
                    }
                }
            case .custom:
                // Ungrouped fields, then one section per custom field section.
                CustomFieldGroupSections(fields: sshKey.customFields, itemId: item.id, content: item.content,
                                         hiding: SSHConfigDetailSection.shownFieldIndices(in: sshKey.customFields), onCopy: onCopy)
            default: EmptyView()
            }
        }
    }
}

#if DEBUG
#Preview("SSHKey", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(data.items[5])
    }
}
#endif
