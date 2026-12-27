import AppKit
import AuthenticationServices
import Combine
import SwiftUI
import os.log

@main
struct VaultPassApp: App {

    @NSApplicationDelegateAdaptor(AppVisibilityController.self) private var appDelegate
    @State private var showingDemo = false

    private func closeDemo() {
        // Before the real views appear: `onDisappear` of the demo can come after their first load.
        AttachmentIconService.shared.isSuspended = false
        showingDemo = false
    }

    @StateObject private var container: AppContainer
    @StateObject private var rootVM:    RootViewModel
    // Built at launch but empty: it generates only when the menu's button asks for a password.
    @StateObject private var menuGenerator = PasswordGeneratorViewModel(
        provider: CryptographicRandomnessProvider(), reloadBeforeGenerate: true, generatesOnInit: false)
    @StateObject private var lifetime: AppLifetimeController
    @State       private var optionKeyMonitor = OptionKeyMonitor()

    // Used by the About menu item to open the custom About window scene.
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    init() {
        let c = AppContainer()
        _container = StateObject(wrappedValue: c)
        let root = RootViewModel(container: c)
        SyncVaultIntent.root = root
        _rootVM = StateObject(wrappedValue: root)
        SafariAppBridge.start(root: root, vault: c.vaultStore, saves: c.safariSaves, favicons: c.faviconLoader,
                              activeAccountID: { c.accountDirectory?.activeAccountID })
        _lifetime = StateObject(wrappedValue: AppLifetimeController(container: c, root: root))
        root.vaultBrowserVM.observeSyncSources(settings: c.settingsSyncViewModel, appleSync: c.credentialExchange.appleSync)
        c.credentialExchange.onImportCompleted = { [weak browser = root.vaultBrowserVM] in
            // Imports bypass the editor. Request the same coalesced offline/AutoFill refresh.
            browser?.lastLocalEditAt = Date()
            browser?.refreshItems()
            browser?.refreshCounts()
        }
        let browser = root.vaultBrowserVM
        c.credentialExchange.previewServices = .init(faviconLoader: c.faviconLoader,
            loadMetadataIcon: { [loader = c.metadataIconLoader] in await loader.load($0) },
            makeEditViewModel: { [unowned c] in
                c.makeItemEditViewModel(for: $0, folders: browser.folders, organizations: browser.organizations, collections: browser.collections)
            },
            makeCodesViewModel: { [unowned c] in c.makeTOTPCodesViewModel() },
            copy: { [weak browser] in browser?.copy($0) })
    }

