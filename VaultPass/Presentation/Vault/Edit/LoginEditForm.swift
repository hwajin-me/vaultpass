import SwiftUI

// MARK: - LoginEditForm

/// Edit form for Login vault items.
///
/// Mirrors the layout of `LoginDetailView`: Credentials card, Websites card,
/// Notes card, Custom Fields card. URIs can be added, removed, and reordered.
/// Password is masked by default.
struct LoginEditForm: View {
    @State private var asksAppID = false
    @State private var appID = ""
    @Environment(\.isReviewDemo) private var isReviewDemo

    @Binding var draft: DraftLoginContent
    /// The item name, filled from a scanned QR code's issuer only when empty.
    var name: Binding<String>? = nil
    /// New logins offer a generated password, like a browser's strong password suggestion.
    var isCreating = false
    /// The vault's items, for "Sign in with".
    var items: [VaultItem] = []
    var itemID = ""
    /// Whether the "Prefer on this site" switch stands for the priority field. Decided when the
    /// form opens or the switch is used, not on every change: typing "10" into a visible
    /// Login Priority field must not remove the field after the "1".
    @State private var switchOwnsPreference: Bool?
    @Environment(\.oneTimeCodeQRDetector) private var qrDetector
    @Environment(\.oneTimeCodeGenerator) private var codeGenerator
    @Environment(\.randomnessProvider) private var randomness
    @Environment(\.demoPreferences) private var demoPreferences
    /// The website row to focus once it exists ("Add Website" creates it first).
    @FocusState private var focusedURI: UUID?

    var body: some View {
        Group {
            Group {

                Section("Credentials") {
                    if isReviewDemo {
                        OptionalEditFieldRow(label: "Username", value: $draft.username)
                    } else {
                        UsernameEditFieldRow(value: $draft.username, website: websiteHost)
                    }

                    MaskedEditFieldRow(label: "Password", value: $draft.password, generatorBinding: $draft.password,
                                       copyable: true)
                    // Under the password, updated as it is typed: a weak one is pointed out
                    // before it is saved, not later in Security Check.
                    PasswordStrengthMeter(password: draft.password ?? "")
                    if isCreating, (draft.password ?? "").isEmpty, randomness != nil {
                        Button("Use Strong Password", systemImage: "key.viewfinder", action: suggestPassword)
                            .buttonStyle(.borderless)
                            .help("Fill in a password made with your generator settings")
                    }
                    if FieldIntegrations.current[.signIn].isEnabled {
                        SignInWithField(fields: $draft.customFields, items: items, itemID: itemID)
                    }
                }

                Section("Verification Code") {
                    MaskedEditFieldRow(label: "Setup Key or otpauth URI", value: $draft.totp,
                                       onRemove: { draft.totp = nil })
                    // Said where the key is typed, as it is typed, instead of only when saving.
                    if let error = SetupKeyValidation.error(draft.totp) {
                        InlineNotice(message: error, isError: true)
                    } else if let seed = draft.totp, !seed.isEmpty, let codeGenerator {
                        OneTimeCodePreview(seed: seed, generator: codeGenerator)
                    }
                    if let qrDetector {
                        OneTimeCodeScanControls(detector: qrDetector) { setup in
                            // Local copies: two inout accesses to the binding would overlap.
                            var login = draft
                            var name = self.name?.wrappedValue ?? ""
                            OneTimeCodeFill.apply(setup, totp: &login.totp, username: &login.username, name: &name)
                            draft = login
                            self.name?.wrappedValue = name
                        }
                    }
                }

                // Form rows draw their own separators; an explicit Divider() here renders as an empty row.
                Section("Websites & Apps") {
                    ForEach(draft.uris) { uri in
                        if let index = draft.uris.firstIndex(where: { $0.id == uri.id }) {
                            URIEditRow(
                                uri: $draft.uris.element(index, fallback: uri),
                                focus: $focusedURI,
                                canMoveUp: index > 0,
                                canMoveDown: index < draft.uris.count - 1,
                                showReorderButtons: draft.uris.count > 1,
                                onMoveUp: {
                                    guard let i = draft.uris.firstIndex(where: { $0.id == uri.id }), i > 0 else { return }
                                    draft.uris.swapAt(i, i - 1)
                                },
                                onMoveDown: {
                                    guard let i = draft.uris.firstIndex(where: { $0.id == uri.id }), i < draft.uris.count - 1 else { return }
                                    draft.uris.swapAt(i, i + 1)
                                },
                                onRemove: {
                                    guard let i = draft.uris.firstIndex(where: { $0.id == uri.id }) else { return }
                                    draft.uris.remove(at: i)
                                }
                            )
                        }
                    }
                    Button(action: addWebsite) {
                        Label("Add Website or App", systemImage: "plus")
                            .detailActionTarget()
                            .font(Typography.fieldValue)
                            .foregroundStyle(AccentStyle.text)
                    }
                    .buttonStyle(.borderless)
                    // Native apps: AutoFill offers this login in the app with this ID.
                    Button { appID = ""; asksAppID = true } label: {
                        Label("Add App for AutoFill…", systemImage: "app.badge")
                            .detailActionTarget()
                            .font(Typography.fieldValue)
                            .foregroundStyle(AccentStyle.text)
                    }
                    .buttonStyle(.borderless)
                    .help("AutoFill offers this login in the app with this ID. AutoFill shows the ID when nothing is saved for an app.")
                    .alert("Add App", isPresented: $asksAppID) {
                        TextField("com.example.app", text: $appID)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                        Button("Add") { addApp() }
                            .disabled(!AutoFillApp.isValid(appID.trimmingCharacters(in: .whitespacesAndNewlines)))
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("The app's ID, such as com.example.app. AutoFill shows it, with Copy App ID, when an app has no saved login.")
                    }
                    if let preferred = LoginPreference.binding(for: $draft.customFields, configuration: FieldIntegrations.current) {
                        Toggle("Prefer on this site", isOn: Binding(get: { preferred.wrappedValue }, set: {
                            switchOwnsPreference = true
                            preferred.wrappedValue = $0
                        }))
                            .font(Typography.fieldValue)
                            .help(LoginPreference.help)
                            .accessibilityHint(LoginPreference.help)
                    }
                }

                Section("Notes") {
                    OptionalEditFieldRow(label: "Notes", value: $draft.notes)
                }

                CustomFieldsEditSection(fields: $draft.customFields, linkTargets: LinkedFieldChoices.targets(for: .login), offersDirectory: true,
                                        managedElsewhere: managedPreference)
            }
        }
        .onAppear {
            if switchOwnsPreference == nil { switchOwnsPreference = preferenceIndex != nil }
        }
    }

