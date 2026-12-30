import SwiftUI

/// The open vault: Home, Items, Watchtower, Settings and Search, as in 1Password for iOS.
struct VaultTabs: View {
    @ObservedObject private var vault: VaultBrowserViewModel
    @ObservedObject private var settings: SettingsSyncViewModel
    @State private var coordinator: VaultCoordinator
    @ObservedObject private var shortcuts = VaultShortcuts.shared
    @State private var accessChecked = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.isReviewDemo) private var isReviewDemo
    @Preference("secretRevealTimeoutSeconds") private var verificationTimeout = SecretDisplay.revealTimeoutSeconds
    @Preference(ItemListSort.defaultsKey) private var sortField = ItemListSort.name
    @Preference(ItemListSort.descendingKey) private var sortDescending = false
    @Preference(ItemListFilter.defaultsKey) private var listFilter = ItemListFilter.all

    init(container: AppContainer, model: VaultBrowserViewModel, settings: SettingsSyncViewModel) {
        self.vault = model
        self.settings = settings
        _coordinator = State(initialValue: VaultCoordinator(container: container, vault: model))
    }

    var body: some View {
        confirmations(sheets(tabs))
            .environment(coordinator)
            .environment(\.vaultReadOnly, vault.isReadOnly)
            .environment(\.vaultCanShare, !vault.organizations.isEmpty)
            .environment(\.vaultCanArchive, vault.isArchiveAvailable)
            .environment(\.openVaultPassSettings, OpenVaultPassSettings { if !isReviewDemo { coordinator.tab = .settings } })
            .task {
                vault.observeSyncSources(settings: settings)
                await vault.refreshAccessMode()
                if !Task.isCancelled { accessChecked = true }
            }
            .onChange(of: phase == .active && accessChecked ? shortcuts.pending : nil, initial: true) { _, request in
                guard let request, !isReviewDemo, shortcuts.consume(request) else { return }
                coordinator.performShortcut(request.action)
            }
            // Icons load in the background after unlock and each sync (from the encrypted disk
            // copy when there is one), so list rows show them in their first frame instead of a
            // letter tile. Only public website hosts; nothing secret is sent.
            .task(id: vault.itemsRevision) {
                let items = vault.metadataItems
                let hosts = await ItemListRow.iconHosts(items)
                await coordinator.container.faviconLoader.prefetch(hosts)
            }
            #if DEBUG && targetEnvironment(simulator)
            // Profile the seeded list without XCTest polling the accessibility tree.
            .task {
                guard UITestFixtures.isEnabled, UITestFixtures.isLarge,
                      CommandLine.arguments.contains("--ui-test-profile-codes"),
                      coordinator.path(.home).wrappedValue.isEmpty, coordinator.tab == .home else { return }
                coordinator.push(.list(.verificationCodes))
            }
            .task { if UITestFixtures.receivesImport { coordinator.container.credentialExchange.receive(token: UUID()) } }
            // `--ui-test-open-item <id>`: open one sample item to look at its layout.
            .task {
                let arguments = CommandLine.arguments
                guard UITestFixtures.isEnabled, let flag = arguments.firstIndex(of: "--ui-test-open-item"),
                      arguments.indices.contains(flag + 1) else { return }
                coordinator.push(.item(arguments[flag + 1]))
                // `--ui-test-edit`: also open its editor.
                guard arguments.contains("--ui-test-edit") else { return }
                for _ in 0..<150 {
                    try? await Task.sleep(for: .milliseconds(100))
                    if !vault.isReadOnly, let item = vault.metadataItems.first(where: { $0.id == arguments[flag + 1] }) {
                        coordinator.perform(.edit, on: item)
                        return
                    }
                }
            }
            #endif
            .onChange(of: ItemListOptions(sort: sortField, descending: sortDescending, filter: listFilter), initial: true) { _, options in
                vault.listOptions = options
            }
            .onChange(of: phase) { _, phase in
                if phase == .background { coordinator.left() }
                if phase == .active { coordinator.returned(timeout: verificationTimeout) }
            }
            .onChange(of: vault.isReadOnly) { _, readOnly in
                guard readOnly else { return }
                coordinator.sharingItem = nil
                coordinator.showsCreateSend = false
                vault.clearSends()
            }
            .onReceive(coordinator.container.credentialExchange.importFinished) { coordinator.showHome() }
            .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in
                vault.clear()
                coordinator.vaultClosed()
            }
            .onDisappear { coordinator.vaultClosed() }
    }

    private var tabs: some View {
        @Bindable var coordinator = coordinator
        return TabView(selection: $coordinator.tab) {
            Tab("Home", systemImage: "house", value: VaultCoordinator.Tab.home) {
                VaultStack(tab: .home, vault: vault) { HomeScreen(vault: vault, sends: vault.sendList) }
            }
            Tab("Items", systemImage: "square.grid.2x2", value: VaultCoordinator.Tab.items) {
                VaultStack(tab: .items, vault: vault) { ItemsScreen(vault: vault) }
            }
            Tab("Security", systemImage: "checkmark.shield", value: VaultCoordinator.Tab.securityCheck) {
                VaultStack(tab: .securityCheck, vault: vault) { SecurityCheckScreen(vault: vault) }
            }
            if !isReviewDemo {
                Tab("Settings", systemImage: "gearshape", value: VaultCoordinator.Tab.settings) {
                    NavigationStack { SettingsScreen(container: coordinator.container, settings: settings, vault: vault) }
                }
                // The red badge of a notification; details are in Settings > Sync and iCloud.
                .badge(vault.syncAlerts.isEmpty ? nil : Text("!").accessibilityLabel("Sync needs attention"))
            }
            Tab("Search", systemImage: "magnifyingglass", value: VaultCoordinator.Tab.search, role: .search) {
                VaultStack(tab: .search, vault: vault) { SearchScreen(vault: vault) }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabBarMinimizeBehavior(.onScrollDown)
        .overlay(alignment: .bottom) { feedback }
        .safeAreaInset(edge: .top) {
            if let work = vault.itemWork { ItemWorkHUD(work: work) }
            else if let progress = vault.peerProgress {
                Label(progress, systemImage: "lock.icloud").font(Typography.utility).padding(Spacing.headerGap)
            }
        }
    }

    /// Undo above "Copied", so a copy right after a delete never covers Undo.
    private var feedback: some View {
        VStack(spacing: Spacing.headerGap) {
            RemovalUndoToast(model: vault.removalUndo) { Task { await vault.undoLastRemoval() } }
            if let notice = vault.copyNotice {
                Label(notice, systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, MobileMetrics.pageMargin)
                    .frame(minHeight: MobileMetrics.touchTarget)
                    .glassSurface(Capsule())
                    .transition(.opacity)
                    // The view model announces the copy itself.
                    .accessibilityHidden(true)
            }
        }
        .padding(.bottom, MobileMetrics.touchTarget * 1.8)
    }

    private func sheets(_ content: some View) -> some View {
        @Bindable var coordinator = coordinator
        return content
            .sheet(isPresented: $coordinator.choosesNewItem) { NewItemPicker() }
            .sheet(isPresented: Binding(get: { coordinator.createModel != nil }, set: { if !$0 { coordinator.editorClosed() } })) {
                if let model = coordinator.createModel {
                    ItemEditView(viewModel: model, isPresented: Binding(
                        get: { coordinator.createModel != nil }, set: { if !$0 { coordinator.editorClosed() } }))
                        .sheetNavigation()
                }
            }
            .sheet(item: $coordinator.sharingItem) { item in
                ShareItemSheet(item: item, organizations: vault.organizations, collections: vault.collections,
                               onShare: { try await vault.shareItem(item, organizationId: $0, collectionIds: $1) },
                               canWrite: { !$0.readOnly })
            }
            .sheet(isPresented: $coordinator.showsCreateSend) { CreateSendSheet(list: vault.sendList) }
            .sheet(isPresented: Binding(get: { coordinator.setupCodes != nil }, set: { if !$0 { coordinator.setupCodes = nil } }),
                   onDismiss: { coordinator.openSetupLink() }) {
                if let model = coordinator.setupCodes {
                    AuthenticatorImportSheet(model: model, items: vault.metadataItems, itemsRevision: vault.itemsRevision,
                                             readOnly: vault.isReadOnly,
                                             canEdit: { vault.permissions(for: $0).blockedReason(for: .edit) == nil },
                                             onImported: { vault.refreshItems(); vault.refreshCounts() })
                }
            }
            // A setup link from another app, also one that arrived while the vault was locked.
            .onChange(of: OneTimeCodeLinkInbox.shared.revision, initial: true) { coordinator.openSetupLink() }
            .onChange(of: vault.isReadOnly) { coordinator.openSetupLink() }
            .sheet(isPresented: Binding(get: { vault.verificationItem != nil }, set: { if !$0 { vault.cancelVerification() } }),
                   onDismiss: { coordinator.verificationSheetClosed() }) {
                VerificationSheet(vault: vault)
            }
    }

    private func confirmations(_ content: some View) -> some View {
        @Bindable var coordinator = coordinator
        let trashCount = coordinator.trashPending.count
        return content
            .alert("Action Failed", isPresented: Binding(get: { vault.actionError != nil }, set: { if !$0 { vault.actionError = nil } })) {
                Button("OK", role: .cancel) { vault.actionError = nil }
            } message: { Text(vault.actionError ?? "") }
            .alert(trashCount == 1 ? "Move to Trash?" : "Move \(trashCount) Items to Trash?",
                   isPresented: Binding(get: { !coordinator.trashPending.isEmpty }, set: { if !$0 { coordinator.trashPending = [] } })) {
                Button("Move to Trash", role: .destructive) {
                    let ids = coordinator.trashPending
                    coordinator.trashPending = []
                    coordinator.moveToTrash(ids)
                }
                Button("Cancel", role: .cancel) { coordinator.trashPending = [] }
            } message: { Text("Items in Trash can be restored until they are deleted permanently.") }
            .alert("Delete Permanently?", isPresented: Binding(get: { coordinator.deletionPending != nil },
                                                               set: { if !$0 { coordinator.deletionPending = nil } }),
                   presenting: coordinator.deletionPending) { deletion in
                Button("Delete", role: .destructive) { coordinator.deletionPending = nil; coordinator.delete(deletion) }
                Button("Cancel", role: .cancel) { coordinator.deletionPending = nil }
            } message: { deletion in
                switch deletion {
                case .everything: Text("Every item in Trash is deleted. This cannot be undone.")
                case .items(let ids): Text(ids.count == 1 ? "This item is deleted. This cannot be undone."
                                           : "\(ids.count) items are deleted. This cannot be undone.")
                }
            }
    }
}

/// One tab's navigation stack and the destinations every tab shares.
private struct VaultStack<Content: View>: View {
    let tab: VaultCoordinator.Tab
    @ObservedObject var vault: VaultBrowserViewModel
    @ViewBuilder let content: Content
    @Environment(VaultCoordinator.self) private var coordinator

    var body: some View {
        NavigationStack(path: coordinator.path(tab)) {
            content.navigationDestination(for: VaultRoute.self) { route in
                switch route {
                case .list(let selection): ItemListScreen(vault: vault, selection: selection, tab: tab)
                case .item(let id): ItemDetailScreen(vault: vault, itemID: id)
                case .recommendation(let report):
                    SecurityCategoryView(model: report.model, kind: report.kind, filterIDs: report.filterIDs,
                                         openItem: { coordinator.push(.item($0)) })
                case .securityCheck: SecurityCheckScreen(vault: vault)
                case .sends: SendsScreen(vault: vault, list: vault.sendList)
                case .generator: GeneratorScreen()
                }
            }
        }
    }
}

/// Master password re-prompt for protected items. The typed password leaves memory as soon as
/// it is submitted or the sheet closes.
private struct VerificationSheet: View {
    @ObservedObject var vault: VaultBrowserViewModel
    @State private var password = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Master Password", text: $password)
                        // System Password AutoFill can fill it with Face ID or Touch ID, also after a reinstall.
                        .textContentType(.password)
                        .focused($focused).submitLabel(.go).onSubmit(submit)
                        .disabled(vault.verificationBusy)
                    if let error = vault.verificationError { InlineNotice(message: error, isError: true) }
                } footer: {
                    Text("“\(vault.verificationItem?.name ?? "This item")” is protected. Enter your master password to continue.")
                }
            }
            .navigationTitle("Verify Master Password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { vault.cancelVerification() } }
                ToolbarItem(placement: .confirmationAction) {
                    if vault.verificationBusy { ProgressView().accessibilityLabel("Verifying") }
                    else { Button("Verify", action: submit).disabled(password.isEmpty) }
                }
            }
        }
        .presentationDetents([.medium])
        .onAppear { focused = true }
        .onChange(of: vault.verificationError) { _, error in if error != nil { focused = true } }
        .onDisappear { password = "" }
    }

    private func submit() {
        guard !password.isEmpty, !vault.verificationBusy else { return }
        var bytes = Data(password.utf8)
        password = ""
        Task {
            defer { bytes.wipe() }
            await vault.verify(bytes)
        }
    }
}

#if DEBUG
#Preview("Sample vault") {
    CanvasPreview(seed: true) { data in
        data.browser()
    }
}

#Preview("Empty vault") {
    CanvasPreview(seed: true, empty: true) { $0.browser() }
}
#endif
