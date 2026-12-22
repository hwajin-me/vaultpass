import SwiftUI

/// One received item before anything is saved: all its values when it becomes a new item, or each
/// difference from the existing item with a switch to overwrite it or leave it.
struct CredentialImportPreviewView: View {
    @ObservedObject var model: CredentialExchangeViewModel
    let entry: CredentialImportEntry
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsSecrets = false

    private var fields: [CredentialImportField] { model.previewFields(for: entry) }
    private var writesIntoExisting: Bool { model.existingItem(for: entry) != nil }

    var body: some View {
        NavigationStack {
            Form {
                if model.needsMasterPassword {
                    Section {
                        MasterPasswordPrompt(count: 1, error: model.masterPasswordError, busy: model.busy,
                            verify: { model.verifyMasterPasswordAndSend($0) }, cancel: { model.cancelMasterPassword() },
                            text: "This item asks for your master password before its values are shown.",
                            actionTitle: "Verify")
                    }
                }
                actionSection
                fieldSection
            }
            .formStyle(.grouped)
            .navigationTitle(entry.draft.name.isEmpty ? "Preview" : entry.draft.name)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("import.preview.done")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: ControlMetrics.exchangeMinWidth, minHeight: ControlMetrics.exchangeMinHeight)
        #endif
        .onChange(of: scenePhase) { _, phase in if phase != .active { showsSecrets = false } }
        .onDisappear { if model.needsMasterPassword { model.cancelMasterPassword() } }
    }

    private var actionSection: some View {
        Section {
            CredentialImportActionPicker(model: model, entry: entry)
            Toggle("Import this item", isOn: Binding(
                get: { model.selection.contains(entry.id) },
                set: { if $0 { model.selection.insert(entry.id) } else { model.selection.remove(entry.id) } }))
            Toggle("Show passwords and other secrets", isOn: $showsSecrets)
                .accessibilityIdentifier("import.preview.secrets")
            if showsSecrets, model.hidesCurrentSecrets(for: entry) {
                if model.isConcealed(for: entry) {
                    Text(ItemPermissions.hiddenSecretsReason).font(Typography.fieldLabel)
                } else if model.canVerifyMasterPassword {
                    Button("Enter Master Password to Show Current Values") { model.requestCurrentSecrets() }
                        .disabled(model.needsMasterPassword)
                } else {
                    Text("This item asks for your master password, so its current values stay hidden here.").font(Typography.fieldLabel)
                }
            }
        }
        .disabled(model.busy)
    }

    @ViewBuilder private var fieldSection: some View {
        if fields.isEmpty {
            Section { Text(writesIntoExisting ? "The existing item already has these values." : "This item has no values.") }
        } else if writesIntoExisting {
            let chosen = model.chosenFields(for: entry)
            Section {
                ForEach(fields) { field in
                    Toggle(isOn: Binding(get: { chosen.contains(field.key) }, set: { isOn in
                        var keys = model.chosenFields(for: entry)
                        if isOn { keys.insert(field.key) } else { keys.remove(field.key) }
                        model.setChosen(keys, for: entry)
                    })) { difference(field) }
                }
            } header: {
                HStack {
                    Text("\(chosen.count) of \(fields.count) differences overwritten")
                    Spacer()
                    Button("All") { model.setChosen(Set(fields.map(\.key)), for: entry) }
                        .accessibilityLabel("Overwrite all differences")
                    Button("None") { model.setChosen([], for: entry) }
                        .accessibilityLabel("Overwrite no differences")
                }
            } footer: {
                Text("Fields that are off keep their value in VaultPass. Values that are the same are not listed.")
            }
            .disabled(model.busy)
        } else {
            Section("Values") {
                ForEach(fields) { field in
                    VStack(alignment: .leading, spacing: Spacing.headerGap) {
                        Text(field.label).font(Typography.fieldLabel).foregroundStyle(.secondary)
                        Text(shown(field.received, secret: field.isSecret)).font(Typography.fieldValue)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func difference(_ field: CredentialImportField) -> some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            Text(field.label).font(Typography.fieldLabel).foregroundStyle(.secondary)
            switch field.change {
            case .added:
                Text("Add: \(shown(field.received, secret: field.isSecret))").font(Typography.fieldValue)
            case .changed:
                Text("Now: \(shown(field.current, secret: field.isSecret, isCurrent: true))").font(Typography.fieldValue)
                Text("Import: \(shown(field.received, secret: field.isSecret))").font(Typography.fieldValue)
            case .removed:
                Text("Now: \(shown(field.current, secret: field.isSecret, isCurrent: true))").font(Typography.fieldValue)
                Text("Not in the import. Turn on to remove it.").font(Typography.fieldLabel).foregroundStyle(.secondary)
            }
        }
        // Never cut: two long notes may differ only at the end.
        .fixedSize(horizontal: false, vertical: true)
    }

    private func shown(_ value: String?, secret: Bool, isCurrent: Bool = false) -> String {
        guard let value else { return "" }
        guard secret else { return value }
        guard showsSecrets, !(isCurrent && model.hidesCurrentSecrets(for: entry)) else { return "Hidden" }
        return value
    }
}

/// What to do with a received item: add it, update or overwrite an existing one, or add its passkey.
struct CredentialImportActionPicker: View {
    @ObservedObject var model: CredentialExchangeViewModel
    let entry: CredentialImportEntry

    var body: some View {
        let offered = model.options(for: entry)
        if offered.count > 1 {
            Picker("Action", selection: Binding(get: { model.action(for: entry) }, set: { model.actions[entry.id] = $0 })) {
                ForEach(offered, id: \.self) { Text(model.title(for: $0, in: entry)).tag($0) }
            }
            .disabled(model.busy)
            .accessibilityLabel("Action for \(entry.draft.name)")
        } else {
            Text("Add as new item").font(Typography.fieldLabel).foregroundStyle(.secondary)
        }
    }
}

/// One choice for all duplicates of an import.
struct CredentialImportDuplicatesMenu: View {
    @ObservedObject var model: CredentialExchangeViewModel

    var body: some View {
        let count = model.duplicates.count
        if count > 0 {
            Menu("\(count) Duplicates") {
                Button("Overwrite Existing Items") { model.resolveDuplicates(.overwrite) }
                Button("Add as New Items") { model.resolveDuplicates(.addNew) }
                Button("Skip") { model.resolveDuplicates(.skip) }
            }
            .disabled(model.busy)
            .accessibilityIdentifier("import.duplicates")
        }
    }
}

/// The confirmation both platforms ask for before existing items are overwritten.
struct CredentialImportOverwriteConfirmation: ViewModifier {
    @ObservedObject var model: CredentialExchangeViewModel

    func body(content: Content) -> some View {
        content.confirmationDialog(model.overwriteCount == 1 ? "Overwrite 1 existing item?" : "Overwrite \(model.overwriteCount) existing items?",
                                   isPresented: $model.confirmingOverwrite, titleVisibility: .visible) {
            Button("Overwrite", role: .destructive) { model.confirmOverwrite() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The fields chosen in each item's preview are replaced with the imported values. Replaced passwords stay in the item's password history; other replaced values may not be recoverable.")
        }
    }
}
