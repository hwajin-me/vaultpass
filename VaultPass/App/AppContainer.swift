import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

/// Dependency injection container — wires together all Data-layer implementations
/// and exposes the Domain-layer protocols used by the Presentation layer.
///
/// Created once at app launch and passed down via `@StateObject` / environment.
/// All types are instantiated eagerly; nothing is lazy in Phase 4.
@MainActor
final class AppContainer: ObservableObject {

    // MARK: - Data layer

    let apiClient:     VaultPassAPIClientImpl
    let crypto:        VaultPassCryptoServiceImpl
    let keychain:      any KeychainService & Sendable
    let biometricKeychain: any BiometricKeychainService
    /// True for a fixture run (`FixtureIsolation`): every store below is in memory or in a
    /// temporary folder, and the network refuses every request.
    let isIsolated: Bool
    let vaultStore:    VaultRepositoryImpl
    let itemHistory:   any ItemHistoryRepository
    /// Username generation, including forwarded email aliases with Keychain-held service tokens.
    let usernameGeneration: UsernameGeneration
    /// Rebuilds the system AutoFill index when the login order or priority field changed.
    let refreshAutoFillRanks: () async -> Void
    let faviconLoader: FaviconLoader
    /// In-memory cache mapping cipher ID → 64-byte effective key.
    /// Populated at sync time by `SyncRepositoryImpl`; cleared on vault lock alongside
    /// `vaultStore` so key material does not outlive the vault session (Constitution §III).
    let vaultKeyCache: VaultKeyCache
    /// In-memory cache mapping organization ID → unwrapped 64-byte symmetric key.
    /// Populated at sync time; cleared on vault lock alongside `vaultKeyCache` (Constitution §III).
    let orgKeyCache: OrgKeyCache
    /// Security confirmations and warnings raised by sign-in and sync, shown by `VaultPassApp`.
    let securityPrompts: SecurityPrompts

    // MARK: - Domain repositories (Data implementations)

    let authRepository: AuthRepositoryImpl
    let syncRepository: SyncRepositoryImpl
    let settingsSyncRepository: SettingsSyncRepositoryImpl
    let settingsSyncViewModel: SettingsSyncViewModel
    let metadataIconLoader: MetadataIconLoader
    #if !APP_STORE
    let softwareUpdate: SoftwareUpdateViewModel
    #endif
    /// Settings › Vault Contexts. Organizations come from the active, unlocked vault.
    let vaultContextsSettings: VaultContextsSettingsModel
    let settingsNavigation = SettingsNavigation()
    let quickAccessStatus = QuickAccessShortcutStatus()
    private var settingsSubscriptions = Set<AnyCancellable>()

    // MARK: - Domain use cases

    let syncUseCase:                     SyncUseCaseImpl
    let loginUseCase:                    LoginUseCaseImpl
    let unlockUseCase:                   UnlockUseCaseImpl
    let searchVaultUseCase:              RankedSearchVaultUseCaseImpl
    let generateTOTPCodeUseCase:         GenerateTOTPCodeUseCaseImpl
    let removePasskeyUseCase: RemovePasskeyUseCaseImpl
    let editVaultItemUseCase:            EditVaultItemUseCaseImpl
    let createVaultItemUseCase:          CreateVaultItemUseCaseImpl
    let safariSaves:                     SafariSaveCoordinator
    let deleteVaultItemUseCase:          DeleteVaultItemUseCaseImpl
    let permanentDeleteVaultItemUseCase: PermanentDeleteVaultItemUseCaseImpl
    let restoreVaultItemUseCase:         RestoreVaultItemUseCaseImpl
    let createFolderUseCase:             CreateFolderUseCaseImpl
    let renameFolderUseCase:             RenameFolderUseCaseImpl
    let deleteFolderUseCase:             DeleteFolderUseCaseImpl
    let moveItemToFolderUseCase:         MoveItemToFolderUseCaseImpl
    let createCollectionUseCase:         CreateCollectionUseCaseImpl
    let renameCollectionUseCase:         RenameCollectionUseCaseImpl
    let deleteCollectionUseCase:         DeleteCollectionUseCaseImpl
    let syncTimestampRepository:         SyncTimestampRepositoryImpl
    let getLastSyncDateUseCase:          any GetLastSyncDateUseCase

    // MARK: - Attachment use cases

    let uploadAttachmentUseCase:   UploadAttachmentUseCaseImpl
    let downloadAttachmentUseCase: DownloadAttachmentUseCaseImpl
    let deleteAttachmentUseCase:   DeleteAttachmentUseCaseImpl

    // MARK: - Temp file lifecycle

    /// Singleton temp-file manager — injected into `AttachmentRowViewModel` via the
    /// `TempFileManaging` protocol to keep Presentation decoupled from AppKit (Constitution §II).
    let tempFileManager: AttachmentTempFileManager

