import SwiftUI

// The two fields that point at other items of the vault, "Sign in with" and "Related items".
// Both show what is chosen in the form and choose in the same searchable list of every item.

// MARK: - Options

/// What the item picker lists, built once when it opens.
nonisolated enum ItemPickerOptions {
    static let itemPrefix = "item:"
    static let providerPrefix = "provider:"

    /// The vault's items by name, without deleted and excluded ones. The subtitle tells items of
    /// the same name apart: the account, else the website.
    static func options(_ items: [VaultItem], excluding ids: Set<String>, loginsOnly: Bool = false) -> [PickerOption] {
        items.compactMap { item -> PickerOption? in
            guard !item.isDeleted, !ids.contains(item.id) else { return nil }
            guard case .login(let login) = item.content else {
                return loginsOnly ? nil : PickerOption(id: itemPrefix + item.id, title: item.name,
                                                       subtitle: item.displayType.displayName)
            }
            let hosts = login.uris.compactMap { URL(string: $0.uri)?.host() ?? ($0.uri.isEmpty ? nil : $0.uri) }
            let account = login.username.flatMap { $0.isEmpty ? nil : $0 }
            return PickerOption(id: itemPrefix + item.id, title: item.name, subtitle: account ?? hosts.first,
                                keywords: hosts)
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// - Parameter current: a provider saved by another client is listed too, so it can be found.
    static func signIn(_ items: [VaultItem], itemID: String, current: String) -> [PickerOptionSection] {
        var providers = SignInProviders.names
        if !current.isEmpty, !current.hasPrefix(itemPrefix), !providers.contains(current) { providers.append(current) }
        return [
            PickerOptionSection(id: "providers", title: "Providers",
                                options: providers.map { PickerOption(id: providerPrefix + $0, title: $0) }),
            PickerOptionSection(id: "logins", title: "Logins",
                                options: options(items, excluding: [itemID], loginsOnly: true)),
        ]
    }

    /// Items related when the picker opened come first, so they can be found and removed.
    static func related(_ items: [VaultItem], itemID: String, current: [String]) -> [PickerOptionSection] {
        let all = options(items, excluding: [itemID])
        let chosen = Set(current.map { itemPrefix + $0 })
        return [
            PickerOptionSection(id: "chosen", title: "Related", options: all.filter { chosen.contains($0.id) }),
            PickerOptionSection(id: "items", title: "All Items", options: all.filter { !chosen.contains($0.id) }),
        ]
    }

    /// The stored "Sign in with" value for a chosen option, and back.
    static func signInValue(_ option: String) -> String {
        option.hasPrefix(providerPrefix) ? String(option.dropFirst(providerPrefix.count)) : option
    }
    static func signInOption(_ value: String) -> String? {
        value.isEmpty ? nil : value.hasPrefix(itemPrefix) ? value : providerPrefix + value
    }
}

/// `OptionPickerList` with each item's own icon.
private struct ItemPickerList: View {
    let prompt: String
    let items: [VaultItem]
    let selected: Set<String>
    let load: () -> [PickerOptionSection]
    let choose: (String) -> Void
    @State private var itemsByID: [String: VaultItem] = [:]

    var body: some View {
        OptionPickerList(prompt: prompt, selected: selected, load: load, choose: choose) { option in
            if option.id.hasPrefix(ItemPickerOptions.providerPrefix) {
                SignInChoiceRow(choice: .init(provider: option.title, account: nil))
            } else {
                SignInChoiceRow(choice: .init(name: option.title, subtitle: option.subtitle,
                                              item: itemsByID[String(option.id.dropFirst(ItemPickerOptions.itemPrefix.count))],
                                              domain: nil))
            }
        }
        .onAppear { itemsByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
}

// MARK: - Sign in with

/// One chosen account, shown as the detail view shows it (logo, name, account). Imported
/// 1Password "sign in with" fields are its value until something else is chosen; choosing
/// replaces them, so the item keeps one answer.
struct SignInWithField: View {
    @Binding var fields: [DraftCustomField]
    let items: [VaultItem]
    let itemID: String
    @State private var showsPicker = false

    var body: some View {
        // One read per render: the configuration sits behind a lock.
        let configuration = FieldIntegrations.current
        let value = ItemMetadata.storedValue(.signIn, in: fields, configuration: configuration)
        let chosen = choice(value)
        LabeledContent("Sign in with") {
            HStack(spacing: Spacing.itemRowGap) {
                Button { showsPicker = true } label: {
                    if let chosen {
                        HStack(spacing: Spacing.headerGap) {
                            SignInChoiceRow(choice: chosen)
                            PickerChevron()
                        }
                    } else {
                        PickerValueLabel(text: "Choose a login or provider", isPlaceholder: true)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Sign in with")
                .accessibilityValue(chosen.map { [$0.name, $0.subtitle].compactMap { $0 }.joined(separator: ", ") } ?? "None")
                .accessibilityHint("Opens a searchable list of logins and providers")
                .accessibilityIdentifier(AccessibilityID.Edit.signInWith)
                if let chosen {
                    RemoveLinkButton(label: "Remove Sign in with \(chosen.name)") { set("", configuration) }
                }
            }
        }
        #if os(iOS)
        .labeledContentStyle(.vertical)
        #endif
        .pickerPresentation(isPresented: $showsPicker, title: "Sign in with") {
            ItemPickerList(prompt: "Search logins and providers", items: items,
                           selected: Set([ItemPickerOptions.signInOption(value)].compactMap { $0 }),
                           load: { ItemPickerOptions.signIn(items, itemID: itemID, current: value) }) { option in
                set(ItemPickerOptions.signInValue(option), configuration)
                showsPicker = false
            }
        }
    }

    private func set(_ value: String, _ configuration: FieldIntegrationSettings) {
        // The imported fields the control stood for give way to the chosen value (or to none);
        // any other field of their section is left alone.
        let imported = SignInWithFields.managedIndices(in: fields.map(\.customField))
        var updated = fields.enumerated().filter { !imported.contains($0.offset) }.map(\.element)
        ItemMetadata.set(configuration[.signIn].fieldName, value: value, in: &updated, configuration: configuration)
        fields = updated
        let shown = choice(value)
        AccessibilityNotification.Announcement(shown.map { "Sign in with \($0.name)" } ?? "Sign in with removed").post()
    }

    private func choice(_ value: String) -> SignInChoice? {
        if value.hasPrefix(ItemPickerOptions.itemPrefix) {
            let id = String(value.dropFirst(ItemPickerOptions.itemPrefix.count))
            guard let item = items.first(where: { $0.id == id && !$0.isDeleted }) else {
                return SignInChoice(name: "Unavailable login", subtitle: nil, item: nil, domain: nil)
            }
            return SignInChoice(item: item)
        }
        if !value.isEmpty { return SignInChoice(provider: value, account: nil) }
        return SignInWithFields.entries(in: fields.map(\.customField)).first
            .map { SignInChoice(provider: $0.provider, account: $0.account) }
    }
}

// MARK: - Related items

/// The related items, each with its icon, and a button that opens the item picker. Checking an
/// item there relates it at once; "Done" closes the list.
struct RelatedItemsField: View {
    @Binding var fields: [DraftCustomField]
    let items: [VaultItem]
    let itemID: String
    @State private var showsPicker = false

    var body: some View {
        let configuration = FieldIntegrations.current
        let related = Self.ids(ItemMetadata.storedValue(.related, in: fields, configuration: configuration))
        LabeledContent("Related items") {
            VStack(alignment: .leading, spacing: Spacing.compact) {
                ForEach(ItemLinks.resolve(related, in: items)) { link in
                    HStack(spacing: Spacing.itemRowGap) {
                        SignInChoiceRow(choice: link.item.map(SignInChoice.init(item:))
                            ?? SignInChoice(name: "Unavailable item", subtitle: nil, item: nil, domain: nil))
                        RemoveLinkButton(label: "Remove \(link.item?.name ?? "unavailable item")") {
                            set(related.filter { $0 != link.id }, configuration)
                        }
                    }
                }
                Button { showsPicker = true } label: {
                    Label(related.isEmpty ? "Add Related Items" : "Edit Related Items", systemImage: "plus")
                        .detailActionTarget()
                        .foregroundStyle(AccentStyle.text)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier(AccessibilityID.Edit.relatedItems)
            }
        }
        #if os(iOS)
        .labeledContentStyle(.vertical)
        #endif
        .pickerPresentation(isPresented: $showsPicker, title: "Related Items", closeTitle: "Done") {
            ItemPickerList(prompt: "Search items", items: items,
                           selected: Set(related.map { ItemPickerOptions.itemPrefix + $0 }),
                           load: { ItemPickerOptions.related(items, itemID: itemID, current: related) }) { option in
                let id = String(option.dropFirst(ItemPickerOptions.itemPrefix.count))
                set(related.contains(id) ? related.filter { $0 != id } : related + [id], configuration)
            }
        }
    }

    private func set(_ ids: [String], _ configuration: FieldIntegrationSettings) {
        ItemMetadata.set(configuration[.related].fieldName, value: ids.joined(separator: ","), in: &fields,
                         configuration: configuration)
    }

    static func ids(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// Stored item IDs matched to the vault, in stored order and without repeats.
enum ItemLinks {
    struct Link: Identifiable {
        let id: String
        /// Nil when the item was deleted or is not in this vault.
        let item: VaultItem?
    }

    static func resolve(_ ids: [String], in items: [VaultItem]) -> [Link] {
        guard !ids.isEmpty else { return [] }
        let wanted = Set(ids)
        let found = Dictionary(items.lazy.filter { wanted.contains($0.id) && !$0.isDeleted }.map { ($0.id, $0) },
                               uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }.map { Link(id: $0, item: found[$0]) }
    }
}

private struct RemoveLinkButton: View {
    let label: String
    let action: () -> Void

    var body: some View {
        Button(label, systemImage: "xmark.circle.fill", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            #if os(iOS)
            .frame(minWidth: ControlMetrics.listRowMinHeight, minHeight: ControlMetrics.listRowMinHeight)
            .contentShape(Rectangle())
            #endif
    }
}

// MARK: - Rows

/// What "Sign in with" points at, ready to show: a login of the vault or a named provider.
struct SignInChoice {
    let name: String
    let subtitle: String?
    let item: VaultItem?
    let domain: String?

    init(name: String, subtitle: String?, item: VaultItem?, domain: String?) {
        self.name = name; self.subtitle = subtitle; self.item = item; self.domain = domain
    }

    init(item: VaultItem) {
        var username: String?
        if case .login(let login) = item.content { username = login.username }
        self.init(name: item.name, subtitle: SignInAccountRow.accountText(account: username, itemName: item.name),
                  item: item, domain: nil)
    }

    init(provider: String, account: String?) {
        self.init(name: provider, subtitle: account, item: nil,
                  domain: SignInWithFields.providerDomain(provider) ?? SignInProviders.website(for: provider)?.host())
    }
}

/// One login or provider in the Sign in with editor, laid out as a list row.
struct SignInChoiceRow: View {
    let choice: SignInChoice
    @Environment(\.itemFaviconLoader) private var faviconLoader

    var body: some View {
        HStack(spacing: Spacing.itemRowGap) {
            logo.frame(width: Spacing.itemRowIconSize, height: Spacing.itemRowIconSize).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                Text(choice.name).font(Typography.listTitle).foregroundStyle(.primary)
                if let subtitle = choice.subtitle {
                    Text(subtitle).font(Typography.listSubtitle).secondaryText()
                }
            }
            .lineLimit(1)
            Spacer(minLength: Spacing.none)
        }
        .frame(minHeight: ControlMetrics.listRowMinHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var logo: some View {
        if let item = choice.item, let faviconLoader {
            VaultItemIcon(row: ItemListRow(item: item, orgName: nil), faviconLoader: faviconLoader)
        } else if let domain = choice.domain, let faviconLoader {
            FaviconView(domain: domain, itemType: .login, loader: faviconLoader, size: Spacing.itemRowIconSize)
        } else {
            SymbolTile(symbol: choice.item == nil ? "person.crop.circle.badge.checkmark" : "key")
        }
    }
}

#if DEBUG
#Preview("Item Link Fields", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[0]), isPresented: .constant(true))
    }
}
#endif
