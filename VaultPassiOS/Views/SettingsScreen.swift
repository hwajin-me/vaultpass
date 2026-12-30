import AuthenticationServices
import LocalAuthentication
import SwiftUI
import os

/// Settings. Choices that also exist on the Mac write the same keys, so iCloud keeps both in
/// step; Mac-only ones (Dock, menu bar, Safari) are not shown.
struct SettingsScreen: View {
    @EnvironmentObject private var push: PushDelegate
    let container: AppContainer
    @ObservedObject var settings: SettingsSyncViewModel
    @ObservedObject var vault: VaultBrowserViewModel
    @Environment(AccountSwitcherModel.self) private var accounts
    @State private var editingAccount: AccountSummary?
    @State private var signingOut: AccountSummary?
    @State private var demo = false

    var body: some View {
        Form {
            let alerts = vault.syncAlerts
            if let first = alerts.first {
                Section {
                    NavigationLink { syncPage } label: {
                        Label {
                            VStack(alignment: .leading, spacing: Spacing.none) {
                                Text(alerts.count == 1 ? first.title : "\(first.title) and \(alerts.count - 1) more")
                                    .foregroundStyle(.primary)
                                Text(first.message).font(Typography.listSubtitle).foregroundStyle(.secondary)
                            }
                        } icon: { AlertBadge() }
                    }
                    .accessibilityIdentifier("settings.syncAttention")
                }
            }
            Section {
                ForEach(accounts.accounts) { account in
                    HStack {
                        AccountRow(account: account)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(account.accessibilityDescription)
                        if account.id == accounts.activeID {
                            Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Current account")
                        } else {
                            Button("Switch") { accounts.onSwitch(account.id) }.buttonStyle(.borderless)
                                .accessibilityLabel(account.switchActionLabel)
                        }
                    }
                    .swipeActions { Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right") { signingOut = account }.tint(.red) }
                    .contextMenu {
                        Button("Edit Names…", systemImage: "pencil") { editingAccount = account }
                        Button("Sign Out…", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { signingOut = account }
                    }
                }
                ForEach(accounts.accounts) { account in
                    Button("Edit Names for \(account.displayName)…") { editingAccount = account }
                }
                Button("Add Account…", systemImage: "person.badge.plus") { accounts.onAdd() }
            } header: { Text("Accounts") } footer: {
                Text("Only one vault is unlocked at a time. Switching locks the current one.")
            }
            Section {
                link("Security", "lock", .blue) { SecuritySettings(container: container, settings: settings) }
                link("AutoFill", "keyboard", .green) { AutoFillSettings(settings: settings, refreshIndex: container.refreshAutoFillIndex) }
                link("Appearance", "paintbrush", .purple) { AppearanceSettings(settings: settings) }
                link("Generator", "wand.and.stars", .indigo) { GeneratorSettingsPane() }
                link("Custom Fields", "list.bullet.rectangle", .brown) { CustomFieldSettingsPane(viewModel: settings) }
                NavigationLink { syncPage } label: {
                    HStack {
                        CategoryLabel(title: "Sync and iCloud", symbol: "arrow.triangle.2.circlepath.icloud", tint: .teal)
                        if !alerts.isEmpty { Spacer(); AlertBadge() }
                    }
                }
            } header: { Text("Preferences") }
            Section {
                Button { container.credentialExchange.open(.importing) } label: {
                    CategoryLabel(title: "Import from Another App", symbol: "square.and.arrow.down", tint: .blue)
                }
                .accessibilityIdentifier("settings.import")
            } footer: { Text("Move passwords, passkeys and more from 1Password or Apple Passwords.") }
            Section {
                Toggle("Push Notifications", isOn: Binding(get: { push.enabled }, set: push.setEnabled))
                switch push.state {
                case .idle: EmptyView()
                case .pending: ProgressView("Registering…")
                case .denied:
                    Button("Allow Notifications in Settings") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                case .failed: Button("Registration failed. Retry") { push.refresh(prompt: true) }
                case .registered: Text("Registered with Apple").foregroundStyle(.secondary)
                }
            } footer: { Text("This device can register with Apple. No notification server is connected yet.") }
            Section {
                Label {
                    Text("Enable VaultPass in Settings → Apps → Safari → Extensions, then open VaultPass from Safari’s page menu.")
                        .font(.body)
                } icon: { Image(systemName: "puzzlepiece.extension") }
                Button("Open Settings", systemImage: "gear") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                SafariInlineMenuToggle()
            } header: { Text("Safari Extension") } footer: {
                Text("iOS does not let VaultPass check whether its Safari extension is enabled. Allow VaultPass on the websites you choose in Safari’s extension settings.")
            }
            Section {
                Button("Lock Now", systemImage: "lock") { accounts.onLock() }
                if let active = accounts.active {
                    Button("Sign Out…", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { signingOut = active }
                }
            }
            Section {
                Button("Try Demo", systemImage: "play.circle") { demo = true }
                    .accessibilityIdentifier("settings.demo")
            } footer: { Text("Opens a sample vault. Your own items are not shown or changed.") }
            Section("About") { AboutRows() }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .fullScreenCover(isPresented: $demo) { ReviewDemoView() }
        .sheet(item: $editingAccount) { account in
            AccountNamesEditor(account: account, model: accounts)
        }
        .modifier(SignOutConfirmation(account: $signingOut, signOut: accounts.onSignOut))
        .accountErrorAlert(accounts)
    }

    private var syncPage: some View {
        SyncSettings(settings: settings, vault: vault).navigationTitle("Sync and iCloud").navigationBarTitleDisplayMode(.inline)
    }

    private func link(_ title: String, _ symbol: String, _ tint: Color, @ViewBuilder destination: () -> some View) -> some View {
        let page = destination().navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        return NavigationLink { page } label: { CategoryLabel(title: title, symbol: symbol, tint: tint) }
    }
}

private struct AboutRows: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "–") (\(info?["CFBundleVersion"] as? String ?? "–"))"
    }
    var body: some View {
        LabeledContent("Version", value: version)
        Link(destination: Config.privacyPolicyURL) {
            Label("Privacy Policy", systemImage: "hand.raised")
                .font(Typography.fieldLabel)
        }
        .accessibilityLabel("Privacy Policy")
    }
}

private extension SettingsSyncViewModel {
    func binding<Value>(_ key: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(get: { self.settings[keyPath: key] }, set: { value in self.edit { $0[keyPath: key] = value } })
    }
}

// MARK: - Security

private struct SecuritySettings: View {
    let container: AppContainer
    @ObservedObject var settings: SettingsSyncViewModel
    @State private var hasBiometrics = false
    @State private var neverLocks = false
    @AppStorage(PrivacyShield.showsContentKey, store: AppDefaults.store) private var showsInAppSwitcher = false

