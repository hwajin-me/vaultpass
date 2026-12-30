import SwiftUI
import SafariServices

/// Settings > General > Safari: how the Safari popover and the page's inline menu look. The
/// values live in the App Group (`SafariDisplayPreferences`); the popover reads them each time
/// it opens, so a change shows at the next opening.
struct SafariDisplaySettingsSection: View {
    @State private var preferences = SafariDisplayPreferences.load()

    @Environment(\.scenePhase) private var scenePhase
    @State private var extensionStatus = "Checking…"
    @State private var settingsError: String?
    private let extensionID = "us.myong.vaultpass.safari"

    private func refreshExtensionState() {
        // SafariServices sometimes replies on its XPC queue despite the SDK's UI actor
        // annotation. Define the callback independently so it does not inherit that isolation.
        let receive: @Sendable (SFSafariExtensionState?, Error?) -> Void = { state, error in
            let status = error != nil ? "Status unavailable" : (state?.isEnabled == true ? "Enabled" : "Disabled")
            Task { @MainActor in extensionStatus = status }
        }
        SFSafariExtensionManager.getStateOfSafariExtension(withIdentifier: extensionID, completionHandler: receive)
    }

    private func openExtensionSettings() {
        SFSafariApplication.showPreferencesForExtension(withIdentifier: extensionID) { @Sendable error in
            let message = error == nil ? nil : "Safari settings could not be opened. Open Safari → Settings → Extensions."
            Task { @MainActor in settingsError = message }
        }
    }

    var body: some View {
        Section {
            LabeledContent("Safari Extension", value: extensionStatus)
            Button("Open Safari Extension Settings", action: openExtensionSettings)
            Button("Reinstall Safari Extension…", action: openExtensionSettings)
                .help("Safari extensions are bundled with VaultPass. Open Safari settings to disable and enable VaultPass again.")
            Text("To reinstall, disable and enable VaultPass in Safari → Settings → Extensions. If it is missing, reinstall VaultPass from the same distribution. A sandboxed app cannot install or remove Safari extensions itself.")
                .font(Typography.listSubtitle)
                .foregroundStyle(.secondary)
            if let settingsError { Text(settingsError).foregroundStyle(.secondary) }

            Toggle("Use separate appearance for Safari", isOn: Binding(
                get: { preferences.appearance != nil },
                set: { preferences.appearance = $0 ? .system : nil }
            ))
            if preferences.appearance != nil {
                Picker("Safari appearance", selection: Binding(
                    get: { preferences.appearance ?? .system },
                    set: { preferences.appearance = $0 }
                )) {
                    ForEach(SafariDisplayPreferences.Appearance.allCases) { Text($0.title).tag($0) }
                }
            }
            Picker("Text size", selection: $preferences.textSize) {
                Text("Same as VaultPass").tag(SafariDisplayPreferences.TextSize?.none)
                Divider()
                ForEach(SafariDisplayPreferences.TextSize.allCases) { Text($0.title).tag(Optional($0)) }
            }
            Picker("Item name font", selection: $preferences.fontDesign) {
                ForEach(SafariDisplayPreferences.FontDesign.allCases) { design in
                    Text(design.title).fontDesign(design.design).tag(design)
                }
            }
            Toggle("Show item icons", isOn: $preferences.showIcons)
            if preferences.showIcons {
                Picker("Icons", selection: $preferences.iconSource) {
                    ForEach(SafariDisplayPreferences.IconSource.allCases) { Text($0.title).tag($0) }
                }
                if preferences.iconSource == .favicon {
                    Picker("Without a website icon", selection: $preferences.iconFallback) {
                        ForEach(SafariDisplayPreferences.IconFallback.allCases) { Text($0.title).tag($0) }
                    }
                }
            }
        } header: {
            Text("Safari")
        } footer: {
            Text("The Safari popover and VaultPass’s menu in page fields follow VaultPass’s appearance and accent color unless you choose otherwise here. Website icons are those VaultPass already has; Safari never downloads them. Changes apply the next time the popover opens.")
        }
        .task { refreshExtensionState() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshExtensionState() }
        }
        .onChange(of: preferences) { _, next in next.save() }
    }
}

#if DEBUG
#Preview("General", traits: .fixedLayout(width: 880, height: 680)) {
    CanvasPreview { data in
        data.settings(.general)
    }
}
#endif
