import SwiftUI

/// Avoid invalidating the whole detail form for subpoint margin changes during live resize.
nonisolated struct DetailPaneLayout: Equatable, Sendable {
    let narrow: Bool
    let compactHeight: Bool
    let sideMargin: CGFloat

    /// Capture appearance-dependent metrics once on the main actor.
    @MainActor static func measure() -> @Sendable (CGSize) -> Self {
        let narrowWidth = ControlMetrics.detailHeaderNarrowWidth
        let compactHeight = ControlMetrics.mainWindowMinHeight
        let margin = Spacing.pageMargin
        let maximum = ControlMetrics.detailContentMax
        return { size in
            let inset = min(margin, size.width * 0.035)
            let side = max(inset, (size.width - maximum) * 0.15, (size.width - maximum * 1.5) / 2)
            return Self(narrow: size.width < narrowWidth, compactHeight: size.height < compactHeight,
                        sideMargin: side.rounded())
        }
    }
}

// MARK: - ItemDetailView

/// Detail pane: type-specific content, metadata footer, edit sheet.
struct ItemDetailView: View {

    @Environment(\.vaultReadOnly) private var readOnly

    var passkeyAlias: (Data) -> String? = { _ in nil }
    var renamePasskeyAlias: (Data, String) throws -> Void = { _, _ in }
    let item:              VaultItem?
    var preparedRow: ItemListRow? = nil
    let faviconLoader:     FaviconLoader
    let folders:           [Folder]
    var collections: [OrgCollection] = []
    var organizations:     [Organization] = []
    let onCopy:            (String) -> Void
    var decryptionFailures: [CipherDecryptionFailure] = []
    let makeEditViewModel: (VaultItem) -> ItemEditViewModel
    /// Factory that creates an `AttachmentAddViewModel` for the given cipher ID.
    /// Injected from `AppContainer` so `ItemDetailView` stays decoupled from Data layer.
    var makeAddAttachmentViewModel: ((String) -> AttachmentAddViewModel)? = nil
    /// Factory that creates an `AttachmentBatchViewModel` for a drag-and-drop upload.
    var makeBatchAttachmentViewModel: ((String) -> AttachmentBatchViewModel)? = nil
    /// Replaces the open panel behind "Add Attachment": iOS shows its own file importer.
    var onAddAttachment: (() -> Void)? = nil
    /// Factory for `AttachmentRowViewModel` — passed to `AttachmentsSectionView` so each
    /// row gets its own ViewModel instance (Constitution §II decoupling).
    var makeAttachmentRowViewModel: ((String, Attachment) -> AttachmentRowViewModel)? = nil
    /// Called when an attachment upload sheet is dismissed, whether the upload
    /// succeeded or was cancelled. The parent view uses this to refresh `itemSelection`
    /// so the attachment list in the detail pane reflects the new server state.
    var onAttachmentsChanged: (() -> Void)? = nil
    var onEditSheetChanged: ((Bool) -> Void)? = nil
    var onSoftDelete: ((String) async -> Void)? = nil
    var onRestore: ((String) async -> Void)? = nil
    /// Creates a tracker for the Verification Code card (injected from `AppContainer`).
    var makeCodesViewModel: (() -> TOTPCodesViewModel)? = nil
    var verifiedItemID: String?
    /// Asks for the master password, then runs the closure. Used by re-prompt secrets.
    var onVerify: ((VaultItem, @escaping @MainActor () -> Void) -> Void)?
    var consumeEdit: ((String) -> Bool)?
    var editTrigger: Int = 0
    var saveTrigger: Int = 0
    var metadataItems: [VaultItem] = []
    /// Built once per vault change by the view model; the pane only reads from it.
    var metadataIndex = ItemMetadataIndex()
    /// Changes whenever `metadataItems` does; observed instead of comparing the whole array.
    var itemsRevision = 0
    var onSelectRelated: ((VaultItem) -> Void)?
    var onMenuAction: ((VaultMenuAction, VaultItem) -> Void)? = nil
    var loadMetadataIcon: ((URL) async -> Data?)?
    /// Opens a folder, collection or organization from its label in the header.
    var onShowLocation: ((SidebarSelection) -> Void)? = nil
    /// Local change history (this Mac only); nil leaves only the synced password history.
    var itemHistory: (any ItemHistoryRepository)? = nil

    @State private var isEditSheetPresented = false
    @State private var editViewModel: ItemEditViewModel?

