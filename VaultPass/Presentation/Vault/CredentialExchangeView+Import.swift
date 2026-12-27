import SwiftUI

/// The import review of `CredentialExchangeView`: destination, item table and what was left out.
extension CredentialExchangeView {
    // MARK: Import review

    var importReview: some View {
        Form {
            if let preview = viewModel.preview {
                if viewModel.needsMasterPassword, previewed == nil {
                    Section {
                        MasterPasswordPrompt(count: viewModel.protectedTargetCount, error: viewModel.masterPasswordError, busy: viewModel.busy,
                            verify: { viewModel.verifyMasterPasswordAndSend($0) }, cancel: { viewModel.cancelMasterPassword() },
                            text: "\(viewModel.protectedTargetCount) selected existing items ask for your master password before they are changed.",
                            actionTitle: "Verify and Import")
                    }
                }
                destinationSection(preview)
                Section("Review items") {
                    if preview.entries.isEmpty {
                        ContentUnavailableView("Nothing Left to Import", systemImage: "key",
                            description: Text("Everything selected was imported, or nothing in this transfer could be."))
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                selectionControls(preview)
                                Spacer()
                                CredentialImportDuplicatesMenu(model: viewModel)
                            }
                            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                                selectionControls(preview)
                                CredentialImportDuplicatesMenu(model: viewModel)
                            }
                        }
                        .disabled(viewModel.busy)
                        Table(viewModel.reviewRows, sortOrder: Binding(get: { sortOrder }, set: { sortOrder = $0; viewModel.sortReview($0) })) {
                            TableColumn("Import") { entry in
                                Toggle("Import \(entry.draft.name)", isOn: selected(entry.id))
                                    .labelsHidden().disabled(viewModel.busy)
                            }.width(ControlMetrics.checkColumnWidth)
                            TableColumn("Name", sortUsing: ImportReviewComparator(key: .name)) { Text($0.reviewName) }
                            TableColumn("Status", sortUsing: ImportReviewComparator(key: .duplicate)) { entry in
                                Text(viewModel.status(for: entry)).font(Typography.fieldLabel)
                            }
                            TableColumn("Action") { entry in CredentialImportActionPicker(model: viewModel, entry: entry).labelsHidden() }
                            TableColumn("Preview") { entry in
                                Button("Preview") { previewed = entry }
                                    .accessibilityLabel("Preview \(entry.draft.name)")
                                    .disabled(viewModel.busy)
                            }.width(ControlMetrics.previewColumnWidth)
                        }
                        .frame(minHeight: ControlMetrics.reviewTableMinHeight)
                    }
                }
                if let kept = preview.notConvertedDescription {
                    Section("Kept as data") { Text(kept).font(Typography.fieldLabel) }
                }
                if preview.passkeysNeedingTransfer > 0 {
                    Section("Passkeys to move another way") {
                        Text("\(preview.passkeysNeedingTransfer) passkeys came without their private key, so VaultPass did not create them. 1Password sends passkeys only from iPhone and iPad: there, open 1Password → Settings → Advanced → Start Export and choose VaultPass. Import the logins here first; the passkeys can then be added to them.")
                            .font(Typography.fieldLabel)
                    }
                }
                if preview.attachmentCount > 0 {
                    Section("Attached files") {
                        Text("\(preview.attachmentCount) attached files are uploaded with their items. Your account must allow attachments; files that cannot be added are listed after the import.")
                            .font(Typography.fieldLabel)
                    }
                }
                if preview.attachmentsNotImported > 0 {
                    Section("Attached files left out") {
                        Text("\(preview.attachmentsNotImported) attached files or custom icons are not imported. Save them from the source app and add them to the items in VaultPass.")
                            .font(Typography.fieldLabel)
                    }
                }
                if !preview.pending.isEmpty {
                    Section("Not imported, or imported without some parts") {
                        ForEach(preview.pending) { pending in
                            LabeledContent(pending.title, value: pending.reason)
                        }
                    }
                }
                if viewModel.importedFile != nil || viewModel.fileTrashed { fileSection }
            } else if !viewModel.busy {
                Section("Receive through macOS") {
                    Text("In Apple Passwords, or any app that offers to export to another app, choose the items and select VaultPass. macOS hands them over directly; no file is created. Return here to review before anything is saved.")
                    if let problem = viewModel.availabilityProblem {
                        InlineNotice(message: problem, isError: true)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $previewed) { CredentialImportPreviewView(model: viewModel, entry: $0) }
    }

    private func selectionControls(_ preview: CredentialImportPreview) -> some View {
        HStack {
            Button("Select All") { viewModel.selection = Set(preview.entries.map(\.id)) }
                .disabled(viewModel.selection.count == preview.entries.count)
            Button("Deselect All") { viewModel.selection = [] }
                .disabled(viewModel.selection.isEmpty)
            Text("\(viewModel.selection.count) of \(preview.entries.count) selected")
                .font(Typography.utility).monospacedDigit()
        }
    }

    @ViewBuilder
    private func destinationSection(_ preview: CredentialImportPreview) -> some View {
        Section("Destination") {
            if let destination = viewModel.destination {
                LabeledContent("Server", value: destination.server)
                LabeledContent("Account", value: destination.account)
                Toggle("Import into this server and account", isOn: $viewModel.destinationConfirmed)
                    .disabled(viewModel.busy)
            }
            Picker("Folder", selection: $viewModel.folderID) {
                Text("No folder").tag(String?.none)
                ForEach(viewModel.folders) { folder in Text(folder.name).tag(Optional(folder.id)) }
            }
            .disabled(viewModel.busy)
            if !preview.sourceFolders.isEmpty {
                Toggle("Recreate the \(preview.sourceFolders.count) folders from \(preview.source.displayName) instead",
                       isOn: $viewModel.recreateSourceFolders)
                    .disabled(viewModel.busy)
                    .help(preview.sourceFolders.joined(separator: ", "))
            }
            if preview.hasTags {
                Picker("Tags", selection: $viewModel.tagHandling) {
                    ForEach(CredentialExchangeViewModel.TagHandling.allCases) { Text($0.title).tag($0) }
                }
                .disabled(viewModel.busy)
            }
            Picker("Vault", selection: $viewModel.organizationID) {
                Text("Personal vault").tag(String?.none)
                ForEach(viewModel.organizations) { organization in
                    Text(organization.name).tag(Optional(organization.id))
                }
            }
            .disabled(viewModel.busy)
            .onChange(of: viewModel.organizationID) { _, _ in viewModel.collectionIDs = [] }
            if let organizationID = viewModel.organizationID {
                Text("Select at least one destination collection.").font(Typography.fieldLabel)
                ForEach(viewModel.collections.filter { $0.organizationId == organizationID }) { collection in
                    Toggle(collection.name, isOn: Binding(
                        get: { viewModel.collectionIDs.contains(collection.id) },
                        set: { selected in
                            if selected { viewModel.collectionIDs.insert(collection.id) }
                            else { viewModel.collectionIDs.remove(collection.id) }
                        }
                    ))
                    .disabled(viewModel.busy)
                }
            }
        }
    }

    private var fileSection: some View {
        Section("The export file") {
            if viewModel.fileTrashed {
                Label("Moved to the Trash. Empty the Trash to remove it completely.", systemImage: "trash")
            } else {
                InlineNotice(message: "The export file is not encrypted: anyone who opens it can read every password. Delete it once the import is done.", isError: true)
                Button("Move File to Trash") { viewModel.moveImportedFileToTrash() }
                    .disabled(viewModel.busy)
            }
        }
    }
}
