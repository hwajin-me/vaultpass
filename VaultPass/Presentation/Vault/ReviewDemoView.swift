import SwiftUI

extension EnvironmentValues {
    @Entry var isReviewDemo = false
}

private enum DemoRoute: Hashable {
    case security
    case item(String)
}

/// A fresh session per presentation. Never authenticates or replaces the signed-out root.
struct ReviewDemoView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = ReviewDemoStore()
    @State private var query = ""
    @State private var searching = false
    @State private var path: [DemoRoute] = []
    @State private var editor: ItemEditViewModel?
    @State private var confirmingReset = false
    @State private var favoritesOnly = false

    @State private var newestID: String?

    private struct SearchRequest: Equatable {
        let revision: Int
        let text: String
        let favorites: Bool
        var active: Bool { favorites || !text.isEmpty }
    }

    @State private var completed: SearchRequest?
    @State private var hits: [VaultItem] = []

    private var request: SearchRequest {
        SearchRequest(revision: store.revision, text: query.trimmingCharacters(in: .whitespacesAndNewlines),
                      favorites: favoritesOnly)
    }

    private var results: [VaultItem] {
        if request.active {
            // Keep row geometry stable during typing, never across a filter or vault change.
            guard let completed, completed.revision == request.revision,
                  completed.favorites == request.favorites, completed.text.isEmpty == request.text.isEmpty
            else { return [] }
            return hits
        }
        var rows = store.items
        if let newestID, let i = rows.firstIndex(where: { $0.id == newestID }) {
            let row = rows.remove(at: i)
            rows.insert(row, at: 0)
        }
        return rows
    }

    private func clearFilters() {
        hits = []
        completed = nil
        query = ""
        searching = false
        favoritesOnly = false
        newestID = nil
    }

    private var vaultPicker: some View {
        Menu {
            Section("Vaultwarden · Simulated logins") {
                ForEach(ReviewDemoStore.Account.allCases, id: \.self) { target in
                    Button {
                        clearFilters()
                        store.login(target)
                    } label: {
                        Label(target.rawValue, systemImage: target == store.account ? "checkmark" :
                              (store.signedIn.contains(target) ? "person.circle" : "person.badge.plus"))
                    }
                    .accessibilityIdentifier("demo.account." + target.rawValue)
                }
                if store.signedIn.count > 1 {
                    Button("Sign Out of This Demo Account") { clearFilters(); store.signOut() }
                }
            }
            Section("Vaults & Collections") {
                ForEach(store.scopes, id: \.self) { scope in
                    Button {
                        clearFilters()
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
                    clearFilters()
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
        NavigationStack(path: $path) {
            let rows = results
            let pending = request.active && completed != request
            List {
                if !searching || request.text.isEmpty {
                    vaultPicker
                }
                Section {
                    if !searching || request.text.isEmpty {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Sample data only").font(.headline)
                                Text("Try editing a login or viewing a verification code. Changes disappear when you exit. Do not enter real passwords.")
                                    .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        } icon: { Image(systemName: "lock.shield").foregroundStyle(.tint) }
                        Button { path.append(.security) } label: {
                            Label("Security Check", systemImage: "checkmark.shield").detailActionTarget()
                        }
                    }
                    Toggle(isOn: $favoritesOnly) { Label("Favorites Only", systemImage: "star") }
                }
                Section {
                    if store.loadingSamples {
                        ProgressView("Preparing 100,000 samples…")
                    } else if store.scope == .bulk && store.items.isEmpty {
                        ProgressView("Preparing 10,000 samples…")
                    } else if !pending && rows.isEmpty {
                        ContentUnavailableView("No Items", systemImage: "magnifyingglass")
                    }
                    ForEach(rows, id: \.id) { item in
                        NavigationLink(value: DemoRoute.item(item.id)) {
                            HStack {
                                Label {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name).font(.headline)
                                        Text(item.demoKind.displayName).font(.caption).foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName: item.demoKind.sfSymbol).foregroundStyle(.tint)
                                }
                                Spacer()
                                if item.isFavorite {
                                    Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("Favorite")
                                }
                            }
                        }
                        .accessibilityIdentifier("demo.item." + item.name)
                    }
                    .disabled(pending)
                    .accessibilityHidden(pending)
                } header: {
                    if pending && store.indexing.totalUnitCount >= 8192 && !store.indexing.isFinished {
                        ProgressView(store.indexing)
                            .progressViewStyle(.linear)
                            .accessibilityLabel("Preparing search")
                    } else if pending {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Searching…")
                        }
                    } else {
                        Text("Items · \(rows.count)")
                    }
                }
            }
            .task(id: store.selectionRevision) {
                await store.loadLargeVault()
                if store.hundredThousandQA && !Task.isCancelled {
                    _ = await store.prepareSearch()
                }
            }
            .task(id: request) {
                let key = request
                guard key.active else { hits = []; completed = nil; return }
                if !key.text.isEmpty {
                    do { try await Task.sleep(for: .milliseconds(85)) } catch { return }
                }
                let matches = await store.search(key.text, favorites: key.favorites)
                guard !Task.isCancelled, request == key else { return }
                hits = matches
                completed = key
            }
            .searchable(text: $query, isPresented: $searching, prompt: "Search demo vault")
            .searchPresentationToolbarBehavior(.avoidHidingContent)
            .onChange(of: path) { _, routes in
                if !routes.isEmpty { searching = false }
            }
            .navigationTitle("Demo Vault")
            .navigationDestination(for: DemoRoute.self) { route in
                switch route {
                case .security: ReviewDemoSecurity(store: store)
                case .item(let id):
                    if let item = store.items.first(where: { $0.id == id }) {
                        ReviewDemoDetail(item: item, writable: store.writable, favorite: { store.toggleFavorite(id) }, edit: {
                            editor = ItemEditViewModel(item: item, useCase: DemoWriter(store: store))
                        }, remove: {
                            path.removeAll()
                            store.remove(id)
                        })
                        .id(id)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Exit Demo") { dismiss() }.accessibilityIdentifier("demo.exit")
                }
                ToolbarItem(placement: .automatic) {
                    VaultSearchFilterMenu(query: $query)
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        ForEach([ItemType.login, .card, .identity, .secureNote]) { type in
                            Button(type.displayName, systemImage: type.sfSymbol) {
                                let model = ItemEditViewModel(type: type, useCase: DemoWriter(store: store))
                                model.onSaveSuccess = { item in
                                    newestID = item.id
                                    query = ""
                                    favoritesOnly = false
                                }
                                editor = model
                            }
                        }
                    } label: { Label("New Item", systemImage: "plus") }
                    .accessibilityIdentifier("demo.create")
                    .disabled(!store.writable)
                }
            }
        }
        .onDisappear { store.cancelPreparation() }
        .sheet(isPresented: Binding(get: { editor != nil }, set: { if !$0 { editor = nil } })) {
            if let editor {
                NavigationStack {
                    ItemEditView(viewModel: editor, isPresented: Binding(get: { self.editor != nil },
                                                                         set: { if !$0 { self.editor = nil } }))
                }
            }
        }
        .environment(\.isReviewDemo, true)
        .environment(\.usernameGeneration, nil)
        .environment(\.loginLinkOpener, nil)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .confirmationDialog("Restore the sample items and discard demo changes?", isPresented: $confirmingReset) {
            Button("Reset Demo", role: .destructive) {
                clearFilters()
                store.reset()
            }
        }
        #if os(macOS)
        .frame(minWidth: 540, idealWidth: 620, minHeight: 520, idealHeight: 680)
        #endif
    }
}

