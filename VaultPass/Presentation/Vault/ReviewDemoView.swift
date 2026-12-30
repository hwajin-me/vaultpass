import Combine
import SwiftUI

extension EnvironmentValues {
    @Entry var isReviewDemo = false
    /// The item shown is not in the vault yet (import preview): nothing can be added to it.
    @Entry var isItemPreview = false
}

extension EnvironmentValues {
    @Entry var enterDemo: () -> Void = {}
}

/// One isolated repository per selection. Switching accounts discards navigation and pending edits.
@MainActor
private final class DemoSession: ObservableObject {
    let container = AppContainer(isolated: true)
    let accounts = AccountSwitcherModel(namingDefaults: InMemoryDefaults())
    let model: VaultBrowserViewModel

    init(store: ReviewDemoStore) {
        model = container.makeVaultBrowserViewModel()
        model.demoStore = store
        model.syncAction = nil
        accounts.update(accounts: ReviewDemoStore.Account.allCases.map {
            AccountSummary(id: $0.rawValue, email: $0.email, name: $0.rawValue, serverHost: $0.server)
        }, activeID: store.account.rawValue, isAddingAccount: false)
        accounts.onSwitch = { [weak store] id in
            if let account = ReviewDemoStore.Account(rawValue: id) { store?.login(account) }
        }
    }
}

private struct DemoBrowser: View {
    @ObservedObject var store: ReviewDemoStore
    @StateObject private var session: DemoSession

    init(store: ReviewDemoStore) {
        self.store = store
        _session = StateObject(wrappedValue: DemoSession(store: store))
    }

    var body: some View {
        let container = session.container
        let model = session.model
        Group {
            #if os(macOS)
            VaultBrowserView(viewModel: model, faviconLoader: container.faviconLoader,
                makeEditViewModel: { ItemEditViewModel(item: $0, useCase: DemoWriter(store: store)) },
                makeCreateViewModel: { type, template, _ in
                    ItemEditViewModel(type: type, template: template, useCase: DemoWriter(store: store))
                },
                makeCodesViewModel: { container.makeTOTPCodesViewModel() })
            #else
            VaultTabs(container: container, model: model, settings: container.settingsSyncViewModel)
            #endif
        }
        .environment(session.accounts)
        .environment(\.itemFaviconLoader, container.faviconLoader)
        .environment(\.oneTimeCodeGenerator, container.generateTOTPCodeUseCase)
        .task(id: store.revision) {
            await container.vaultRepo.populate(items: store.items, folders: [], organizations: [],
                                               collections: [], syncedAt: Date())
            guard !Task.isCancelled else { return }
            model.isReadOnly = !store.writable
            model.refreshItems()
            model.refreshCounts()
        }
    }
}

struct ReviewDemoView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = ReviewDemoStore()
    @State private var confirmingReset = false
    @State private var preferences: UserDefaults = InMemoryDefaults()
    var onExit: (() -> Void)? = nil

    private var vaultPicker: some View {
        Menu {
            Section("Vaultwarden · Simulated logins") {
                ForEach(ReviewDemoStore.Account.allCases, id: \.self) { target in
                    Button {
                        store.login(target)
                    } label: {
                        Label(target.rawValue, systemImage: target == store.account ? "checkmark" :
                              (store.signedIn.contains(target) ? "person.circle" : "person.badge.plus"))
                    }
                    .accessibilityIdentifier("demo.account." + target.rawValue)
                }
                if store.signedIn.count > 1 {
                    Button("Sign Out of This Demo Account") { store.signOut() }
                }
            }
            Section("Vaults & Collections") {
                ForEach(store.scopes, id: \.self) { scope in
                    Button {
                        store.select(scope)
                    } label: {
                        Label(store.hundredThousandQA ? "\(scope.rawValue) · 100,000 extra" :
                              (scope == .bulk ? "Large Vault · 10,000" : scope.rawValue),
                              systemImage: scope == store.scope ? "checkmark" : "folder")
                    }
                    .accessibilityIdentifier("demo.scope." + scope.rawValue)
                }
            }
            if !store.hundredThousandQA {
                Button("Enable 100,000 Samples per Vault") {
                    store.enableHundredThousandQA()
                }
                .accessibilityIdentifier("demo.enable100k")
            }
            Button("Reset Demo", role: .destructive) { confirmingReset = true }
        } label: {
            HStack {
                Image(systemName: "person.2.circle")
                VStack(alignment: .leading) {
                    Text(store.account.rawValue + " / " + store.scope.rawValue).font(.headline)
                    Text(store.account.email + " · " + store.account.server).font(.caption)
                    Text(store.writable ? "Simulated login · Can edit" : "Simulated login · Read only").font(.caption)
                }
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
            }.contentShape(Rectangle())
        }
        #if os(macOS)
        // A bordered menu button has a fixed height and cuts off the three lines.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        #endif
        .accessibilityIdentifier("demo.vaults")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                vaultPicker
                Spacer()
                Button("Exit Demo") {
                    if let onExit { onExit() } else { dismiss() }
                }.accessibilityIdentifier("demo.exit")
            }.padding(.horizontal).padding(.vertical, 8)
            Divider()
            DemoBrowser(store: store).id(store.selectionRevision)
        }
        .task(id: store.selectionRevision) { await store.loadLargeVault() }
        .onAppear { AttachmentIconService.shared.isSuspended = true }
        .onDisappear {
            store.cancelPreparation()
            AttachmentIconService.shared.isSuspended = false
        }
        .environment(\.isReviewDemo, true)
        .demoPreferences(preferences)
        .environment(\.usernameGeneration, nil)
        .environment(\.loginLinkOpener, nil)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .confirmationDialog("Restore the sample items and discard demo changes?", isPresented: $confirmingReset) {
            Button("Reset Demo", role: .destructive) { store.reset() }
        }
    }
}

struct DemoWriter: CreateVaultItemUseCase, EditVaultItemUseCase {
    let store: ReviewDemoStore
    func execute(draft: DraftVaultItem) async throws -> VaultItem { try store.save(draft) }
}

/// Native menu shared by mobile search and the sample vault.
struct VaultSearchFilterMenu: View {
    @Binding var query: String
    var concealed: Binding<Bool>?

    var body: some View {
        Menu {
            Section("Item Type") { choices(types: true) }
            Menu("Properties", systemImage: "line.3.horizontal.decrease") { choices(types: false) }
            if let concealed {
                Section {
                    Toggle("Passwords & Hidden Fields", isOn: concealed)
                        .accessibilityLabel("Also search passwords and hidden fields")
                }
            }
        } label: {
            Label("Search Filters", systemImage: concealed?.wrappedValue == true
                  ? "eye.trianglebadge.exclamationmark" : "line.3.horizontal.decrease.circle")
        }
        .accessibilityIdentifier("search.filters")
    }

    @ViewBuilder private func choices(types: Bool) -> some View {
        let tokens = Set(SearchOperators.filterParts(in: query).map { $0.lowercased() })
        ForEach(SearchOperators.fixed, id: \.token) { option in
            if option.token.hasPrefix("type:") == types,
               concealed != nil || !["type:ssh", "has:attachment", "has:passkey"].contains(option.token) {
                Button {
                    query = SearchOperators.toggling(option.token, in: query)
                } label: {
                    Label(option.title, systemImage: tokens.contains(option.token) ? "checkmark" : option.symbol)
                }
            }
        }
    }
}

#if DEBUG
#Preview("Review Demo View") {
    ReviewDemoView()
        #if os(macOS)
        .environment(OptionKeyMonitor())
        #endif
}
#endif
