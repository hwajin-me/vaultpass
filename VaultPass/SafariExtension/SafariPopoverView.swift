import AppKit
import SwiftUI

/// The Safari toolbar popover. Keyboard: type to search, ↓ moves into the list, ↑/↓ choose,
/// Return fills, Escape closes (or cancels a question).
struct SafariPopoverView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var model: SafariPopoverModel
    @State private var selection: String?
    @FocusState private var focus: Focus?
    /// The row under the pointer (`safariRowGlass`).
    @State private var hovered: String?
    @Environment(\.safariDisplay) private var display

    private enum Focus: Hashable { case search, list }
    private struct IconRequest: Equatable {
        let listing: UInt64
        let ids: [String]
    }

    var body: some View {
        let icons = IconRequest(listing: model.listing, ids: model.rowsAreProvisional ? [] : model.visibleRows.map(\.itemID))
        VStack(alignment: .leading, spacing: Spacing.rowHorizontal) {
            header
            Divider()
            content
        }
        .padding(Spacing.rowHorizontal)
        .frame(width: ControlMetrics.safariPopoverWidth)
        .fixedSize(horizontal: true, vertical: true)
        // A solid surface under the rows: the popover's own glass let the page show through
        // and made the list hard to read. The row highlights stay glass.
        .background(Color(nsColor: .windowBackgroundColor), ignoresSafeAreaEdges: .all)
        .onChange(of: model.visibleRows.map(\.id)) { _, ids in
            // A choice made in the list survives rows that are added or narrowed around it.
            if focus == .list, let selection, ids.contains(selection) { return }
            selection = model.preselected
        }
        // The popover closes moments later: VoiceOver says it rather than leaving it on screen.
        .onChange(of: model.announcement) { _, text in
            if let text { AccessibilityNotification.Announcement(text).post() }
        }
        // Each opening starts loading: re-read Settings > Appearance from the app then.
        // Settings > Appearance with the Safari display settings on top (`SafariPopoverDisplay`).
        .safariPopoverAppearance(reloadingOn: model.origin == nil)
        // Icons the app already holds for the listed items; nothing is fetched from here.
        .task(id: icons) { await SafariIconStore.shared.load(itemIDs: icons.ids) }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: Spacing.headerGap) {
            VaultPassExtensionIcon()
                .frame(width: Spacing.itemRowIconSize + Spacing.itemRowGap, height: Spacing.itemRowIconSize + Spacing.itemRowGap)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                Text("VaultPass").font(Typography.sectionHeader.weight(.semibold))
                if let origin = model.origin {
                    Text(origin).font(Typography.listSubtitle).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                if let hint = model.vaultContext.hint {
                    Text(hint).font(Typography.utility).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                        .accessibilityLabel("Vault context: " + hint)
                }
            }
            Spacer()
            if !model.contexts.isEmpty { contextSwitcher }
            if model.isPrivate {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.secondary)
                    .help("Private window: VaultPass’s extension writes nothing about this page.")
                    .accessibilityLabel("Private window")
            }
            Button { model.perform { await $0.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                .buttonBorderShape(.circle)
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .keyboardShortcut("r", modifiers: .command)
                .help("Refresh")
                .accessibilityLabel("Refresh")
        }
    }

    /// "Work ▾": this window's vault context. "Automatic" follows the site rules and default.
    private var contextSwitcher: some View {
        Menu {
            Picker("Vault Context", selection: contextSelection) {
                Text("Automatic (site rules)").tag(VaultContextChoice.automatic)
                Divider()
                ForEach(model.contexts) { context in
                    Label(context.name, systemImage: context.symbol).tag(VaultContextChoice.context(id: context.id))
                }
                Divider()
                Text("No Context").tag(VaultContextChoice.noContext)
            }
            .pickerStyle(.inline)
        } label: {
            Text(model.vaultContext.context?.name ?? "No Context").font(Typography.utility)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.window == nil || model.busy)
        .help("Vault context for this window. Its logins come first; Automatic follows your site rules.")
        .accessibilityLabel("Vault context")
        .accessibilityValue(model.vaultContext.hint ?? "")
    }

    private var contextSelection: Binding<VaultContextChoice> {
        Binding(get: { model.contextChoice }, set: { choice in
            model.perform { await $0.chooseContext(choice) }
        })
    }

    // MARK: - Content

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            skeleton
        case .notWebPage:
            message("Open a web page to fill from VaultPass.", systemImage: "globe")
        case .noAccess:
            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                message("Safari hasn’t given VaultPass access to this website.", systemImage: "lock.shield")
                Text("Select VaultPass Safari AutoFill, allow access to this website, then reload the page.")
                    .font(Typography.utility).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                // The only way forward from here, so it is the prominent action.
                if let notice = model.notice {
                    message(notice.text, systemImage: "exclamationmark.triangle", isError: true)
                }
                Button { model.perform { await $0.openExtensionSettings() } } label: {
                    Label(model.busy ? "Opening Settings…" : "Open Extension Settings", systemImage: "gearshape")
                }
                .disabled(model.busy)
                .buttonStyle(.borderedProminent)
            }
        case .needsReload:
            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                message("Reload this page so VaultPass can see its forms. Pages that were open before you allowed VaultPass need one reload.", systemImage: "arrow.clockwise")
                if let notice = model.notice {
                    message(notice.text, systemImage: notice.isError ? "exclamationmark.triangle" : "info.circle", isError: notice.isError)
                }
                Button("Reload Page") { model.perform { await $0.reloadPage() } }
                    .modifier(FloatingActionStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .accessibilityHint("Reloads this page in Safari and closes the VaultPass popover.")
            }
        case .locked:
            VStack(alignment: .leading, spacing: Spacing.itemRowGap) {
                if model.waitingForUnlock {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Waiting for VaultPass…")
                        Spacer()
                        Button("Open App") { model.openVaultPass() }
                    }
                } else {
                    message("Unlock to see logins for this site.", systemImage: "lock.fill")
                    HStack {
                        Button("Unlock VaultPass") { model.perform { await $0.requestUnlock() } }
                            .modifier(FloatingActionStyle(prominent: true))
                            .keyboardShortcut(.defaultAction)
                        Button("Open App") { model.openVaultPass() }
                    }
                }
            }
        case .busy:
            message("VaultPass is busy. This list refreshes by itself.", systemImage: "hourglass")
        case .notRunning:
            stateWithApp("VaultPass is not running. Open it and unlock your vault.", systemImage: "app.dashed")
        case .bridgeFailed:
            stateWithApp("VaultPass couldn’t open its connection for Safari the last time it started. Quit and reopen VaultPass; if this keeps happening, restart your Mac.", systemImage: "exclamationmark.triangle")
        case .untrusted:
            message("VaultPass could not be verified. Install VaultPass and its Safari extension from the same signed build.", systemImage: "exclamationmark.shield", isError: true)
        case .ready:
            ready
        }
        if model.offersLoginActions && model.phase == .locked { loginActions }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: Spacing.rowHorizontal) {
            HStack(spacing: Spacing.itemRowGap) {
                Label("AutoFill", systemImage: Self.icon(model.kind))
                    .font(Typography.fieldLabelProminent)
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Fill", selection: kindSelection) {
                    ForEach([SafariFillKind.login, .otp, .card, .identity]) { Text($0.title).tag($0) }
                    Divider()
                    ForEach(SafariFillKind.documents) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityLabel("AutoFill category")
            }
            if !model.rows.isEmpty { searchField }
            if let checking = model.provisionalStatus {
                // Rows remembered from the last opening: visible, but not filled until VaultPass
                // has confirmed them for this page.
                HStack(spacing: Spacing.headerGap) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(checking).font(Typography.utility).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(checking)
                .accessibilityAddTraits(.updatesFrequently)
            }
            if let prompt = model.prompt { promptPanel(prompt) }
            if let passkey = model.passkeySignIn { passkeySignIn(passkey) }
            if model.suggestsNewPassword { newPassword }
            if model.passkeySignIn == nil, !model.passkeyRows.isEmpty { passkeys }
            if !model.rows.isEmpty { list }
            if !model.frameChoices.isEmpty { frameChoices }
            if let notice = model.notice {
                if let title = notice.title, model.rows.isEmpty {
                    emptyLogins(title, detail: notice.text)
                } else {
                    message(notice.text, systemImage: notice.isError ? "exclamationmark.triangle" : "info.circle", isError: notice.isError)
                }
            }
            if let hint = model.hint {
                Text(hint).font(Typography.utility).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let signIn = model.signInNotice {
                Text(signIn).font(Typography.utility).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Sign-in status: " + signIn)
            }
            if model.offersLoginActions { loginActions }
        }
        .onAppear { focus = model.rows.isEmpty ? nil : .search }
        // Rows often arrive after the popover opened (the app lists them): typing searches then too,
        // unless the user already moved into the list.
        .onChange(of: model.rows.isEmpty) { _, empty in
            if !empty, focus == nil { focus = .search }
        }
        // ⌘F returns to the search field from the list, as in the app.
        .background {
            Button("Find") { if !model.rows.isEmpty { focus = .search } }
                .keyboardShortcut("f", modifiers: .command)
                // Without a list there is no search field: ⌘F then goes on to Safari.
                .disabled(model.rows.isEmpty)
                // Invisible but in the view tree: a `.hidden()` button may not take its shortcut.
                .opacity(0)
                .frame(width: Spacing.none, height: Spacing.none)
                .accessibilityHidden(true)
        }
    }

    /// A glass search capsule, like Quick Access and the system search fields on macOS 26. The
    /// popover keeps Safari's own background: glass on the whole panel would be a second layer.
    private var searchField: some View {
        HStack(spacing: Spacing.headerGap) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search", text: $model.search, prompt: Text("Search"))
                .textFieldStyle(.plain)
                .focused($focus, equals: .search)
                .onKeyPress(.downArrow) {
                    selection = model.visibleRows.first?.id
                    focus = .list
                    return .handled
                }
                .accessibilityLabel("Search items")
        }
        .padding(.horizontal, Spacing.rowHorizontal)
        .padding(.vertical, Spacing.headerGap)
        .glassSurface(Capsule())
    }

    /// Only a choice made here is remembered: the model's own guess from the page must not
    /// overwrite the user's last kind or trigger a second listing.
    private var kindSelection: Binding<SafariFillKind> {
        Binding(get: { model.kind }, set: { kind in
            guard kind != model.kind else { return }
            model.kind = kind
            model.perform { await $0.kindChanged() }
        })
    }

    private var selectedRow: SafariPopoverModel.Row? {
        selection.flatMap { id in model.visibleRows.first { $0.id == id } }
    }

    private func activate(_ row: SafariPopoverModel.Row) {
        guard !row.used, !model.busy else { return }
        model.perform { await $0.choose(row) }
    }

    /// Shown at once while the page is read and the app lists: the shape of the last list,
    /// so the popover never waits empty and nothing jumps when rows arrive.
    private var skeleton: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            ForEach(0..<model.placeholderCount, id: \.self) { _ in
                HStack(spacing: Spacing.itemRowGap) {
                    Image(systemName: Self.icon(model.kind)).frame(width: Spacing.itemRowIconSize).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                        Text(verbatim: "Placeholder item name").font(Typography.listTitle)
                        Text(verbatim: "placeholder@example.com").font(Typography.listSubtitle)
                    }
                }
            }
        }
        .redacted(reason: .placeholder)
        .padding(.vertical, Spacing.compact)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading")
    }

    /// A sign-up form: the generator comes before the logins already saved for this site.
    private var newPassword: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Text("This form asks for a new password.").font(Typography.bannerText)
            Button("Generate and Fill a Password") { model.perform { await $0.generatePassword() } }
                .modifier(FloatingActionStyle(prominent: true))
                .disabled(model.busy)
                .help("Fills a new password from VaultPass’s generator into this form, then offers to save it.")
        }
    }

    /// Sign-in frames of other sites on this page, offered by name only: choosing one lists the
    /// logins saved for that frame's own site.
    private var frameChoices: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            ForEach(model.frameChoices, id: \.self) { origin in
                Button {
                    model.perform { await $0.chooseLoginFrame(origin) }
                } label: {
                    Label(SafariLoginFrames.choiceTitle(origin), systemImage: "rectangle.inset.filled.and.person.filled")
                }
                .modifier(FloatingActionStyle())
                .disabled(model.busy)
                .help("This page signs in inside a frame from \(origin). VaultPass lists the logins saved for that site and fills only that frame.")
            }
        }
    }

    /// The top row when the page offers its own passkey sign-in and VaultPass holds a passkey for
    /// the site: starts that sign-in on the page; macOS then shows its passkey sheet.
    private func passkeySignIn(_ passkey: SafariPasskeyLookup) -> some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Button {
                model.perform { await $0.signInWithPasskey() }
            } label: {
                Label("Sign in with passkey", systemImage: "person.badge.key")
            }
            .modifier(FloatingActionStyle(prominent: true))
            .disabled(model.busy)
            .help("Starts this page’s passkey sign-in. Choose the passkey in the macOS sheet; VaultPass signs in without your password.")
            .accessibilityHint(passkey.subtitle.map { "Passkey for \($0)" } ?? "Uses the passkey VaultPass holds for this site")
            if let subtitle = passkey.subtitle {
                Text(subtitle).font(Typography.utility).foregroundStyle(.secondary).lineLimit(1)
                    .accessibilityHidden(true)
            }
        }
    }

    /// Passkeys come before passwords. macOS performs the sign-in, so this only says how.
    private var passkeys: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            ForEach(model.passkeyRows) { row in
                Label {
                    Text(["Passkey: \(row.title)", row.subtitle].compactMap { $0 }.joined(separator: " · ")).lineLimit(1)
                } icon: {
                    Image(systemName: "person.badge.key")
                }
                .font(Typography.listTitle)
            }
            Text(model.passkeyHelp).font(Typography.utility).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    /// A scroll view rather than a `List`: the system list draws its own opaque selection,
    /// which would sit under the glass highlight as a second one. The keys a list gives for
    /// free are handled here: ↑/↓ move, ↑ on the first row returns to the search field,
    /// Return fills.
    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // One container, so the highlight glass moves from row to row as one shape.
                GlassEffectContainer(spacing: Spacing.none) {
                    LazyVStack(alignment: .leading, spacing: Spacing.none) {
                        ForEach(model.visibleRows) { row in
                            listRow(row, selected: row.id == selection).id(row.id)
                        }
                    }
                }
            }
            .frame(minHeight: ControlMetrics.listRowMinHeight,
                   maxHeight: min(ControlMetrics.safariPopoverListHeight,
                                  CGFloat(max(1, model.visibleRows.count)) * (ControlMetrics.listRowMinHeight + Spacing.pageTop)))
            .scrollBounceBehavior(.basedOnSize)
            .focusable()
            // The highlighted row already shows where the keys act; a ring around the whole
            // list would be a second indicator.
            .focusEffectDisabled()
            .focused($focus, equals: .list)
            .onKeyPress(.downArrow) { moveSelection(by: 1); return .handled }
            .onKeyPress(.upArrow) {
                if selection == model.visibleRows.first?.id { focus = .search } else { moveSelection(by: -1) }
                return .handled
            }
            .onKeyPress(.return) {
                guard let row = selectedRow else { return .ignored }
                activate(row)
                return .handled
            }
            .onChange(of: selection) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Matching items")
    }

    private func listRow(_ row: SafariPopoverModel.Row, selected: Bool) -> some View {
        // Logins carry their reveal and copy actions (`SafariRowWithActions`).
        SafariRowWithActions(row: row) { rowView(row) }
            .padding(.horizontal, Spacing.headerGap)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                selection = row.id
                activate(row)
            }
            .foregroundStyle(row.used ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
            .safariRowGlass(selected: selected, hovered: hovered == row.id && !row.used)
            .onHover { inside in
                if inside { hovered = row.id } else if hovered == row.id { hovered = nil }
            }
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { activate(row) }
    }

    /// Clamped at both ends, like a list: a move past the last row stays on it.
    private func moveSelection(by offset: Int) {
        let rows = model.visibleRows
        guard !rows.isEmpty else { return }
        let current = selection.flatMap { id in rows.firstIndex { $0.id == id } }
        let next = current.map { min(max($0 + offset, 0), rows.count - 1) } ?? 0
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
            selection = rows[next].id
        }
    }

    private func rowView(_ row: SafariPopoverModel.Row) -> some View {
        HStack(alignment: .top, spacing: Spacing.itemRowGap) {
            // Settings > General > Safari: icon source and fallback, or no icon at all.
            SafariRowIconView(row: row)
            VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                HStack(spacing: Spacing.small) {
                    Text(row.title).font(Typography.listTitle).fontDesign(display.fontDesign.design).lineLimit(1)
                    if row.favorite {
                        Image(systemName: "star.fill").foregroundStyle(.yellow).font(Typography.listSubtitle)
                            .accessibilityLabel("Favorite")
                    }
                    if row.passkey && model.passkeyRows.isEmpty {
                        Image(systemName: "person.badge.key").foregroundStyle(.secondary).font(Typography.listSubtitle)
                            .help("Has a passkey for this site")
                            .accessibilityLabel("Has a passkey for this site")
                    }
                }
                // One secondary line, so every row keeps the same compact height: the account, then
                // where it was saved and the badge. The passkey shows as a symbol by the title.
                if let line = secondaryLine(row) {
                    Text(line).font(Typography.listSubtitle).foregroundStyle(.secondary).lineLimit(1)
                }
                if let note = row.automaticNote {
                    Text(note).font(Typography.utility).lineLimit(2).help(note)
                }
            }
        }
        // Without icons the rows are compact.
        .padding(.vertical, display.showIcons ? Spacing.compact : Spacing.none)
        .accessibilityElement(children: .combine)
        .accessibilityHint(row.used ? "Already used. Choose Refresh for a new list." : "Fills this item into the page.")
    }

    private func secondaryLine(_ row: SafariPopoverModel.Row) -> String? {
        let parts = [row.signIn ?? row.subtitle, row.savedHost.map { "Saved for \($0)" }, row.badge]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func icon(_ kind: SafariFillKind) -> String {
        switch kind {
        case .login: "person.crop.circle"
        case .otp: "number"
        case .card: "creditcard"
        case .identity: "person.text.rectangle"
        default: "doc.text"
        }
    }

    /// Secondary actions under the list: neutral glass, so they never outrank filling an item.
    private func emptyLogins(_ title: String, detail: String) -> some View {
        VStack(spacing: Spacing.headerGap) {
            Image(systemName: "key.horizontal")
                .font(Typography.screenHeading).foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(title).font(Typography.sectionHeader.weight(.semibold))
            Text(detail).font(Typography.bannerText).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.pageMargin)
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius))
        .accessibilityElement(children: .combine)
    }

    private var loginActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.itemRowGap) { loginButtons }
            VStack(spacing: Spacing.itemRowGap) { loginButtons }
        }
        .controlSize(.large)
        .disabled(model.busy)
    }

    private var saveLoginButton: some View {
        Button { model.perform { await $0.saveLogin() } } label: {
            Label("Save Login…", systemImage: "plus").fixedSize().frame(maxWidth: .infinity)
        }
        .accessibilityLabel("Save Login from Page")
        .help("Reads the username and password you typed on this page; you finish saving in VaultPass.")
    }

    @ViewBuilder private var loginButtons: some View {
        if model.notice?.title != nil {
            saveLoginButton.buttonStyle(.borderedProminent)
        } else {
            saveLoginButton.buttonStyle(.bordered)
        }
        if !model.suggestsNewPassword {
            Button { model.perform { await $0.generatePassword() } } label: {
                Label("Generate Password", systemImage: "wand.and.stars").fixedSize().frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .help("Fills a new password from VaultPass’s generator into this sign-up form, then offers to save it.")
        }
    }

    private func promptPanel(_ prompt: SafariPopoverModel.Prompt) -> some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            Text(prompt.message).font(Typography.bannerText).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: Spacing.small) {
                ForEach(Array(prompt.choices.enumerated()), id: \.offset) { index, label in
                    Button(label) { model.answer(index == prompt.choices.count - 1 ? nil : index) }
                        // The default choice (Return) is the prominent one; the rest stay neutral.
                        .modifier(FloatingActionStyle(prominent: shortcut(index, of: prompt.choices.count) == .defaultAction))
                        .keyboardShortcut(shortcut(index, of: prompt.choices.count))
                }
            }
        }
        .padding(Spacing.rowHorizontal)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: ControlMetrics.monogramCornerRadius))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    /// The first choice is the default action, the last one cancels (see `Prompt.choices`).
    private func shortcut(_ index: Int, of count: Int) -> KeyboardShortcut? {
        if index == count - 1 { return .cancelAction }
        return index == 0 ? .defaultAction : nil
    }

    private func stateWithApp(_ text: String, systemImage: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            message(text, systemImage: systemImage)
            Button("Open VaultPass") { model.openVaultPass() }
                .modifier(FloatingActionStyle(prominent: true))
                .keyboardShortcut(.defaultAction)
        }
    }

    private func message(_ text: String, systemImage: String, isError: Bool = false) -> some View {
        Label(text, systemImage: systemImage)
            .font(Typography.bannerText)
            .foregroundStyle(isError ? Color.red : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(text)
    }
}

