import SwiftUI

/// The import review of `CredentialExchangeView`: destination, item table and what was left out.
extension CredentialExchangeView {
    // MARK: Import review

    var importReview: some View {
        Form {
            if let preview = viewModel.preview {
                destinationSection(preview)
                Section("Review items") {
                    if preview.entries.isEmpty {
                        ContentUnavailableView("Nothing Left to Import", systemImage: "key",
                            description: Text("Everything selected was imported, or nothing in this transfer could be."))
                    } else {
                        HStack {
                            Button("Select All") { viewModel.selection = Set(preview.entries.map(\.id)) }
                            Button("Deselect All") { viewModel.selection = [] }
                            Text("\(viewModel.selection.count) of \(preview.entries.count) selected").font(Typography.utility)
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
                            TableColumn("Action") { entry in actionPicker(entry) }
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
                        Text("\(preview.attachmentsNotImported) attached files are not imported. Save them from the source app and add them to the items in VaultPass.")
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

    @ViewBuilder
    private func actionPicker(_ entry: CredentialImportEntry) -> some View {
        let offered = viewModel.options(for: entry)
        if offered.count > 1 {
            Picker("Action for \(entry.draft.name)", selection: Binding(
                get: { viewModel.actions[entry.id] ?? .create },
                set: { viewModel.actions[entry.id] = $0 })) {
                ForEach(offered, id: \.self) { action in Text(viewModel.title(for: action, in: entry)).tag(action) }
            }
            .labelsHidden()
            .disabled(viewModel.busy)
        } else {
            Text("Add as new item").font(Typography.fieldLabel).foregroundStyle(.secondary)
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
