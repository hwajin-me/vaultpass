import AppKit
import SwiftUI

nonisolated struct QuickAccessEntry: Identifiable, Equatable {
    let section: String
    let item: VaultItem
    var id: String { item.id }
}

nonisolated enum QuickAccessPolicy {
    static let limit = 20
    /// ⌘1 to ⌘9 pick the first nine entries.
    static let numberedShortcuts = 9

    static func results(_ items: [VaultItem], unlocked: Bool) -> [VaultItem] {
        unlocked ? Array(items.prefix(limit)) : []
    }

    /// Quick Access has no page, so the default vault context applies (Settings › Vault
    /// Contexts): its items first, or only them. No contexts: the order is unchanged.
    static func contextOrdered(_ items: [VaultItem], configuration: VaultContextConfiguration,
                               accountID: String?) -> [VaultItem] {
        guard !configuration.isEmpty else { return items }
        let context = VaultContextResolver(configuration: configuration).context(forHost: nil)
        return VaultContextRanking.ranking(items, context: context, accountID: accountID)
    }
    /// What Return (and ⌘1–9) does for an item, as the hint says it: the primary action, or
    /// "Open in VaultPass" when there is none or the item first asks for the master password
    /// (`perform` opens re-prompt items instead of copying their secrets).
    static func returnTitle(for action: VaultMenuAction?, reprompt: Int) -> String {
        guard let action, reprompt == 0 || !action.requiresVerification else { return "Open in VaultPass" }
        // "Copy Password" reads as "Copy password" in the hint line.
        let words = action.rawValue.split(separator: " ")
        return ([String(words.first ?? "")] + words.dropFirst().map { $0.lowercased() }).joined(separator: " ")
    }

    /// Arrow keys stop at the ends instead of wrapping.
    static func move(_ index: Int, by offset: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(index + offset, 0), count - 1)
    }
    /// With no query: recently used first, then favorites not already listed. With a query:
    /// the search results. Never more than `limit` rows.
    static func entries(query: String, recents: [VaultItem], results: [VaultItem]) -> [QuickAccessEntry] {
        guard query.isEmpty else {
            return results.prefix(limit).map { QuickAccessEntry(section: "Results", item: $0) }
        }
        let recent = recents.prefix(limit).map { QuickAccessEntry(section: "Recently Used", item: $0) }
        let recentIDs = Set(recent.map(\.id))
        let favorites = results.filter { !recentIDs.contains($0.id) }
            .map { QuickAccessEntry(section: "Favorites", item: $0) }
        return Array((recent + favorites).prefix(limit))
    }
}

struct MenuBarContent: View {
    @ObservedObject var root: RootViewModel
    let search: any SearchVaultUseCase
    @ObservedObject var generator: PasswordGeneratorViewModel
    let generateCode: any GenerateTOTPCodeUseCase
    let faviconLoader: FaviconLoader
    /// Ends the app, unlike Command-Q, which only closes the windows.
    let quitCompletely: () -> Void
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var entries: [QuickAccessEntry] = []
    @State private var highlighted = 0
    @State private var visible = false
    @State private var error: String?
    /// A search is running and no results are shown yet: says so instead of "No Results".
    @State private var searching = false
    @State private var feedback: String?
    @State private var feedbackTask: Task<Void, Never>?

    private var current: VaultItem? { entries.indices.contains(highlighted) ? entries[highlighted].item : nil }

