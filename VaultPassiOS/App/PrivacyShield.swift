import SwiftUI
import UIKit

/// Covers the app whenever it is not active, so the app switcher's snapshot and a glance over
/// the shoulder show no vault content.
///
/// - Security goal: iOS stores a picture of the app when it leaves the screen. Without a cover
///   that picture would hold decrypted names, notes and revealed passwords on disk.
/// - A window of its own, because a SwiftUI cover in the root view stays below open sheets.
/// - The auto-lock check runs before the cover goes away, so an expired vault never flashes.
@MainActor
final class PrivacyShield {
    /// Settings > Passwords and Secrets > "Show VaultPass in the app switcher" (this device only,
    /// off by default). On, the app switcher's snapshot shows the vault as it was left.
    nonisolated static let showsContentKey = "privacy.showInAppSwitcher"

    /// Whether an open vault is covered. "Never lock" leaves the vault open to whoever holds the
    /// device, so a cover would protect nothing there and only hide what the user left on screen.
    nonisolated static func coversOpenVault(neverLocks: Bool, showsContent: Bool) -> Bool { !neverLocks && !showsContent }

    /// Whether there is something to hide (an open vault).
    var isNeeded: () -> Bool = { false }
    /// Runs the auto-lock check; true when it locked the vault.
    var beforeReveal: () -> Bool = { false }

    private var windows: [ObjectIdentifier: UIWindow] = [:]
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        let cover: (Notification.Name) = UIScene.willDeactivateNotification
        // Also on entering the background: a vault opened while inactive has no cover yet.
        for name in [cover, UIScene.didEnterBackgroundNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let scene = note.object as? UIWindowScene
                MainActor.assumeIsolated { self?.show(in: scene) }
            })
        }
        observers.append(center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { [weak self] note in
            let scene = note.object as? UIWindowScene
            MainActor.assumeIsolated { self?.reveal(scene) }
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private func show(in scene: UIWindowScene?) {
        guard let scene, isNeeded(), windows[ObjectIdentifier(scene)] == nil else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: PrivacyCover())
        window.accessibilityViewIsModal = true
        // Shown, not made key: the keyboard and focus stay where they were.
        window.isHidden = false
        windows[ObjectIdentifier(scene)] = window
    }

    private func reveal(_ scene: UIWindowScene?) {
        guard let scene else { return }
        // Also without a cover (the app switcher opt-out): a vault that locks on return must
        // still close its sheets, or a revealed password could stay above the lock screen.
        if beforeReveal() {
            // Open sheets belong to the vault that was just locked.
            for window in scene.windows { window.rootViewController?.dismiss(animated: false) }
        }
        // One turn later, so SwiftUI has drawn the lock screen underneath.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.windows.removeValue(forKey: ObjectIdentifier(scene))?.isHidden = true
            }
        }
    }
}

private struct PrivacyCover: View {
    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            LockMark()
        }
        .accessibilityLabel("VaultPass is hidden")
    }
}

#if DEBUG
#Preview("Privacy Shield") {
    PrivacyCover()
}
#endif
