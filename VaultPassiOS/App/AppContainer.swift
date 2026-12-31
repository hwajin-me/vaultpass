import ActivityKit
import os
import BackgroundTasks
import Combine
import Foundation
import SwiftUI

/// Dependency container of the iOS app: the same Data layer and use cases as the macOS
/// `AppContainer`, without the Mac-only parts (Safari extension bridge, menu bar, updates).
///
/// It has the same type name on purpose: `RootViewModel` and the lock and sign-out order it
/// enforces are shared source, and exist once.
@MainActor
final class AppContainer: ObservableObject {
    let apiClient: VaultPassAPIClientImpl
    let crypto: VaultPassCryptoServiceImpl
    let keychain: any KeychainService & Sendable
    /// True for a fixture run (`FixtureIsolation`): every store is in memory or in a temporary
    /// folder, and the network refuses every request.
    let isIsolated: Bool
    let vaultStore: VaultRepositoryImpl
    let itemHistory: any ItemHistoryRepository
    let usernameGeneration: UsernameGeneration
    let refreshAutoFillRanks: () async -> Void
    let refreshAutoFillIndex: () async -> Void
    let faviconLoader: FaviconLoader
    let metadataIconLoader: MetadataIconLoader
    /// Receives logins and passkeys that another app hands over through iOS.
    let credentialExchange: CredentialExchangeViewModel
    let vaultKeyCache: VaultKeyCache
    let orgKeyCache: OrgKeyCache
    let securityPrompts = SecurityPrompts()
    let vaultAccessState: VaultAccessState
    let authRepository: AuthRepositoryImpl
    let syncUseCase: SyncUseCaseImpl
    let settingsSyncViewModel: SettingsSyncViewModel
    let generateTOTPCodeUseCase: GenerateTOTPCodeUseCaseImpl
    let createVaultItemUseCase: CreateVaultItemUseCaseImpl
    let editVaultItemUseCase: EditVaultItemUseCaseImpl
    let tempFileManager = AttachmentTempFileManager()
    private let loginUseCase: LoginUseCaseImpl
    private let uploadAttachment: UploadAttachmentUseCaseImpl
    private let downloadAttachment: DownloadAttachmentUseCaseImpl
    private let deleteAttachment: DeleteAttachmentUseCaseImpl
    private var subscriptions = Set<AnyCancellable>()
    private var hasMirroredAccount = false

    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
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
    /// Mirrors the macOS `AppContainer.makeStores(isolated:)`.
    /// Fix: the iOS container always wired the real keychain, so a UI-test launch tripped
    /// `FixtureIsolation.assertRealKeychainAllowed()` while reading the launch account.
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
            defaults: AppDefaults.store,
            settings: isRunningTests ? InMemorySettingsStore() : UbiquitousSettingsStore(),
            offlineCache: EncryptedVaultCache(), itemHistory: ItemHistoryLocation(),
            identities: SystemCredentialIdentityStore(), network: nil, scratch: .standard, directory: nil)
    }

    /// The preferences of this container; an isolated one never has the user's.
    private let preferences: UserDefaults

    init(isolated: Bool = FixtureIsolation.isActive) {
        #if DEBUG
        // First, so no session is created before requests are refused.
        if FixtureIsolation.isActive { FixtureNetwork.install() }
        #endif
        // Before anything reads the keychain: see `FreshInstallCleanup`. A fixture run never
        // touches the real keychain, so it has nothing to clean up.
        if !Self.isRunningTests && !isolated {
            FreshInstallCleanup.run()
            for stale in Activity<ManualSyncAttributes>.activities {
                let staleID = stale.id
                Task { await ManualSyncSession.send(staleID) }
            }
            for activity in Activity<QueueAttributes>.activities {
                let staleID = activity.id
                Task {
                    await MobileItemActivity.send(staleID)
                }
            }
        }
        let stores = Self.makeStores(isolated: isolated, forDemo: isolated && !FixtureIsolation.isActive)
        self.preferences = stores.defaults
        isIsolated = isolated

        let api = VaultPassAPIClientImpl(session: stores.network ?? .shared, scratch: stores.scratch)
        let crypto = VaultPassCryptoServiceImpl()
        let settings = SettingsSyncRepositoryImpl(store: stores.settings, defaults: stores.defaults)
        settingsSyncViewModel = SettingsSyncViewModel(repository: settings,
            history: CloudHistoryRepository(store: stores.settings, defaults: stores.defaults, crypto: crypto,
                                            shared: isolated ? nil : SharedPreferences.store))
        let keychain = stores.keychain
        let keyCache = VaultKeyCache()
        let orgKeys = OrgKeyCache()
        let offlineCache = stores.offlineCache
        let accessState = VaultAccessState()
        let tokens = ForwarderTokenStoreImpl(keychain: keychain)
        usernameGeneration = UsernameGeneration(
            forwarder: ForwardedAliasGenerator(clients: EmailForwarderClients.all(session: stores.network ?? .shared),
                                               tokens: tokens), tokens: tokens)
        let accountID: @Sendable () throws -> String? = {
            String(data: try keychain.read(key: KeychainKey.activeUserId), encoding: .utf8)
        }
        let history = ItemHistoryRepositoryImpl(crypto: crypto, location: stores.itemHistory, accountID: accountID)
        let vault = VaultRepositoryImpl(apiClient: api, crypto: crypto, orgKeyCache: orgKeys, accessState: accessState,
                                        vaultKeyCache: keyCache, itemHistory: history)
        PublicSuffixList.shared.prewarm()
        let identities = CredentialIdentitySync(store: stores.identities, priorityFieldNames: { FieldIntegrations.current.readNames(.priority) })
        let auth = AuthRepositoryImpl(apiClient: api, crypto: crypto, keychain: keychain,
                                      biometricKeychain: stores.biometricKeychain, offlineCache: offlineCache,
                                      itemHistory: history, credentialIdentities: identities)
        auth.onVaultLocked = { await vault.clearVault() }
        // A grant left by a crash or a kill while unlocked: the app starts locked, so does AutoFill.
        auth.removeAutoFillGrants()
        Task { await auth.revokeAutoFillAtLaunch() }
        // `vault` is held weakly because it owns this handler.
        Task {
            await vault.setOnItemsChanged { [weak vault] in
                guard let vault else { return }
                await identities.vaultItemsChanged { try await vault.allItems() }
            }
        }
        Task {
            await api.setAuthorizationRefresher { [weak auth] rejected in
                guard let auth else { throw SyncError.sessionChanged }
                try await auth.refreshUnlockedSessionToken(rejected: rejected)
            }
        }
        let sync = SyncRepositoryImpl(
            apiClient: api, crypto: crypto, vaultRepository: vault, vaultKeyCache: keyCache, orgKeyCache: orgKeys,
            offlineCache: offlineCache, accountIDProvider: accountID, accessState: accessState,
            serverURLProvider: { auth.serverEnvironment?.base }, credentialIdentities: identities,
            organizationKeyPins: OrganizationKeyPins(read: { try keychain.read(key: $0) },
                                                     write: { try keychain.write(data: $0, key: $1) }))
        let prompts = securityPrompts
        auth.confirmSecurityChange = { [weak prompts] request in await prompts?.ask(request) ?? false }
        auth.showSecurityWarning = { [weak prompts] message in prompts?.warning = message }
        Task { await sync.setOnProfileSynced { id, color in auth.recordAvatarColor(color, for: id) } }
        Task {
            await sync.setOnOrganizationKeysChanged { [weak prompts] changes in
                guard let prompts else { return }
                Task { await prompts.confirmOrganizationKeys(changes, trust: { try await sync.trustOrganizationKeys($0) }) }
            }
        }
        let attachments = AttachmentRepositoryImpl(apiClient: api, crypto: crypto, vaultRepository: vault, accessState: accessState)
        let attachmentKeys = VaultKeyServiceImpl(cache: keyCache, crypto: crypto)

        apiClient = api
        self.crypto = crypto
        self.keychain = keychain
        // A fixture run keeps icons in memory only: nothing of it may outlive the process.
        let iconDisk = stores.network != nil ? nil : FaviconDiskCache.defaultDirectory().map {
            FaviconDiskCache(keychain: keychain, directory: $0, legacyDirectory: FaviconDiskCache.defaultLegacyDirectory())
        }
        if let iconDisk, !AppDefaults.isTesting {
            AttachmentIconService.shared.savePickerIcon = { image, item, id in
                iconDisk.saveAttachmentThumbnail(image, item: item, id: id)
            }
            Task.detached(priority: .background) { iconDisk.performMaintenance() }
        }
        metadataIconLoader = MetadataIconLoader(disk: iconDisk, refusesNetwork: isolated)
        faviconLoader = stores.network.map { FaviconLoader(session: $0) } ?? FaviconLoader(disk: iconDisk)
        vaultStore = vault
        itemHistory = history
        refreshAutoFillIndex = { await identities.vaultItemsChanged { try await vault.allItems() } }
        refreshAutoFillRanks = { await identities.preferencesChanged { try await vault.allItems() } }
        vaultKeyCache = keyCache
        orgKeyCache = orgKeys
        vaultAccessState = accessState
        authRepository = auth
        syncUseCase = SyncUseCaseImpl(sync: sync)
        loginUseCase = LoginUseCaseImpl(auth: auth, sync: sync)
        generateTOTPCodeUseCase = GenerateTOTPCodeUseCaseImpl(crypto: crypto)
        createVaultItemUseCase = CreateVaultItemUseCaseImpl(repository: vault)
        editVaultItemUseCase = EditVaultItemUseCaseImpl(repository: vault)
        uploadAttachment = UploadAttachmentUseCaseImpl(repository: attachments, vaultKeyService: attachmentKeys)
        downloadAttachment = DownloadAttachmentUseCaseImpl(repository: attachments, vaultKeyService: attachmentKeys)
        deleteAttachment = DeleteAttachmentUseCaseImpl(repository: attachments)
        let exchangeService: any CredentialExchangeService = isolated
            ? FixtureCredentialExchange() : CredentialExchangeServiceImpl(vault: vault)
        var importCreate: any CreateVaultItemUseCase = createVaultItemUseCase
        #if DEBUG
        if isolated, UITestFixtures.receivesImport { importCreate = FixtureImportCreate() }
        #endif
        credentialExchange = CredentialExchangeViewModel(
            vault: vault,
            importer: ImportCredentialsUseCaseImpl(service: exchangeService, vault: vault),
            exporter: ExportCredentialsUseCaseImpl(service: exchangeService, vault: vault),
            create: importCreate,
            onePassword: OnePasswordImportUseCaseImpl(vault: vault),
            history: CredentialTransferHistoryStoreImpl(directory: stores.directory),
            destination: { [weak auth] in
                guard let account = auth?.storedAccount() else { return nil }
                let base = account.serverEnvironment.base
                return CredentialExchangeDestination(server: base.host ?? base.absoluteString, account: account.email,
                                                     scope: AppleSyncScope.of(account))
            },
            merger: vault,
            uploader: uploadAttachment,
            syncBarrier: sync,
            verifyPassword: { [auth] in try await VerifyMasterPasswordUseCaseImpl(auth: auth).execute($0) })
        // The demo runs beside the user's real container. These are process-wide, so a demo that
        // set them would leave the real vault with the demo's services after it is closed.
        let isDemo = isolated && !FixtureIsolation.isActive
        if !isDemo {
            AttachmentIconService.shared.upload = uploadAttachment
            AttachmentIconService.shared.download = downloadAttachment
            AttachmentIconService.shared.delete = deleteAttachment
            AttachmentIconService.shared.urlLoader = metadataIconLoader
        }

        // Each copy follows the policy in force when it was made (see `SecretClipboard`).
        if !isDemo {
            settingsSyncViewModel.$settings.map(SecretClipboardPolicy.init(settings:)).removeDuplicates()
                .sink { SecretClipboard.shared.policy = $0 }.store(in: &subscriptions)
        }
        settingsSyncViewModel.canApplyServer = { [weak auth] in auth?.storedAccount() == nil }
        settingsSyncViewModel.writeActiveServer = { [weak auth] settings in
            guard let auth else { return }
            try await Self.applyServer(settings, to: auth)
        }
        auth.onAccountChanged = { [weak self] in self?.mirrorActiveAccount() }
        if !Self.isRunningTests {
            Task { [weak self, keychain] in
                let account = await loadLaunchAccount(from: keychain)
                // A sign-in or sign-out that finished first has already mirrored newer values.
                guard let self, !hasMirroredAccount else { return }
                mirror(account)
            }
        }
    }

    private static func applyServer(_ settings: AppSettings, to auth: any AuthRepository) async throws {
        try settings.validate()
        guard let base = URL(string: settings.serverURL) else { throw AuthError.invalidURL }
        try await auth.setServerEnvironment(ServerEnvironment(base: base, overrides: ServerURLOverrides(
            api: URL(string: settings.apiURL), identity: URL(string: settings.identityURL),
            icons: URL(string: settings.iconsURL))))
    }

    private func mirrorActiveAccount() { mirror(authRepository.storedAccount()) }

    private func mirror(_ account: Account?) {
        hasMirroredAccount = true
        // Site icons come only from the signed-in server, so host names reach no third party.
        let server = account?.serverEnvironment
        Task { [faviconLoader] in await faviconLoader.setServer(server) }
        metadataIconLoader.setTrustedServer(server)
        guard let account else { return }
        var active = settingsSyncViewModel.settings
        active.serverURL = account.serverEnvironment.base.absoluteString
        active.apiURL = account.serverEnvironment.overrides?.api?.absoluteString ?? ""
        active.identityURL = account.serverEnvironment.overrides?.identity?.absoluteString ?? ""
        active.iconsURL = account.serverEnvironment.overrides?.icons?.absoluteString ?? ""
        active.accountEmail = account.email
        settingsSyncViewModel.mirrorActiveServer(active)
    }

    // MARK: - Factories

    func makeItemEditViewModel(for item: VaultItem, browser: VaultBrowserViewModel) -> ItemEditViewModel {
        if let store = browser.demoStore {
            return ItemEditViewModel(item: item, useCase: DemoWriter(store: store))
        }
        let model = ItemEditViewModel(item: item, useCase: editVaultItemUseCase, folders: browser.folders,
                                      organizations: browser.organizations, collections: browser.collections)
        model.removePasskeyUseCase = RemovePasskeyUseCaseImpl(repository: vaultStore)
        model.metadataItems = browser.metadataItems
        model.repromptVerified = browser.verifiedItemID == item.id
        configure(model, browser: browser)
        return model
    }

    func makeItemCreateViewModel(type: ItemType, template: ItemTemplate?, contextID: String?,
                                 browser: VaultBrowserViewModel) -> ItemEditViewModel {
        if let store = browser.demoStore {
            return ItemEditViewModel(type: type, template: template, useCase: DemoWriter(store: store))
        }
        var folder: String?, organization: String?, collections: [String] = []
        switch NewItemPlacement.resolve(contextId: contextID, collections: browser.collections) {
        case .folder(let id): folder = id
        case .collection(let id):
            organization = browser.collections.first { $0.id == id }?.organizationId
            collections = [id]
        }
        let model = ItemEditViewModel(type: type, template: template, useCase: createVaultItemUseCase,
                                      folders: browser.folders, folderId: folder, organizationId: organization,
                                      collectionIds: collections, organizations: browser.organizations,
                                      collections: browser.collections, editUseCase: editVaultItemUseCase)
        model.metadataItems = browser.metadataItems
        configure(model, browser: browser)
        return model
    }

    private func configure(_ model: ItemEditViewModel, browser: VaultBrowserViewModel) {
        model.progressOwner = browser
        model.onSaveSuccess = { [weak browser] in browser?.handleItemSaved($0) }
        model.onRequestSync = { [weak browser] in Task { await browser?.syncNow() } }
    }

    func makeTOTPCodesViewModel() -> TOTPCodesViewModel { TOTPCodesViewModel(generate: generateTOTPCodeUseCase) }

    func makeSecurityCheckDependencies() -> SecurityCheckDependencies {
        let vault = vaultStore
        return SecurityCheckDependencies(items: { try await vault.allItems() },
                                         collections: { try await vault.collections() },
                                         breachCheck: CheckBreachedPasswordsUseCaseImpl(),
                                         defaults: preferences)
    }

    func makeBatchAttachmentViewModel(for id: String) -> AttachmentBatchViewModel {
        AttachmentBatchViewModel(cipherId: id, uploadUseCase: uploadAttachment)
    }

    /// Preview and sharing go through Quick Look, whose share sheet saves to Files. There is no
    /// save panel on iOS, so the row's own Save and Retry pickers stay unused.
    func makeAttachmentRowViewModel(itemID: String, attachment: Attachment) -> AttachmentRowViewModel {
        AttachmentRowViewModel(cipherId: itemID, attachment: attachment, downloadUseCase: downloadAttachment,
                               deleteUseCase: deleteAttachment, uploadUseCase: uploadAttachment,
                               tempFileManager: tempFileManager, fileSaver: { _ in nil },
                               retryFilePicker: { nil }, fileOpener: { _ in })
    }
}