    private func open(_ item: VaultItem? = nil) {
        if let item {
            root.vaultBrowserVM.itemSelection = item
            root.vaultBrowserVM.recordUse(item.id)
        }
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
        dismiss()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            if root.isVaultUnlocked { unlocked } else { locked }
        }
        .padding(Spacing.rowHorizontal)
        .frame(width: ControlMetrics.quickAccessWidth)
        // The menu bar panel is its own window root (no window chrome modifier).
        .interfaceAppearance()
        .onAppear { visible = true; focused = true }
        .onDisappear { visible = false; clear() }
        .onChange(of: root.isVaultUnlocked) { _, unlocked in if !unlocked { clear() } }
        // The revision re-runs the search after a sync, so entries never show removed items.
        .task(id: "\(visible)-\(root.isVaultUnlocked)-\(root.vaultBrowserVM.itemsRevision)-\(query)") {
            guard visible, root.isVaultUnlocked else { clear(); return }
            searching = true
            defer { if !Task.isCancelled { searching = false } }
            do {
                if !query.isEmpty { try await Task.sleep(for: .milliseconds(150)) }
                // The same ranked engine as the main window; concealed values are never searched here.
                let scope: SidebarSelection = query.isEmpty ? .favorites : .allItems
                let items: [VaultItem]
                if let ranked = search as? any RankedSearchVaultUseCase {
                    items = try await ranked.search(query, in: scope, includeConcealed: false).items
                } else {
                    items = try await search.execute(query: query, in: scope)
                }
                guard !Task.isCancelled, visible, root.isVaultUnlocked else { return }
                let contexts = VaultContextStore().configuration()
                let account = root.accountSwitcher.activeID
                let recents = QuickAccessPolicy.contextOrdered(root.vaultBrowserVM.recentItems,
                                                               configuration: contexts, accountID: account)
                let ordered = QuickAccessPolicy.contextOrdered(items, configuration: contexts, accountID: account)
                entries = QuickAccessPolicy.entries(query: query, recents: recents,
                                                    results: QuickAccessPolicy.results(ordered, unlocked: true))
                highlighted = 0
                error = nil
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                entries = []
                self.error = "Search unavailable. Open VaultPass to retry."
            }
        }
    }

    @ViewBuilder private var locked: some View {
        Label("VaultPass Is Locked", systemImage: "lock").font(Typography.listTitle)
        Button("Open VaultPass to Unlock") { open() }.keyboardShortcut(.defaultAction)
        Divider()
        footer
    }

    @ViewBuilder private var unlocked: some View {
        // A glass search capsule, like the system search fields on macOS 26. The panel itself
        // keeps the menu bar window's own background: glass on it would be a second layer.
        HStack(spacing: Spacing.headerGap) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search vault", text: $query, prompt: Text("Search vault"))
                .textFieldStyle(.plain)
                .focused($focused)
                .accessibilityLabel("Search vault")
            .onSubmit { if let current { perform(primaryAction(for: current), item: current) } }
            .onKeyPress(.downArrow) { highlighted = QuickAccessPolicy.move(highlighted, by: 1, count: entries.count); return .handled }
                .onKeyPress(.upArrow) { highlighted = QuickAccessPolicy.move(highlighted, by: -1, count: entries.count); return .handled }
        }
        .padding(.horizontal, Spacing.rowHorizontal)
        .padding(.vertical, Spacing.headerGap)
        .glassSurface(Capsule())
        if entries.isEmpty && searching {
            HStack(spacing: Spacing.headerGap) {
                ProgressView().controlSize(.small)
                Text("Searching…").font(Typography.listSubtitle).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else if entries.isEmpty {
            NativeEmptyState(title: query.isEmpty ? "Nothing Here Yet" : "No Results",
                             symbol: query.isEmpty ? "clock" : "magnifyingglass",
                             message: query.isEmpty ? "Recently used items and favorites appear here. Type to search your vault." : "No items match “\(query)”.")
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    // One container, so the selection glass moves from row to row as one shape.
                    GlassEffectContainer(spacing: Spacing.none) {
                    LazyVStack(alignment: .leading, spacing: Spacing.none) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            if index == 0 || entries[index - 1].section != entry.section {
                                Text(entry.section).font(Typography.fieldLabel)
                                    .foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                                    .padding(.horizontal, Spacing.headerGap)
                                    .padding(.top, index == 0 ? Spacing.none : Spacing.headerGap)
                            }
                            row(entry.item, index: index, selected: index == highlighted).id(entry.id)
                        }
                    }
                    }
                }
                .frame(height: ControlMetrics.quickAccessListHeight)
                .onChange(of: highlighted) { if let current { proxy.scrollTo(current.id) } }
            }
            Text(current.map { "↑↓ Select   ↩ \(returnTitle(for: $0))   ⌘1–9 By row number   ⌘↩ Open in VaultPass" }
                 ?? "↑↓ Select   ⌘↩ Open in VaultPass")
                .font(Typography.utility).foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        // Invisible, keyboard-only twins. Each one is also reachable in the row's action menu.
        Group {
            Button("Open in VaultPass") { open(current) }.keyboardShortcut(.return, modifiers: .command)
            ForEach(0..<min(entries.count, QuickAccessPolicy.numberedShortcuts), id: \.self) { index in
                Button("Use result \(index + 1)") {
                    let item = entries[index].item
                    highlighted = index
                    perform(primaryAction(for: item), item: item)
                }
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
            }
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        if let feedback {
            Label(feedback, systemImage: "checkmark.circle.fill")
                .font(Typography.bannerText)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true) // announced by the vault view model
        }
        if let error { InlineNotice(message: error, isError: true) }
        if let message = generator.errorMessage { InlineNotice(message: message, isError: true) }
        Divider()
        HStack {
            Button("Lock", systemImage: "lock") { clear(); root.lockVault() }
            Button(root.vaultBrowserVM.isReadOnly ? "Reconnect" : "Sync", systemImage: "arrow.triangle.2.circlepath") {
                Task { await root.vaultBrowserVM.syncNow() }
            }.disabled(!root.vaultBrowserVM.canSync)
            Button("Generate Password", systemImage: "wand.and.stars") {
                generator.generate()
                generator.copyToClipboard()
                showFeedback("Copied Generated Password")
            }
        }.controlSize(.small)
        footer
    }

    private var footer: some View {
        HStack {
            Button("Open VaultPass") { open() }
            Spacer()
            Button("Settings…") { openSettings(); NSApp.activate(ignoringOtherApps: true); dismiss() }
            Button("Quit Completely") { quitCompletely() }
        }.buttonStyle(.borderless)
    }

    private func row(_ item: VaultItem, index: Int, selected: Bool) -> some View {
        HStack(spacing: Spacing.headerGap) {
            Button { open(item) } label: {
                ItemRowView(item: item, faviconLoader: faviconLoader)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            }.buttonStyle(.plain)
            if index < QuickAccessPolicy.numberedShortcuts {
                Text("⌘\(index + 1)").font(Typography.utility.monospacedDigit()).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            Menu {
                VaultItemActions(item: item, readOnly: true,
                                 supported: [.username, .password, .code, .website, .openWebsite, .openAndFill],
                                 permissions: root.vaultBrowserVM.permissions(for: item)) { perform($0, item: item) }
                Divider()
                // Favorites are the panel's default list, so they are managed here too.
                Button(VaultMenuAction.favorite.title(for: item), systemImage: VaultMenuAction.favorite.symbol(for: item)) {
                    toggleFavorite(item)
                }
                .disabled(root.vaultBrowserVM.isReadOnly
                          || root.vaultBrowserVM.permissions(for: item).blockedReason(for: .favorite) != nil)
                Button("Open in VaultPass", systemImage: "macwindow") { open(item) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Actions for \(item.name)")
        }
        .padding(.horizontal, Spacing.headerGap)
        .glassRowHighlight(selected)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(index < QuickAccessPolicy.numberedShortcuts
            ? "Command \(index + 1): \(returnTitle(for: item).lowercased())" : "")
    }

    private func returnTitle(for item: VaultItem) -> String {
        QuickAccessPolicy.returnTitle(for: primaryAction(for: item), reprompt: item.reprompt)
    }

    /// Return copies the password; items without one open instead of doing nothing.
    private func primaryAction(for item: VaultItem) -> VaultMenuAction? {
        VaultMenuAction.available(item: item, readOnly: true).contains(.password)
            && root.vaultBrowserVM.permissions(for: item).viewSecrets ? .password : nil
    }

    private func clear() {
        query = ""; entries = []; highlighted = 0; error = nil; searching = false
        feedbackTask?.cancel(); feedback = nil
    }

    /// `announce` is false when the vault view model already announced the copy.
    private func showFeedback(_ text: String, announce: Bool = true) {
        feedback = text
        if announce { AccessibilityNotification.Announcement(text).post() }
        feedbackTask?.cancel()
        feedbackTask = Task {
            do { try await Task.sleep(for: FeedbackTiming.copiedVisible) } catch { return }
            feedback = nil
        }
    }

    /// Toggles Favorite on the current item, not the snapshot the row was built from: a sync
    /// may have changed it while the panel was open.
    private func toggleFavorite(_ snapshot: VaultItem) {
        guard let item = root.vaultBrowserVM.currentItem(id: snapshot.id), !item.isDeleted else {
            error = "This item is no longer available."
            return
        }
        if root.vaultBrowserVM.isReadOnly {
            error = VaultAccessError.readOnly.localizedDescription
            return
        }
        if let reason = root.vaultBrowserVM.permissions(for: item).blockedReason(for: .favorite) {
            error = reason
            return
        }
        root.vaultBrowserVM.toggleFavorite(item: item)
    }

    private func perform(_ action: VaultMenuAction?, item snapshot: VaultItem) {
        guard let action else { open(snapshot); return }
        // Entries are snapshots; a sync while the panel is open may have deleted the item,
        // added re-prompt or revoked access. Authorise and copy from the current item only.
        guard let item = root.vaultBrowserVM.currentItem(id: snapshot.id), !item.isDeleted else {
            error = "This item is no longer available."
            return
        }
        // Secrets of re-prompt items are copied from the main window after verification.
        guard item.reprompt == 0 || !action.requiresVerification else { open(item); return }
        // Keyboard shortcuts bypass the disabled menu item, so state the collection's reason.
        if let reason = root.vaultBrowserVM.permissions(for: item).blockedReason(for: action) {
            error = reason
            return
        }
        guard visible, root.isVaultUnlocked,
              VaultMenuAction.available(item: item, readOnly: true).contains(action),
              case .login(let login) = item.content else { return }
        let vault = root.vaultBrowserVM
        switch action {
        case .username: if let value = login.username { vault.copy(value, label: action.copiedLabel, itemID: item.id) }
        case .password: if let value = login.password { vault.copy(value, label: action.copiedLabel, itemID: item.id) }
        case .website: if let value = login.uris.first?.uri { vault.copy(value, label: action.copiedLabel, itemID: item.id) }
        case .openAndFill:
            Task {
                switch await SafariAppBridge.openAndFill(item) {
                case .fillingInSafari:
                    vault.recordUse(item.id)
                    dismiss()
                case .openedWithoutFill: showFeedback("Opened — use VaultPass in Safari to fill")
                case .nothingToOpen: break
                }
            }
            return
        case .openWebsite:
            if let value = login.uris.first?.uri, let url = URL(string: value) {
                vault.recordUse(item.id)
                NSWorkspace.shared.open(url)
                dismiss()
            }
            return
        case .code:
            if let seed = login.totp {
                Task {
                    do {
                        let code = try await generateCode.execute(seed: seed, at: Date())
                        guard visible, root.isVaultUnlocked else { return }
                        vault.copy(code.copyValue, label: action.copiedLabel, itemID: item.id)
                        showFeedback("Copied \(action.copiedLabel ?? "")", announce: false)
                    } catch { self.error = "One-time code unavailable." }
                }
            }
            return
        default: return
        }
        showFeedback(action.copiedLabel.map { "Copied \($0)" } ?? "Copied", announce: false)
    }
}

#if DEBUG
#Preview("Menu Bar Content") {
    CanvasPreview { data in
        MenuBarContent(root: data.root, search: data.container.searchVaultUseCase, generator: PasswordGeneratorViewModel(provider: CryptographicRandomnessProvider()), generateCode: data.container.generateTOTPCodeUseCase, faviconLoader: data.container.faviconLoader, quitCompletely: {})
    }
}
#endif
