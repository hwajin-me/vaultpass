import SwiftUI
import os

/// "Never lock": keeps the vault open on this device, also after a relaunch. Asks first, because
/// it gives up the protection of locking. Shared by the macOS and iOS security settings.
struct NeverLockToggle: View {
    let authRepository: any AuthRepository
    /// Read by the automatic lock settings beside it, which do nothing while this is on.
    @Binding var isOn: Bool
    @State private var asksToConfirm = false
    @State private var isBusy = false
    @State private var errorMessage: String?

    static let footer = "Opens VaultPass without Touch ID, Face ID or your master password, also after a restart. "
        + "Only for this account on this device. Lock by hand still works and lasts until you unlock."

    /// Organizations that limit the vault timeout do not allow a vault that never locks.
    private var policies: EffectivePolicies { OrganizationPolicyState.shared.effective }
    private var isForbidden: Bool { policies.maximumVaultTimeoutMinutes != nil }

    var body: some View {
        Toggle("Never lock", isOn: Binding(get: { isOn }, set: { $0 ? (asksToConfirm = true) : change(to: false) }))
            .disabled(isBusy || (isForbidden && !isOn))
            .accessibilityIdentifier(AccessibilityID.Settings.neverLock)
            .onAppear { isOn = authRepository.neverLockEnabled }
            .alert("Never lock this vault?", isPresented: $asksToConfirm) {
                Button("Never Lock", role: .destructive) { change(to: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Anyone who can use this device while it is unlocked can see all your passwords. "
                     + "The vault key stays in this device’s Keychain until you turn this off, lock by hand or sign out.")
            }
        if isForbidden {
            Text(policies.attributed("Your organization requires the vault to lock", .maximumVaultTimeout))
                .font(Typography.utility).foregroundStyle(.secondary)
        }
        if let errorMessage {
            Text(errorMessage).font(Typography.utility).foregroundStyle(.red)
        }
    }

    private func change(to enabled: Bool) {
        isBusy = true
        errorMessage = nil
        Task {
            defer { isBusy = false }
            do { try await authRepository.setNeverLock(enabled) } catch {
                Logger(subsystem: "com.vaultpass", category: "NeverLock")
                    .error("Changing never lock failed: \(error.localizedDescription, privacy: .public)")
                errorMessage = enabled ? "Unlock the vault and try again." : "Couldn’t remove the saved key. Try again."
            }
            isOn = authRepository.neverLockEnabled
        }
    }
}