    var body: some Scene {
        let _ = lifetime.configureOnce { configureReopen() }
        // `Window`, not `WindowGroup`: a group restores every window it ever had and adds one for
        // each reopen or external event, so VaultPass came up with two windows.
        Window("VaultPass", id: "main") {
            Group {
                if showingDemo {
                    ReviewDemoView(onExit: closeDemo)
                } else {
                    // Sheets of the real account belong to its own screens, never over the demo.
                    rootView.environment(\.enterDemo, { showingDemo = true })
                        .modifier(CredentialExchangePresentation(viewModel: container.credentialExchange))
                        .onReceive(container.credentialExchange.importFinished) { rootVM.vaultBrowserVM.showHome() }
                        .modifier(SafariSavePresentation(saves: container.safariSaves))
                        .modifier(SecurityPromptPresentation(prompts: container.securityPrompts))
                }
            }
                .modifier(DemoInterruption(showingDemo: showingDemo, saves: container.safariSaves,
                                           prompts: container.securityPrompts, close: closeDemo))
                .environment(rootVM.accountSwitcher)
                .vaultpassWindowChrome()
                .background { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
                .onReceive(NotificationCenter.default.publisher(for: AppVisibilityController.openNotification)) { _ in
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .tracksWindowCoverage()
                .onContinueUserActivity(ASCredentialExchangeActivity) { activity in
                    closeDemo()   // The transfer is for the real account.
                    let raw = activity.userInfo?[ASCredentialImportToken]
                    if let token = raw as? UUID {
                        lifetime.receive(token: token)
                    } else if let text = raw as? String, let token = UUID(uuidString: text) {
                        lifetime.receive(token: token)
                    } else {
                        container.credentialExchange.invalidActivity()
                    }
                }
                .alert("Credential Import Expired", isPresented: Binding(get: { lifetime.importNotice != nil }, set: { if !$0 { lifetime.importNotice = nil } })) {
                    Button("OK") { lifetime.importNotice = nil }
                } message: { Text(lifetime.importNotice ?? "") }
                .safeAreaInset(edge: .top) { SettingsChangeNotice(viewModel: container.settingsSyncViewModel) }
                .frame(minWidth: ControlMetrics.mainWindowMinWidth, minHeight: ControlMetrics.mainWindowMinHeight)
                .task { AppVisibilityController.apply(container.settingsSyncViewModel.settings) }
                .onReceive(container.settingsSyncViewModel.$settings) { AppVisibilityController.apply($0) }
                .environment(optionKeyMonitor)
                .environment(\.oneTimeCodeQRDetector, VisionQRCodeDetector())
                .environment(\.oneTimeCodeGenerator, container.generateTOTPCodeUseCase)
                .environment(\.randomnessProvider, CryptographicRandomnessProvider())
                .environment(\.usernameGeneration, container.usernameGeneration)
                .environment(\.keyFiles, KeyFileConverter())
                .environment(\.loginLinkOpener, LoginLinkOpener())
                .environment(\.passkeySetup, PasskeySetupOpener())
                .environment(\.itemFaviconLoader, container.faviconLoader)
                .preferredColorScheme(container.settingsSyncViewModel.colorScheme)
        }
        // Wait for the launch Apple event before presenting a window.
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 1100, height: 700)
        .commands {
            // Replace the default "About VaultPass" panel with our custom SwiftUI window.
            CommandGroup(replacing: .appInfo) {
                Button("About VaultPass") {
                    openWindow(id: "about")
                }
                #if !APP_STORE
                Button("Check for Updates…") {
                    container.settingsNavigation.pane = .updates
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                    container.softwareUpdate.checkNow()
                }
                #endif
            }

            CommandGroup(replacing: .appTermination) {
                Button("Close VaultPass Windows") { appDelegate.handleCommandQ() }
                    .keyboardShortcut("q", modifiers: .command)
            }

            // VaultPass has one main window ("Open VaultPass" shows it), so the default
            // "New Window" item is removed; it had no document type to create.
            CommandGroup(replacing: .newItem) { }

            CommandGroup(after: .appInfo) {
                Button("Open VaultPass") { AppVisibilityController.showMainWindow(open: { openWindow(id: "main") }) }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Sign Out…") {
                    rootVM.confirmSignOut()
                }
                .disabled(!rootVM.isSignedIn || showingDemo)

                Button("Lock Vault") {
                    rootVM.lockVault()
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(!rootVM.isVaultUnlocked)
            }

            // Works in every state: signed out, locked or with the vault open.
            CommandGroup(before: .help) {
                Button("Try Demo") { showingDemo = true; openWindow(id: "main") }
            }

            VaultCommands(isDemo: showingDemo)
            InterfaceSizeCommands(settings: container.settingsSyncViewModel)
            CommandGroup(after: .newItem) {
                Button("Import & Export…") { container.credentialExchange.open(.hub) }
                    .disabled(!rootVM.isVaultUnlocked || rootVM.vaultBrowserVM.isReadOnly || showingDemo)
            }

        }

        // Custom About window — opened via VaultPass → About VaultPass.
        // hiddenTitleBar: AboutView provides its own header with the app icon and name,
        // so the system title bar would be redundant.
        // contentSize resizability: window sizes to AboutView's fixed 380pt width; no
        // free resize since the content is a fixed-layout info panel.
        Window("About VaultPass", id: "about") {
            AboutView()
                .vaultpassWindowChrome()
        }
        .windowStyle(.hiddenTitleBar)

        .windowResizability(.contentSize)

        // Settings window — opened via ⌘, (macOS convention) or the gear toolbar button.
        // The Settings scene does not inherit the main window's environment, so we pass
        // the container explicitly via .environmentObject().
        MenuBarExtra("VaultPass", systemImage: rootVM.isVaultUnlocked ? "lock.open.fill" : "lock.fill", isInserted: Binding(
            get: { !container.settingsSyncViewModel.settings.hideMenuBarIcon },
            set: { container.settingsSyncViewModel.menuBarIconInsertionChanged($0) }
        )) {
            MenuBarContent(root: rootVM, search: container.searchVaultUseCase,
                           generator: menuGenerator, generateCode: container.generateTOTPCodeUseCase,
                           faviconLoader: container.faviconLoader,
                           quitCompletely: { appDelegate.quitCompletely() })
        }.menuBarExtraStyle(.window)

        Settings {
            #if APP_STORE
            SettingsView(authRepository: container.authRepository,
                         settingsSync: container.settingsSyncViewModel,
                         credentialExchange: container.credentialExchange,
                         exchangeEnabled: rootVM.isVaultUnlocked && !rootVM.vaultBrowserVM.isReadOnly,
                         quickAccessStatus: container.quickAccessStatus,
                         navigation: container.settingsNavigation,
                         itemHistory: container.itemHistory,
                         vault: rootVM.isVaultUnlocked ? rootVM.vaultBrowserVM : nil)

                .environment(rootVM.accountSwitcher)
                .environment(container.vaultContextsSettings)
                .environment(\.usernameGeneration, container.usernameGeneration)
                .environment(\.keyFiles, KeyFileConverter())
                .environment(\.randomnessProvider, CryptographicRandomnessProvider())
                .preferredColorScheme(container.settingsSyncViewModel.colorScheme)
                .vaultpassWindowChrome()
            #else
            SettingsView(authRepository: container.authRepository,
                         settingsSync: container.settingsSyncViewModel,
                         credentialExchange: container.credentialExchange,
                         exchangeEnabled: rootVM.isVaultUnlocked && !rootVM.vaultBrowserVM.isReadOnly,
                         softwareUpdate: container.softwareUpdate,
                         quickAccessStatus: container.quickAccessStatus,
                         navigation: container.settingsNavigation,
                         itemHistory: container.itemHistory,
                         vault: rootVM.isVaultUnlocked ? rootVM.vaultBrowserVM : nil)
                .environment(rootVM.accountSwitcher)
                .environment(container.vaultContextsSettings)
                .environment(\.usernameGeneration, container.usernameGeneration)
                .environment(\.keyFiles, KeyFileConverter())
                .environment(\.randomnessProvider, CryptographicRandomnessProvider())
                .preferredColorScheme(container.settingsSyncViewModel.colorScheme)
                .vaultpassWindowChrome()
            #endif
        }
        .windowStyle(.hiddenTitleBar)
    }

    private func configureReopen() {
        rootVM.vaultBrowserVM.organizationWebVault = { [weak container] in
            container?.authRepository.serverEnvironment?.webVaultURL
        }
        rootVM.vaultBrowserVM.syncAction = { try await container.syncUseCase.execute(progress: { _ in }) }
        rootVM.vaultBrowserVM.discardSyncIssueAction = { try await container.syncUseCase.discardPendingPasskeyChange($0) }
        lifetime.openMainWindow = { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        container.safariSaves.openMainWindow = {
            AppVisibilityController.showMainWindow(open: { openWindow(id: "main") })
        }
        rootVM.accountSwitcher.onOpenSettings = {
            container.settingsNavigation.pane = .accounts
            openSettings()
        }
        appDelegate.settingsProvider = { container.settingsSyncViewModel.settings }
        appDelegate.hasUnsavedEdit = { rootVM.vaultBrowserVM.editSheetOpen }
        appDelegate.openMainWindow = {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @ViewBuilder
    private var rootView: some View {
        switch rootVM.screen {
        case .starting:
            ProgressView("Loading…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .login, .loading, .totpPrompt:
            if rootVM.awaitingTOTP {
                TOTPPromptView(viewModel: rootVM.loginVM)
            } else {
                LoginView(viewModel: rootVM.loginVM)
            }

        case .unlock:
            if let unlockVM = rootVM.unlockVM {
                UnlockView(viewModel: unlockVM)
            }

        case .syncing(let message):
            SyncProgressView(message: message)
                .toolbarVisibility(.hidden, for: .windowToolbar)

        case .vault:
            VaultBrowserView(
                viewModel:         rootVM.vaultBrowserVM,
                faviconLoader:     container.faviconLoader,
                makeEditViewModel: { [vaultBrowserVM = rootVM.vaultBrowserVM] item in
                    let vm = container.makeItemEditViewModel(
                        for: item,
                        folders: vaultBrowserVM.folders,
                        organizations: vaultBrowserVM.organizations,
                        collections: vaultBrowserVM.collections
                    )
                    // Wire the list-pane refresh callback to the shared VaultBrowserViewModel.
                    vm.progressOwner = vaultBrowserVM
                    vm.onSaveSuccess = { [weak vaultBrowserVM] updatedItem in
                        vaultBrowserVM?.handleItemSaved(updatedItem)
                    }
                    return vm
                },
                onOpenSettings: { pane in
                    if let pane { container.settingsNavigation.pane = pane }
                    openSettings()
                },
                makeCreateViewModel: { [vaultBrowserVM = rootVM.vaultBrowserVM] type, template, contextId in
                    // contextId is either a folderId (personal item) or collectionId (org item),
                    // determined by whether the current sidebar selection is a collection.
                    let cols = vaultBrowserVM.collections
                    let vm: ItemEditViewModel
                    switch NewItemPlacement.resolve(contextId: contextId, collections: cols) {
                    case .collection(let collectionId):
                        vm = container.makeItemCreateViewModel(
                            for: type, template: template, collectionId: collectionId,
                            folders: vaultBrowserVM.folders, organizations: vaultBrowserVM.organizations, collections: cols
                        )
                    case .folder(let folderId):
                        vm = container.makeItemCreateViewModel(
                            for: type, template: template, folderId: folderId,
                            folders: vaultBrowserVM.folders, organizations: vaultBrowserVM.organizations, collections: cols
                        )
                    }
                    vm.progressOwner = vaultBrowserVM
                    vm.onSaveSuccess = { [weak vaultBrowserVM] item in
                        vaultBrowserVM?.handleItemSaved(item)
                    }
                    return vm
                },
                loadMetadataIcon: { url in await container.metadataIconLoader.load(url) },
                makeAddAttachmentViewModel: { cipherId in
                    container.makeAddAttachmentViewModel(for: cipherId)
                },
                makeBatchAttachmentViewModel: { cipherId in
                    container.makeBatchAttachmentViewModel(for: cipherId)
                },
                makeAttachmentRowViewModel: { cipherId, attachment in
                    container.makeAttachmentRowViewModel(cipherId: cipherId, attachment: attachment)
                },
                makeCodesViewModel: { container.makeTOTPCodesViewModel() },
                securityCheck: container.makeSecurityCheckDependencies(),
                itemHistory: container.itemHistory,
                makeAuthenticatorImport: {
                    AuthenticatorImportViewModel(create: container.createVaultItemUseCase,
                                                 edit: container.editVaultItemUseCase)
                }
            )

        }
    }
}

/// Shows the confirmation sheet for a login sent by the Safari extension.
/// Closes the demo when the real account has a question. A login waiting to be saved from Safari
/// expires, and a security decision keeps its caller waiting, so neither may stay hidden.
private struct DemoInterruption: ViewModifier {
    let showingDemo: Bool
    let saves: SafariSaveCoordinator
    @ObservedObject var prompts: SecurityPrompts
    let close: () -> Void

    private var isNeeded: Bool {
        showingDemo && (saves.presented != nil || prompts.pending != nil || prompts.warning != nil)
    }

    func body(content: Content) -> some View {
        content.onChange(of: isNeeded, initial: true) { _, needed in if needed { close() } }
    }
}

private struct SafariSavePresentation: ViewModifier {
    @Bindable var saves: SafariSaveCoordinator

    func body(content: Content) -> some View {
        content.sheet(item: $saves.presented) { SafariSaveLoginView(model: $0) }
    }
}
