import SwiftUI

/// One received item before anything is saved, in the detail view it will have in the vault. When it
/// goes into an existing item, a second page lists each difference with a switch to overwrite or
/// keep it, and the detail view follows those choices.
struct CredentialImportPreviewView: View {
    private enum Page: Hashable { case result, changes }

    @ObservedObject var model: CredentialExchangeViewModel
    let entry: CredentialImportEntry
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsSecrets = false
    @State private var page = Page.result
    @State private var headerHeight: CGFloat = 0
    @State private var windowHeight: CGFloat = 0
    /// Continues what the detail view asked for once the master password is verified.
    @State private var afterVerification: (@MainActor () -> Void)?

    private var fields: [CredentialImportField] { model.previewFields(for: entry) }
    private var choosesFields: Bool { model.choosesFields(for: entry) }

    var body: some View {
        NavigationStack {
            Group {
                if page == .result || !choosesFields, let services = model.previewServices, let previewed = model.previewedItem(for: entry) {
                    detail(previewed, services: services)
                } else {
                    Form {
                        secretsSection
                        fieldSection
                    }
                    .formStyle(.grouped)
                }
            }
            .safeAreaInset(edge: .top, spacing: Spacing.none) { header }
            .navigationTitle("Preview")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("import.preview.done")
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { windowHeight = $0 }
        #if os(macOS)
        .frame(minWidth: ControlMetrics.exchangeMinWidth, minHeight: ControlMetrics.exchangeMinHeight)
        #endif
        .onChange(of: scenePhase) { _, phase in if phase != .active { showsSecrets = false } }
        .onChange(of: model.protectedItemsVerified) { _, verified in
            guard verified else { return }
            afterVerification?()
            afterVerification = nil
        }
        .onChange(of: model.needsMasterPassword) { _, needed in if !needed, !model.protectedItemsVerified { afterVerification = nil } }
        .onDisappear { if model.needsMasterPassword { model.cancelMasterPassword() } }
    }

    // MARK: Header

    /// Scrolls within half of the window: the password prompt and a warning together, at a large text
    /// size, would otherwise push the item off a small screen.
    private var header: some View {
        ScrollView {
            headerContent.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(headerHeight, windowHeight / 2))
        .background(.bar)
    }

    private var headerContent: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            if model.needsMasterPassword {
                MasterPasswordPrompt(count: 1, error: model.masterPasswordError, busy: model.busy,
                    verify: { model.verifyMasterPasswordAndSend($0) }, cancel: { model.cancelMasterPassword() },
                    text: "This item asks for your master password before its values are shown.",
                    actionTitle: "Verify")
            }
            Toggle("Import this item", isOn: Binding(
                get: { model.selection.contains(entry.id) },
                set: { if $0 { model.selection.insert(entry.id) } else { model.selection.remove(entry.id) } }))
                .disabled(model.busy)
            CredentialImportActionPicker(model: model, entry: entry, showSingleAction: false)
            if case .replace = model.action(for: entry), let existing = model.existingItem(for: entry) {
                let lost = model.loss(replacing: existing, with: entry)
                InlineNotice(message: "“\(existing.name)” is deleted permanently and this item takes its place."
                    + (CredentialExchangeViewModel.lossDescription(passkeys: lost.passkeys, files: lost.files)
                        .map { " \($0) not in the import will be lost." } ?? ""), isError: true)
            }
            if entry.origin.icon != nil {
                Text("The picture from the import becomes the item's icon.").font(Typography.fieldLabel).foregroundStyle(.secondary)
            }
            if choosesFields, model.previewServices != nil {
                Picker("Show", selection: $page) {
                    Text("Result").tag(Page.result)
                    Text("\(fields.count) Differences").tag(Page.changes)
                }
                .pickerStyle(.segmented).labelsHidden()
                .accessibilityIdentifier("import.preview.page")
            }
        }
        .padding(.horizontal, Spacing.pageMargin)
        .padding(.vertical, Spacing.rowVertical)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Result

    private func detail(_ previewed: CredentialImportPreviewedItem, services: CredentialImportPreviewServices) -> some View {
        ItemDetailView(item: previewed.item, faviconLoader: services.faviconLoader,
                       folders: model.folders + [previewed.newFolder].compactMap { $0 },
                       collections: model.collections, organizations: model.organizations,
                       onCopy: services.copy, makeEditViewModel: services.makeEditViewModel,
                       makeCodesViewModel: services.makeCodesViewModel,
                       verifiedItemID: model.protectedItemsVerified ? previewed.item.id : nil,
                       onVerify: { _, then in
                           afterVerification = then
                           model.requestCurrentSecrets()
                       },
                       metadataItems: previewed.linked + [previewed.item],
                       metadataIndex: ItemMetadataIndex(items: previewed.linked + [previewed.item]),
                       loadMetadataIcon: services.loadMetadataIcon)
            // Nothing exists yet to edit, attach to or set a passkey up for.
            .environment(\.vaultReadOnly, true)
            .environment(\.isItemPreview, true)
            .accessibilityIdentifier("import.preview.item")
    }