    // MARK: - Init

    let vaultAccessState: VaultAccessState
    let credentialExchange: CredentialExchangeViewModel
    /// Links of the two-way Apple Passwords sync; cleared on sign-out.
    let appleSyncStore: any AppleSyncStateStore

    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    /// Update checks use their own ephemeral session; the save panel is the user's
    /// approval to write outside the sandbox container.
    #if !APP_STORE
    static func makeSoftwareUpdate(session: URLSession? = nil) -> SoftwareUpdateViewModel {
        let service = session.map { GitHubSoftwareUpdateService(session: $0) } ?? GitHubSoftwareUpdateService()
        let model = SoftwareUpdateViewModel(service: service,
                                            currentVersion: SoftwareUpdateViewModel.runningVersion())
        model.chooseDestination = { suggestedName in
            let panel = NSSavePanel()
            panel.title = "Save New Version of VaultPass"
            panel.message = "Choose a folder such as Downloads. VaultPass cannot replace itself while it is running."
            panel.nameFieldStringValue = suggestedName
            panel.canCreateDirectories = true
            panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            NSApp.activate(ignoringOtherApps: true)
            return panel.runModal() == .OK ? panel.url : nil
        }
        model.reveal = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        return model
    }

    #endif

    static func makeSettingsStore() -> any SettingsKeyValueStore {
        isRunningTests ? InMemorySettingsStore() : UbiquitousSettingsStore()
    }

    /// Everything that holds state outside this process: keychain, preferences, iCloud
    /// settings, files, the system AutoFill index and the network.
    struct Stores {
        let keychain: any KeychainService & Sendable
        let biometricKeychain: any BiometricKeychainService
        let defaults: UserDefaults
        let settings: any SettingsKeyValueStore
        let offlineCache: EncryptedVaultCache
        let itemHistory: any EncryptedVaultCacheLocation
        let identities: any CredentialIdentityStore
        /// Nil: each client keeps its own default session.
        let network: URLSession?
        let scratch: TransferScratch
        /// Nil: each store keeps its default folder in the sandbox container.
        let directory: URL?
    }

    /// The user's stores, or for a fixture run (`isolated`) stores that cannot reach them.
    /// Fix: fixture runs used the real stores; a sign-in form showed the real server and
    /// email, AutoFill filled the master password and it was sent to the real server.
    static func makeStores(isolated: Bool, forDemo: Bool = false) -> Stores {
        if isolated {
            let root = FixtureSandbox.makeRoot()
            let keychain = EphemeralKeychain()
            return Stores(
                keychain: keychain, biometricKeychain: FixtureBiometricKeychain(),
                defaults: FixtureIsolation.isolatedDefaults(forDemo: forDemo), settings: InMemorySettingsStore(),
                offlineCache: EncryptedVaultCache(
                    location: FixtureStoreLocation(directory: root.appendingPathComponent("OfflineVault", isDirectory: true)),
                    keychain: keychain),
                itemHistory: FixtureStoreLocation(directory: root.appendingPathComponent("ItemHistory", isDirectory: true)),
                identities: FixtureCredentialIdentities(),
                network: FixtureNetwork.refusingSession,
                scratch: TransferScratch(root: root.appendingPathComponent("Scratch", isDirectory: true)),
                directory: root)
        }
        return Stores(
            keychain: KeychainServiceImpl(), biometricKeychain: BiometricKeychainServiceImpl(),
            defaults: AppDefaults.store, settings: makeSettingsStore(),
            offlineCache: EncryptedVaultCache(), itemHistory: ItemHistoryLocation(),
            identities: SystemCredentialIdentityStore(), network: nil, scratch: .standard, directory: nil)
    }

    /// The preferences of this container; an isolated one never has the user's.
    private let preferences: UserDefaults