private struct DemoWriter: CreateVaultItemUseCase, EditVaultItemUseCase {
    let store: ReviewDemoStore
    func execute(draft: DraftVaultItem) async throws -> VaultItem { try store.save(draft) }
}

private extension VaultItem {
    var demoKind: ItemType {
        switch content {
        case .login: .login
        case .identity: .identity
        case .card: .card
        case .secureNote: .secureNote
        case .sshKey: .sshKey
        }
    }
}

private struct ReviewDemoSecurity: View {
    @ObservedObject var store: ReviewDemoStore
    @State private var report: SecurityReport?
    @State private var names: [String: String] = [:]
    @State private var failed = false
    var body: some View {
        List {
            if let report {
                ForEach(SecurityIssueKind.allCases, id: \.self) { kind in
                    let issues = report.issues.filter { $0.kind == kind }
                    if !issues.isEmpty {
                        Section(kind.title) {
                            ForEach(issues) { issue in
                                if let name = names[issue.itemID] {
                                    NavigationLink(name, value: DemoRoute.item(issue.itemID))
                                }
                            }
                        }
                    }
                }
                if report.issues.isEmpty { Text("No findings in the demo vault.") }
            } else if failed { Text("Could not analyze the demo items.") }
            else { ProgressView("Checking items…") }
        }
        .task(id: store.revision) {
            let rows = store.items
            failed = false
            report = nil
            let result = await Task.detached(priority: .userInitiated) {
                try? SecurityCheckAnalyzer.analyze(rows, collections: [], now: .now, configuration: .init())
            }.value
            guard !Task.isCancelled else { return }
            names = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.name) })
            report = result
            failed = result == nil
        }
        .navigationTitle("Security Check")
    }
}

private struct ReviewDemoDetail: View {
    let item: VaultItem
    let writable: Bool
    let favorite: () -> Void
    let edit: () -> Void
    let remove: () -> Void
    @State private var confirming = false
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                Label("Demo Vault", systemImage: "lock.shield").foregroundStyle(.secondary)
                if writable { Button(item.isFavorite ? "Remove from Favorites" : "Add to Favorites", action: favorite) } else { Text("Read only") }
            }
            switch item.content {
            case .login(let login):
                LoginDetailView(item: item, login: login, onCopy: copy, makeCodesViewModel: {
                    TOTPCodesViewModel(generate: GenerateTOTPCodeUseCaseImpl(crypto: VaultPassCryptoServiceImpl()))
                })
            case .card(let card): CardDetailView(item: item, card: card, onCopy: copy)
            case .identity(let identity): IdentityDetailView(item: item, identity: identity, onCopy: copy)
            case .secureNote(let note): SecureNoteDetailView(item: item, secureNote: note, onCopy: copy)
            case .sshKey: EmptyView()
            }
            if writable { Button("Delete Demo Item", role: .destructive) { confirming = true } }
        }
        .formStyle(.grouped)
        .navigationTitle(item.name)
        .toolbar { if writable { Button("Edit", action: edit).accessibilityIdentifier("demo.edit") } }
        .confirmationDialog("Delete this demo item?", isPresented: $confirming) {
            Button("Delete", role: .destructive, action: remove)
        }
        .overlay(alignment: .bottom) {
            if copied {
                Text("Copied").padding().background(.regularMaterial, in: Capsule())
                    .task { try? await Task.sleep(for: .seconds(1)); copied = false }
            }
        }
    }

    private func copy(_ value: String) {
        #if os(iOS)
        UIPasteboard.general.setItems([["public.utf8-plain-text": value]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(30)])
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #endif
        copied = true
    }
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
