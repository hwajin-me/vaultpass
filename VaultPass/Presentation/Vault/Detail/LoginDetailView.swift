import SwiftUI

// MARK: - LoginDetailView

/// Detail view for Login items (FR-025, FR-029).
///
/// Fields are grouped into labelled card sections to reduce cognitive load
/// when scanning items with multiple URIs, notes, and custom fields.
/// Sections are hidden entirely when their content is nil/empty.
struct LoginDetailView: View {

    var passkeyAlias: (Data) -> String? = { _ in nil }
    var renamePasskeyAlias: (Data, String) throws -> Void = { _, _ in }
    @State private var renamingID: Data?
    @State private var aliasText = ""
    @State private var aliasRevision = 0
    let item:  VaultItem
    let login: LoginContent
    let onCopy: (String) -> Void
    /// Creates the tracker for the Verification Code card; nil hides the card (e.g. previews).
    var makeCodesViewModel: (() -> TOTPCodesViewModel)? = nil

    var removePasskey: ((Data) async throws -> Void)? = nil
    @Environment(\.vaultReadOnly) private var readOnly
    @Environment(\.itemEditBlockedReason) private var editBlockedReason
    @Environment(\.secretGate) private var gate
    @Environment(\.loginLinkOpener) private var linkOpener
    @Environment(\.passkeySetup) private var passkeySetup
    @State private var passkeySetupNote: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var pendingRemoval: Data?
    @State private var removalError: String?
    @State private var removing = false

    /// Loads provider logos for the "Sign in with" rows; nil (previews) shows no imported rows.
    var faviconLoader: FaviconLoader? = nil
    /// The item's own "Sign in with" link (`ItemDetailView.signInRow`), shown under the password.
    var signInRow: AnyView? = nil
    /// The logins a named provider can stand for, and how to open one.
    var signInTargets: ((_ provider: String, _ account: String?) -> [VaultItem])? = nil
    var openItem: ((VaultItem) -> Void)? = nil

    /// A positive priority with websites to apply to: the Websites card says so, and Custom
    /// Fields leaves its field out. Zero, negative or unreadable values stay ordinary fields;
    /// the editor always lists the field (and its Prefer on this site switch).
    private var shownPriority: (index: Int, priority: Int)? {
        guard !login.uris.isEmpty, FieldIntegrations.current.priority.isEnabled,
              let field = LoginMatchRanking.priorityField(in: login.customFields,
                                                          fieldNames: FieldIntegrations.current.readNames(.priority)),
              field.priority > 0 else { return nil }
        return field
    }

    /// Imported 1Password "sign in with" sections, shown in the card instead of as custom fields.
    private var importedSignIns: [SignInWithFields] {
        faviconLoader == nil ? [] : SignInWithFields.entries(in: login.customFields)
    }

    // A Credentials card is only meaningful when at least one credential field is present.
    private var hasCredentials: Bool {
        login.username?.isEmpty == false || login.password?.isEmpty == false || signInRow != nil || !importedSignIns.isEmpty
    }

    var offersPasskeySetup = false
    /// The sections to show: `ItemDetailView` asks for one at a time, between its own sections.
    var parts: [DetailPart]? = nil