    private var maximum: Int? { OrganizationPolicyState.shared.effective.maximumVaultTimeoutMinutes }

    private func rows(_ options: [Double], current: Double, never: Bool) -> [Double] {
        let all = options.contains(current) || current == 0 ? options : (options + [current]).sorted()
        return never ? all + [0] : all
    }

    var body: some View {
        Form {
            Section {
                if hasBiometrics {
                    BiometricUnlockToggle(authRepository: container.authRepository, settingsSync: settings)
                    Picker("Require master password", selection: settings.binding(\.reauthIntervalDays)) {
                        ForEach(AppVisibilityPolicy.reauthIntervalOptions, id: \.self) { Text(interval($0)).tag($0) }
                    }
                } else {
                    Text("Set up \(Biometry.name == "Biometrics" ? "Face ID or Touch ID" : Biometry.name) in iOS Settings to unlock with it.")
                        .foregroundStyle(.secondary)
                }
            } header: { Text("Unlock") } footer: {
                if hasBiometrics { Text("\(Biometry.name) unlocks VaultPass until this interval has passed since you last entered your master password.") }
            }
            Section {
                NeverLockToggle(authRepository: container.authRepository, isOn: $neverLocks)
                Group {
                Picker("Lock after", selection: Binding(
                    get: { PolicyEvaluator.cappedLockTimeout(settings.settings.lockTimeout, maximumMinutes: maximum) },
                    set: { value in settings.edit { $0.lockTimeout = value } })) {
                    ForEach(PolicyEvaluator.lockTimeoutOptions(AppVisibilityPolicy.lockTimeoutRows(current: settings.settings.lockTimeout),
                                                               maximumMinutes: maximum), id: \.self) {
                        Text(SettingsDurationFormatter.string(seconds: $0)).tag($0)
                    }
                }
                Toggle("Lock when the device locks", isOn: settings.binding(\.lockOnScreenLock))
                }
                .disabled(neverLocks)
            } header: { Text("Auto-Lock") } footer: {
                Text(neverLocks ? NeverLockToggle.footer : "Time without using VaultPass, also while other apps are open. Device locking is controlled separately by “Lock when the device locks”.")
            }
            Section {
                AutoFillWithoutVerificationSettings(authRepository: container.authRepository)
            } header: { Text("Fill Without Verification") } footer: {
                Text(AutoFillWithoutVerificationSettings.footer)
            }
            Section {
                Picker("Passwords and secrets", selection: settings.binding(\.revealSecretsByDefault)) {
                    Text("Hidden until tapped").tag(false)
                    Text("Always shown").tag(true)
                }
                Picker("Hide revealed secrets after", selection: settings.binding(\.revealTimeout)) {
                    ForEach(rows([10, 30, 60, 300], current: settings.settings.revealTimeout, never: true), id: \.self) {
                        Text(SettingsDurationFormatter.string(seconds: $0)).tag($0)
                    }
                }
                Toggle("Show VaultPass in the app switcher", isOn: neverLocks ? .constant(true) : $showsInAppSwitcher)
                    .disabled(neverLocks)
            } header: { Text("Passwords and Secrets") } footer: {
                Text(showsInAppSwitcher || neverLocks
                     ? (neverLocks ? "Always on while VaultPass never locks. " : "") + "The app switcher shows VaultPass as you left it, including any revealed passwords, and iOS keeps that picture on this device. Items that ask for the master password again always stay hidden until you confirm it."
                     : "The app switcher shows a cover instead of your vault. Items that ask for the master password again always stay hidden until you confirm it.")
            }
            Section {
                Toggle("Clear copied secrets", isOn: settings.binding(\.clearClipboardAutomatically))
                if settings.settings.clearClipboardAutomatically {
                    Picker("Clear after", selection: settings.binding(\.clipboardClearSeconds)) {
                        ForEach(AppVisibilityPolicy.clipboardClearRows(current: settings.settings.clipboardClearSeconds), id: \.self) {
                            Text(SettingsDurationFormatter.string(seconds: $0)).tag($0)
                        }
                    }
                }
            } header: { Text("Clipboard") } footer: {
                Text("Copied secrets stay on this device: they are never offered to your other devices through Universal Clipboard.")
            }
            HistorySettings(repository: container.itemHistory)
        }
        .task {
            hasBiometrics = LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        }
    }

