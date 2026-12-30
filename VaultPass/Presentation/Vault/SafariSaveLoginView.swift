import SwiftUI

/// Confirms a login sent from Safari before it reaches the vault. Present with
/// `.sheet(item: $safariSaves.presented) { SafariSaveLoginView(model: $0) }`.
struct SafariSaveLoginView: View {
    @Bindable var model: SafariSaveLoginViewModel
    @State private var confirmDiscard = false
    @FocusState private var masterFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if model.insecure {
                        InlineNotice(message: "This page is not encrypted (HTTP). Others on the network may have seen this password.", isError: true)
                    }
                    if model.generated {
                        InlineNotice(message: "VaultPass generated this password for the page. Save it now: it is not kept anywhere else.")
                    }
                    Picker("Save as", selection: $model.target) {
                        Text("New login").tag(SafariSaveLoginViewModel.Target.new)
                        ForEach(model.candidates) { item in
                            Text("Update password for “\(item.name)”" + username(item).map { " — \($0)" }.orEmpty)
                                .tag(SafariSaveLoginViewModel.Target.update(item.id))
                        }
                    }
                    if model.target == .new {
                        TextField("Name", text: $model.name)
                    }
                    // No `.username` content type: the value comes from the page Safari submitted,
                    // and with the master password field below macOS Password AutoFill would
                    // treat this sheet as a sign-in form, open its panel over the fields and
                    // offer to replace both with a saved login.
                    TextField("Username", text: $model.username)
                    LabeledContent("Password") {
                        HStack(spacing: Spacing.headerGap) {
                            Text(model.revealPassword ? model.password : String(repeating: "•", count: min(model.password.count, 16)))
                                .font(Typography.fieldValue.monospaced())
                                .textSelection(.disabled)
                                .accessibilityLabel(model.revealPassword ? model.password : "Hidden password")
                            Button(model.revealPassword ? "Hide" : "Show") { model.revealPassword.toggle() }
                                .accessibilityLabel(model.revealPassword ? "Hide password" : "Show password")
                            if model.generated {
                                Button("Copy") { model.copyPassword() }
                                    .accessibilityLabel("Copy password")
                            }
                        }
                    }
                    LabeledContent("Website", value: model.origin)
                } header: {
                    Text("Save login from Safari").font(Typography.sectionHeader)
                }
                if model.target != .new {
                    Section("Changes") {
                        if model.changes.isEmpty {
                            Text("This login already has this username and password.").foregroundStyle(.secondary)
                        }
                        ForEach(Array(model.changes.enumerated()), id: \.offset) { _, change in
                            switch change {
                            case .username(let from, let to):
                                Label("Username: \(from ?? "none") → \(to)", systemImage: "person")
                            case .password:
                                Label("Password replaced. The previous password moves to password history.", systemImage: "key")
                            }
                        }
                    }
                }
                if model.needsMasterPassword {
                    Section {
                        SecureField("Master password", text: $model.masterPassword)
                            .focused($masterFocused)
                            .onSubmit { Task { await model.save() } }
                    } footer: {
                        Text("This login asks for your master password before changes.").font(Typography.utility)
                    }
                }
                if let error = model.error {
                    InlineNotice(message: error, isError: true)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Save Login")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        // A generated password may already be on the page: losing it locks the user out.
                        if model.generated && !model.isFinished { confirmDiscard = true } else { model.cancel() }
                    }
                        .keyboardShortcut(.cancelAction)
                }
                if model.offersNever {
                    // Automatic prompts only: stops them for this site; Save Login still works.
                    ToolbarItem(placement: .secondaryAction) {
                        Button("Never for This Site") { model.neverForThisSite() }
                            .help("VaultPass stops offering to save logins you submit on this site. Save Login in the Safari popover still works there.")
                            .disabled(model.isSaving)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.isSaving ? "Saving…" : (model.target == .new ? "Save" : "Update Password")) { Task { await model.save() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canSave)
                }
            }
            .confirmationDialog("Discard the generated password?", isPresented: $confirmDiscard) {
                Button("Discard", role: .destructive) { model.cancel() }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text("If the site already uses it, you will need to reset that password.")
            }
            .onChange(of: model.needsMasterPassword) { _, needed in masterFocused = needed }
        }
        .frame(minWidth: ControlMetrics.editorMinWidth, idealWidth: ControlMetrics.editorMinWidth, minHeight: ControlMetrics.editorMinHeight)
        .interactiveDismissDisabled(model.generated && !model.isFinished)
        // However the sheet goes away, its credentials go with it.
        .onDisappear { if !model.isFinished { model.cancel() } }
    }

    private func username(_ item: VaultItem) -> String? {
        guard case .login(let login) = item.content else { return nil }
        return login.username
    }
}

private extension Optional where Wrapped == String {
    var orEmpty: String { self ?? "" }
}

#if DEBUG
#Preview("Safari Save Login View") {
    CanvasPreview { data in
        SafariSaveLoginView(model: .init(origin: "https://example.com", username: "alex", password: "sample", generated: false, candidates: data.items, create: data.container.createVaultItemUseCase, edit: data.container.editVaultItemUseCase, verifyPassword: { _ in }, isWritable: { true }, isCurrent: { true }, copy: { _ in }))
    }
}
#endif