    private var preferenceIndex: Int? {
        LoginPreference.managedIndex(draft.customFields, configuration: FieldIntegrations.current)
    }
    private var managedPreference: Set<Int> {
        switchOwnsPreference == true ? Set([preferenceIndex].compactMap { $0 }) : []
    }

    /// The first website's host, recorded by forwarding services with a new alias.
    private var websiteHost: String? {
        draft.uris.lazy.compactMap { URL(string: $0.uri.trimmingCharacters(in: .whitespaces))?.host() }.first
    }

    /// Starts the new row with "https://" and puts the cursor after it, so typing the domain
    /// is all that is left. An untouched "https://" counts as empty (`LoginURIPrefill`).
    private func addApp() {
        let id = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AutoFillApp.isValid(id) else { return }
        let link = AutoFillApp.service(appID: id)
        guard !draft.uris.contains(where: { AutoFillApp.matches(saved: $0.uri, requested: link) }) else { return }
        draft.uris.append(DraftLoginURI(uri: link))
    }

    private func addWebsite() {
        let uri = DraftLoginURI(uri: LoginURIPrefill.scheme)
        draft.uris.append(uri)
        // The row does not exist until the next update; focus it once it does.
        Task { @MainActor in
            await Task.yield()
            focusedURI = uri.id
        }
    }

    /// Uses the saved generator settings and the system CSPRNG. Nothing is logged.
    private func suggestPassword() {
        guard let randomness else { return }
        let generator = PasswordGeneratorViewModel(provider: randomness, defaults: demoPreferences ?? AppDefaults.store)
        generator.generate()
        guard !generator.generatedValue.isEmpty else { return }
        draft.password = generator.generatedValue
    }
}

// MARK: - URIEditRow

/// An editable row for a single LoginURI: the address, a compact match-type menu, reorder
/// and remove controls.
private struct URIEditRow: View {

    @Binding var uri: DraftLoginURI
    var focus: FocusState<UUID?>.Binding
    let canMoveUp: Bool
    let canMoveDown: Bool
    let showReorderButtons: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onRemove: () -> Void