    // Both add-attachment and batch sheets use .sheet(item:) so SwiftUI receives the
    // ViewModel directly — eliminating the race where the sheet body evaluated before
    // the optional ViewModel state was committed, producing a blank sheet window.
    @State private var addAttachmentViewModel: AttachmentAddViewModel?
    @State private var attachmentError: String?
    @State private var isPickingAttachment = false   // drives spinner while NSOpenPanel blocks

    @State private var batchAttachmentViewModel: AttachmentBatchViewModel?

    @State private var historyModel: ItemHistoryViewModel?
    /// Why the custom icon the user set cannot be shown (the header falls back to a favicon).
    @State private var iconError: String?
    /// Set by Change History's Restore; applied after its sheet closes.
    @State private var pendingRestore: ItemHistoryViewModel.Row?
    @State private var showsPasswordHistory = false
    /// Set by Password History's Restore; applied after its sheet closes.
    @State private var pendingPasswordRestore: String?

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.vaultCanArchive) private var canArchive

    @ViewBuilder private var offlineEditingNotice: some View {
        if readOnly {
            Text("Offline — your draft is preserved. Sync before saving.")
                .font(Typography.fieldValue)
                .padding()
        }
    }

    private func secretGate(for item: VaultItem, access: ItemPermissions? = nil) -> SecretGate {
        SecretGate(isLocked: item.reprompt != 0 && verifiedItemID != item.id,
                   hiddenReason: (access ?? permissions(for: item)).viewSecrets ? nil : ItemPermissions.hiddenSecretsReason,
                   unlock: { then in onVerify?(item, then) })
    }

    /// Rows of a "Sign in with" target: hidden if the target's collection hides passwords, and
    /// still behind this item's re-prompt (the target itself has none, or no rows are shown).
    private func linkedGate(item: VaultItem, target: VaultItem) -> SecretGate {
        SecretGate.linked(own: secretGate(for: item), target: secretGate(for: target))
    }

    private func permissions(for item: VaultItem) -> ItemPermissions {
        var result = ItemPermissions(item: item, collections: collections)
        if decryptionFailures.contains(where: { $0.cipherID == item.id && SyncIssueDiagnostics.blocksEditing($0) }) { result.edit = false }
        return result
    }

    @State private var layout = DetailPaneLayout(narrow: true, compactHeight: true, sideMargin: 0)

    @State private var arrangesLayout = false
    @Environment(\.isReviewDemo) private var isReviewDemo
    @Environment(\.isItemPreview) private var isItemPreview

    var body: some View {
        if let item {
            let access = permissions(for: item)
            let gate = secretGate(for: item, access: access)
            Form {
                Group {
                    VStack(alignment: .leading, spacing: Spacing.rowHorizontal) {
                        if item.isDeleted {
                            trashBanner.padding(.top, Spacing.headerGap)
                        } else if item.isArchived { archiveBanner(for: item) }
                        itemHeader(for: item, access: access)
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    if let issue = decryptionFailures.first(where: { $0.cipherID == item.id }) {
                        InlineNotice(message: SyncIssueDiagnostics.text(issue), isError: true)
                    }
                    if let iconError { InlineNotice(message: iconError, isError: true) }
                    if gate.isLocked {
                        HStack {
                            InlineNotice(message: "Secrets in this item need your master password.")
                            Spacer()
                            Button("Verify…") { onVerify?(item, {}) }
                        }
                    }
                    ForEach(DetailLayout.parts(for: item.displayType, in: ItemArrangement.shared.orders), id: \.self) { part in
                        section(part, for: item)
                    }

                    // A section footer, not a row: page metadata under the last card, not a card
                    // of its own.
                    Section { } footer: { metadataFooter(for: item) }
                }
            }
            .contextMenu {
                VaultItemActions(item: item, readOnly: readOnly, permissions: access) {
                    onMenuAction?($0, item)
                }
            }
            .environment(\.secretGate, gate)
            .environment(\.itemEditBlockedReason, access.edit ? nil : ItemPermissions.readOnlyReason)
            .id(item.id)
            .formStyle(.grouped)
            .detailSurface()
            #if os(macOS)
            .contentMargins(.horizontal, layout.sideMargin, for: .scrollContent)
            #else
            // Zero would remove the cards' own side margins on a phone.
            .contentMargins(.horizontal, Spacing.pageMargin, for: .scrollContent)
            #endif
            #if os(macOS)
            // The toolbar's safe area and the grouped Form's own top inset are already there; a
            // third margin left the title floating a toolbar's height below the toolbar.
            .contentMargins(.top, Spacing.none, for: .scrollContent)
            #else
            .contentMargins(.top, Spacing.pageTop, for: .scrollContent)
            #endif
            .contentMargins(.bottom, Spacing.footerPadding, for: .scrollContent)
            #if os(iOS)
            .listSectionSpacing(Spacing.pageMargin)
            .safeAreaPadding(.bottom)
            #endif
            .onGeometryChange(for: DetailPaneLayout.self) { [measure = DetailPaneLayout.measure()] in
                measure($0.size)
            } action: { layout = $0 }
            .onChange(of: item.id) { _, _ in iconError = nil }
            .sheet(isPresented: $arrangesLayout) { DetailLayoutSheet(type: item.displayType) }
            .onDisappear {
                iconError = nil
            }
            #if os(macOS)
            .scrollEdgeEffectStyle(.soft, for: .top)
            #else
            .scrollEdgeEffectHidden(true, for: .top)
            #endif
            .sheet(isPresented: Binding(get: { historyModel != nil }, set: { if !$0 { historyModel = nil } }),
                   onDismiss: {
                       guard let row = pendingRestore else { return }
                       pendingRestore = nil
                       applyRestore(row, to: item)
                   }) {
                if let historyModel {
                    ItemHistoryView(model: historyModel, itemName: item.name, onCopy: onCopy,
                                    onRestore: permissions(for: item).blockedReason(for: .edit) == nil && !readOnly
                                        ? { pendingRestore = $0 } : nil)
                        .environment(\.secretGate, secretGate(for: item))
                        .environment(\.vaultReadOnly, readOnly)
                        .vaultpassWindowChrome()
                }
            }
            .onChange(of: item.id) {
                historyModel = nil
                pendingRestore = nil
                showsPasswordHistory = false
                pendingPasswordRestore = nil
            }
            .sheet(isPresented: $showsPasswordHistory, onDismiss: {
                guard let password = pendingPasswordRestore else { return }
                pendingPasswordRestore = nil
                openEditSheet(for: item)
                editViewModel?.restorePassword(password)
            }) {
                if case .login(let login) = item.content {
                    PasswordHistoryView(item: item, entries: login.passwordHistory, onCopy: onCopy,
                                        onRestore: canRestorePassword(item) ? { pendingPasswordRestore = $0 } : nil)
                        .environment(\.secretGate, secretGate(for: item))
                        .environment(\.vaultReadOnly, readOnly)
                        .environment(\.itemEditBlockedReason, permissions(for: item).edit ? nil : ItemPermissions.readOnlyReason)
                        .vaultpassWindowChrome()
                }
            }
            // Item ▸ Show History (⌘Y) and the list's context menu.
            .onChange(of: ItemHistoryCommands.shared.pending) { handleHistoryCommand(for: item) }
            .onAppear { handleHistoryCommand(for: item) }
            .sheet(isPresented: $isEditSheetPresented, onDismiss: {
                editViewModel = nil
                onEditSheetChanged?(false)
            }) {
                if let vm = editViewModel {
                    // Read-only (offline, or the item's collection) disables only mutations:
                    // Discard and Esc keep working so the sheet can always be left.
                    ItemEditView(viewModel: vm, isPresented: $isEditSheetPresented,
                                 onDelete: onSoftDelete)
                        .sheetNavigation()
                        .environment(\.vaultReadOnly, readOnly)
                        .safeAreaInset(edge: .top) { offlineEditingNotice }
                }
            }
            .sheet(item: $addAttachmentViewModel, onDismiss: {
                onAttachmentsChanged?()
            }) { vm in
                AttachmentConfirmSheet(viewModel: vm)
                    .environment(\.vaultReadOnly, readOnly)
                    .safeAreaInset(edge: .top) { offlineEditingNotice }
            }
            .sheet(item: $batchAttachmentViewModel, onDismiss: {
                onAttachmentsChanged?()
            }) { vm in
                AttachmentBatchSheet(viewModel: vm)
                    .environment(\.vaultReadOnly, readOnly)
                    .safeAreaInset(edge: .top) { offlineEditingNotice }
            }
            .onChange(of: itemsRevision) { _, _ in editViewModel?.metadataItems = metadataItems }
            .onAppear {
                if consumeEdit?(item.id) == true, !item.isDeleted { openEditSheet(for: item) }
            }
            .onChange(of: editTrigger) {
                if consumeEdit?(item.id) != false, !item.isDeleted { openEditSheet(for: item) }
            }
            .onChange(of: saveTrigger) { if !readOnly { editViewModel?.save() } }
        } else {
            ContentUnavailableView(
                "No Item Selected",
                systemImage: "square.dashed",
                description: Text("Select an item from the list.")
            )
            .accessibilityIdentifier(AccessibilityID.Detail.emptyState)
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private func itemHeader(for item: VaultItem, access: ItemPermissions) -> some View {
        #if os(iOS)
        let narrow = false
        #else
        // A narrow pane: the labels get the full width under the icon and title, instead of
        // wrapping into a thin column beside a tall icon.
        let narrow = layout.narrow
        #endif
        let icon = ItemDetailIconControl(item: item, collections: collections, readOnly: readOnly || !access.edit,
                                         makeEditViewModel: makeEditViewModel) {
            // Click, drop or paste on the icon to change it; saved at once (ItemIconEditor.swift).
            // A save or sync can update the detail before the list snapshot catches up.
            let row = preparedRow.flatMap { $0.item == item ? $0 : nil } ?? ItemListRow(item: item, orgName: nil)
            VaultItemIcon(row: row, faviconLoader: faviconLoader,
                          size: ControlMetrics.detailHeaderIcon, loadMetadataIcon: loadMetadataIcon,
                          onIconFailure: { iconError = $0 })
                .clipShape(RoundedRectangle(cornerRadius: ControlMetrics.detailHeaderIconCornerRadius, style: .continuous))
        }
        // A long name takes the smaller title and at most two lines (shrinking a little before
        // it is cut short), so the header stays a header; the whole name is in the tooltip.
        let long = item.name.count > ControlMetrics.detailTitleLongLength
        let title = Text(item.name.isEmpty ? "Untitled" : item.name)
            .font(narrow || long ? Typography.compactPageTitle : Typography.pageTitle)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .help(item.name)
            .textSelection(.enabled)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier(AccessibilityID.Detail.itemName)
        let labels = DetailHeaderLabels {
            ForEach(headerLabels(for: item), id: \.self) { kind in
                ItemLabel(kind: kind, action: labelAction(kind, item: item))
            }
            ForEach(ItemTags.tags(of: item), id: \.self) { tag in
                Button { onShowLocation?(.tag(tag)) } label: { ItemTag(title: tag, quiet: true) }
                    .buttonStyle(.plain)
                    .disabled(onShowLocation == nil)
                    .help("Tag \(tag). Click to show items with this tag.")
                    .accessibilityLabel("Tag \(tag)")
            }
        }
        return Group {
            if narrow {
                VStack(alignment: .leading, spacing: Spacing.headerGap) {
                    HStack(alignment: .center, spacing: Spacing.rowHorizontal) { icon; title }
                    labels
                }
            } else {
                HStack(alignment: .center, spacing: Spacing.rowHorizontal) {
                    icon
                    VStack(alignment: .leading, spacing: Spacing.headerGap) { title; labels }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Section headers get the small header font by default; the title keeps its own.
        .textCase(nil)
        .foregroundStyle(.primary)
        .padding(.top, Spacing.none)
        .padding(.bottom, layout.compactHeight ? Spacing.small : Spacing.pageHeaderBottom)
    }

    /// Where the item lives. Labelled rows replace the old unlabelled Folder/Organization cards.
    @ViewBuilder
    /// Type, location (organization, collections, folder) and traits, as wrapping labels.
    private func headerLabels(for item: VaultItem) -> [ItemLabelKind] {
        let type = item.template.map { ($0.title, $0.symbol) } ?? (item.displayType.displayName, item.displayType.sfSymbol)
        return ItemLabelKind.labels(
            for: item, typeName: type.0, typeSymbol: type.1,
            folderName: item.folderId.flatMap { id in folders.first { $0.id == id }?.name },
            folderSymbol: item.folderId.map(ItemArrangement.shared.folderSymbol),
            organizationName: item.organizationId.flatMap { id in organizations.first { $0.id == id }?.name },
            collectionNames: collections.filter { item.collectionIds.contains($0.id) }.map(\.name),
            permissions: permissions(for: item))
    }

    /// Location labels open their place in the sidebar; the others are plain labels.
    private func labelAction(_ kind: ItemLabelKind, item: VaultItem) -> (() -> Void)? {
        guard let onShowLocation else { return nil }
        switch kind {
        case .folder:
            guard let id = item.folderId else { return nil }
            return { onShowLocation(.folder(id)) }
        case .organization:
            guard let id = item.organizationId else { return nil }
            return { onShowLocation(.organization(id)) }
        case .collection(let name):
            guard let id = collections.first(where: { $0.name == name && item.collectionIds.contains($0.id) })?.id else { return nil }
            return { onShowLocation(.collection(id)) }
        default:
            return nil
        }
    }

    /// One quiet line each for Updated and Created. Earlier values are in the History section.
    private func metadataFooter(for item: VaultItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.headerGap) {
            VStack(alignment: .leading, spacing: Spacing.compact) {
                Text("Updated \(item.revisionDate.formatted(date: .abbreviated, time: .shortened))")
                Text("Created \(item.creationDate.formatted(date: .abbreviated, time: .shortened))")
            }
            .font(Typography.utility)
            .secondaryText()
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            Spacer(minLength: Spacing.headerGap)
            if ItemArrangement.shared.canEdit, !isItemPreview {
                Button("Change Order…", systemImage: "arrow.up.arrow.down") { arrangesLayout = true }
                    .buttonStyle(.borderless)
                    .font(Typography.utility)
                    .help("Change the order of the sections and fields")
                    .accessibilityIdentifier(AccessibilityID.Settings.changeOrder)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var trashBanner: some View {
        TrashNotice(message: "This item is in Trash.")
            .accessibilityIdentifier(AccessibilityID.Trash.statusBanner)
    }

    /// Says why the item is missing from All Items, search and AutoFill, with the way back.
    @ViewBuilder
    private func archiveBanner(for item: VaultItem) -> some View {
        HStack(spacing: Spacing.headerGap) {
            Image(systemName: "archivebox").foregroundStyle(.secondary).accessibilityHidden(true)
            Text("This item is archived. It stays out of search, Watchtower and AutoFill.")
                .font(Typography.bannerText).foregroundStyle(.secondary)
            Spacer()
            if canArchive, !readOnly, let onMenuAction,
               permissions(for: item).blockedReason(for: .unarchive) == nil {
                Button("Unarchive") { onMenuAction(.unarchive, item) }
                    .accessibilityHint("Returns the item to All Items.")
                    .vaultMutationControl()
            }
        }
        .padding(.vertical, Spacing.headerGap)
        .padding(.horizontal, Spacing.rowHorizontal)
        .background(Color.secondary.opacity(Opacity.trashBanner(contrast)),
                    in: RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.Archive.statusBanner)
    }

    // MARK: - Change History

    /// Restoring an earlier password reveals it and changes the item.
    private func canRestorePassword(_ item: VaultItem) -> Bool {
        permissions(for: item).canRestorePassword && !readOnly
    }

    /// Re-prompt items verify first, so the sheet never stacks the verification sheet.
    private func openPasswordHistory(for item: VaultItem) {
        guard secretGate(for: item).hiddenReason == nil else { return }
        if secretGate(for: item).isLocked { onVerify?(item, { showsPasswordHistory = true }) } else { showsPasswordHistory = true }
    }

    /// Opens Change History when a menu asked for it while this item is shown.
    private func handleHistoryCommand(for item: VaultItem) {
        guard ItemHistoryCommands.shared.take(for: item.id) else { return }
        openHistory(for: item)
    }

    /// Re-prompt items verify first, so the history sheet never stacks the verification sheet.
    private func openHistory(for item: VaultItem) {
        let open: @MainActor () -> Void = {
            var passwords: [PasswordHistoryEntry] = []
            if case .login(let login) = item.content { passwords = login.passwordHistory }
            historyModel = ItemHistoryViewModel(itemID: item.id, passwordHistory: passwords, repository: itemHistory)
        }
        if secretGate(for: item).isLocked { onVerify?(item, open) } else { open() }
    }

    private func applyRestore(_ row: ItemHistoryViewModel.Row, to item: VaultItem) {
        openEditSheet(for: item)
        guard let editViewModel else { return }
        if !editViewModel.restoreField(key: row.fieldKey, label: row.label, value: row.value ?? "") {
            attachmentError = "That field no longer exists in this item, so its earlier value cannot be restored."
        }
    }

    // MARK: - Edit sheet

    private func openEditSheet(for item: VaultItem) {
        guard !readOnly, (item.reprompt == 0 || verifiedItemID == item.id), !isEditSheetPresented,
              permissions(for: item).blockedReason(for: .edit) == nil else { return }
        editViewModel = makeEditViewModel(item)
        editViewModel?.repromptVerified = verifiedItemID == item.id
        isEditSheetPresented = true
        onEditSheetChanged?(true)
    }

    @ViewBuilder
    private func relatedItemsSection(for item: VaultItem) -> some View {
        let related = metadataIndex.related(to: item)
        if !related.isEmpty {
            NativeDetailSection("Related items") {
                ForEach(related) { relatedItem in
                    Button {
                        onSelectRelated?(relatedItem)
                    } label: {
                        Label(relatedItem.name, systemImage: "arrow.up.right")
                            .font(Typography.fieldValue)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .detailActionTarget()
                    }
                    .buttonStyle(.borderless)
                    .padding(.vertical, Spacing.formRowVertical)
                    .accessibilityLabel("Open related item \(relatedItem.name)")
                }
            }
        }
    }

    // MARK: - Attachments section

    @ViewBuilder
    private func attachmentsSection(for item: VaultItem) -> some View {
        AttachmentsSectionView(
            attachments:      item.attachments,
            onAddTapped:      { if let onAddAttachment { onAddAttachment() } else { openAddAttachmentSheet(for: item) } },
            onDropFiles:      { urls in openBatchAttachmentSheet(for: item, with: urls) },
            isPicking:        isPickingAttachment,
            makeRowViewModel: makeAttachmentRowViewModel.map { factory in
                { [onAttachmentsChanged] attachment in
                    let vm = factory(item.id, attachment)
                    vm.onAttachmentChanged = onAttachmentsChanged
                    return vm
                }
            },
            metadataIcon: (metadataIndex.metadata[item.id] ?? item.itemMetadata).icon
        )
    }

    private func openAddAttachmentSheet(for item: VaultItem) {
        guard !readOnly, addAttachmentViewModel == nil, !isPickingAttachment,
              let factory = makeAddAttachmentViewModel else { return }
        let vm = factory(item.id)
        // isPickingAttachment drives the spinner independently of the ViewModel reference.
        // addAttachmentViewModel is only set atomically with isAddAttachmentSheetPresented so
        // the sheet body always evaluates with non-nil data on its first render pass —
        // eliminating the blank-sheet flash that occurred when the two writes were separated
        // by the NSOpenPanel session.
        isPickingAttachment = true
        Task {
            attachmentError = nil
            await vm.selectFile()
            attachmentError = vm.sizeError
            isPickingAttachment = false
            if vm.isConfirming {
                // Single file — show the per-file confirm sheet.
                addAttachmentViewModel = vm
            } else if !vm.pickedURLs.isEmpty, let batchFactory = makeBatchAttachmentViewModel {
                // Multiple files — route to the batch sheet that already handles N files.
                let batchVM = batchFactory(item.id)
                batchVM.loadItems(from: vm.pickedURLs)
                batchAttachmentViewModel = batchVM
            }
        }
    }

    private func openBatchAttachmentSheet(for item: VaultItem, with urls: [URL]) {
        // Reject new drops while an upload is already in progress (task 6b.4).
        if let existing = batchAttachmentViewModel, existing.isUploading { return }
        guard !readOnly, batchAttachmentViewModel == nil,
              let factory = makeBatchAttachmentViewModel else { return }
        let vm = factory(item.id)
        vm.loadItems(from: urls)
        batchAttachmentViewModel = vm   // non-nil → .sheet(item:) presents immediately
    }

    @ViewBuilder
    private func signInSection(for item: VaultItem) -> some View {
        // Parsed once per sync in the index; only an item not indexed yet is parsed here.
        let metadata = metadataIndex.metadata[item.id] ?? item.itemMetadata
        // A login shows its link in the Credentials card instead (`signInRow`), as 1Password does.
        let isLogin = if case .login = item.content { true } else { false }
        if let provider = metadata.signInWith, !isLogin {
            NativeDetailSection("Sign In") {
                if let targetID = metadata.signInItemID {
                    if let target = metadataIndex.itemsByID[targetID],
                       case .login(let login) = target.content,
                       (try? metadata.resolveSignInChain(itemID: item.id, metadata: metadataIndex.metadata)) != nil {
                        // The account is shown only where the fields below may be shown, too.
                        SignInAccountRow(target: target, account: target.reprompt == 0 ? login.username : nil,
                                         faviconLoader: faviconLoader, loadMetadataIcon: loadMetadataIcon) {
                            onSelectRelated?(target)
                        }
                        if target.reprompt == 0 {
                            // The linked item's own rules apply, not this item's: an organization
                            // login with hidden passwords stays hidden when a personal item links to it.
                            Group {
                                if let username = login.username {
                                    FieldRowView(label: "Username", value: username, itemId: target.id, onCopy: onCopy)
                                }
                                if let password = login.password {
                                    FieldRowView(label: "Password", value: password, itemId: target.id, isMasked: true, onCopy: onCopy)
                                }
                            }
                            .environment(\.secretGate, linkedGate(item: item, target: target))
                        } else {
                            Text("Open this item to verify access before copying credentials.").font(Typography.utility)
                        }
                        if let website = SignInProviders.website(of: target) {
                            Link("Open Website", destination: website)
                        }
                    } else {
                        Label("Linked login is missing or contains a cycle.", systemImage: "exclamationmark.triangle")
                            .font(Typography.bannerText)
                    }
                } else {
                    let targets = signInTargets(provider: provider, account: nil, for: item)
                    if !targets.isEmpty {
                        SignInProviderRow(provider: provider, account: nil, faviconLoader: faviconLoader,
                                          targets: targets, open: onSelectRelated)
                    }
                    let url = SignInProviders.website(for: provider)
                    if targets.isEmpty || url != nil { HStack(spacing: Spacing.itemRowGap) {
                        if let host = url?.host(), targets.isEmpty {
                            FaviconView(domain: host, itemType: .login, loader: faviconLoader, size: ControlMetrics.signInLogo)
                                .accessibilityHidden(true)
                        }
                        if let url { Link("Sign in with \(provider)", destination: url) }
                        else { Text("Sign in with \(provider)").font(Typography.fieldValue) }
                    } }
                }
            }
        }
        let dependents = metadataIndex.dependents(of: item.id)
        if !dependents.isEmpty {
            NativeDetailSection(dependents.count == 1 ? "Used to sign in to 1 item" : "Used to sign in to \(dependents.count) items") {
                ForEach(dependents) { dependent in
                    Button(dependent.name) { onSelectRelated?(dependent) }
                }
            }
        }
    }

    /// The logins in this vault that a provider named in text can stand for.
    private func signInTargets(provider: String, account: String?, for item: VaultItem) -> [VaultItem] {
        let username: String? = if case .login(let login) = item.content { login.username } else { nil }
        return SignInWithFields.logins(provider: provider, account: account, likelyAccount: username,
                                       excluding: item.id, in: metadataIndex.itemsByID.values)
    }

    /// A login's own "Sign in with" link as one Credentials row: the linked login (opens it) or a
    /// named provider. Nil without a link.
    private func signInRow(for item: VaultItem) -> AnyView? {
        let metadata = metadataIndex.metadata[item.id] ?? item.itemMetadata
        guard let provider = metadata.signInWith else { return nil }
        guard let targetID = metadata.signInItemID else {
            return AnyView(SignInProviderRow(provider: provider, account: nil, faviconLoader: faviconLoader,
                                             targets: signInTargets(provider: provider, account: nil, for: item),
                                             open: onSelectRelated))
        }
        guard let target = metadataIndex.itemsByID[targetID], case .login(let login) = target.content,
              (try? metadata.resolveSignInChain(itemID: item.id, metadata: metadataIndex.metadata)) != nil else {
            return AnyView(Label("Linked login is missing or contains a cycle.", systemImage: "exclamationmark.triangle")
                .font(Typography.bannerText)
                .padding(.vertical, Spacing.rowVertical)
                .padding(.horizontal, Spacing.rowHorizontal))
        }
        // The account is shown only where the linked login's own fields may be shown.
        return AnyView(VStack(alignment: .leading, spacing: Spacing.none) {
            SignInAccountRow(target: target, account: target.reprompt == 0 ? login.username : nil,
                             faviconLoader: faviconLoader, loadMetadataIcon: loadMetadataIcon) {
                onSelectRelated?(target)
            }
            if target.reprompt == 0, let password = login.password, !password.isEmpty {
                // The linked login's password, under its own rules: an organization login with
                // hidden passwords stays hidden when a personal item links to it.
                FieldRowView(label: "\(target.name) Password", value: password, itemId: target.id, isMasked: true, onCopy: onCopy)
                    .environment(\.secretGate, linkedGate(item: item, target: target))
            }
        })
    }

    @ViewBuilder
    private func section(_ part: DetailPart, for item: VaultItem) -> some View {
        switch part {
        case .signIn: signInSection(for: item)
        case .related: relatedItemsSection(for: item)
        case .attachments:
            if let attachmentError { InlineNotice(message: attachmentError, isError: true) }
            if !item.isCertificate, !isItemPreview || !item.attachments.isEmpty { attachmentsSection(for: item) }
        case .history:
            ItemHistorySection(item: item, hasChangeHistory: itemHistory != nil,
                               onShowPasswordHistory: { openPasswordHistory(for: item) },
                               onShowChangeHistory: { openHistory(for: item) })
        default: typeDetailView(for: item, part: part)
        }
    }

    @ViewBuilder
    private func typeDetailView(for item: VaultItem, part: DetailPart) -> some View {
        switch item.content {
        case .login(let l):      LoginDetailView(passkeyAlias: passkeyAlias, renamePasskeyAlias: renamePasskeyAlias, item: item, login: l, onCopy: onCopy, makeCodesViewModel: makeCodesViewModel,
            removePasskey: { credentialID in
            guard let useCase = makeEditViewModel(item).removePasskeyUseCase else { throw PasskeyError.invalidRequest }
            try await useCase.execute(itemId: item.id, credentialId: credentialID)
            onAttachmentsChanged?()
        }, faviconLoader: faviconLoader, signInRow: part == .main ? signInRow(for: item) : nil,
            signInTargets: { signInTargets(provider: $0, account: $1, for: item) }, openItem: onSelectRelated,
            offersPasskeySetup: part == .main && !item.isDeleted && !readOnly && permissions(for: item).edit
                && !isReviewDemo && !isItemPreview && PasskeySetupOffer.website(for: l) != nil,
            parts: [part])
        case .card(let c):       CardDetailView(item: item, card: c, onCopy: onCopy, parts: [part])
        case .identity(let i):   IdentityDetailView(item: item, identity: i, onCopy: onCopy, parts: [part])
        case .secureNote(let n): SecureNoteDetailView(item: item, secureNote: n, onCopy: onCopy, parts: [part])
        case .sshKey(let k):     SSHKeyDetailView(item: item, sshKey: k, onCopy: onCopy, parts: [part])
        }
    }
}

/// Wraps semantic tags without imposing a minimum detail-column width.
/// Also lays out the tag tokens of the edit sheet (`ItemMetadataEditSection`).
struct DetailTagLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (index, point) in result.points.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                                 proposal: ProposedViewSize(width: min(bounds.width, subviews[index].sizeThatFits(.unspecified).width), height: nil))
        }
    }
    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        var points: [CGPoint] = []
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0 && x + size.width > width { x = 0; y += rowHeight + Spacing.tagGap; rowHeight = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + Spacing.tagGap; rowHeight = max(rowHeight, size.height)
            usedWidth = max(usedWidth, x - Spacing.tagGap)
        }
        return (CGSize(width: width.isFinite ? width : usedWidth, height: y + rowHeight), points)
    }
}

/// A single horizontal chip row on phones; desktop labels retain their wrapping layout.
private struct DetailHeaderLabels<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        #if os(iOS)
        ScrollView(.horizontal) {
            HStack(spacing: Spacing.tagGap) { content().fixedSize() }
        }
        .scrollIndicators(.hidden)
        #else
        DetailTagLayout { content() }
        #endif
    }
}

/// Explicit header styling avoids Form applying prominent control labels on iOS.
struct ItemDetailSection<Content: View, Actions: View>: View {
    let title: String?
    let actions: Actions
    let content: Content
    let onTitleTap: (() -> Void)?
    init(_ title: String? = nil, onTitleTap: (() -> Void)? = nil, @ViewBuilder headerActions: () -> Actions = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.onTitleTap = onTitleTap
        self.actions = headerActions()
        self.content = content()
    }
    var body: some View {
        #if os(iOS)
        Section { content } header: {
            HStack {
                HStack {
                    if let title {
                        Text(title).font(Typography.sectionHeader).foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture { onTitleTap?() }
                actions.labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            .textCase(nil)
        }
        #else
        NativeDetailSection(title, onTitleTap: onTitleTap, headerActions: { actions }) { content }
        #endif
    }
}

#if DEBUG
#Preview("Login", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(data.items[0])
    }
}

#Preview("Card", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(data.items[2])
    }
}

#Preview("Identity", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(data.items[3])
    }
}

#Preview("SecureNote", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(data.items[4])
    }
}

#Preview("SSHKey", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(data.items[5])
    }
}

#Preview("No selection", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(nil)
    }
}
#endif