    /// `isolated` defaults to `FixtureIsolation.isActive`, the one place a fixture run is
    /// recognized; everything after reads `isIsolated` or the stores made for it.
    init(isolated: Bool = FixtureIsolation.isActive) {
        #if DEBUG
        // First, so no session is created before requests are refused.
        if FixtureIsolation.isActive { FixtureNetwork.install() }
        #endif
        let stores = Self.makeStores(isolated: isolated, forDemo: isolated && !FixtureIsolation.isActive)
        self.preferences = stores.defaults
        self.isIsolated = isolated
        let settings = SettingsSyncRepositoryImpl(store: stores.settings, defaults: stores.defaults)
        self.settingsSyncRepository = settings
        let crypto = VaultPassCryptoServiceImpl()
        self.settingsSyncViewModel = SettingsSyncViewModel(repository: settings,
            history: CloudHistoryRepository(store: stores.settings, defaults: stores.defaults, crypto: crypto,
                                            shared: isolated ? nil : SharedPreferences.store))
        #if !APP_STORE
        self.softwareUpdate = Self.makeSoftwareUpdate(session: stores.network)
        #endif
        let api           = VaultPassAPIClientImpl(session: stores.network ?? .shared, scratch: stores.scratch)
        let keychain      = stores.keychain
        let biometricKeychain = stores.biometricKeychain
        let forwarderTokens = ForwarderTokenStoreImpl(keychain: keychain)
        usernameGeneration = UsernameGeneration(
            forwarder: ForwardedAliasGenerator(clients: EmailForwarderClients.all(session: stores.network ?? .shared),
                                               tokens: forwarderTokens),
            tokens: forwarderTokens)
        let keyCache      = VaultKeyCache()
        let offlineCache = stores.offlineCache
        let accessState = VaultAccessState()
        self.vaultAccessState = accessState
        let orgKeyCache   = OrgKeyCache()
        let itemHistory = ItemHistoryRepositoryImpl(crypto: crypto, location: stores.itemHistory, accountID: {
            String(data: try keychain.read(key: KeychainKey.activeUserId), encoding: .utf8)
        })
        self.itemHistory = itemHistory
        let vault = VaultRepositoryImpl(apiClient: api, crypto: crypto, orgKeyCache: orgKeyCache,
                                        accessState: accessState, vaultKeyCache: keyCache,
                                        itemHistory: itemHistory)
        let vaultKeyService = VaultKeyServiceImpl(cache: keyCache, crypto: crypto)

        // Parsed off the main actor now, so the first AutoFill or Safari match does not wait for it.
        PublicSuffixList.shared.prewarm()
        let credentialIdentities = CredentialIdentitySync(store: stores.identities, priorityFieldNames: {
            FieldIntegrations.current.readNames(.priority)
        })
        let auth = AuthRepositoryImpl(
            apiClient: api,
            crypto:    crypto,
            keychain:  keychain,
            biometricKeychain: biometricKeychain,
            offlineCache: offlineCache,
            itemHistory: itemHistory,
            credentialIdentities: credentialIdentities
        )
        auth.onVaultLocked = { await vault.clearVault() }
        // A grant left by a crash or a kill while unlocked: the app starts locked, so does AutoFill.
        auth.removeAutoFillGrants()
        Task { await auth.revokeAutoFillAtLaunch() }
        // Quitting ends the unlocked session: AutoFill asks again at once (a crash is bounded by
        // the grant's short lifetime instead).
        _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                   queue: .main) { [weak auth] _ in
            MainActor.assumeIsolated { auth?.removeAutoFillGrants() }
        }
        // Keeps the system AutoFill index in step with local edits between syncs.
        // `vault` is held weakly because it owns this handler.
        Task {
            await vault.setOnItemsChanged { [weak vault] in
                guard let vault else { return }
                await credentialIdentities.vaultItemsChanged { try await vault.allItems() }
            }
        }
        // Every authenticated request, sync included, shares this one token refresh.
        Task {
            await api.setAuthorizationRefresher { [weak auth] rejected in
                guard let auth else { throw SyncError.sessionChanged }
                try await auth.refreshUnlockedSessionToken(rejected: rejected)
            }
        }
        let sync = SyncRepositoryImpl(
            apiClient:       api,
            crypto:          crypto,
            vaultRepository: vault,
            vaultKeyCache:   keyCache,
            orgKeyCache:     orgKeyCache,
            offlineCache: offlineCache,
            accountIDProvider: {
                String(data: try keychain.read(key: KeychainKey.activeUserId), encoding: .utf8)
            },
            accessState: accessState,
            serverURLProvider: { auth.serverEnvironment?.base },
            credentialIdentities: credentialIdentities,
            organizationKeyPins: OrganizationKeyPins(
                read: { try keychain.read(key: $0) },
                write: { try keychain.write(data: $0, key: $1) })
        )
        let prompts = SecurityPrompts()
        auth.confirmSecurityChange = { [weak prompts] request in await prompts?.ask(request) ?? false }
        auth.showSecurityWarning = { [weak prompts] message in prompts?.warning = message }
        Task {
            await sync.setOnProfileSynced { accountID, color in auth.recordAvatarColor(color, for: accountID) }
        }
        Task {
            await sync.setOnOrganizationKeysChanged { [weak prompts] changes in
                guard let prompts else { return }
                Task { await prompts.confirmOrganizationKeys(changes, trust: { try await sync.trustOrganizationKeys($0) }) }
            }
        }

        let attachmentRepo = AttachmentRepositoryImpl(
            apiClient:       api,
            crypto:          crypto,
            vaultRepository: vault,
            accessState: accessState
        )

