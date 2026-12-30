import SwiftUI
import UniformTypeIdentifiers

/// One item, pushed from any list. The content is the shared `ItemDetailView`; this screen adds
/// navigation, the toolbar and the file importer.
struct ItemDetailScreen: View {
    @ObservedObject var vault: VaultBrowserViewModel
    let itemID: String
    @Environment(VaultCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss
    @State private var editSequence = 0
    @State private var isOnScreen = false
    @State private var importsFiles = false
    @State private var batch: AttachmentBatchViewModel?
    /// Files the importer lent to this app; returned when the upload sheet closes.
    @State private var borrowed: [URL] = []

    private var item: VaultItem? {
        if let selected = vault.itemSelection, selected.id == itemID { return selected }
        return vault.currentItem(id: itemID)
    }

    var body: some View {
        Group {
            if let item { detail(item) } else {
                ContentUnavailableView("Item Not Available", systemImage: "questionmark.square.dashed",
                                       description: Text("This item was deleted or moved to Trash."))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            isOnScreen = true
            select()
            openRequestedEditor()
        }
        .onDisappear {
            returnFiles()
            isOnScreen = false
            // Leaving the item ends its master password verification.
            if vault.itemSelection?.id == itemID { vault.itemSelection = nil }
        }
        // A sync or filter may deselect an item its list no longer shows; this screen still does.
        .onChange(of: vault.itemSelection?.id) { _, id in if id == nil { select() } }
        .onChange(of: coordinator.editRequest) { openRequestedEditor() }
        // Trashing or restoring the item moves it to another list, so this screen closes.
        .onChange(of: item?.isDeleted) { old, new in if isOnScreen, old != nil, old != new { dismiss() } }
        .fileImporter(isPresented: $importsFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): attach(urls)
            case .failure(let error): vault.actionError = error.localizedDescription
            }
        }
        .sheet(item: $batch, onDismiss: {
            returnFiles()
            vault.refreshItemSelection()
        }) { model in
            AttachmentBatchSheet(viewModel: model).environment(\.vaultReadOnly, vault.isReadOnly)
        }
    }

    private func select() {
        guard isOnScreen, vault.itemSelection?.id != itemID, let item = vault.currentItem(id: itemID) else { return }
        vault.itemSelection = item
    }

    private func openRequestedEditor() {
        guard isOnScreen, coordinator.editRequest == itemID else { return }
        coordinator.editRequest = nil
        if !vault.isReadOnly, !vault.busy(itemID) { editSequence += 1 }
    }

    private func attach(_ urls: [URL]) {
        guard !urls.isEmpty, !vault.isReadOnly else { return }
        returnFiles()
        borrowed = urls.filter { $0.startAccessingSecurityScopedResource() }
        let model = coordinator.container.makeBatchAttachmentViewModel(for: itemID)
        model.loadItems(from: urls)
        batch = model
    }

    private func returnFiles() {
        borrowed.forEach { $0.stopAccessingSecurityScopedResource() }
        borrowed = []
    }

    private func detail(_ item: VaultItem) -> some View {
        let container = coordinator.container
        return ItemDetailView(
                passkeyAlias: vault.passkeyAlias, renamePasskeyAlias: vault.renamePasskeyAlias,
            item: item, preparedRow: vault.listRowsByID[item.id],
            faviconLoader: container.faviconLoader, folders: vault.folders,
            collections: vault.collections, organizations: vault.organizations,
            onCopy: { [vault] in vault.copy($0, itemID: itemID) },
            decryptionFailures: vault.decryptionFailures,
            makeEditViewModel: { [vault] in container.makeItemEditViewModel(for: $0, browser: vault) },
            makeBatchAttachmentViewModel: { container.makeBatchAttachmentViewModel(for: $0) },
            onAddAttachment: { importsFiles = true },
            makeAttachmentRowViewModel: { container.makeAttachmentRowViewModel(itemID: $0, attachment: $1) },
            onAttachmentsChanged: { [vault] in vault.refreshItemSelection() },
            onEditSheetChanged: { [vault] in vault.handleEditSheetState($0) },
            onSoftDelete: { [vault] in await vault.performSoftDelete(id: $0) },
            onRestore: { [vault] in await vault.performRestore(id: $0) },
            makeCodesViewModel: { container.makeTOTPCodesViewModel() },
            verifiedItemID: vault.verifiedItemID,
            onVerify: { coordinator.withVerification($0, $1) },
            // Screens further back in the stack must not answer the trigger too.
            editTrigger: editSequence,
            metadataItems: vault.metadataItems, metadataIndex: vault.metadataIndex, itemsRevision: vault.itemsRevision,
            onSelectRelated: { coordinator.push(.item($0.id)) },
            onMenuAction: { coordinator.perform($0, on: $1) },
            loadMetadataIcon: { await container.metadataIconLoader.load($0) },
            onShowLocation: { coordinator.push(.list($0)) },
            itemHistory: container.itemHistory
        )
        .toolbar { toolbar(item) }
        .environment(\.vaultReadOnly, vault.isReadOnly || vault.busy(itemID))
    }

    @ToolbarContentBuilder private func toolbar(_ item: VaultItem) -> some ToolbarContent {
        let permissions = vault.permissions(for: item)
        if item.isDeleted {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Restore") { coordinator.perform(.restore, on: item) }
                    .disabled(!permissions.restore).vaultMutationControl()
            }
        } else if !item.isCertificate {
            ToolbarItem(placement: .topBarTrailing) {
                Button(item.isFavorite ? "Remove from Favorites" : "Add to Favorites", systemImage: item.isFavorite ? "star.fill" : "star") {
                    vault.toggleFavorite(item: item)
                }
                .vaultMutationControl()
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit") { coordinator.perform(.edit, on: item) }
                    .disabled(permissions.blockedReason(for: .edit) != nil)
                    .vaultMutationControl()
                    .accessibilityIdentifier(AccessibilityID.Edit.editButton)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu("More", systemImage: "ellipsis") { ItemActionsMenu(vault: vault, item: item) }
        }
    }
}

#if DEBUG
#Preview("ItemDetailScreen") {
    CanvasPreview(seed: true) { data in
        NavigationStack { ItemDetailScreen(vault: data.vault, itemID: data.items[0].id) }
    }
}
#endif