    // MARK: Differences

    private var secretsSection: some View {
        Section {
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
        let fields = self.fields
        if fields.isEmpty {
            Section { Text(choosesFields ? "The existing item already has these values." : "This item has no values.") }
        } else if choosesFields {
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
                let summary = Text("\(chosen.count) of \(fields.count) differences selected").monospacedDigit()
                ViewThatFits(in: .horizontal) {
                    HStack {
                        summary
                        Spacer()
                        fieldButtons(fields)
                    }
                    VStack(alignment: .leading, spacing: Spacing.headerGap) {
                        summary
                        fieldButtons(fields)
                    }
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

    private func fieldButtons(_ fields: [CredentialImportField]) -> some View {
        HStack(spacing: Spacing.itemRowGap) {
            Button("All") { model.setChosen(Set(fields.map(\.key)), for: entry) }
                .accessibilityLabel("Overwrite all differences")
            Button("None") { model.setChosen([], for: entry) }
                .accessibilityLabel("Overwrite no differences")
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
    var showSingleAction = true

    var body: some View {
        let offered = model.options(for: entry)
        if offered.count > 1 {
            Picker("Action", selection: Binding(get: { model.action(for: entry) }, set: { model.chooseAction($0, for: entry) })) {
                ForEach(offered, id: \.self) { Text(model.title(for: $0, in: entry)).tag($0) }
            }
            .disabled(model.busy)
            .accessibilityLabel("Action for \(entry.draft.name)")
        } else if showSingleAction {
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
            Menu(count == 1 ? "1 Duplicate" : "\(count) Duplicates") {
                if model.canOverwriteDuplicates {
                    Button("Overwrite Matching Items") { model.resolveDuplicates(.overwrite) }
                }
                if model.canReplaceDuplicates {
                    Button("Replace Matching Items (Delete Them)", role: .destructive) { model.resolveDuplicates(.replace) }
                }
                Button("Add as New Items") { model.resolveDuplicates(.addNew) }
                Button("Skip") { model.resolveDuplicates(.skip) }
            }
            .disabled(model.busy)
            .accessibilityIdentifier("import.duplicates")
        }
    }
}

/// The confirmation both platforms ask for before existing items are overwritten or deleted.
struct CredentialImportOverwriteConfirmation: ViewModifier {
    @ObservedObject var model: CredentialExchangeViewModel

    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: $model.confirmingOverwrite, titleVisibility: .visible) {
            Button(action, role: .destructive) { model.confirmOverwrite() }
            Button("Cancel", role: .cancel) {}
        } message: { Text(message) }
    }

    private func items(_ count: Int) -> String { count == 1 ? "1 existing item" : "\(count) existing items" }

    private var title: String {
        if model.replaceCount == 0 { return "Overwrite \(items(model.overwriteCount))?" }
        if model.overwriteCount == 0 { return "Replace \(items(model.replaceCount))?" }
        return "Replace \(items(model.replaceCount)) and overwrite \(model.overwriteCount)?"
    }

    private var action: String {
        model.replaceCount == 0 ? "Overwrite" : model.overwriteCount == 0 ? "Delete and Replace" : "Replace and Overwrite"
    }

    private var message: String {
        var parts: [String] = []
        if model.replaceCount > 0 {
            parts.append("Replaced items are deleted permanently, with their password history. They do not go to the Trash. Each one is deleted only after the imported item is saved.")
            if let loss = model.replacementLoss { parts.append("\(loss) that only the existing items have will be lost.") }
        }
        if model.overwriteCount > 0 {
            parts.append("The fields chosen in each item's preview are replaced with the imported values. Replaced passwords stay in the item's password history; other replaced values may not be recoverable.")
        }
        return parts.joined(separator: "\n\n")
    }
}

#if DEBUG
#Preview("Credential Import Preview View") {
    CanvasPreview { data in
        CredentialImportPreviewView(model: data.exchange, entry: .init(draft: DraftVaultItem(data.items[0]), isDuplicate: false))
    }
}
#endif
