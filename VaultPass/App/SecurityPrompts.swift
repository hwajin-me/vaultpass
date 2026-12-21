import Combine
import SwiftUI

/// Isolates the unit-test host from iCloud, including synchronization notifications.
@MainActor
final class InMemorySettingsStore: SettingsKeyValueStore {
    var onExternalChange: (@MainActor () -> Void)?
    private var values: [String: Data] = [:]
    func data(forKey key: String) -> Data? { values[key] }
    func set(_ data: Data, forKey key: String) { values[key] = data }
    func remove(forKey key: String) { values[key] = nil }
    func keys(withPrefix prefix: String) -> [String] { values.keys.filter { $0.hasPrefix(prefix) } }
    func synchronize() -> Bool { true }
}

// MARK: - SecurityPrompts

/// Bridges security decisions from the Data layer (weaker KDF, changed organization key)
/// to one alert in the main window. A newer request answers an older one with "no", so a
/// caller can never wait forever behind a prompt that was replaced.
@MainActor
final class SecurityPrompts: ObservableObject {
    @Published private(set) var pending: SecurityConfirmation?
    @Published var warning: String?
    private var continuation: CheckedContinuation<Bool, Never>?

    func ask(_ request: SecurityConfirmation) async -> Bool {
        answer(false)
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            pending = request
        }
    }

    func answer(_ confirmed: Bool) {
        let waiting = continuation
        continuation = nil
        pending = nil
        waiting?.resume(returning: confirmed)
    }

    func confirmOrganizationKeys(_ changes: [OrganizationKeyChange],
                                 trust: @escaping @Sendable (Set<String>) async throws -> Void) async {
        let names = changes.map { $0.name.isEmpty ? "an organization" : "\u{201C}\($0.name)\u{201D}" }
            .joined(separator: ", ")
        let request = SecurityConfirmation(
            title: "Organization Key Changed",
            message: "The server sent a different encryption key for \(names). This is expected only "
                + "after an administrator rotated the organization key. If nobody did, the server may be "
                + "trying to read items you save. Saving into this organization is blocked until you trust the new key.",
            confirmTitle: "Trust New Key")
        guard await ask(request) else { return }
        do { try await trust(Set(changes.map(\.id))) }
        catch { warning = "VaultPass could not trust the new organization key: \(error.localizedDescription)" }
    }
}

/// Shows sign-in and sync security decisions (weaker password protection, changed
/// organization key) as standard alerts on the main window.
struct SecurityPromptPresentation: ViewModifier {
    @ObservedObject var prompts: SecurityPrompts

    func body(content: Content) -> some View {
        content
            .alert(prompts.pending?.title ?? "", isPresented: Binding(
                get: { prompts.pending != nil },
                // Only the buttons answer: SwiftUI may reset this binding before running
                // a button's action, which must not turn "Trust" into "Cancel".
                set: { _ in }
            ), presenting: prompts.pending) { request in
                Button(request.confirmTitle, role: .destructive) { prompts.answer(true) }
                Button("Cancel", role: .cancel) { prompts.answer(false) }
            } message: { request in
                Text(request.message)
            }
            .alert("Security Notice", isPresented: Binding(
                get: { prompts.warning != nil && prompts.pending == nil },
                set: { if !$0 { prompts.warning = nil } }
            )) {
                Button("OK") { prompts.warning = nil }
            } message: {
                Text(prompts.warning ?? "")
            }
    }
}
