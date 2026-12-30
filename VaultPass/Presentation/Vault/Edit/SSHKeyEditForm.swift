import SwiftUI

// MARK: - SSHKeyEditForm

/// Edit form for SSH Key vault items.
///
/// Private key is masked by default (same treatment as Login password and Hidden
/// custom fields — spec §4.9). Key fingerprint is read-only: it is auto-derived
/// from the private key by the server and is not sent in the PUT request body.
struct SSHKeyEditForm: View {

    @Binding var draft: DraftSSHKeyContent

    var body: some View {
        Group {
            Group {

                Section("SSH Key") {
                    // Private key is sensitive — masked by default with reveal toggle.
                    MaskedEditFieldRow(label: "Private Key", value: $draft.privateKey)

                    OptionalEditFieldRow(label: "Public Key", value: $draft.publicKey)

                    // Key fingerprint is server-derived; shown for reference only.
                    readOnlyFingerprintRow

                    SSHKeyFileImportRow(draft: $draft)
                }

                SSHConfigEditSection(fields: $draft.customFields)

                Section("Notes") {
                    OptionalEditFieldRow(label: "Notes", value: $draft.notes)
                }

                CustomFieldsEditSection(fields: $draft.customFields,
                                        managedElsewhere: SSHHostConfig.indices(in: draft.customFields.map(\.customField)))
            }
        }

    }

    @ViewBuilder
    private var readOnlyFingerprintRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: Spacing.compact) {
                Text("Key Fingerprint")
                    .font(Typography.fieldLabel)
                    .foregroundStyle(.secondary)
                Text(draft.keyFingerprint ?? "—")
                    .font(Typography.fieldValue.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

#if DEBUG
#Preview("SSHKey", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[5]), isPresented: .constant(true))
    }
}
#endif