#if DEBUG
@MainActor
private final class CanvasChannel: SafariFrameChannel {
    func activeTab() async -> SafariTabID? { nil }
    func tabs(in window: SafariWindowID) async -> [SafariTabID] { [] }
    func windows() async -> [SafariWindowID] { [] }
    func window(of tab: SafariTabID) async -> SafariWindowID? { nil }
    func info(of tab: SafariTabID) async -> SafariPageInfo? { nil }
    func send(_ name: String, _ payload: [String: SafariJSON], to tab: SafariTabID,
              expectedOrigin: String?, timeout: Duration) async throws -> [String: SafariJSON] { [:] }
    func send(_ name: String, _ payload: [String: SafariJSON], to tab: SafariTabID,
              expectedOrigin: String?, timeout: Duration,
              gate: @MainActor () async -> Bool) async throws -> [String: SafariJSON] { [:] }
    func reload(_ tab: SafariTabID) async throws {}
    func events() -> AsyncStream<SafariPageEvent> { AsyncStream { $0.finish() } }
    func broadcast(_ name: String, _ payload: [String: SafariJSON], to tab: SafariTabID,
                   expectedOrigin: String, window: Duration, expected: Int) async throws -> [[String: SafariJSON]] { [] }
    func sendToDocument(_ name: String, _ payload: [String: SafariJSON], to tab: SafariTabID,
                        expectedOrigin: String, timeout: Duration) async throws -> [String: SafariJSON] { [:] }
}

#Preview("Safari · No tab") {
    SafariPopoverView(model: SafariPopoverModel(.init(channel: CanvasChannel(), defaults: InMemoryDefaults())))
}
#endif
