import SwiftUI

/// Shows the screen of the shared `RootViewModel` state machine.
struct RootScreen: View {
    let container: AppContainer
    @ObservedObject var root: RootViewModel
    @ObservedObject var settings: SettingsSyncViewModel

    var body: some View {
        screen
            .safeAreaInset(edge: .top, spacing: 0) { SettingsChangeNotice(viewModel: settings) }
            .tint(AccentStyle.text)
            .preferredColorScheme(settings.colorScheme)
            .vaultpassWindowChrome()
    }

    @ViewBuilder private var screen: some View {
        switch root.screen {
        case .starting:
            ProgressView("Loading…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .login, .loading, .totpPrompt:
            if root.awaitingTOTP { TwoStepScreen(model: root.loginVM) } else { LoginScreen(model: root.loginVM) }
        case .unlock:
            if let model = root.unlockVM { UnlockScreen(model: model).id(ObjectIdentifier(model)) }
        case .syncing(let message):
            VStack(spacing: Spacing.authCardGap) {
                LockMark()
                ProgressView(message)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .vault:
            VaultTabs(container: container, model: root.vaultBrowserVM, settings: settings)
        }
    }
}

#if DEBUG
#Preview("RootScreen") {
    CanvasPreview(seed: true) { data in
        NavigationStack { RootScreen(container: data.container, root: data.root, settings: data.container.settingsSyncViewModel) }
    }
}
#endif
