import SwiftUI
import UniformTypeIdentifiers

struct ItemMetadataEditSection: View {
    @EnvironmentObject private var iconTransaction: IconAttachmentTransaction
    @Binding var fields: [DraftCustomField]
    let items: [VaultItem]
    let itemID: String
    @Binding var pendingIconData: Data?
    var isCreating = false
    @State private var signInSearch = ""
    @State private var relatedSearch = ""
    @State private var tagInput = ""
    @FocusState private var tagInputFocused: Bool

    /// A feature's value as the editor shows it: read under the configured, earlier or default
    /// name, written under the configured name (Settings > Custom Fields).
    private func value(_ feature: FieldIntegrationSettings.Feature,
                       _ configuration: FieldIntegrationSettings) -> Binding<String> {
        Binding(get: { ItemMetadata.storedValue(feature, in: fields, configuration: configuration) },
                set: { ItemMetadata.set(configuration[feature].fieldName, value: $0, in: &fields,
                                        configuration: configuration) })
    }

    private func related(_ configuration: FieldIntegrationSettings) -> [String] {
        ItemMetadataEditSection.relatedIDs(ItemMetadata.storedValue(.related, in: fields, configuration: configuration))
    }

    static func relatedIDs(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// The controls shown: a feature switched off in Settings has no control here, and its
    /// field (if any) edits as an ordinary custom field instead.
    static func visibleFeatures(_ configuration: FieldIntegrationSettings) -> [FieldIntegrationSettings.Feature] {
        [.signIn, .icon, .related].filter { configuration[$0].isEnabled }
    }

    var body: some View {
        // One read per render: the configuration sits behind a lock.
        let configuration = FieldIntegrations.current
        let visible = Self.visibleFeatures(configuration)
        // Always shown: tags need no feature switch.
        Section("Item Metadata") {
            #if os(iOS)
            VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) { tagControls() }
                .padding(.vertical, Spacing.formRowVertical)
            if visible.contains(.signIn) {
                VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) { signInControls(configuration) }
                    .padding(.vertical, Spacing.formRowVertical)
            }
            if visible.contains(.icon) {
                VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) { iconControls(configuration) }
                    .padding(.vertical, Spacing.formRowVertical)
            }
            if visible.contains(.related) {
                VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) { relatedControls(configuration) }
                    .padding(.vertical, Spacing.formRowVertical)
            }
            #else
            // One form row per control, each with its label on the leading side and its field
            // or menu on the trailing side, as the rest of the sheet.
            Group {
                tagControls()
                if visible.contains(.signIn) { signInControls(configuration) }
                if visible.contains(.icon) { iconControls(configuration) }
                if visible.contains(.related) { relatedControls(configuration) }
            }
            .font(Typography.fieldValue)
            #endif
        }
    }

    // MARK: Tags

    /// The item's tags, read and written only through `ItemTags`, which owns their field.
    private var tags: [String] { ItemTags.tags(in: fields.map(\.customField)) }

    private func setTags(_ tags: [String]) {
        let updated = DraftCustomField.rebuilding(ItemTags.setting(tags, in: fields.map(\.customField)), preserving: fields)
        if updated != fields { fields = updated }
    }

    /// Tokens typed so far: split on commas and new lines, trimmed, without empty ones and
    /// without tags the item already has (case-insensitive).
    static func adding(_ input: String, to tags: [String]) -> [String] {
        var result = tags
        var seen = Set(tags.map { $0.lowercased() })
        for part in input.split(whereSeparator: { $0 == "," || $0.isNewline }) {
            let tag = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty, seen.insert(tag.lowercased()).inserted else { continue }
            result.append(tag)
        }
        return result
    }

    /// A token field: each tag is a removable token; typing a comma or pressing Return turns
    /// the text into tokens, and Delete in an empty box removes the last one.
    @ViewBuilder
    private func tagControls() -> some View {
        let current = tags
        #if os(iOS)
        Text("Tags").font(Typography.fieldLabel).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
        #endif
        if !current.isEmpty {
            DetailTagLayout {
                ForEach(current, id: \.self) { tag in
                    ItemTag(title: tag, remove: { setTags(current.filter { $0 != tag }) })
                }
            }
        }
        TextField(text: $tagInput, prompt: Text("Add tags, separated by commas")) { Text("Tags") }
                .focused($tagInputFocused)
                .accessibilityLabel("Add tags")
                .accessibilityHint("Type a tag and press Return. Separate several with commas.")
                .onSubmit(commitTags)
                .onChange(of: tagInput) { if tagInput.contains(",") { commitTags() } }
                .onKeyPress(.delete) {
                    guard tagInput.isEmpty, let last = current.last else { return .ignored }
                    setTags(Array(current.dropLast()))
                    AccessibilityNotification.Announcement("Removed tag \(last)").post()
                    return .handled
                }
    }

    private func commitTags() {
        let current = tags
        let updated = Self.adding(tagInput, to: current)
        tagInput = ""
        if updated != current { setTags(updated) }
        tagInputFocused = true
    }

    @ViewBuilder
    private func signInControls(_ configuration: FieldIntegrationSettings) -> some View {
        let signIn = value(.signIn, configuration)
        let linked = linkedName(signIn.wrappedValue)
        Picker("Sign in with", selection: signIn) {
            Text("None").tag("")
            if signIn.wrappedValue.hasPrefix("item:") {
                Text("Linked: " + linked).tag(signIn.wrappedValue)
            }
            ForEach(providers(current: signIn.wrappedValue), id: \.self) { Text($0).tag($0) }
        }
        if !signIn.wrappedValue.isEmpty {
            ItemTag(title: signIn.wrappedValue.hasPrefix("item:") ? linked : signIn.wrappedValue,
                    remove: { signIn.wrappedValue = "" })
        }
        TextField(text: $signInSearch, prompt: Text("Search login items")) { Text("Link a login") }
        ForEach(ItemLinkSearch.matches(signInSearch, in: items, excluding: [itemID], loginsOnly: true)) { candidate in
            Button(candidate.name, systemImage: "link") {
                signIn.wrappedValue = "item:" + candidate.id
                signInSearch = ""
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Sign in with \(candidate.name)")
        }
    }

    /// The same icon editor as the sheet header and the detail pane (`ItemIconEditor`): upload,
    /// paste, drop, web address, symbol or remove. Uploads go through the sheet's transaction.
    @ViewBuilder
    private func iconControls(_ configuration: FieldIntegrationSettings) -> some View {
        let control = DraftItemIconControl(fields: $fields, pendingIconData: $pendingIconData, itemID: itemID,
                                           isCreating: isCreating, transaction: iconTransaction,
                                           item: items.first { $0.id == itemID }, fallbackSymbol: "photo",
                                           showsSummary: true)
        #if os(iOS)
        Text("Icon").font(Typography.fieldLabel).accessibilityAddTraits(.isHeader)
        control
        #else
        LabeledContent("Icon") { control }
        #endif
    }

    @ViewBuilder
    private func relatedControls(_ configuration: FieldIntegrationSettings) -> some View {
        let relatedValue = value(.related, configuration)
        let related = related(configuration)
        #if os(iOS)
        Text("Related items").font(Typography.fieldLabel).accessibilityAddTraits(.isHeader)
        #endif
        ForEach(ItemLinkSearch.links(related, in: items)) { link in
            ItemTag(title: link.title ?? "Unavailable item", remove: {
                relatedValue.wrappedValue = related.filter { $0 != link.id }.joined(separator: ",")
            })
        }
        TextField(text: $relatedSearch, prompt: Text("Search items to relate")) { Text("Related items") }
        ForEach(ItemLinkSearch.matches(relatedSearch, in: items, excluding: Set(related + [itemID]))) { item in
            Button(item.name, systemImage: "plus.circle") {
                relatedValue.wrappedValue = (related + [item.id]).joined(separator: ",")
                relatedSearch = ""
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Relate \(item.name)")
        }
    }

    private func linkedName(_ signIn: String) -> String {
        guard signIn.hasPrefix("item:") else { return "" }
        let id = String(signIn.dropFirst(5))
        return items.first(where: { $0.id == id && !$0.isDeleted })?.name ?? "Unavailable login"
    }
    /// The providers the Safari flow knows, plus a value saved by another client so it stays
    /// selectable instead of disappearing from the picker.
    private func providers(current: String) -> [String] {
        let known = SignInProviders.names
        guard !current.isEmpty, !current.hasPrefix("item:"), !known.contains(current) else { return known }
        return known + [current]
    }
}

/// The editor re-renders on every keystroke, so it must never build a control per vault item.
/// Candidates appear only for a query and stop at `limit`.
enum ItemLinkSearch {
    static let limit = 8

    struct Link: Identifiable {
        let id: String
        /// Nil when the item was deleted or is not in this vault.
        let title: String?
    }

    static func matches(_ query: String, in items: [VaultItem], excluding ids: Set<String>,
                        loginsOnly: Bool = false) -> [VaultItem] {
        // Folded like the vault search (case, accents, width, kana), every word must match.
        let words = SearchFolding.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        return Array(items.lazy.filter { item in
            guard !item.isDeleted, !ids.contains(item.id) else { return false }
            if loginsOnly { guard case .login = item.content else { return false } }
            let name = SearchFolding.fold(item.name)
            return words.allSatisfy { name.contains($0) }
        }.prefix(limit))
    }

    static func links(_ ids: [String], in items: [VaultItem]) -> [Link] {
        guard !ids.isEmpty else { return [] }
        let wanted = Set(ids)
        let names = Dictionary(items.lazy.filter { wanted.contains($0.id) && !$0.isDeleted }.map { ($0.id, $0.name) },
                               uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }.map { Link(id: $0, title: names[$0]) }
    }
}
