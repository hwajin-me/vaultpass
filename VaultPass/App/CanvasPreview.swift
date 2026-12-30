#if DEBUG
import Combine
import DeveloperToolsSupport
import SwiftUI

/// A fresh graph per canvas. Keep leaf previews independent of app startup and session restore.
@MainActor
final class CanvasData: ObservableObject {
    // Match the preview window to the content so a fixed-size view never hides its toolbar.
    static var itemLayout: PreviewTrait<Preview.ViewTraits> {
        #if os(macOS)
        .fixedLayout(width: 680, height: 780)
        #else
        .defaultLayout
        #endif
    }

    static var vaultLayout: PreviewTrait<Preview.ViewTraits> {
        #if os(macOS)
        .fixedLayout(width: 1150, height: 740)
        #else
        .defaultLayout
        #endif
    }

    let container = AppContainer(isolated: true)
    lazy var root = RootViewModel(container: container, restoreSession: false)
    var vault: VaultBrowserViewModel { root.vaultBrowserVM }
    lazy var accounts = AccountSwitcherModel(namingDefaults: InMemoryDefaults())
    lazy var exchange: CredentialExchangeViewModel = {
        let model = container.credentialExchange
        model.previewServices = .init(faviconLoader: container.faviconLoader, loadMetadataIcon: { _ in nil },
            makeEditViewModel: { [container] in ItemEditViewModel(item: $0, useCase: container.editVaultItemUseCase) },
            makeCodesViewModel: { [container] in container.makeTOTPCodesViewModel() }, copy: { _ in })
        model.stageCanvasImport(items)
        return model
    }()
    lazy var unlock: UnlockViewModel = {
        let account = LockedFixture.account(for: LockedFixture.accounts[0])
        return UnlockViewModel(auth: LockedFixtureAuth(account: account), sync: LockedFixtureSync(), account: account)
    }()
    #if os(iOS)
    lazy var coordinator = VaultCoordinator(container: container, vault: vault)
    #else
    lazy var optionKeyMonitor = OptionKeyMonitor()
    #endif

    let items: [VaultItem]
    let folders = [Folder(id: "work", name: "Work")]
    init(empty: Bool) {
        items = empty ? [] : Self.samples
        accounts.update(accounts: LockedFixture.accounts, activeID: LockedFixture.accounts.first?.id, isAddingAccount: false)
    }

    static let samples = ReviewDemoStore.samples() + [
        VaultItem(id: "ssh", name: "Development", isFavorite: false, isDeleted: false,
                  creationDate: .now, revisionDate: .now, content: .sshKey(SSHKeyContent(
                    privateKey: "Sample only", publicKey: "ssh-ed25519 sample", keyFingerprint: "SHA256:sample",
                    notes: "Development server", customFields: [])))
    ]
    static let attachment = Attachment(id: "sample", fileName: "Recovery instructions.pdf",
        encryptedKey: "", size: 2048, sizeName: "2 KB", url: nil, isUploadIncomplete: false)

    func editor(_ item: VaultItem) -> ItemEditViewModel {
        let model = ItemEditViewModel(item: item, useCase: container.editVaultItemUseCase, folders: folders)
        model.metadataItems = items
        return model
    }

    func detail(_ item: VaultItem?) -> some View {
        ItemDetailView(item: item, faviconLoader: container.faviconLoader, folders: folders,
                       onCopy: { _ in }, makeEditViewModel: editor,
                       makeCodesViewModel: { self.container.makeTOTPCodesViewModel() })
    }

    func browser() -> some View {
        #if os(macOS)
        VaultBrowserView(viewModel: vault, faviconLoader: container.faviconLoader, makeEditViewModel: editor,
                         makeCreateViewModel: { type, template, _ in
                             ItemEditViewModel(type: type, template: template, useCase: self.container.createVaultItemUseCase)
                         },
                         makeCodesViewModel: { self.container.makeTOTPCodesViewModel() })
        #else
        VaultTabs(container: container, model: vault, settings: container.settingsSyncViewModel)
        #endif
    }

    #if os(macOS)
    func settings(_ pane: SettingsNavigation.Pane) -> some View {
        SettingsView(authRepository: container.authRepository, settingsSync: container.settingsSyncViewModel,
                     credentialExchange: container.credentialExchange, exchangeEnabled: true,
                     quickAccessStatus: container.quickAccessStatus, navigation: container.settingsNavigation,
                     itemHistory: container.itemHistory, vault: vault)
            .environment(container.vaultContextsSettings)
            .onAppear { self.container.settingsNavigation.pane = pane }
    }
    #endif
}

struct CanvasPreview<Content: View>: View {
    @StateObject private var data: CanvasData
    private let seed: Bool
    private let content: (CanvasData) -> Content

    init(seed: Bool = false, empty: Bool = false, @ViewBuilder content: @escaping (CanvasData) -> Content) {
        _data = StateObject(wrappedValue: CanvasData(empty: empty))
        self.seed = seed
        self.content = content
    }

    var body: some View {
        content(data)
            .environment(data.accounts)
            .environment(\.itemFaviconLoader, data.container.faviconLoader)
            .environment(\.oneTimeCodeGenerator, data.container.generateTOTPCodeUseCase)
            .environment(\.randomnessProvider, CryptographicRandomnessProvider())
            .environment(\.usernameGeneration, data.container.usernameGeneration)
            .environment(\.keyFiles, KeyFileConverter())
            #if os(iOS)
            .environment(data.coordinator)
            #else
            .environment(data.optionKeyMonitor)
            #endif
            .task {
                guard seed else { return }
                await data.container.vaultRepo.populate(items: data.items, folders: data.folders,
                    organizations: [], collections: [], syncedAt: .now)
                guard !Task.isCancelled else { return }
                data.vault.refreshItems()
                data.vault.refreshCounts()
            }
    }
}

/// Use Live mode to compare the same item in the reader and editor without launching the app.
private struct CanvasGallery: View {
    let data: CanvasData
    @State private var selection = CanvasData.samples[0].id
    @State private var editing = false

    var body: some View {
        VStack {
            HStack {
                Picker("Item", selection: $selection) {
                    ForEach(data.items) { item in Text(item.name).tag(item.id) }
                }
                Toggle("Edit", isOn: $editing)
            }
            .padding()
            Divider()
            if let item = data.items.first(where: { $0.id == selection }) {
                Group {
                    if editing {
                        ItemEditView(viewModel: data.editor(item), isPresented: $editing)
                    } else {
                        data.detail(item)
                    }
                }
                .id(item.id)
            }
        }
    }
}

#Preview("Items · Live", traits: CanvasData.itemLayout) {
    CanvasPreview { CanvasGallery(data: $0) }
}

#Preview("Korean · Dark · Large text", traits: CanvasData.itemLayout) {
    CanvasPreview { CanvasGallery(data: $0) }
        .environment(\.locale, Locale(identifier: "ko_KR"))
        .preferredColorScheme(.dark)
        .dynamicTypeSize(.accessibility1)
}

#Preview("Vault · Offline", traits: CanvasData.vaultLayout) {
    CanvasPreview(seed: true) { data in
        data.browser().onAppear {
            data.vault.isReadOnly = true
            data.vault.accessMode = .offlineReadOnly
            data.vault.syncErrorMessage = "Offline. Showing the last synced items."
        }
    }
}
#endif