    private func interval(_ days: Int) -> String {
        switch days {
        case 0: "Every unlock"
        case AppVisibilityPolicy.reauthNever: "Never"
        case 1: "After 1 day"
        default: "After \(days) days"
        }
    }
}

private struct HistorySettings: View {
    let repository: any ItemHistoryRepository
    @AppStorage("itemHistoryEnabled", store: AppDefaults.store) private var isEnabled = true
    @State private var confirms = false
    @State private var isClearing = false
    @State private var result: (text: String, isError: Bool)?
    private let logger = Logger(subsystem: "com.vaultpass", category: "ItemHistorySettings")

    var body: some View {
        Section {
            Toggle("Keep change history on this device", isOn: $isEnabled)
            Button("Clear All Change History…", role: .destructive) { confirms = true }.disabled(isClearing)
            if let result { InlineNotice(message: result.text, isError: result.isError) }
        } header: { Text("Change History") } footer: {
            Text("Earlier versions of items you edit are kept on this device only and never synced.")
        }
        .alert("Clear all change history?", isPresented: $confirms) {
            Button("Clear History", role: .destructive, action: clear)
            Button("Cancel", role: .cancel) {}
        } message: { Text("Earlier versions of every item are removed from this device. This cannot be undone.") }
    }

    private func clear() {
        isClearing = true
        Task {
            defer { isClearing = false }
            do { try await repository.clearAll(); result = ("Change history was cleared.", false) }
            catch {
                logger.error("Clearing change history failed: \(error.localizedDescription, privacy: .public)")
                result = ("Change history could not be cleared. \(error.localizedDescription)", true)
            }
        }
    }
}

// MARK: - AutoFill

private struct AutoFillSettings: View {
    @ObservedObject var settings: SettingsSyncViewModel
    let refreshIndex: () async -> Void
    @State private var isEnabled: Bool?
    @State private var failure: String?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Form {
            Section {
                LabeledContent("VaultPass AutoFill", value: isEnabled.map { $0 ? "On" : "Off" } ?? "Checking…")
                if isEnabled == false {
                    Button("Turn On AutoFill…") {
                        Task {
                            // iOS asks the person itself; a refusal leaves the state at Off.
                            isEnabled = await ASSettingsHelper.requestToTurnOnCredentialProviderExtension()
                        }
                    }
                }
                Button("Open AutoFill Settings…") {
                    Task {
                        do { try await ASSettingsHelper.openCredentialProviderAppSettings() }
                        catch { failure = "iOS Settings could not be opened. Go to Settings › General › AutoFill & Passwords." }
                    }
                }
                if let failure { InlineNotice(message: failure, isError: true) }
            } footer: {
                Text("Fills passwords, passkeys and one-time codes from VaultPass in Safari and other apps. With AutoFill on, tapping a sign-in field shows this site’s or app’s VaultPass logins above the keyboard; choose one and confirm with Face ID. The Passwords key there opens every login.")
            }
            Section {
                Picker("Order logins by", selection: settings.binding(\.loginOrder)) {
                    ForEach(LoginOrder.allCases) { Text($0.title).tag($0) }
                }
            } footer: {
                Text("Best match puts logins with a higher Login Priority first, then the closest matching subdomain, favorites and recently used logins.")
            }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            let enabled = await ASCredentialIdentityStore.shared.state().isEnabled
            if !Task.isCancelled { isEnabled = enabled }
        }
        .onChange(of: isEnabled) { previous, enabled in
            // While disabled the system ignores replacements. Populate it immediately
            // after the in-app prompt or a return from Settings.
            if previous == false, enabled == true { Task { await refreshIndex() } }
        }
    }
}