    var body: some View {
        ForEach(parts ?? DetailLayout.parts(for: .login, in: ItemArrangement.shared.orders), id: \.self) { part in
            switch part {
            case .main:
                if hasCredentials || offersPasskeySetup {
                    ItemDetailSection("Credentials") {
                        ForEach(DetailLayout.fields(for: .login, in: .main, orders: ItemArrangement.shared.orders), id: \.self) { field in
                            switch field {
                            case "Username":
                        if let username = login.username, !username.isEmpty {
                            FieldRowView(
                                label:  "Username",
                                value:  username,
                                itemId: item.id,
                                onCopy: onCopy
                            )
                        }
                            case "Password":
                        if let password = login.password, !password.isEmpty {
                            FieldRowView(
                                label:    "Password",
                                value:    password,
                                itemId:   item.id,
                                isMasked: true,
                                onCopy:   onCopy
                            )
                        }
                            default: EmptyView()
                            }
                        }
                        if let signInRow { signInRow }
                        if let faviconLoader {
                            ForEach(importedSignIns.indices, id: \.self) { index in
                                let entry = importedSignIns[index]
                                SignInProviderRow(provider: entry.provider, account: entry.account ?? login.username,
                                                  faviconLoader: faviconLoader,
                                                  targets: signInTargets?(entry.provider, entry.account) ?? [], open: openItem, onCopy: onCopy)
                            }
                        }
                        if offersPasskeySetup { passkeySetupRow }
                    }
                }
            case .passkeys:
                if !login.passkeys.isEmpty {
                    ItemDetailSection("Passkey") {
                        ForEach(login.passkeys.indices, id: \.self) { index in
                            let passkey = login.passkeys[index]
                            passkeyRow(passkey)
                        }
                    }
                }

                if let removalError { InlineNotice(message: removalError, isError: true) }
            case .codes:
                if item.hasTOTPSeed, let makeCodesViewModel {
                    VerificationCodeCard(item: item, makeViewModel: makeCodesViewModel, onCopy: onCopy)
                }
            case .websites:
                if !login.uris.isEmpty {
                    ItemDetailSection("Websites") {
                        ForEach(login.uris.indices, id: \.self) { index in
                            let uri = login.uris[index]
                            URIRowView(uri: uri.uri, itemId: item.id, onCopy: onCopy)
                            // The editor sets a match rule per website; without this line the
                            // detail pane hid why AutoFill does (or never) offers the login.
                            if let match = uri.matchType {
                                Text(URIMatchLabel.detail(match))
                                    .font(Typography.utility)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, Spacing.rowHorizontal)
                            }
                        }
                        // The priority field is left out of Custom Fields below (`shownPriority`);
                        // this is where the detail says what it does.
                        if let priority = shownPriority?.priority {
                            Label(priority == 1 ? "Preferred for AutoFill on these websites"
                                                : "Preferred for AutoFill on these websites (priority \(priority))",
                                  systemImage: "star.circle")
                                .font(Typography.utility)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, Spacing.rowHorizontal)
                                .padding(.vertical, Spacing.rowVertical)
                                .accessibilityHint(LoginPreference.help)
                        }
                    }
                }
            case .notes:
                if let notes = login.notes, !notes.isEmpty {
                    ItemDetailSection("Notes") {
                        FieldRowView(label: "Notes", value: notes, itemId: item.id, isMultiLine: true, showsLabel: false, isSecret: true, onCopy: onCopy)
                    }
                }
            case .wifi:
                if let network = WiFiNetwork(customFields: login.customFields, itemName: item.name) {
                    WiFiNetworkSection(network: network, itemID: item.id, onCopy: onCopy)
                }
            case .custom:
                // Ungrouped fields, then one section per custom field section.
                CustomFieldGroupSections(fields: login.customFields, itemId: item.id, content: item.content,
                                         hiding: (faviconLoader == nil ? [] : SignInWithFields.fieldIndices(in: login.customFields))
                                            .union(WiFiNetwork.fieldIndices(in: login.customFields, itemName: item.name))
                                            .union(shownPriority.map { [$0.index] } ?? []), onCopy: onCopy)
                // Password History is in the item's History section (`ItemHistorySection`).
            default: EmptyView()
            }
        }
        .id(item.id)
        .alert("Rename Passkey", isPresented: Binding(get: { renamingID != nil }, set: { if !$0 { renamingID = nil } })) {
            TextField("Display name", text: $aliasText)
            Button("Cancel", role: .cancel) { renamingID = nil }
            Button("Save") {
                if let id = renamingID {
                    do { try renamePasskeyAlias(id, aliasText); aliasRevision += 1 }
                    catch { removalError = error.localizedDescription }
                }
                renamingID = nil
            }
        } message: { Text("A display name for your devices. Leave empty to use the website name.") }
        .confirmationDialog("Remove this passkey?", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            Button("Remove Passkey", role: .destructive) {
                guard let id = pendingRemoval, !item.isDeleted, !readOnly, !gate.isLocked, editBlockedReason == nil else { return }
                pendingRemoval = nil
                removing = true
                Task { @MainActor in
                    defer { removing = false }
                    do { try await removePasskey?(id) }
                    catch { removalError = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        }

    }

    /// One passkey as a row: a tile, the site and account, and an actions menu at the trailing
    /// edge, so Remove is a deliberate second step instead of a bare red button under the text.
    private func passkeyRow(_ passkey: PasskeySummary) -> some View {
        HStack(alignment: .center, spacing: Spacing.itemRowGap) {
            SymbolTile(symbol: "person.badge.key.fill", size: Spacing.itemRowIconSize)
            VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                let _ = aliasRevision
                let alias = passkey.credentialId.flatMap(passkeyAlias)
                Text(alias ?? passkey.rpId ?? "Unknown website")
                    .font(Typography.fieldValue)
                let subtitle = [alias == nil ? nil : passkey.rpId, passkey.userName, passkey.creationDate.map { "Created " + $0.formatted(date: .abbreviated, time: .omitted) }].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }.joined(separator: " · ")
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Typography.listSubtitle)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: Spacing.headerGap)
            if removing { ProgressView().controlSize(.small) }
            if !item.isDeleted, let credentialID = passkey.credentialId {
                Menu {
                    Button("Rename…", systemImage: "pencil") {
                        aliasText = passkeyAlias(credentialID) ?? ""
                        renamingID = credentialID
                    }
                    Button("Remove Passkey…", systemImage: "trash", role: .destructive) {
                        // A write outside the editor: re-prompt items verify first.
                        if gate.isLocked { gate.unlock? { pendingRemoval = credentialID } }
                        else { pendingRemoval = credentialID }
                    }
                    .vaultMutationControl()
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(removing)
                .help("Passkey actions")
                .accessibilityLabel("Actions for the passkey for \(passkey.rpId ?? "website")")
            }
        }
        .padding(.vertical, Spacing.formRowVertical)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Passkey for \(passkey.rpId ?? "unknown website")")
    }

    /// A website creates the passkey, on any site that offers one. With VaultPass already the
    /// AutoFill provider this opens the login's website, where the site's own "add a passkey"
    /// asks VaultPass to save it; otherwise it opens the setting that turns VaultPass on.
    private var passkeySetupRow: some View {
        VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) {
            Button {
                Task { await setUpPasskey() }
            } label: {
                // Names the site: an edited item could point a trusted-looking button elsewhere.
                Label {
                    VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) {
                        Text("Set Up Passkey…")
                        if let host = passkeySetupHost {
                            Text(verbatim: host).font(Typography.listSubtitle).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .multilineTextAlignment(.leading)
                } icon: {
                    Image(systemName: "person.badge.key")
                }
                .detailActionTarget()
            }
            // A row action inside a content card: an accent row, like Settings, not a glass
            // control (glass is for the layer floating above content, and grey glass read as disabled).
            .accentLinkButton()
            .frame(maxWidth: .infinity, alignment: .leading)
            .help("Opens the website to create a passkey there; VaultPass saves it. Turns on VaultPass in AutoFill & Passwords first if needed.")
            // The visible name first, so Voice Control's "Tap Set Up Passkey" finds it.
            .accessibilityLabel("Set Up Passkey on the website")
            .accessibilityValue(Text(verbatim: passkeySetupHost ?? ""))
            .font(Typography.fieldValue)
            if let passkeySetupNote {
                Text(passkeySetupNote)
                    .font(Typography.fieldLabel)
                    .secondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, Spacing.formRowVertical)
        // A note about the setting is stale once the user comes back from it.
        .onChange(of: scenePhase) { if scenePhase == .active { passkeySetupNote = nil } }
    }

    private var passkeySetupHost: String? {
        PasskeySetupOffer.website(for: login).flatMap(PasskeySetupOffer.host(of:))
    }

    private func setUpPasskey() async {
        guard let passkeySetup, let linkOpener else {
            showPasskeyNote("Passkey setup is not available here.")
            return
        }
        guard await passkeySetup.isProviderEnabled() else {
            showPasskeyNote("Turn on VaultPass in AutoFill & Passwords, then choose Set Up Passkey again.")
            await passkeySetup.openProviderSettings()
            return
        }
        guard let website = PasskeySetupOffer.website(for: login) else {
            showPasskeyNote("Add the website to this login first.")
            return
        }
        showPasskeyNote(linkOpener.open(website)
            ?? "On the website, sign in and add a passkey in its security settings. VaultPass offers to save it.")
    }

    /// Shown under the button and read out, as VoiceOver otherwise hears nothing after the tap.
    private func showPasskeyNote(_ note: String) {
        passkeySetupNote = note
        AccessibilityNotification.Announcement(note).post()
    }
}

/// How a website's AutoFill match rule reads in the detail pane. Same names as the editor's
/// "Match" picker; nil (the default rule) shows nothing.
nonisolated enum URIMatchLabel {
    static func title(_ match: URIMatchType) -> String {
        switch match {
        case .domain: "Domain"
        case .host: "Host"
        case .startsWith: "Starts With"
        case .exact: "Exact"
        case .regularExpression: "Regular Expression"
        case .never: "Never"
        }
    }

    static func detail(_ match: URIMatchType) -> String {
        match == .never ? "Match: Never (not offered by AutoFill)" : "Match: \(title(match))"
    }
}

// MARK: - Injection

nonisolated private struct PasskeySetupKey: EnvironmentKey {
    // Computed, so no shared stored default has to be Sendable.
    static var defaultValue: (any PasskeySetupOpening)? { nil }
}

extension EnvironmentValues {
    /// The system side of "Set Up Passkey…"; injected by the App layer (Data-layer implementation).
    var passkeySetup: (any PasskeySetupOpening)? {
        get { self[PasskeySetupKey.self] }
        set { self[PasskeySetupKey.self] = newValue }
    }
}

#if DEBUG
#Preview("Login", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        data.detail(data.items[0])
    }
}
#endif
