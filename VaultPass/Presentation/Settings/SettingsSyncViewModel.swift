import Combine
import Security
import SwiftUI

@MainActor
final class SettingsSyncViewModel: ObservableObject {
    @Published private(set) var settings: NonSecretSettings {
        didSet { if settings != oldValue { applyInterfaceAppearance() } }
    }
    @Published private(set) var isEnabled: Bool
    @Published private(set) var errorMessage: String?
    /// iCloud's own failure; `errorMessage` also holds what is wrong with a server being typed.
    @Published private(set) var syncError: String?
    /// The server another device saved to iCloud while this one uses a different one; nil once
    /// the user chose to keep this device's server (`keepOwnServer`).
    @Published private(set) var serverConflict: String?
    private let defaults: UserDefaults
    private static let ignoredServerKey = "settingsSync.ignoredRemoteServer"

    func keepOwnServer() {
        guard let pendingServer else { return }
        // Server addresses only, as already stored with the settings.
        defaults.set(Self.endpoints(pendingServer), forKey: Self.ignoredServerKey)
        updateServerConflict()
    }

    private func updateServerConflict() {
        guard let pendingServer, defaults.stringArray(forKey: Self.ignoredServerKey) != Self.endpoints(pendingServer) else {
            serverConflict = nil
            return
        }
        serverConflict = URL(string: pendingServer.serverURL)?.host() ?? pendingServer.serverURL
    }
    @Published private(set) var securityNotice: String?
    @Published private(set) var pendingServer: AppSettings? { didSet { updateServerConflict() } }
    func dismissSecurityNotice() { securityNotice = nil; pendingServer = nil }

    var canApplyServer: () -> Bool = { false }
    var writeActiveServer: ((AppSettings) async throws -> Void)?
    private var localUpdate = false
    private let repository: any SettingsSyncRepository
    let history: (any ActivityHistoryRepository)?
    @Published private(set) var historyEnabled: Bool
    @Published private(set) var historyError: String?
    @Published private(set) var historyReady = false

    func setHistoryEnabled(_ value: Bool) {
        history?.setEnabled(value)
        historyEnabled = history?.enabled ?? false
    }
    var onSettingsChanged: ((NonSecretSettings) -> Void)?

    /// Inspect this executable, without reading account or Keychain contents.
    var syncAvailable: Bool {
        #if os(macOS)
        var code: SecCode?
        var info: CFDictionary?
        var staticCode: SecStaticCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any],
              let entitlements = values[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let identifier = entitlements["com.apple.developer.ubiquity-kvstore-identifier"] as? String
        else { return false }
        return !identifier.isEmpty
        #else
        // iOS has no SecCode API. A build without the entitlement fails `synchronize()`, which
        // the repository reports as `.unavailable`.
        return true
        #endif
    }