        // Resolve the stored account email for per-account timestamp scoping.
        // Defer account scoping to the successful login/unlock callback.
        // Container construction must not perform a stored-account keychain read.
        let accountEmail = ""
        let syncTimestamp = SyncTimestampRepositoryImpl(email: accountEmail)

        self.apiClient       = api
        self.crypto          = crypto
        self.keychain        = keychain
        self.biometricKeychain = biometricKeychain
        self.vaultStore      = vault
        self.vaultContextsSettings = VaultContextsSettingsModel(organizations: { [vault] in
            try await vault.organizations()
        })
        self.refreshAutoFillRanks = {
            await credentialIdentities.preferencesChanged { try await vault.allItems() }
        }
        // A fixture run keeps icons in memory only: nothing of it may outlive the process.
        let iconDisk = isolated ? nil : FaviconDiskCache.defaultDirectory().map {
            FaviconDiskCache(keychain: keychain, directory: $0, legacyDirectory: FaviconDiskCache.defaultLegacyDirectory())
        }
        if let iconDisk, !AppDefaults.isTesting {
            AttachmentIconService.shared.savePickerIcon = { image, item, id in
                iconDisk.saveAttachmentThumbnail(image, item: item, id: id)
            }
            Task.detached(priority: .background) { iconDisk.performMaintenance() }
        }
        self.metadataIconLoader = MetadataIconLoader(disk: iconDisk, refusesNetwork: isolated)
        self.faviconLoader   = stores.network.map { FaviconLoader(session: $0) } ?? FaviconLoader(disk: iconDisk)
        self.vaultKeyCache   = keyCache
        self.orgKeyCache     = orgKeyCache
        self.securityPrompts = prompts
        self.authRepository  = auth
        self.syncRepository  = sync
        self.syncUseCase                     = SyncUseCaseImpl(sync: sync)
        self.loginUseCase                    = LoginUseCaseImpl(auth: auth, sync: sync)
        self.unlockUseCase                   = UnlockUseCaseImpl(auth: auth, sync: sync)
        self.searchVaultUseCase              = RankedSearchVaultUseCaseImpl(repository: vault)
        self.generateTOTPCodeUseCase         = GenerateTOTPCodeUseCaseImpl(crypto: crypto)
        self.removePasskeyUseCase = RemovePasskeyUseCaseImpl(repository: vault)
        self.editVaultItemUseCase            = EditVaultItemUseCaseImpl(repository: vault)
        self.createVaultItemUseCase          = CreateVaultItemUseCaseImpl(repository: vault)
        let verifyMaster = VerifyMasterPasswordUseCaseImpl(auth: auth)
        self.safariSaves = SafariSaveCoordinator(.init(
            items: { try await vault.allItems() },
            currentGeneration: { await vault.sessionGeneration },
            accessMode: { await accessState.mode },
            create: CreateVaultItemUseCaseImpl(repository: vault),
            edit: EditVaultItemUseCaseImpl(repository: vault),
            verifyPassword: { try await verifyMaster.execute($0) },
            collections: { try await vault.collections() }
        ))
        let exchangeService = Self.makeExchangeService(vault: vault, isolated: isolated)
        let exchangeDestination: @MainActor () -> CredentialExchangeDestination? = { [weak auth] in
            auth?.storedAccount().map { account in
                let base = account.serverEnvironment.base
                return CredentialExchangeDestination(server: base.host ?? base.absoluteString, account: account.email,
                                                     scope: AppleSyncScope.of(account))
            }
        }
        let exchangeAvailability: @MainActor @Sendable () -> String?
        if isolated {
            exchangeAvailability = { "Apple Passwords transfers are off in fixture runs: they would reach this Mac's real Passwords app." }
        } else {
            exchangeAvailability = { CredentialExchangeAvailability.problem() }
        }
        let appleSyncStore = AppleSyncStateStoreImpl(
            keychain: keychain, directory: stores.directory?.appendingPathComponent("AppleSync", isDirectory: true))
        self.appleSyncStore = appleSyncStore
        let appleSync = AppleSyncViewModel(
            vault: vault,
            service: exchangeService,
            exporter: ExportCredentialsUseCaseImpl(service: exchangeService, vault: vault),
            create: CreateVaultItemUseCaseImpl(repository: vault),
            merger: vault,
            store: appleSyncStore,
            destination: exchangeDestination,
            verifyPassword: { try await verifyMaster.execute($0) },
            // Fixture runs schedule no notifications in the user's Notification Center.
            reminders: isolated ? nil : AppleSyncReminderScheduler()
        )
        let uploadAttachmentUseCase = UploadAttachmentUseCaseImpl(repository: attachmentRepo, vaultKeyService: vaultKeyService)
        self.uploadAttachmentUseCase = uploadAttachmentUseCase
        self.credentialExchange = CredentialExchangeViewModel(
            vault: vault,
            importer: ImportCredentialsUseCaseImpl(service: exchangeService, vault: vault),
            exporter: ExportCredentialsUseCaseImpl(service: exchangeService, vault: vault),
            create: CreateVaultItemUseCaseImpl(repository: vault),
            onePassword: OnePasswordImportUseCaseImpl(vault: vault),
            history: CredentialTransferHistoryStoreImpl(directory: stores.directory),
            destination: exchangeDestination,
            availability: exchangeAvailability,
            merger: vault,
            uploader: uploadAttachmentUseCase,
            syncBarrier: sync,
            verifyPassword: { try await verifyMaster.execute($0) },
            appleSync: appleSync,
            vaultFiles: VaultFileImportUseCaseImpl(vault: vault, crypto: crypto),
            vaultExport: VaultFileExportUseCaseImpl(vault: vault, crypto: crypto)
        )
        // Export always asks where to save; the file is written only where the user chooses.
        self.credentialExchange.chooseExportDestination = { suggestedName in
            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedName
            panel.allowedContentTypes = [.json]
            panel.canCreateDirectories = true
            return panel.runModal() == .OK ? panel.url : nil
        }
        self.deleteVaultItemUseCase          = DeleteVaultItemUseCaseImpl(repository: vault)
        self.permanentDeleteVaultItemUseCase = PermanentDeleteVaultItemUseCaseImpl(repository: vault)
        self.restoreVaultItemUseCase         = RestoreVaultItemUseCaseImpl(repository: vault)
        self.createFolderUseCase             = CreateFolderUseCaseImpl(repository: vault)
        self.renameFolderUseCase             = RenameFolderUseCaseImpl(repository: vault)
        self.deleteFolderUseCase             = DeleteFolderUseCaseImpl(repository: vault)
        self.moveItemToFolderUseCase         = MoveItemToFolderUseCaseImpl(repository: vault)
        self.createCollectionUseCase         = CreateCollectionUseCaseImpl(repository: vault)
        self.renameCollectionUseCase         = RenameCollectionUseCaseImpl(repository: vault)
        self.deleteCollectionUseCase         = DeleteCollectionUseCaseImpl(repository: vault)
        self.syncTimestampRepository         = syncTimestamp
        self.getLastSyncDateUseCase          = GetLastSyncDateUseCaseImpl(repository: syncTimestamp)
        // Attachment use cases — Upload and Download inject VaultKeyService;
        // Delete does NOT (no key material required, Constitution §VI).
        self.downloadAttachmentUseCase = DownloadAttachmentUseCaseImpl(repository: attachmentRepo, vaultKeyService: vaultKeyService)
        self.deleteAttachmentUseCase   = DeleteAttachmentUseCaseImpl(repository: attachmentRepo)
        // The demo runs beside the user's real container. These are process-wide, so a demo that
        // set them would leave the real vault with the demo's services after it is closed.
        let isDemo = isolated && !FixtureIsolation.isActive
        if !isDemo {
            AttachmentIconService.shared.upload = uploadAttachmentUseCase
            AttachmentIconService.shared.download = downloadAttachmentUseCase
            AttachmentIconService.shared.delete = deleteAttachmentUseCase
            AttachmentIconService.shared.urlLoader = metadataIconLoader
        }
        // A fixture must not purge the plaintext copies of the user's app (same container).
        self.tempFileManager = stores.directory.map {
            AttachmentTempFileManager(directory: $0.appendingPathComponent("Attachments", isDirectory: true),
                                      transferScratch: stores.scratch)
        } ?? AttachmentTempFileManager()
        // Each copy follows the policy in force when it was made (see SecretClipboard).
        if !isDemo {
            settingsSyncViewModel.$settings
                .map(SecretClipboardPolicy.init(settings:))
                .removeDuplicates()
                .sink { SecretClipboard.shared.policy = $0 }
                .store(in: &settingsSubscriptions)
        }
        settingsSyncViewModel.canApplyServer = { [weak self] in self?.authRepository.storedAccount() == nil }
        settingsSyncViewModel.writeActiveServer = { [weak self] settings in
            guard let self else { return }
            try await Self.applyServer(settings, to: self.authRepository)
        }
        auth.onAccountChanged = { [weak self] in self?.mirrorActiveAccount() }
        // Read off the main actor: a slow or prompting keychain must not delay the first window.
        if !Self.isRunningTests && !isolated {
            Task { [weak self, keychain] in
                let account = await loadLaunchAccount(from: keychain)
                // A sign-in or sign-out that finished first has already mirrored newer values.
                guard let self, !hasMirroredAccount else { return }
                mirror(account)
            }
        }
    }

    /// Apple Passwords import and export, or for a fixture run a service that refuses both.
    private static func makeExchangeService(vault: VaultRepositoryImpl, isolated: Bool) -> any CredentialExchangeService {
        if isolated { return FixtureCredentialExchange() }
        return CredentialExchangeServiceImpl(vault: vault)
    }

    static func applyServer(_ settings: AppSettings, to auth: any AuthRepository) async throws {
        try settings.validate()
        guard let base = URL(string: settings.serverURL) else { throw AuthError.invalidURL }
        let environment = ServerEnvironment(base: base, overrides: ServerURLOverrides(
            api: URL(string: settings.apiURL), identity: URL(string: settings.identityURL),
            icons: URL(string: settings.iconsURL)))
        try await auth.setServerEnvironment(environment)
    }

    private func mirrorActiveAccount() { mirror(authRepository.storedAccount()) }

    private var hasMirroredAccount = false

    private func mirror(_ account: Account?) {
        hasMirroredAccount = true
        // Site icons come only from the signed-in server, so host names reach no third party.
        let server = account?.serverEnvironment
        Task { [faviconLoader] in await faviconLoader.setServer(server) }
        metadataIconLoader.setTrustedServer(server)
        guard let account else { return }
        let environment: ServerEnvironment? = account.serverEnvironment
        var active = settingsSyncViewModel.settings
        active.serverURL = environment?.base.absoluteString ?? ""
        active.apiURL = environment?.overrides?.api?.absoluteString ?? ""
        active.identityURL = environment?.overrides?.identity?.absoluteString ?? ""
        active.iconsURL = environment?.overrides?.icons?.absoluteString ?? ""
        active.accountEmail = account.email
        settingsSyncViewModel.mirrorActiveServer(active)
    }

    // MARK: - Factories

    /// Returns a fresh `SyncTimestampRepository` and matching `GetLastSyncDateUseCase`
    /// scoped to the given account email.
    ///
    /// Called by `RootViewModel` after a successful login or unlock to ensure the
    /// `VaultBrowserViewModel` is always scoped to the correct account — not the
    /// fallback empty-email instance created before any account was known.
    func makeSyncTimestampDependencies(for email: String) -> (repository: any SyncTimestampRepository, useCase: any GetLastSyncDateUseCase) {
        let repo = SyncTimestampRepositoryImpl(email: email)
        return (repo, GetLastSyncDateUseCaseImpl(repository: repo))
    }

    /// Scoped to the local account ID, moving a timestamp an earlier version stored under the
    /// email (see `SyncTimestampRepositoryImpl.init(accountID:legacyEmail:)`).
    func makeSyncTimestampDependencies(for account: Account) -> (repository: any SyncTimestampRepository, useCase: any GetLastSyncDateUseCase) {
        let repo = SyncTimestampRepositoryImpl(accountID: account.userId, legacyEmail: account.email)
        return (repo, GetLastSyncDateUseCaseImpl(repository: repo))
    }

    /// Creates a `LoginViewModel` pre-wired with the container's login use case.
    func makeLoginViewModel() -> LoginViewModel {
        #if DEBUG
        // The locked fixture's sign-in form must not reach a server or show this Mac's real
        // server and email (see `LockedFixtureLogin`).
        if LockedFixture.isEnabled {
            let vm = LoginViewModel(loginUseCase: LockedFixtureLogin())
            vm.serverURL = "https://vault.example.com"
            vm.email = ""
            return vm
        }
        #endif
        let vm = LoginViewModel(loginUseCase: loginUseCase)
        vm.ssoLogin = SSOLoginImpl(auth: authRepository, api: apiClient)
        vm.serverURL = settingsSyncViewModel.settings.serverURL
        vm.email = settingsSyncViewModel.settings.accountEmail
        settingsSyncViewModel.canApplyServer = { [weak self] in self?.authRepository.storedAccount() == nil }
        settingsSyncViewModel.onSettingsChanged = { [weak vm, weak self] settings in
            vm?.serverURL = settings.serverURL
            vm?.email = settings.accountEmail
            self?.objectWillChange.send()
        }
        vm.$flowState.sink { [weak self, weak vm] state in
            guard case .vault = state, let self, let vm else { return }
            mirrorActiveAccount()
        }.store(in: &settingsSubscriptions)
        return vm
    }

    /// Creates an `UnlockViewModel` for a returning user with a stored session.
    func makeUnlockViewModel(account: Account) -> UnlockViewModel {
        UnlockViewModel(auth: authRepository, sync: syncUseCase, account: account, embeddedBiometric: authRepository)
    }

    /// Everything the Security Check screen reads. The breach check only runs on request.
    func makeSecurityCheckDependencies() -> SecurityCheckDependencies {
        let vault = vaultStore
        return SecurityCheckDependencies(items: { try await vault.allItems() },
                                         collections: { try await vault.collections() },
                                         breachCheck: CheckBreachedPasswordsUseCaseImpl(),
                                         defaults: preferences)
    }

    /// Creates the once-per-second tracker that keeps displayed TOTP codes current.
    func makeTOTPCodesViewModel() -> TOTPCodesViewModel {
        TOTPCodesViewModel(generate: generateTOTPCodeUseCase)
    }

    /// Creates a `VaultBrowserViewModel` backed by the live vault store.
    func makeVaultBrowserViewModel() -> VaultBrowserViewModel {
        let model = VaultBrowserViewModel(
            vault:            vaultStore,
            search:           searchVaultUseCase,
            delete:           deleteVaultItemUseCase,
            permanentDelete:  permanentDeleteVaultItemUseCase,
            restore:          restoreVaultItemUseCase,
            createFolder:     createFolderUseCase,
            renameFolder:     renameFolderUseCase,
            deleteFolder:     deleteFolderUseCase,
            moveItem:         moveItemToFolderUseCase,
            createCollection: createCollectionUseCase,
            renameCollection: renameCollectionUseCase,
            deleteCollection: deleteCollectionUseCase,
            syncTimestamp:    syncTimestampRepository,
            getLastSyncDate:  getLastSyncDateUseCase,
            textSend: TextSendUseCaseImpl(api: apiClient, crypto: crypto, accessState: vaultAccessState,
                webVaultURL: { [authRepository] in
                    await MainActor.run { authRepository.serverEnvironment?.webVaultURL }
                })
        )
        let verifyMasterPassword = VerifyMasterPasswordUseCaseImpl(auth: authRepository)
        model.verifyPassword = { password in try await verifyMasterPassword.execute(password) }
        model.archiveUseCase = ArchiveVaultItemUseCaseImpl(repository: vaultStore)
        // A save, delete or upload can be the first to learn that the session was revoked.
        Task { [apiClient] in
            await apiClient.setSessionExpiredHandler { [weak model] in model?.onSessionRevoked?() }
        }
        if !Self.isRunningTests && !FixtureIsolation.isActive {
            let relay = ItemWorkRelay()
            credentialExchange.importCoordination = relay
            credentialExchange.refreshForImport = { [syncUseCase] in
                let result = try await syncUseCase.execute(progress: { _ in })
                guard result.accessMode == .online else { throw SyncError.networkUnavailable }
            }
            model.openRelay = { [weak model, crypto, vaultStore, settingsSyncViewModel] account in
                guard let model else { return }
                let generation = model.lockGeneration
                Task { [weak model] in
                    for await ids in await vaultStore.observeWrites() {
                        guard let model, model.lockGeneration == generation else { return }
                        model.writingIDs = ids
                    }
                }
                Task {
                    guard let keys = try? await crypto.currentKeys(), generation == model.lockGeneration else { return }
                    relay.open(account: account, keys: keys, cloud: { settingsSyncViewModel.isEnabled },
                               current: { [weak model] in
                        guard let model, let work = model.itemWork else { return ([], 0, 0, false) }
                        return (model.itemJobs.reduce(into: Set<String>()) { $0.formUnion($1.ids) },
                                work.completed, work.total, work.paused)
                    }, changed: { [weak model] ids, progress, sync in
                        guard let model, model.lockGeneration == generation else { return }
                        model.peerIDs = ids
                        model.peerProgress = progress
                        if sync {
                            model.lastLocalEditAt = Date()
                            if model.canSync { Task { _ = await model.syncNow() } }
                        }
                    })
                    if model.itemWork != nil { relay.publish() }
                }
            }
            model.workChanged = { relay.publish() }
            model.closeRelay = { relay.close() }
        }
        model.bindHistory(settingsSyncViewModel.history)
        model.aliasSettingsSubscription = settingsSyncViewModel.$settings.dropFirst().sink { [weak model] _ in
            model?.objectWillChange.send()
        }
        model.passkeyAlias = { [settingsSyncViewModel] id in
            settingsSyncViewModel.settings.passkeyAliases[PasskeyAliasStore.key(id)]?.value
        }
        model.renamePasskeyAlias = { [settingsSyncViewModel] id, alias in
            var next = settingsSyncViewModel.settings
            try PasskeyAliasStore.set(alias, credentialID: id, in: &next)
            settingsSyncViewModel.update(next)
            guard settingsSyncViewModel.settings.passkeyAliases == next.passkeyAliases else {
                throw NSError(domain: "PasskeyAlias", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    settingsSyncViewModel.errorMessage ?? "The display name could not be saved."])
            }
        }
        return model
    }

    /// Creates an `ItemEditViewModel` for the given item, wired with the live edit use case.
    /// The caller is responsible for setting `onSaveSuccess` to update the UI after a save.
    /// Pass the cached `folders`, `organizations`, and `collections` from `VaultBrowserViewModel`
    /// — these are pre-fetched on the actor so no additional async call is needed here.
    func makeItemEditViewModel(for item: VaultItem,
                               folders: [Folder] = [],
                               organizations: [Organization] = [],
                               collections: [OrgCollection] = []) -> ItemEditViewModel {
        let model = ItemEditViewModel(item: item, useCase: editVaultItemUseCase,
                          folders: folders, organizations: organizations, collections: collections)
        model.removePasskeyUseCase = removePasskeyUseCase
        return model
    }

    /// Creates an `ItemEditViewModel` in create mode for the given item type.
    /// Pass `collectionId` to pre-fill the collection when creating from a collection context (task 5.9 / 7.2).
    /// Pass the cached `folders`, `organizations`, and `collections` from `VaultBrowserViewModel`.
    func makeItemCreateViewModel(for type: ItemType, template: ItemTemplate? = nil, folderId: String? = nil,
                                 collectionId: String? = nil,
                                 folders: [Folder] = [],
                                 organizations: [Organization] = [],
                                 collections: [OrgCollection] = []) -> ItemEditViewModel {
        // Pre-populate org and collection when creating in a collection context.
        var orgId: String? = nil
        var colIds: [String] = []
        if let colId = collectionId,
           let col = collections.first(where: { $0.id == colId }) {
            orgId  = col.organizationId
            colIds = [colId]
        }
        return ItemEditViewModel(
            type: type, template: template, useCase: createVaultItemUseCase, folders: folders,
            folderId: folderId, organizationId: orgId, collectionIds: colIds,
            organizations: organizations, collections: collections,
            editUseCase: editVaultItemUseCase // Stores icon metadata after the first save.
        )
    }

    // MARK: - AppKit panel defaults (App layer — Constitution §II)
    //
    // These closures wrap AppKit classes (NSOpenPanel, NSSavePanel, NSWorkspace) and are
    // injected into Presentation-layer ViewModels so the Presentation layer never imports
    // AppKit directly.

    /// Default multi-file picker using `NSOpenPanel`.
    @MainActor
    private static func defaultNSOpenPanel() -> [(url: URL, bytes: Int)] {
        let panel = NSOpenPanel()
        panel.canChooseFiles          = true
        panel.canChooseDirectories    = false
        panel.allowsMultipleSelection = true
        panel.message                 = "Choose files to attach"
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.map { url in
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return (url, bytes)
        }
    }

    /// Default save panel using `NSSavePanel`.
    @MainActor
    private static func defaultSavePanel(suggestedName: String) -> URL? {
        let panel                  = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.message              = "Choose where to save the attachment"
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Default single-file picker for retry using `NSOpenPanel`.
    @MainActor
    private static func defaultRetryOpenPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles          = true
        panel.canChooseDirectories    = false
        panel.allowsMultipleSelection = false
        panel.message                 = "Select the file to re-upload"
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Default file opener using `NSWorkspace`.
    @MainActor
    private static func defaultFileOpener(url: URL) {
        NSWorkspace.shared.open(url)
    }

    /// Creates an `AttachmentAddViewModel` for the given cipher ID.
    @MainActor
    func makeAddAttachmentViewModel(for cipherId: String) -> AttachmentAddViewModel {
        AttachmentAddViewModel(
            cipherId:      cipherId,
            uploadUseCase: uploadAttachmentUseCase,
            filePicker:    Self.defaultNSOpenPanel
        )
    }

    /// Creates an `AttachmentBatchViewModel` for the given cipher ID.
    @MainActor
    func makeBatchAttachmentViewModel(for cipherId: String) -> AttachmentBatchViewModel {
        AttachmentBatchViewModel(cipherId: cipherId, uploadUseCase: uploadAttachmentUseCase)
    }

    /// Creates an `AttachmentRowViewModel` for the given cipher + attachment pair.
    @MainActor
    func makeAttachmentRowViewModel(cipherId: String, attachment: Attachment) -> AttachmentRowViewModel {
        AttachmentRowViewModel(
            cipherId:        cipherId,
            attachment:      attachment,
            downloadUseCase: downloadAttachmentUseCase,
            deleteUseCase:   deleteAttachmentUseCase,
            uploadUseCase:   uploadAttachmentUseCase,
            tempFileManager: tempFileManager,
            fileSaver:       Self.defaultSavePanel,
            retryFilePicker: Self.defaultRetryOpenPanel,
            fileOpener:      Self.defaultFileOpener
        )
    }
}