// MARK: - RootViewModelDependencies

extension AppContainer: RootViewModelDependencies {
    var authRepo: any AuthRepository { authRepository }
    var vaultRepo: any VaultRepository { vaultStore }
    var accountDirectory: (any AccountDirectory)? { authRepository }

    func loadInitialAccount() async -> Account? { await loadLaunchAccount(from: keychain) }

    func clearSessionImages() async {
        await faviconLoader.clearCache()
        URLCache.shared.removeAllCachedResponses()
        credentialExchange.locked()
    }

    /// Sign-out: the encrypted icon cache goes too (a lock keeps it).
    func clearSavedImages() async { await faviconLoader.clearSavedIcons() }

    func makeLoginViewModel() -> LoginViewModel {
        let model = LoginViewModel(loginUseCase: loginUseCase)
        model.ssoLogin = SSOLoginImpl(auth: authRepository, api: apiClient)
        model.serverURL = settingsSyncViewModel.settings.serverURL
        model.email = settingsSyncViewModel.settings.accountEmail
        settingsSyncViewModel.onSettingsChanged = { [weak model] settings in
            model?.serverURL = settings.serverURL
            model?.email = settings.accountEmail
        }
        model.$flowState.sink { [weak self] state in
            if case .vault = state { self?.mirrorActiveAccount() }
        }.store(in: &subscriptions)
        return model
    }

