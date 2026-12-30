import SwiftUI

/// The shared Security Check, with its findings opening in this tab.
struct SecurityCheckScreen: View {
    @ObservedObject var vault: VaultBrowserViewModel
    @Environment(VaultCoordinator.self) private var coordinator

    var body: some View {
        SecurityCheckView(dependencies: coordinator.container.makeSecurityCheckDependencies(),
                          access: SecurityCheckAccess(mode: vault.accessMode), revision: vault.itemsRevision,
                          openItem: { coordinator.push(.item($0)) })
            .navigationTitle("Security Check")
            .navigationBarTitleDisplayMode(.inline)
    }
}

/// A standalone generator; the same saved options as the one in the editor.
struct GeneratorScreen: View {
    @Environment(\.randomnessProvider) private var randomness
    @Environment(\.demoPreferences) private var demoPreferences

    var body: some View {
        Group {
            if let randomness { Generator(randomness: randomness, defaults: demoPreferences ?? AppDefaults.store) } else {
                ContentUnavailableView("Generator Unavailable", systemImage: "wand.and.stars")
            }
        }
        .navigationTitle("Password Generator")
        .navigationBarTitleDisplayMode(.inline)
    }

    private struct Generator: View {
        @StateObject private var model: PasswordGeneratorViewModel
        init(randomness: any RandomnessProvider, defaults: UserDefaults) {
            _model = StateObject(wrappedValue: PasswordGeneratorViewModel(provider: randomness, defaults: defaults))
        }
        var body: some View {
            PasswordGeneratorView(viewModel: model, targetValue: .constant(nil), showsUseButton: false)
        }
    }
}

// MARK: - Sends

struct SendsScreen: View {
    @ObservedObject var vault: VaultBrowserViewModel
    @ObservedObject var list: SendListViewModel
    @Environment(VaultCoordinator.self) private var coordinator
    @State private var editing: TextSend?
    @State private var deleting: TextSend?

    private var refusal: String? { PolicyEvaluator.sendRefusal(policies: OrganizationPolicyState.shared.effective) }

    var body: some View {
        List {
            if let refusal { InlineNotice(message: refusal) }
            if let error = list.errorMessage { InlineNotice(message: error, isError: true) }
            ForEach(list.sends) { send in
                Button { editing = send } label: { SendRow(send: send) }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("Delete", systemImage: "trash") { deleting = send }.tint(.red).disabled(vault.isReadOnly)
                    }
                    .swipeActions(edge: .leading) { Button("Copy Link", systemImage: "link") { list.copyLink(send) }.tint(.blue) }
                    .contextMenu {
                        Button("Copy Link", systemImage: "link") { list.copyLink(send) }
                        ShareLink("Share Link", item: send.link)
                        Button("Edit Send…", systemImage: "pencil") { editing = send }.disabled(vault.isReadOnly)
                        Button("Delete Send…", systemImage: "trash", role: .destructive) { deleting = send }.disabled(vault.isReadOnly)
                    }
            }
            if list.unreadableCount > 0 {
                Label("\(list.unreadableCount) Send(s) could not be read. Manage them in the web vault.", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .overlay {
            if list.sends.isEmpty, list.errorMessage == nil {
                if list.isLoading { ProgressView("Loading Sends…") } else {
                    ContentUnavailableView("No Sends", systemImage: "paperplane",
                                           description: Text("Share text or a file with an encrypted link that expires."))
                }
            }
        }
        .navigationTitle("Sends")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("New Send", systemImage: "plus") { coordinator.showsCreateSend = true }
                    .disabled(refusal != nil).vaultMutationControl()
            }
        }
        .task { await list.refresh() }
        .refreshable { await list.refresh() }
        .sheet(item: $editing) { SendEditorSheet(list: list, editing: $0) }
        .alert("Delete Send?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { send in
            Button("Delete", role: .destructive) { Task { await list.delete(send) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The link to “\($0.name)” stops working.") }
    }
}

private struct SendRow: View {
    let send: TextSend

    private var details: String {
        var parts: [String] = []
        if send.kind == .file, let size = send.fileSize { parts.append(size) }
        if send.disabled { parts.append("Disabled") }
        if let expiration = send.expirationDate, expiration <= Date() { parts.append("Expired") }
        if send.remainingAccesses == 0 { parts.append("Access limit reached") }
        if send.hasPassword { parts.append("Password") }
        if parts.isEmpty, let deletion = send.deletionDate { parts.append("Deleted \(deletion.formatted(.relative(presentation: .named)))") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: MobileMetrics.rowGap) {
            SymbolTile(symbol: send.kind == .file ? "doc" : "text.alignleft", size: MobileMetrics.listIcon)
            VStack(alignment: .leading, spacing: MobileMetrics.labelGap) {
                Text(send.name).lineLimit(1)
                if !details.isEmpty { Text(details).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: MobileMetrics.touchTarget)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
#Preview("SecurityCheckScreen") {
    CanvasPreview(seed: true) { data in
        NavigationStack { SecurityCheckScreen(vault: data.vault) }
    }
}

#Preview("SendsScreen") {
    CanvasPreview(seed: true) { data in
        NavigationStack { SendsScreen(vault: data.vault, list: data.vault.sendList) }
    }
}

#Preview("Generator") {
    GeneratorScreen().environment(\.randomnessProvider, CryptographicRandomnessProvider())
}
#endif
