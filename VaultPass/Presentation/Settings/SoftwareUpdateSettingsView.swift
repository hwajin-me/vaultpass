#if !APP_STORE
import SwiftUI

/// The Updates pane: version, manual and daily checks, and the download hand-off.
struct SoftwareUpdatePane: View {
    @ObservedObject var viewModel: SoftwareUpdateViewModel
    var settingsSync: SettingsSyncViewModel?
    @Environment(\.openURL) private var openURL

    private var isBusy: Bool {
        switch viewModel.state {
        case .checking, .downloading: true
        default: viewModel.isSaving || viewModel.isInstalling
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Installed version", value: viewModel.currentVersion.description)
                if let lastChecked = viewModel.lastChecked {
                    LabeledContent("Last checked") { Text(lastChecked, format: .relative(presentation: .named)) }
                }
                if let settingsSync { AutomaticUpdateToggle(viewModel: settingsSync) }
                Toggle(isOn: $viewModel.includePrereleases) {
                    Text("Include pre-release versions")
                    // A second text in a toggle's label is the native macOS row description.
                    Text("Pre-releases are for testing and can be less stable. Turning this off doesn't go back "
                         + "to an older version: you get the next stable release that is newer than yours.")
                }
                .disabled(isBusy)
                Button("Check Now") { viewModel.checkNow() }
                    .modifier(FloatingActionStyle())
                    .disabled(isBusy)
            } header: {
                Text("Software Update")
            } footer: {
                Text("VaultPass asks GitHub for the latest published release. No account, vault or device information is sent.")
            }
            if viewModel.showsHomebrewCommand { homebrewSection }
            stateSection
        }
        .formStyle(.grouped)
    }

    /// The `brew` way. Shown for Homebrew installs, and also when the sandbox could not tell.
    private var homebrewSection: some View {
        Section {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.headerGap) {
                Text(verbatim: SoftwareUpdatePolicy.homebrewUpgradeCommand)
                    .font(Typography.fieldValue.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Homebrew update command")
                    .accessibilityValue(SoftwareUpdatePolicy.homebrewUpgradeCommand)
                Spacer(minLength: Spacing.headerGap)
                Button(viewModel.copiedHomebrewCommand ? "Copied" : "Copy") { viewModel.copyHomebrewCommand() }
                    .modifier(FloatingActionStyle())
                    .accessibilityLabel("Copy the Homebrew update command")
            }
        } header: {
            Text(viewModel.installationSource == .homebrew ? "Installed with Homebrew" : "Installed with Homebrew?")
        } footer: {
            Text(viewModel.installationSource == .homebrew
                 ? "Run this in Terminal to update, so Homebrew keeps track of the installed version. Quit VaultPass first. The download below also works."
                 : "If you installed VaultPass with Homebrew, run this in Terminal instead of downloading below. Otherwise use the download.")
        }
    }

    @ViewBuilder private var stateSection: some View {
        switch viewModel.state {
        case .idle:
            EmptyView()
        case .checking:
            Section { ProgressView("Checking for updates…").controlSize(.small) }
        case .upToDate:
            Section {
                Label("VaultPass \(viewModel.currentVersion.description) is the latest version.", systemImage: "checkmark.circle")
            }
        case .noReleasePublished:
            Section { Text("No release has been published yet.") }
        case .available(let update):
            Section {
                releaseNotes(update)
                if viewModel.canDownload {
                    // Each update state has one next step: it is the prominent (default) button.
                    Button("Download and Verify") { viewModel.download() }
                        .modifier(FloatingActionStyle(prominent: true))
                        .keyboardShortcut(.defaultAction)
                } else {
                    InlineNotice(message: UpdateError.unsignedBuild.localizedDescription, isError: false)
                }
                releasePageButton(update)
            } header: {
                Text("VaultPass \(update.version.description) is available")
            }
        case .downloading(let update):
            Section {
                if let fraction = viewModel.downloadProgress {
                    ProgressView("Downloading and verifying VaultPass \(update.version.description)…", value: fraction)
                        .controlSize(.small)
                } else {
                    ProgressView("Downloading and verifying VaultPass \(update.version.description)…").controlSize(.small)
                }
                Button("Cancel", role: .cancel) { viewModel.cancel() }
                    .modifier(FloatingActionStyle())
            }
        case .ready(let update, _):
            Section {
                Label("VaultPass \(update.version.description) was downloaded, and its developer signature and notarization verified.",
                      systemImage: "checkmark.seal")
                if viewModel.canInstallInPlace {
                    Button("Install and Relaunch") { viewModel.installAndRelaunch() }
                        .modifier(FloatingActionStyle(prominent: true))
                        .keyboardShortcut(.defaultAction)
                        .disabled(viewModel.isSaving || viewModel.isInstalling)
                    if viewModel.isInstalling { ProgressView("Installing and verifying…").controlSize(.small) }
                    if let installError = viewModel.installError { InlineNotice(message: installError, isError: true) }
                    Button("Save New Version…") { viewModel.saveAndReveal() }
                        .modifier(FloatingActionStyle())
                        .disabled(viewModel.isSaving || viewModel.isInstalling)
                } else {
                    Button("Save New Version…") { viewModel.saveAndReveal() }
                        .modifier(FloatingActionStyle(prominent: true))
                        .keyboardShortcut(.defaultAction)
                        .disabled(viewModel.isSaving)
                }
                if viewModel.isSaving { ProgressView("Saving and verifying…").controlSize(.small) }
                if let saveError = viewModel.saveError { InlineNotice(message: saveError, isError: true) }
            } footer: {
                Text(viewModel.canInstallInPlace ? Self.installFooter : Self.saveFooter)
            }
        case .saved(let location):
            Section {
                Label("The new version is saved.", systemImage: "arrow.down.app")
                Text(Self.installSteps)
                Button("Show in Finder") { viewModel.reveal?(location) }
                    .modifier(FloatingActionStyle(prominent: true))
            } header: {
                Text("Finish Installing")
            }
        case .installed(let update, let location):
            Section {
                Label("VaultPass \(update.version.description) is installed.", systemImage: "checkmark.circle")
                if let installError = viewModel.installError { InlineNotice(message: installError, isError: true) }
                Button("Show in Finder") { viewModel.reveal?(location) }
                    .modifier(FloatingActionStyle())
            } header: {
                Text("Finish Installing")
            }
        case .failed(let message):
            Section { InlineNotice(message: message, isError: true) }
        }
    }

    static let installFooter = """
        Install and Relaunch replaces this copy of VaultPass and moves the previous one to the Trash. \
        macOS may ask you to allow VaultPass to change the folder it is in, and to confirm opening the new version. \
        If installing isn’t possible, save the new version and move it into place yourself.
        """

    static let saveFooter = "Choose a folder such as Downloads; VaultPass then shows the new copy next to the installed one in Finder. Choosing an older copy that isn’t running replaces it, and it is put back if anything fails."

    static let installSteps = """
        1. Choose Quit Completely from the VaultPass menu bar icon. If the icon is hidden, press ⌘Q and choose Quit Completely.
        2. Drag the new VaultPass into the Applications folder and choose Replace.
        3. Open VaultPass from the Applications folder and confirm that you want to open it.
        """

    @ViewBuilder private func releaseNotes(_ update: AvailableUpdate) -> some View {
        if !update.notes.isEmpty {
            // Release notes are untrusted text: shown verbatim, never as Markdown or links.
            ScrollView {
                Text(verbatim: update.notes)
                    .font(Typography.fieldValue)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: SettingsMetrics.releaseNotesHeight)
            .accessibilityLabel("Release notes")
        }
    }

    @ViewBuilder private func releasePageButton(_ update: AvailableUpdate) -> some View {
        if let page = update.releasePage, SoftwareUpdatePolicy.isTrustedDownloadURL(page) {
            Button("Open Release Page") { openURL(page) }
                .modifier(FloatingActionStyle())
        }
    }
}