    func makeUnlockViewModel(account: Account) -> UnlockViewModel {
        UnlockViewModel(auth: authRepository, sync: syncUseCase, account: account, embeddedBiometric: authRepository)
    }

    func makeVaultBrowserViewModel() -> VaultBrowserViewModel {
        let vault = vaultStore
        // Re-scoped to the account after sign-in or unlock (`RootViewModel`).
        let timestamps = SyncTimestampRepositoryImpl(email: "")
        let model = VaultBrowserViewModel(
            vault: vault, search: RankedSearchVaultUseCaseImpl(repository: vault),
            delete: DeleteVaultItemUseCaseImpl(repository: vault),
            permanentDelete: PermanentDeleteVaultItemUseCaseImpl(repository: vault),
            restore: RestoreVaultItemUseCaseImpl(repository: vault),
            createFolder: CreateFolderUseCaseImpl(repository: vault),
            renameFolder: RenameFolderUseCaseImpl(repository: vault),
            deleteFolder: DeleteFolderUseCaseImpl(repository: vault),
            moveItem: MoveItemToFolderUseCaseImpl(repository: vault),
            createCollection: CreateCollectionUseCaseImpl(repository: vault),
            renameCollection: RenameCollectionUseCaseImpl(repository: vault),
            deleteCollection: DeleteCollectionUseCaseImpl(repository: vault),
            syncTimestamp: timestamps, getLastSyncDate: GetLastSyncDateUseCaseImpl(repository: timestamps),
            textSend: TextSendUseCaseImpl(api: apiClient, crypto: crypto, accessState: vaultAccessState,
                webVaultURL: { [authRepository] in await MainActor.run { authRepository.serverEnvironment?.webVaultURL } }))
        let verify = VerifyMasterPasswordUseCaseImpl(auth: authRepository)
        model.verifyPassword = { try await verify.execute($0) }
        model.archiveUseCase = ArchiveVaultItemUseCaseImpl(repository: vault)
        model.continueItemWork = MobileItemActivity.start
        model.syncAction = { [syncUseCase] in try await syncUseCase.execute(progress: { _ in }) }
        model.retryPasswordSaveAction = { [syncUseCase] in try await syncUseCase.retryPasswordSave($0) }
        model.discardSyncIssueAction = { [syncUseCase] in try await syncUseCase.discardPendingPasskeyChange($0) }
        Task { [apiClient] in
            await apiClient.setSessionExpiredHandler { [weak model] in model?.onSessionRevoked?() }
        }
        if !Self.isRunningTests && !isIsolated {
            model.manualSyncAction = { [syncUseCase] in
                try await ManualSyncSession().run(syncUseCase)
            }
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

    func makeSyncTimestampDependencies(for email: String)
        -> (repository: any SyncTimestampRepository, useCase: any GetLastSyncDateUseCase) {
        let repository = SyncTimestampRepositoryImpl(email: email)
        return (repository, GetLastSyncDateUseCaseImpl(repository: repository))
    }

    func makeSyncTimestampDependencies(for account: Account)
        -> (repository: any SyncTimestampRepository, useCase: any GetLastSyncDateUseCase) {
        let repository = SyncTimestampRepositoryImpl(accountID: account.userId, legacyEmail: account.email)
        return (repository, GetLastSyncDateUseCaseImpl(repository: repository))
    }
}

/// iOS supplies the Live Activity and its cancellation button. Never expose vault content.
@MainActor
final class MobileItemActivity {
    private let id = (Bundle.main.bundleIdentifier ?? "us.myong.vaultpass") + ".items." + UUID().uuidString
    private var liveID: String?
    private var task: BGContinuedProcessingTask?
    private var updateTask: Task<Void, Never>?

    private func content(_ work: ItemWork) -> ActivityContent<QueueAttributes.ContentState> {
        ActivityContent(state: .init(count: work.completed, paused: work.paused, stopping: !work.running),
                        staleDate: Date().addingTimeInterval(120))
    }
    private weak var work: ItemWork?

    static func start(_ work: ItemWork) {
        let activity = MobileItemActivity()
        activity.work = work
        activity.submit(work)
    }

    private func submit(_ work: ItemWork) {
        let scheduler = BGTaskScheduler.shared
        guard scheduler.register(forTaskWithIdentifier: id, using: .main, launchHandler: { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let work = self.work, work.running,
                      let continued = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.task = continued
                work.activeInBackground = true
                continued.expirationHandler = { [weak work] in
                    Task { @MainActor in work?.cancel() }
                }
                continued.progress.totalUnitCount = Int64(work.total)
                self.update(work.completed)
            }
        }) else {
            work.foregroundOnly = true
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: "Updating vault",
                                                       subtitle: "0 / \(work.total)")
        request.strategy = .fail
        do {
            try scheduler.submit(request)
            liveID = try? Activity.request(attributes: QueueAttributes(token: id, total: work.total),
                                         content: content(work), pushType: nil).id
            QueueCommand.handle = { [weak self] token, command in
                guard let self, token == self.id, let work = self.work else { return }
                switch command {
                case "pause": work.setPaused(true)
                case "resume": work.setPaused(false)
                case "stop": work.stop()
                default: break
                }
            }
            work.onState = { [weak self, weak work] in
                if let work { self?.update(work.completed) }
            }
            work.onAdvance = { [weak self] in self?.update($0) }
            work.onFinish = { [self] success in
                QueueCommand.handle = nil
                let previous = updateTask
                previous?.cancel()
                updateTask = nil
                if let liveID {
                    self.liveID = nil
                    Task {
                        await previous?.value
                        await Self.send(liveID)
                    }
                }
                if let task {
                    task.expirationHandler = nil
                    task.setTaskCompleted(success: success)
                    self.task = nil
                } else {
                    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
                }
            }
        } catch {
            work.foregroundOnly = true
        }
    }

    @concurrent nonisolated static func send(_ id: String, _ value: ActivityContent<QueueAttributes.ContentState>? = nil) async {
        guard let live = Activity<QueueAttributes>.activities.first(where: { $0.id == id }) else { return }
        if let value { await live.update(value) }
        else { await live.end(nil, dismissalPolicy: .immediate) }
    }

    private func update(_ count: Int) {
        guard let work else { return }
        if let liveID {
            let next = content(work)
            let previous = updateTask
            previous?.cancel()
            updateTask = Task {
                await previous?.value
                guard !Task.isCancelled else { return }
                await Self.send(liveID, next)
            }
        }
        guard let task else { return }
        task.progress.completedUnitCount = Int64(count)
        task.updateTitle(work.paused ? "Paused" : "Updating vault", subtitle: "\(count) / \(work.total)")
    }
}

/// One owner per explicit button press. Continued processing already provides a
/// cancellable system Live Activity. Only use our own presentation on refusal.
@MainActor
private final class ManualSyncSession {
    private typealias Phase = ManualSyncAttributes.ContentState
    private static let id = (Bundle.main.bundleIdentifier ?? "us.myong.vaultpass") + ".manualsync.vault"
    private static weak var current: ManualSyncSession?
    private var dismissal: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.vaultpass", category: "ManualSync")
    private var phase = Phase.downloading
    private var continued: BGContinuedProcessingTask?
    private var fallbackID: String?
    private var grace = UIBackgroundTaskIdentifier.invalid
    private var submitted = false
    private var finished = false
    private var operation: Task<SyncResult, Error>?
    private var update: Task<Void, Never>?

