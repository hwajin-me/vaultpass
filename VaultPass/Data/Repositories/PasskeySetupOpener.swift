import AuthenticationServices
import os
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

/// Reads and opens the system's AutoFill provider setting for "Set Up Passkey…".
@MainActor
struct PasskeySetupOpener: PasskeySetupOpening {
    private let logger = Logger(subsystem: "com.vaultpass", category: "PasskeySetup")

    func isProviderEnabled() async -> Bool {
        await ASCredentialIdentityStore.shared.state().isEnabled
    }

    func openProviderSettings() async {
        do {
            // Opens VaultPass's own entry in AutoFill & Passwords (macOS 14, iOS 17 and later).
            try await ASSettingsHelper.openCredentialProviderAppSettings()
        } catch {
            logger.error("Opening the AutoFill provider setting failed: \(String(describing: type(of: error)), privacy: .public)")
            #if canImport(AppKit)
            if let url = URL(string: "x-apple.systempreferences:com.apple.Passwords-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
            #else
            if let url = URL(string: UIApplication.openSettingsURLString) { await UIApplication.shared.open(url) }
            #endif
        }
    }
}
