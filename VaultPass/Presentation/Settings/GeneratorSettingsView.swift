import SwiftUI

/// Settings > Generator: how the editor's Generate menu makes usernames, and the email
/// forwarding service for aliases. The service's API token goes to the Keychain when saved and
/// is never shown again; only whether one is saved.
struct GeneratorSettingsPane: View {
    @Environment(\.usernameGeneration) private var generation
    @Environment(\.randomnessProvider) private var randomness
    @State private var model: UsernameGeneratorModel?

    var body: some View {
        Group {
            if let model {
                GeneratorSettingsForm(model: model)
            } else {
                ProgressView()
            }
        }
        .onAppear {
            if model == nil { model = UsernameGeneratorModel(generation: generation, randomness: randomness) }
        }
    }
}

/// Opens the password generator with its saved options: pushed on iOS, a popover on the Mac.
private struct PasswordGeneratorEntry: View {
    @Environment(\.randomnessProvider) private var randomness
    @Environment(\.demoPreferences) private var demoPreferences
    @State private var model: PasswordGeneratorViewModel?
    @State private var showing = false

    var body: some View {
        Group {
            #if os(iOS)
            NavigationLink("Password and Passphrase Options") {
                generator
                    .navigationTitle("Password Generator")
                    .navigationBarTitleDisplayMode(.inline)
            }
            #else
            Button("Password and Passphrase Options…") { showing = true }
                .popover(isPresented: $showing) { generator }
            #endif
        }
        .disabled(randomness == nil)
        .onAppear {
            if model == nil, let randomness {
                model = PasswordGeneratorViewModel(provider: randomness, defaults: demoPreferences ?? AppDefaults.store)
            }
        }
    }

    @ViewBuilder
    private var generator: some View {
        if let model {
            PasswordGeneratorView(viewModel: model, targetValue: .constant(nil), showsUseButton: false)
        }
    }
}

private struct GeneratorSettingsForm: View {
    @Bindable var model: UsernameGeneratorModel
    @State private var tokenInput = ""
    @State private var tokenSaved = false

    private func binding<Value>(_ keyPath: WritableKeyPath<UsernameGeneratorPreferences, Value>) -> Binding<Value> {
        Binding(get: { model.preferences[keyPath: keyPath] }, set: { value in model.update { $0[keyPath: keyPath] = value } })
    }

    var body: some View {
        Form {
            Section {
                PasswordGeneratorEntry()
            } header: {
                Text("Password")
            } footer: {
                Text("Length, uppercase, lowercase, numbers and special characters. The editor's generator uses the same choices.")
            }

            Section {
                Toggle("Capitalize", isOn: binding(\.capitalizeWord))
                Toggle("Include a number", isOn: binding(\.includeNumberInWord))
                Toggle("Include a special character", isOn: binding(\.includeSymbolInWord))
            } header: {
                Text("Username: " + UsernameKind.randomWord.title)
            }

            Section {
                TextField("Email address", text: binding(\.plusAddressEmail), prompt: Text(verbatim: "name@example.com"))
            } header: {
                Text(UsernameKind.plusAddressedEmail.title)
            } footer: {
                Text("Adds a random tag to your address (name+tag@example.com). Your mail provider must support plus addressing.")
            }

            Section {
                TextField("Domain", text: binding(\.catchAllDomain), prompt: Text(verbatim: "example.com"))
            } header: {
                Text(UsernameKind.catchAllEmail.title)
            } footer: {
                Text("Makes a random address at a domain whose catch-all inbox receives all mail.")
            }

            if model.supportsForwarding { forwarderSection }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var forwarderSection: some View {
        Section {
            Picker("Service", selection: binding(\.forwarder)) {
                Text("None").tag(EmailForwarderService?.none)
                ForEach(EmailForwarderService.allCases, id: \.self) { service in
                    Text(service.displayName).tag(Optional(service))
                }
            }
            if let service = model.preferences.forwarder {
                LabeledContent(service.tokenLabel) {
                    HStack(spacing: Spacing.headerGap) {
                        SecureField(text: $tokenInput,
                                    prompt: Text(tokenSaved ? "Saved: enter a new one to replace it" : "Paste from \(service.displayName)")) {
                            Text(service.tokenLabel)
                        }
                        .labelsHidden()
                        .accessibilityLabel("\(service.displayName) \(service.tokenLabel)")
                        Button("Save") {
                            if model.saveToken(tokenInput, for: service) {
                                tokenInput = ""
                                tokenSaved = model.hasToken(for: service)
                            }
                        }
                        .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if tokenSaved {
                            Button("Remove", role: .destructive) {
                                if model.saveToken("", for: service) { tokenSaved = false }
                            }
                        }
                    }
                }
                if service.requiresDomain {
                    TextField("Domain", text: binding(\.forwarderDomain),
                              prompt: Text(verbatim: service == .addyIO ? "anonaddy.me" : "example.com"))
                }
                if service.allowsCustomServer {
                    TextField("Server", text: binding(\.forwarderServer), prompt: Text("Leave empty for \(service.displayName)"))
                }
            }
            if let problem = model.problem {
                InlineNotice(message: problem, isError: true)
            }
        } header: {
            Text(UsernameKind.forwardedAlias.title)
        } footer: {
            Text("Creates a new alias at the service each time. The website you are saving a login for is sent with the request so the service can label the alias. The \(model.preferences.forwarder?.tokenLabel ?? "token") is kept in your Keychain.")
        }
        .onAppear { refreshTokenState() }
        .onChange(of: model.preferences.forwarder) {
            tokenInput = ""
            refreshTokenState()
        }
    }

    private func refreshTokenState() {
        tokenSaved = model.preferences.forwarder.map { model.hasToken(for: $0) } ?? false
    }
}

#if DEBUG
#Preview("GeneratorSettings") {
    CanvasPreview { _ in
        GeneratorSettingsPane()
    }
}
#endif