    func run(_ useCase: SyncUseCaseImpl) async throws -> SyncResult {
        try Task.checkCancellation()
        let work = Task { [weak self] in
            try Task.checkCancellation()
            return try await useCase.execute { [weak self] message in
                // Convert to a closed set before crossing into presentation.
                let step: Phase
                if message == "Updating vault…" { step = .saving }
                else if message.hasPrefix("Decrypting ") { step = .processing }
                else { return }
                Task { @MainActor [weak self] in self?.advance(step) }
            }
        }
        operation = work
        start()
        return try await withTaskCancellationHandler {
            do {
                let result = try await work.value
                try Task.checkCancellation()
                guard !finished else { throw CancellationError() }
                finish(result.accessMode == .online)
                await dismissal?.value
                return result
            } catch {
                let interrupted = finished || Task.isCancelled || work.isCancelled
                finish(false)
                await dismissal?.value
                if interrupted { throw CancellationError() }
                throw error
            }
        } onCancel: {
            // Keep the grant through cancellation cleanup. An OS expiration
            // still completes immediately via its own handler.
            work.cancel()
        }
    }

    // Registration lives for the process. Reuse the single manual-sync slot.
    private static let registered = registerHandler()

    private static func registerHandler() -> Bool {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: id, using: .main
        ) { task in
            MainActor.assumeIsolated {
                guard let session = current, session.submitted, !session.finished,
                      session.continued == nil, let job = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                session.continued = job
                job.expirationHandler = { [weak session] in
                    Task { @MainActor in session?.finish(false) }
                }
                job.progress.totalUnitCount = 3
                session.publish()
                session.endGrace()
            }
        }
    }

