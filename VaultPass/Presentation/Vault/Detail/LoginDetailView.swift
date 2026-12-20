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
    @Environment(\.openURL) private var openURL
    @State private var pendingRemoval: Data?
    @State private var removalError: String?
    @State private var removing = false

    /// Loads provider logos for the "Sign in with" rows; nil (previews) shows no imported rows.
    var faviconLoader: FaviconLoader? = nil
    /// The item's own "Sign in with" link (`ItemDetailView.signInRow`), shown under the password.
    var signInRow: AnyView? = nil

    /// Imported 1Password "sign in with" sections, shown in the card instead of as custom fields.
    private var importedSignIns: [SignInWithFields] {
        faviconLoader == nil ? [] : SignInWithFields.entries(in: login.customFields)
    }

    // A Credentials card is only meaningful when at least one credential field is present.
    private var hasCredentials: Bool {
        login.username?.isEmpty == false || login.password?.isEmpty == false || signInRow != nil || !importedSignIns.isEmpty
    }

    /// Found once per item and vault revision by the owner (`computePasskeyOffer`).
    var offersPasskeySetup = false
    /// The sections to show: `ItemDetailView` asks for one at a time, between its own sections.
    var parts: [DetailPart]? = nil

    static func computePasskeyOffer(item: VaultItem, relatedItems: [VaultItem]) -> Bool {
        guard case .login(let login) = item.content else { return false }
        guard login.passkeys.isEmpty else { return false }
        // A marker is evidence of an external credential, not locally usable key material.
        if login.customFields.contains(where: { $0.name.localizedCaseInsensitiveContains("passkey") }) { return false }
        let hosts = login.uris.compactMap { URL(string: $0.uri)?.host?.lowercased() }
        return !relatedItems.contains { other in
            guard other.id != item.id, !other.isDeleted, case .login(let candidate) = other.content else { return false }
            return candidate.passkeys.contains { passkey in
                guard let rp = passkey.rpId?.lowercased(), !rp.isEmpty else { return false }
                return hosts.contains { $0 == rp || $0.hasSuffix("." + rp) }
            }
        }
    }

    struct PasskeyOfferKey: Equatable {
        let item: VaultItem
        let revision: Int
    }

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
                                                  faviconLoader: faviconLoader, onCopy: onCopy)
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
                    }
                }
            case .notes:
                if let notes = login.notes, !notes.isEmpty {
                    ItemDetailSection("Notes") {
                        FieldRowView(label: "Notes", value: notes, itemId: item.id, isMultiLine: true, showsLabel: false, isSecret: true, onCopy: onCopy)
                    }
                }
            case .custom:
                // Ungrouped fields, then one section per custom field section.
                CustomFieldGroupSections(fields: login.customFields, itemId: item.id, content: item.content,
                                         hiding: faviconLoader == nil ? [] : SignInWithFields.fieldIndices(in: login.customFields), onCopy: onCopy)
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
                guard let id = pendingRemoval, !readOnly, !gate.isLocked, editBlockedReason == nil else { return }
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
            if let credentialID = passkey.credentialId {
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

    /// A website creates the passkey; this opens the setting that lets VaultPass store it.
    private var passkeySetupRow: some View {
        Button {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Passwords-Settings.extension") { openURL(url) }
        } label: {
            Label("Set Up Passkey…", systemImage: "person.badge.key")
                .detailActionTarget()
        }
        // A row action inside a content card: an accent row, like Settings, not a glass
        // control (glass is for the layer floating above content, and grey glass read as disabled).
        .accentLinkButton()
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("Turn on VaultPass in AutoFill & Passwords settings, then create the passkey on the website")
        .accessibilityLabel("Set up a passkey in AutoFill & Passwords settings")
        .font(Typography.fieldValue)
        .padding(.vertical, Spacing.formRowVertical)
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
