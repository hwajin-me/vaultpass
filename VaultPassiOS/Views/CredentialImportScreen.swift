import SwiftUI
import UniformTypeIdentifiers

/// Shows the import whenever a transfer arrives or the user opens it from Settings.
struct CredentialImportPresentation: ViewModifier {
    @ObservedObject var model: CredentialExchangeViewModel

    func body(content: Content) -> some View {
        content.sheet(isPresented: $model.isPresented, onDismiss: { model.sheetClosed() }) {
            CredentialImportScreen(model: model)
        }
        .modifier(CredentialImportCompletionAlert(model: model))
    }
}

/// Receiving logins and passkeys from another app: how to start it, then a review. Nothing is
/// saved before the user taps Import. The rules are those of the Mac's import review
/// (`CredentialExchangeViewModel`).
struct CredentialImportScreen: View {
    @ObservedObject var model: CredentialExchangeViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var choosingArchive = false
    @State private var previewed: CredentialImportEntry?

    var body: some View {
        NavigationStack {
            Group {
                if let progress = model.progress { running(progress) } else { form }
            }
            .navigationTitle("Import")
            .fileImporter(isPresented: $choosingArchive,
                          allowedContentTypes: [UTType(filenameExtension: "1pux", conformingTo: .zip) ?? .zip]) { result in
                switch result {
                case .success(let url): model.importOnePasswordFile(url)
                case .failure: model.fileSelectionFailed()
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let progress = model.progress {
                    ToolbarItem(placement: .cancellationAction) {
                        if model.busy { Button("Stop") { model.stopImport() }.disabled(!progress.canStop) }
                        else if model.preview?.entries.isEmpty == false { Button("Back to Review") { model.returnToReview() } }
                    }
                    if !model.busy {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { model.finishImport() }.accessibilityIdentifier("import.finish")
                        }
                    }
                } else {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.preview == nil || model.message != nil ? "Close" : "Cancel") { dismiss() }
                }
                if model.preview?.entries.isEmpty == false {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Import") { model.perform() }
                            .disabled(!model.canProceed)
                            .accessibilityIdentifier("import.confirm")
                    }
                }
                }
            }
            .modifier(CredentialImportOverwriteConfirmation(model: model))
            .sheet(item: $previewed) { CredentialImportPreviewView(model: model, entry: $0) }
            .interactiveDismissDisabled(model.busy || model.progress != nil || model.preview?.entries.isEmpty == false)
            .confirmationDialog("Add passkeys to existing logins?", isPresented: $model.confirmingPasskeyMerge, titleVisibility: .visible) {
                Button("Add Passkeys") { model.confirmPasskeyMerge() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("The selected passkeys are added to logins you already have. Nothing else in those logins changes.") }
        }
    }

    private var form: some View {
        Form {
            if let error = model.errorMessage { Section { InlineNotice(message: error, isError: true) } }
            if let message = model.message { Section { InlineNotice(message: message, isError: false) } }
            if let notice = model.historyNotice { Section { InlineNotice(message: notice, isError: true) } }
            if model.needsMasterPassword, previewed == nil {
                Section {
                    MasterPasswordPrompt(count: model.protectedTargetCount, error: model.masterPasswordError, busy: model.busy,
                        verify: { model.verifyMasterPasswordAndSend($0) }, cancel: { model.cancelMasterPassword() },
                        text: "\(model.protectedTargetCount) selected existing items ask for your master password before they are changed.",
                        actionTitle: "Verify and Import")
                }
            }
            if let preview = model.preview {
                review(preview)
            } else if model.busy {
                Section { ProgressView("Receiving…") }
            } else {
                instructions
            }
        }
    }

    private func running(_ progress: CredentialImportProgress) -> some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            Group {
                if let error = model.errorMessage { InlineNotice(message: error, isError: true) }
                if let message = model.message { InlineNotice(message: message, isError: false) }
                if let notice = model.historyNotice { InlineNotice(message: notice, isError: true) }
            }
            .padding(.horizontal, Spacing.pageMargin)
            CredentialImportProgressView(progress: progress)
        }
    }

    // MARK: How to start

    @ViewBuilder private var instructions: some View {
        Section {
            step(1, "Open 1Password and unlock it.")
            step(2, "Go to Settings → Advanced → Start Export.")
            step(3, "Choose what to export, then choose VaultPass.")
        } header: { Text("From 1Password") } footer: {
            Text("Passkeys are included. 1Password sends them only from iPhone and iPad, not from a Mac.")
        }
        if model.canReadOnePasswordFiles {
            Section {
                Button { choosingArchive = true } label: {
                    Label("Choose .1pux File…", systemImage: "doc.zipper")
                }
                .accessibilityIdentifier("import.1pux")
                .disabled(model.readOnly)
            } header: { Text("1Password files and custom icons") } footer: {
                Text("Choose a 1Password export to include attached files, custom icons and item links. Transfer passkeys directly from 1Password. The export is unencrypted. Delete it after import.")
            }
        }
        Section {
            step(1, "Open Passwords.")
            step(2, "Open the menu and choose the export to another app.")
            step(3, "Choose the items, then choose VaultPass.")
        } header: { Text("From Apple Passwords") } footer: {
            Text("iOS hands the items over directly, without a file. If VaultPass is not offered, turn on VaultPass in Settings → General → AutoFill & Passwords.")
        }
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        Label { Text(text) } icon: { Image(systemName: "\(number).circle.fill").foregroundStyle(.tint) }
    }

    // MARK: Review

    @ViewBuilder private func review(_ preview: CredentialImportPreview) -> some View {
        if !preview.entries.isEmpty {
            destination(preview)
            Section {
                CredentialImportDuplicatesMenu(model: model)
                ForEach(model.reviewRows) { entry in row(entry) }
            } header: {
                let all = model.selection.count == preview.entries.count
                ViewThatFits(in: .horizontal) {
                    HStack {
                        selectionCount(preview)
                        Spacer()
                        selectAllButton(preview, all: all)
                    }
                    VStack(alignment: .leading, spacing: Spacing.headerGap) {
                        selectionCount(preview)
                        selectAllButton(preview, all: all)
                    }
                }
            }
        }
        if let kept = preview.notConvertedDescription { Section("Kept as data") { Text(kept) } }
        if preview.passkeysNeedingTransfer > 0 {
            Section("Passkeys left out") {
                Text("\(preview.passkeysNeedingTransfer) passkeys came without their private key, so VaultPass did not create them.")
            }
        }
        if preview.attachmentsNotImported > 0 {
            Section("Attached files left out") {
                Text("\(preview.attachmentsNotImported) attached files are not part of the transfer. Save them from the sending app and add them to the items.")
            }
        }
        if !preview.pending.isEmpty {
            Section("Not imported, or imported without some parts") {
                ForEach(preview.pending) { pending in
                    VStack(alignment: .leading) {
                        Text(pending.title).font(Typography.fieldValue)
                        Text(pending.reason).font(Typography.fieldLabel).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func selectionCount(_ preview: CredentialImportPreview) -> some View {
        Text("\(model.selection.count) of \(preview.entries.count) selected").monospacedDigit()
    }

    private func selectAllButton(_ preview: CredentialImportPreview, all: Bool) -> some View {
        Button(all ? "Deselect All" : "Select All") { model.selection = all ? [] : Set(preview.entries.map(\.id)) }
            .disabled(model.busy)
    }

    @ViewBuilder private func destination(_ preview: CredentialImportPreview) -> some View {
        Section("Destination") {
            if let destination = model.destination {
                LabeledContent("Account", value: destination.account)
                LabeledContent("Server", value: destination.server)
                Toggle("Import into this account", isOn: $model.destinationConfirmed)
                    .accessibilityIdentifier("import.destination")
            }
            Picker("Folder", selection: $model.folderID) {
                Text("No folder").tag(String?.none)
                ForEach(model.folders) { Text($0.name).tag(Optional($0.id)) }
            }
            if !preview.sourceFolders.isEmpty {
                Toggle("Recreate \(preview.sourceFolders.count) source folders", isOn: $model.recreateSourceFolders)
            }
            if preview.hasTags {
                Picker("Tags", selection: $model.tagHandling) {
                    ForEach(CredentialExchangeViewModel.TagHandling.allCases) { Text($0.title).tag($0) }
                }
            }
            if !model.organizations.isEmpty {
                Picker("Vault", selection: $model.organizationID) {
                    Text("Personal vault").tag(String?.none)
                    ForEach(model.organizations) { Text($0.name).tag(Optional($0.id)) }
                }
                .onChange(of: model.organizationID) { _, _ in model.collectionIDs = [] }
            }
            if let organizationID = model.organizationID {
                Text("Select at least one destination collection.").font(Typography.fieldLabel)
                ForEach(model.collections.filter { $0.organizationId == organizationID }) { collection in
                    Toggle(collection.name, isOn: Binding(
                        get: { model.collectionIDs.contains(collection.id) },
                        set: { if $0 { model.collectionIDs.insert(collection.id) } else { model.collectionIDs.remove(collection.id) } }))
                }
            }
        }
        .disabled(model.busy)
    }

    private func row(_ entry: CredentialImportEntry) -> some View {
        VStack(alignment: .leading) {
            Toggle(isOn: Binding(get: { model.selection.contains(entry.id) },
                                 set: { if $0 { model.selection.insert(entry.id) } else { model.selection.remove(entry.id) } })) {
                VStack(alignment: .leading) {
                    Text(entry.draft.name).font(Typography.fieldValue)
                    Text(model.status(for: entry)).font(Typography.fieldLabel).foregroundStyle(.secondary)
                    if entry.origin.icon != nil {
                        Label("Custom icon", systemImage: "photo").font(.footnote)
                    }
                }
            }
            CredentialImportActionPicker(model: model, entry: entry, showSingleAction: false)
            // Borderless: otherwise a tap anywhere in the row opens the preview.
            Button("Preview") { previewed = entry }
                .buttonStyle(.borderless)
                .accessibilityLabel("Preview \(entry.draft.name)")
        }
        .disabled(model.busy)
    }
}

#if DEBUG
#Preview("CredentialImportScreen") {
    CanvasPreview(seed: true) { data in
        NavigationStack { CredentialImportScreen(model: data.exchange) }
    }
}
#endif