// MARK: - Appearance

private struct AppearanceSettings: View {
    @ObservedObject var settings: SettingsSyncViewModel

    private var theme: Binding<AppTheme> {
        Binding(get: { AppTheme(rawValue: settings.settings.theme) ?? .system }, set: { theme in settings.edit { $0.theme = theme.rawValue } })
    }

    private func shown(_ key: String) -> Binding<Bool> {
        Binding(get: { !settings.settings.hiddenSidebarCategories.contains(key) },
                set: { shown in settings.edit { if shown { $0.hiddenSidebarCategories.remove(key) } else { $0.hiddenSidebarCategories.insert(key) } } })
    }

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: settings.binding(\.appearance)) {
                    Text("System").tag(AppSettings.Appearance.system)
                    Text("Light").tag(AppSettings.Appearance.light)
                    Text("Dark").tag(AppSettings.Appearance.dark)
                }
                NavigationLink("Item Layout") {
                    DetailLayoutEditor(type: .login).navigationTitle("Item Layout").navigationBarTitleDisplayMode(.inline)
                }
                Picker("Item detail background", selection: settings.binding(\.detailCardStyle)) {
                    Text("System").tag("system")
                    Text("Tinted").tag("tinted")
                }
                Picker("Item detail color", selection: settings.binding(\.detailCardAccent)) {
                    Text("Blue").tag("blue")
                    Text("Purple").tag("purple")
                    Text("Teal").tag("teal")
                    Text("Orange").tag("orange")
                }
                .disabled(settings.settings.detailCardStyle != "tinted")
                Picker("Accent", selection: theme) {
                    ForEach(AppTheme.allCases) { Text($0.title).tag($0) }
                }
            } footer: { Text("Text size follows iOS Settings › Display & Brightness.") }
            Section {
                ForEach(SidebarCategoryOption.all.filter { $0.key != HiddenSidebarCategories.securityCheck }) { option in
                    Toggle(isOn: shown(option.key)) { CategoryLabel(title: option.title, symbol: option.symbol, tint: AccentStyle.text) }
                }
                Button("Show All") { settings.edit { $0.hiddenSidebarCategories = [] } }
                    .disabled(settings.settings.hiddenSidebarCategories.isEmpty)
            } header: { Text("Categories on Home") } footer: {
                Text("Hidden categories leave Home and the Mac sidebar only: their items stay in All Items and search.")
            }
        }
    }
}

// MARK: - Sync

private struct SyncSettings: View {
    @ObservedObject var settings: SettingsSyncViewModel
    /// A partly readable item opened from the problem list (Settings has no vault routes).
    @State private var openedItem: String?
    @ObservedObject var vault: VaultBrowserViewModel

    var body: some View {
        Form {
            SyncAlertsSection(vault: vault, settings: settings, openItem: { openedItem = $0.id })
            Section {
                SyncStatusView(viewModel: vault)
                Button("Sync Now") { Task { await vault.syncNow(manual: true) } }.disabled(!vault.canSync)
                Picker("Automatic sync", selection: Binding(
                    get: { VaultSyncPeriod.mobile(settings.settings.syncInterval) },
                    set: { value in settings.edit { $0.syncInterval = value } })) {
                    Text("Manual").tag(0.0)
                    Text("30 seconds").tag(30.0)
                    Text("1 minute").tag(60.0)
                    ForEach([5, 15, 30, 60], id: \.self) { Text("\($0) minutes").tag(Double($0 * 60)) }
                }
            } header: {
                Text("Vault")
            } footer: {
                Text("While unlocked, VaultPass syncs at the selected interval. iOS decides when background refresh can run.")
            }
            SettingsSyncSection(viewModel: settings)
        }
        .navigationDestination(item: $openedItem) { ItemDetailScreen(vault: vault, itemID: $0) }
    }
}

#if DEBUG
#Preview("SettingsScreen") {
    CanvasPreview(seed: true) { data in
        NavigationStack { SettingsScreen(container: data.container, settings: data.container.settingsSyncViewModel, vault: data.vault) }
    }
}
#endif
