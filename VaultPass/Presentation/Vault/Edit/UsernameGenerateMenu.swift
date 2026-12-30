import SwiftUI

// MARK: - Injection

/// The forwarder use case and token store, built by the app from Data-layer types. Nil hides
/// forwarded aliases; the local kinds (word, plus-addressed, catch-all) still work.
struct UsernameGeneration: Sendable {
    let forwarder: any GenerateForwardedAliasUseCase
    let tokens: any ForwarderTokenStore
}

nonisolated private struct UsernameGenerationKey: EnvironmentKey {
    // Computed, so no shared stored default has to be Sendable.
    static var defaultValue: UsernameGeneration? { nil }
}

extension EnvironmentValues {
    var usernameGeneration: UsernameGeneration? {
        get { self[UsernameGenerationKey.self] }
        set { self[UsernameGenerationKey.self] = newValue }
    }
}

// MARK: - Model

/// Username generator state shared by the editor's Generate menu and Settings > Generator:
/// the preferences (UserDefaults), the forwarder token (Keychain, through the store) and the
/// last problem, shown inline where the user acted.
@Observable
@MainActor
final class UsernameGeneratorModel {
    private(set) var preferences: UsernameGeneratorPreferences
    private(set) var isWorking = false
    /// Why the last action failed; cleared by the next one.
    private(set) var problem: String?

    @ObservationIgnored private let generation: UsernameGeneration?
    @ObservationIgnored private let randomness: (any RandomnessProvider)?
    @ObservationIgnored private let defaults: UserDefaults

    init(generation: UsernameGeneration?, randomness: (any RandomnessProvider)?, defaults: UserDefaults = AppDefaults.store) {
        self.generation = generation
        self.randomness = randomness
        self.defaults = defaults
        self.preferences = UsernameGeneratorPreferences.load(from: defaults)
    }

    var supportsForwarding: Bool { generation != nil }

    func update(_ change: (inout UsernameGeneratorPreferences) -> Void) {
        var next = preferences
        change(&next)
        guard next != preferences else { return }
        preferences = next
        next.save(to: defaults)
    }

    /// Whether a kind can be tried with the current settings; the menu explains the rest.
    func isReady(_ kind: UsernameKind) -> Bool {
        switch kind {
        case .randomWord: randomness != nil
        case .plusAddressedEmail: randomness != nil && !preferences.plusAddressEmail.isEmpty
        case .catchAllEmail: randomness != nil && !preferences.catchAllDomain.isEmpty
        case .forwardedAlias: generation != nil && preferences.forwarder != nil
        }
    }

    /// A new username of this kind, or nil with `problem` set. `website` is the login's site,
    /// passed to forwarding services that record it with the alias.
    func generate(_ kind: UsernameKind, website: String?) async -> String? {
        problem = nil
        do {
            switch kind {
            case .randomWord:
                return try UsernameGenerator.randomWord(capitalize: preferences.capitalizeWord,
                                                        includeNumber: preferences.includeNumberInWord,
                                                        includeSymbol: preferences.includeSymbolInWord,
                                                        provider: try requireRandomness())
            case .plusAddressedEmail:
                return try UsernameGenerator.plusAddressed(preferences.plusAddressEmail, provider: try requireRandomness())
            case .catchAllEmail:
                return try UsernameGenerator.catchAll(domain: preferences.catchAllDomain, provider: try requireRandomness())
            case .forwardedAlias:
                guard let generation else { throw ForwarderError.noServiceChosen }
                isWorking = true
                defer { isWorking = false }
                return try await generation.forwarder.execute(preferences: preferences, website: website)
            }
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }

    // MARK: Token

    /// Whether a token is saved for the service; read from the Keychain, never shown.
    func hasToken(for service: EmailForwarderService) -> Bool {
        guard let generation else { return false }
        do {
            return try generation.tokens.token(for: service)?.isEmpty == false
        } catch {
            problem = "The saved \(service.tokenLabel) could not be read: \(error.localizedDescription)"
            return false
        }
    }

    /// Saves (or, when empty, removes) the token. True when it worked.
    @discardableResult
    func saveToken(_ token: String, for service: EmailForwarderService) -> Bool {
        problem = nil
        guard let generation else { return false }
        do {
            try generation.tokens.setToken(token, for: service)
            return true
        } catch {
            problem = "The \(service.tokenLabel) could not be saved: \(error.localizedDescription)"
            return false
        }
    }

    private func requireRandomness() throws -> any RandomnessProvider {
        guard let randomness else { throw UsernameGenerator.Problem.noWordList }
        return randomness
    }
}

// MARK: - Editor row

/// The login's username with a Generate menu: each kind of username, with the forwarding
/// service named. Plain borderless button inside the field row, like the field's other
/// actions; a forwarded alias shows progress while the service answers, and its error inline.
struct UsernameEditFieldRow: View {
    @FocusState private var inputFocused: Bool
    @Binding var value: String?
    /// The login's website, recorded with forwarded aliases.
    var website: String?

    @Environment(\.usernameGeneration) private var generation
    @Environment(\.randomnessProvider) private var randomness
    @Environment(\.demoPreferences) private var demoPreferences
    @Environment(\.openSettings) private var openSettings
    @State private var model: UsernameGeneratorModel?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            LabeledContent("Username") {
                HStack(spacing: Spacing.headerGap) {
                    TextField(text: Binding(get: { value ?? "" }, set: { value = $0.isEmpty ? nil : $0 }),
                              prompt: Text(verbatim: "name@example.com")) { Text("Username") }
                        .labelsHidden()
                        .accessibilityLabel("Username")
                        .focused($inputFocused)
                    if model?.isWorking == true {
                        ProgressView().controlSize(.small).accessibilityLabel("Creating alias")
                    }
                    generateMenu
                }
            }
            #if os(iOS)
            .labeledContentStyle(.vertical)
            .editorFocusArea($inputFocused)
            #endif
            if let problem {
                InlineNotice(message: problem, isError: true)
            }
        }
        .onAppear {
            if model == nil {
                model = UsernameGeneratorModel(generation: generation, randomness: randomness,
                                               defaults: demoPreferences ?? AppDefaults.store)
            }
        }
    }

    private var generateMenu: some View {
        Menu {
            ForEach(UsernameKind.allCases, id: \.self) { kind in
                if kind != .forwardedAlias || generation != nil {
                    Button(title(for: kind)) { run(kind) }
                        .disabled(!(model?.isReady(kind) ?? false))
                }
            }
            Divider()
            Button("Generator Settings…") { openSettings() }
        } label: {
            Image(systemName: "wand.and.stars")
        }
        // Inside an input row: a plain borderless control, not a glass or bordered button.
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model?.isWorking == true)
        .help("Generate a username")
        .accessibilityLabel("Generate username")
    }

    private func title(for kind: UsernameKind) -> String {
        if kind == .forwardedAlias, let service = model?.preferences.forwarder {
            return "\(kind.title) (\(service.displayName))"
        }
        return kind.title
    }

    private func run(_ kind: UsernameKind) {
        guard let model else { return }
        problem = nil
        Task {
            if let username = await model.generate(kind, website: website) {
                value = username
                AccessibilityNotification.Announcement("Username generated").post()
            } else {
                problem = model.problem
            }
        }
    }
}

#if DEBUG
#Preview("Username Generate Menu", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[0]), isPresented: .constant(true))
    }
}
#endif