    var colorScheme: ColorScheme? {
        switch settings.appearance {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    init(repository: any SettingsSyncRepository, defaults: UserDefaults = AppDefaults.store,
         history: (any ActivityHistoryRepository)? = nil) {
        self.history = history
        historyEnabled = history?.enabled ?? false
        self.repository = repository
        self.defaults = defaults
        settings = repository.settings
        isEnabled = repository.isEnabled
        errorMessage = repository.error?.localizedDescription
        syncError = errorMessage
        ItemArrangement.shared.update(from: settings)
        ItemArrangement.shared.connect { [weak self] change in self?.edit(change) }
        if let sync = repository as? SettingsSyncRepositoryImpl {
            securityNotice = sync.securityNotice
            let incoming = settings
            var local = incoming
            copyServer(from: sync.approvedServer, to: &local)
            if isEnabled, !incoming.serverURL.isEmpty, Self.endpoints(incoming) != Self.endpoints(local) {
                pendingServer = incoming
            }
            settings = local
        }
        updateServerConflict()
        applyInterfaceAppearance()
        history?.onReady = { [weak self] ready in self?.historyReady = ready }
        history?.onError = { [weak self] error in self?.historyError = error }
        repository.onChange = { [weak self] in self?.refresh() }
        repository.onRemoteChange = { [weak self] in self?.refresh(remote: true) }
    }

    private static func endpoints(_ settings: AppSettings) -> [String] {
        [settings.serverURL, settings.apiURL, settings.identityURL, settings.iconsURL]
    }

    private func copyServer(from source: AppSettings, to target: inout AppSettings) {
        target.serverURL = source.serverURL
        target.apiURL = source.apiURL
        target.identityURL = source.identityURL
        target.iconsURL = source.iconsURL
        target.accountEmail = source.accountEmail
    }

    func mirrorActiveServer(_ active: AppSettings) {
        let proposal = pendingServer
        var next = settings
        copyServer(from: active, to: &next)
        settings = next
        // Mirror the active environment without turning a local update into a remote proposal.
        update(next)
        if isEnabled, let proposal, !proposal.serverURL.isEmpty,
           [proposal.serverURL, proposal.apiURL, proposal.identityURL, proposal.iconsURL] !=
           [active.serverURL, active.apiURL, active.identityURL, active.iconsURL] {
            pendingServer = proposal
        }
    }

    // MARK: Appearance

    /// The last choices given to the extensions, so unrelated edits do not rewrite them.
    private var publishedAppearance: (InterfaceAppearance.Values, String)?

    /// Settings > Appearance takes effect in every window at once, and in the AutoFill
    /// provider and Safari popover the next time they open.
    private func applyInterfaceAppearance() {
        let values = InterfaceAppearance.Values(settings: settings)
        InterfaceAppearance.shared.update(values)
        let scheme = settings.appearance.rawValue
        if let published = publishedAppearance, published.0 == values, published.1 == scheme { return }
        publishedAppearance = (values, scheme)
        InterfaceAppearance.publish(values, colorScheme: scheme)
    }

    /// View > Increase Size / Decrease Size; nil steps are ignored at the ends.
    func stepInterfaceSize(larger: Bool) {
        let current = InterfaceSize(rawValue: settings.interfaceSize) ?? .standard
        guard let next = larger ? current.larger : current.smaller else { return }
        edit { $0.interfaceSize = next.rawValue }
    }

    /// View > Actual Size.
    func resetInterfaceSize() {
        guard settings.interfaceSize != InterfaceSize.standard.rawValue else { return }
        edit { $0.interfaceSize = InterfaceSize.standard.rawValue }
    }

    func edit(_ change: (inout NonSecretSettings) -> Void) {
        var next = settings
        change(&next)
        update(next)
    }

    func setEnabled(_ enabled: Bool) { repository.setEnabled(enabled); refresh() }

    /// Setter of the MenuBarExtra `isInserted` binding: macOS reports the icon removed
    /// (⌘-drag) or restored. Writes only a real change, so re-rendering cannot loop.
    func menuBarIconInsertionChanged(_ inserted: Bool) {
        guard let next = AppVisibilityPolicy.menuBarIconInsertionChanged(inserted, settings: settings) else { return }
        update(next)
    }

    func update(_ settings: NonSecretSettings) { _ = persist(settings) }

    private func persist(_ settings: NonSecretSettings) -> Bool {
        localUpdate = true
        defer { localUpdate = false }
        do {
            var published = settings
            if let pendingServer { copyServer(from: pendingServer, to: &published) }
            try repository.update(published)
            (repository as? SettingsSyncRepositoryImpl)?.rememberApprovedServer(settings)
            self.settings = settings
            refresh()
            return true
        } catch {
            errorMessage = error.localizedDescription
            AccessibilityNotification.Announcement(error.localizedDescription).post()
            return false
        }
    }

    @discardableResult
    func save(_ draft: AppSettings) async -> Bool {
        var next = draft
        do {
            if canApplyServer() {
                try next.validate()
                try await writeActiveServer?(next)
            } else {
                copyServer(from: settings, to: &next)
            }
            return persist(next)
        } catch {
            errorMessage = error.localizedDescription
            AccessibilityNotification.Announcement(error.localizedDescription).post()
            return false
        }
    }

    func applyRemoteServer() async {
        guard isEnabled, canApplyServer(), let pendingServer else { return }
        do {
            try await writeActiveServer?(pendingServer)
            self.pendingServer = nil
            var next = settings
            copyServer(from: pendingServer, to: &next)
            update(next)
        } catch {
            errorMessage = error.localizedDescription
            AccessibilityNotification.Announcement(error.localizedDescription).post()
        }
    }
    private func refresh(remote: Bool = false) {
        var next = repository.settings
        if !repository.isEnabled { pendingServer = nil }
        if !localUpdate || pendingServer != nil {
            if remote && repository.isEnabled {
                pendingServer = !next.serverURL.isEmpty && Self.endpoints(next) != Self.endpoints(settings) ? next : nil
            }
            copyServer(from: settings, to: &next)
        }
        settings = next
        securityNotice = (repository as? SettingsSyncRepositoryImpl)?.securityNotice
        isEnabled = repository.isEnabled
        errorMessage = repository.error?.localizedDescription
        syncError = errorMessage
        if let errorMessage { AccessibilityNotification.Announcement(errorMessage).post() }
        #if os(macOS)
        AppVisibilityController.apply(settings)
        #endif
        ItemArrangement.shared.update(from: settings)
        onSettingsChanged?(settings)
    }
}

struct SettingsSyncSection: View {
    @AppStorage("shareItemProgress", store: AppDefaults.store) private var shareProgress = false
    @ObservedObject var viewModel: SettingsSyncViewModel
    /// Server fields are validated as a whole, so they are edited in a draft and saved
    /// on Return or with the Save button; every other control applies immediately.
    @State private var serverDraft = NonSecretSettings()
    @State private var serverEdited = false
    @State private var savingServer = false
    @State private var confirmHistoryClear = false

    private func text(_ path: WritableKeyPath<NonSecretSettings, String>) -> Binding<String> {
        Binding(get: { serverDraft[keyPath: path] }, set: { serverDraft[keyPath: path] = $0; serverEdited = true })
    }

    private func saveServer() {
        guard serverEdited, !savingServer else { return }
        var draft = viewModel.settings
        let paths: [WritableKeyPath<NonSecretSettings, String>] = [\.serverURL, \.accountEmail, \.apiURL, \.identityURL, \.iconsURL]
        for path in paths {
            draft[keyPath: path] = serverDraft[keyPath: path].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        savingServer = true
        Task {
            defer { savingServer = false }
            if await viewModel.save(draft) {
                serverDraft = viewModel.settings
                serverEdited = false
            }
        }
    }

    private var serverSummary: some View {
        let settings = viewModel.settings
        let services = [("API", settings.apiURL), ("Identity", settings.identityURL), ("Icons", settings.iconsURL)]
        let overrides = services.filter { !$0.1.isEmpty }
        return VStack(alignment: .leading, spacing: Spacing.small) {
            Label(settings.accountEmail.isEmpty ? "Account" : settings.accountEmail, systemImage: "person.crop.circle")
                .font(.headline)
            Label(settings.serverURL.isEmpty ? "Default server" : settings.serverURL, systemImage: "server.rack")
                .foregroundStyle(.secondary)
            Divider()
            if overrides.isEmpty {
                Label("API, Identity and Icons use server defaults", systemImage: "network")
            } else {
                ForEach(overrides, id: \.0) { service, url in
                    LabeledContent(service, value: url)
                }
            }
            Label("Sign out to change server settings.", systemImage: "lock")
                .font(Typography.utility)
                .foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Spacing.small)
    }

    var body: some View {
        Section {
            Toggle("Sync non-secret settings between devices", isOn: Binding(
                get: { viewModel.isEnabled }, set: { viewModel.setEnabled($0) }
            ))
            .accessibilityValue(viewModel.isEnabled ? "On" : "Off")
            .disabled(!viewModel.syncAvailable)
        } header: {
            Text("iCloud Settings")
        } footer: {
            Text((viewModel.syncAvailable ? "" : "iCloud sync is unavailable in this build. ")
                 + "Includes appearance, server addresses and account email. Passwords, keys, tokens and vault items are excluded.")
        }
        Section {
            Toggle("Share item progress with my devices", isOn: $shareProgress)
        } footer: {
            Text("Uses Bonjour on the local network and, when sync is enabled, iCloud. Encrypted progress and item identifiers expire after one minute. Enable on each device.")
        }
        Section {
            if let notice = viewModel.securityNotice {
                InlineNotice(message: notice, isError: false)
            }
            if viewModel.pendingServer != nil {
                InlineNotice(message: "Server settings changed on another device.", isError: false)
                Button("Apply Server Settings") { Task { await viewModel.applyRemoteServer() } }
                    .modifier(FloatingActionStyle(prominent: true))
                    .disabled(!viewModel.canApplyServer())
                Text("Sign out before applying a different server environment.").font(Typography.utility)
            }
            DisclosureGroup("Server and account") {
                if viewModel.canApplyServer() {
                    Group {
                        TextField("Server URL", text: text(\.serverURL))
                        TextField("Account email", text: text(\.accountEmail))
                        TextField("API URL override", text: text(\.apiURL))
                        TextField("Identity URL override", text: text(\.identityURL))
                        TextField("Icons URL override", text: text(\.iconsURL))
                    }
                    .disabled(savingServer)
                    .onSubmit(saveServer)
                    Button(savingServer ? "Saving…" : "Save Server Settings", action: saveServer)
                        .modifier(FloatingActionStyle(prominent: true))
                        .disabled(!serverEdited || savingServer)
                } else {
                    serverSummary
                }
            }
            if let error = viewModel.errorMessage {
                InlineNotice(message: error, isError: true)
            }
        }
        .onAppear { serverDraft = viewModel.settings; serverEdited = false }
        // Keep the draft current (another Mac, sign-in) unless the user is editing it.
        .onChange(of: viewModel.settings) { _, settings in if !serverEdited { serverDraft = settings } }
        if let history = viewModel.history {
            Section {
                Toggle("Sync encrypted activity history", isOn: Binding(
                    get: { viewModel.historyEnabled }, set: { viewModel.setHistoryEnabled($0) }
                ))
                .disabled(!viewModel.syncAvailable && !viewModel.historyEnabled)
                if viewModel.historyEnabled {
                    if !viewModel.historyReady && viewModel.historyError == nil {
                        Text("Unlock your vault to manage synced history.").font(Typography.utility)
                    }
                    Button("Clear Synced Activity History…", role: .destructive) { confirmHistoryClear = true }
                        .disabled(!viewModel.historyReady)
                        .confirmationDialog("Clear searches and recently viewed and used items for this vault on all synced devices?",
                                            isPresented: $confirmHistoryClear, titleVisibility: .visible) {
                            Button("Clear History", role: .destructive) { history.clear(HistoryList.allCases) }
                            Button("Cancel", role: .cancel) {}
                        }
                }
                if let error = viewModel.historyError { InlineNotice(message: error, isError: true) }
            } header: {
                Text("Activity History")
            } footer: {
                Text("Keeps your last 200 searches and your recently viewed and used items for this vault, encrypted, and syncs them across your devices through iCloud. Searches in hidden fields are excluded."
                     + (viewModel.historyEnabled ? " Turning this off keeps your existing history in iCloud." : ""))
            }
        }
    }
}

struct SettingsChangeNotice: View {
    @ObservedObject var viewModel: SettingsSyncViewModel
    var body: some View {
        if viewModel.securityNotice != nil || viewModel.pendingServer != nil {
        VStack {
            if let notice = viewModel.securityNotice {
                InlineNotice(message: notice, isError: false)
            }
            if viewModel.pendingServer != nil {
                HStack {
                    InlineNotice(message: "Server settings changed on another device.", isError: false)
                    Button("Apply") { Task { await viewModel.applyRemoteServer() } }
                        .modifier(FloatingActionStyle(prominent: true))
                        .disabled(!viewModel.canApplyServer())
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button("Dismiss") { viewModel.dismissSecurityNotice() }
                .modifier(FloatingActionStyle())
        }
        .padding(Spacing.headerGap)
        .background(.regularMaterial)
        }
    }
}

extension InterfaceAppearance.Values {
    /// Unknown stored values (validated on decode) fall back to the default look.
    init(settings: AppSettings) {
        self.init(size: InterfaceSize(rawValue: settings.interfaceSize) ?? .standard,
                  density: ListDensity(rawValue: settings.listDensity) ?? .standard,
                  theme: AppTheme(rawValue: settings.theme) ?? .system)
        detailCardStyle = settings.detailCardStyle
        detailCardAccent = settings.detailCardAccent
    }

    func write(to settings: inout AppSettings) {
        settings.interfaceSize = size.rawValue
        settings.listDensity = density.rawValue
        settings.theme = theme.rawValue
        settings.detailCardStyle = detailCardStyle
        settings.detailCardAccent = detailCardAccent
    }
}

#if DEBUG
extension SettingsSyncViewModel {
    func showCanvasNotice() { securityNotice = "Security settings changed on another device." }
}

#Preview("Security notice") {
    CanvasPreview { data in
        SettingsChangeNotice(viewModel: data.container.settingsSyncViewModel)
            .onAppear { data.container.settingsSyncViewModel.showCanvasNotice() }
    }
}
#endif