private struct AutomaticUpdateToggle: View {
    @ObservedObject var viewModel: SettingsSyncViewModel

    var body: some View {
        Toggle("Check for updates automatically once a day", isOn: Binding(
            get: { viewModel.settings.automaticUpdateChecks },
            set: { enabled in viewModel.edit { $0.automaticUpdateChecks = enabled } }
        ))
    }
}

#endif

#if DEBUG && !APP_STORE
private struct CanvasUpdateService: SoftwareUpdateService {
    let canVerifyUpdates = false
    let installationSource = InstallationSource.direct
    func check(current: SemanticVersion, includePrereleases: Bool) async throws -> UpdateCheckResult { .upToDate }
    func prepare(_ update: AvailableUpdate, current: SemanticVersion,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> URL { throw CancellationError() }
    func install(_ verifiedApp: URL, current: SemanticVersion) throws -> URL { throw CancellationError() }
    func relaunch(_ app: URL) throws {}
    func save(_ verifiedApp: URL, to destination: URL, current: SemanticVersion) throws { throw CancellationError() }
    func discard(_ preparedApp: URL) {}
    func removeLeftovers() {}
}

#Preview("Updates") {
    SoftwareUpdatePane(viewModel: .init(service: CanvasUpdateService(), currentVersion: .init(major: 1, minor: 0, patch: 0)))
}
#endif