    private func start() {
        grace = UIApplication.shared.beginBackgroundTask(withName: "Vault sync") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.grace != .invalid else { return }
                self.finish(false)
                self.endGrace()
            }
        }
        if Self.current == nil, Self.registered {
            let request = BGContinuedProcessingTaskRequest(identifier: Self.id, title: phase.title, subtitle: phase.subtitle)
            request.strategy = .fail
            do {
                Self.current = self
                submitted = true
                try BGTaskScheduler.shared.submit(request)
                return
            } catch {
                submitted = false
                Self.current = nil
                logger.info("Continued processing unavailable, using limited background time")
            }
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        do {
            fallbackID = try Activity.request(attributes: ManualSyncAttributes(), content: content, pushType: nil).id
        } catch { logger.info("Manual sync Live Activity unavailable") }
    }

    private var content: ActivityContent<Phase> {
        ActivityContent(state: phase, staleDate: Date().addingTimeInterval(300))
    }

    private func advance(_ next: Phase) {
        guard !finished, next.rawValue > phase.rawValue else { return }
        phase = next
        publish()
    }

    @concurrent nonisolated static func send(_ id: String, _ value: ActivityContent<ManualSyncAttributes.ContentState>? = nil) async {
        guard let live = Activity<ManualSyncAttributes>.activities.first(where: { $0.id == id }) else { return }
        if let value { await live.update(value) }
        else { await live.end(nil, dismissalPolicy: .immediate) }
    }

    private func publish() {
        continued?.progress.completedUnitCount = Int64(phase.rawValue - 1)
        continued?.updateTitle(phase.title, subtitle: phase.subtitle)
        if let fallbackID {
            update = Task { [update, content] in
                await update?.value
                guard !Task.isCancelled else { return }
                await Self.send(fallbackID, content)
            }
        }
    }

    private func finish(_ success: Bool) {
        guard !finished else { return }
        finished = true
        if !success { operation?.cancel() }
        operation = nil
        if let continued {
            continued.expirationHandler = nil
            if success { continued.progress.completedUnitCount = 3 }
            continued.setTaskCompleted(success: success)
            self.continued = nil
        } else if submitted {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.id)
        }
        if Self.current === self { Self.current = nil }
        if let fallbackID {
            update?.cancel()
            dismissal = Task { [self] in
                await Self.send(fallbackID)
                endGrace()
            }
        } else { endGrace() }
    }

    private func endGrace() {
        if grace != .invalid {
            UIApplication.shared.endBackgroundTask(grace)
            grace = .invalid
        }
    }
}