    @State private var isHovered = false
    /// Cursor position, set after a prefilled "https://" so focusing the row does not select
    /// the prefix (typing would replace it).
    @State private var selection: TextSelection?

    private var isInvalid: Bool {
        !uri.uri.isEmpty && !LoginURIPrefill.isUntouched(uri.uri) && LoginLink.classify(uri.uri) == .rejected
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.compactControlGap) {
            HStack(spacing: Spacing.headerGap) {
                if showReorderButtons {
                    VStack(spacing: Spacing.compactControlGap) {
                        Button(action: onMoveUp) {
                            Image(systemName: "chevron.up")
                                .font(Typography.utility)
                        }
                        .buttonStyle(.borderless)
                        .help("Move up")
                        .accessibilityLabel("Move up")
                        .disabled(!canMoveUp)

                        Button(action: onMoveDown) {
                            Image(systemName: "chevron.down")
                                .font(Typography.utility)
                        }
                        .buttonStyle(.borderless)
                        .help("Move down")
                        .accessibilityLabel("Move down")
                        .disabled(!canMoveDown)
                    }
                }

                TextField("Website or App", text: $uri.uri, selection: $selection,
                          prompt: Text(verbatim: "https://example.com"))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .focused(focus, equals: uri.id)
                    .accessibilityLabel("Website or App")
                    .accessibilityHint(isInvalid
                        ? "Invalid link. Enter a supported website or app link." : "Enter a website or app link.")

                #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(maxWidth: .infinity, minHeight: MobileMetrics.touchTarget, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { focus.wrappedValue = uri.id }
                #endif
                #if os(macOS)
                matchTypeMenu
                #endif

                RowActionButton(symbol: "minus.circle", label: "Remove website", emphasized: isHovered,
                                action: onRemove)
                    .foregroundStyle(.red)
            }
            #if os(iOS)
            Menu {
                Picker("Match Type", selection: $uri.matchType) {
                    Text("Default").tag(URIMatchType?.none)
                    ForEach(URIMatchType.allCases, id: \.self) { type in
                        Text(type.displayName).tag(URIMatchType?.some(type))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                HStack {
                    Text("Match Type").foregroundStyle(.primary)
                    Spacer(minLength: Spacing.headerGap)
                    Text(uri.matchType?.displayName ?? "Default").multilineTextAlignment(.trailing)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
                .foregroundStyle(.secondary)
                .detailActionTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Match Type")
            .accessibilityValue(uri.matchType?.displayName ?? "Default")
            .accessibilityIdentifier("website.matchType")
            .accessibilityHint("How this address is matched when filling")
            #endif
            if isInvalid {
                InlineNotice(message: "Enter a valid website or app link with a supported scheme.", isError: true)
            }
        }
        #if os(iOS)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        #endif
        .onHover { isHovered = $0 }
        .onChange(of: focus.wrappedValue == uri.id) { _, focused in
            if focused && LoginURIPrefill.isUntouched(uri.uri) {
                selection = TextSelection(insertionPoint: uri.uri.endIndex)
            }
        }
    }

    /// The current rule as a short borderless menu title ("Default", "Host"…), always in view
    /// instead of behind a disclosure, and one click to change.
    private var matchTypeMenu: some View {
        let current = uri.matchType?.displayName ?? "Default"
        return Menu {
            Picker("Match Type", selection: $uri.matchType) {
                Text("Default").tag(URIMatchType?.none)
                ForEach(URIMatchType.allCases, id: \.self) { type in
                    Text(type.displayName).tag(URIMatchType?.some(type))
                }
            }
            .pickerStyle(.inline)
        } label: {
            Text(current)
                .font(Typography.utility)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("How this address is matched when filling")
        .accessibilityLabel("Match type")
        .accessibilityValue(current)
    }
}

// MARK: - URIMatchType + Helpers

private extension URIMatchType {
    static var allCases: [URIMatchType] {
        [.domain, .host, .startsWith, .exact, .regularExpression, .never]
    }

    var displayName: String {
        switch self {
        case .domain:            return "Domain"
        case .host:              return "Host"
        case .startsWith:        return "Starts With"
        case .exact:             return "Exact"
        case .regularExpression: return "Regular Expression"
        case .never:             return "Never"
        }
    }
}

#if DEBUG
#Preview("Login", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[0]), isPresented: .constant(true))
    }
}
#endif
