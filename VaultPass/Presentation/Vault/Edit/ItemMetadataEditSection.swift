import SwiftUI

struct ItemMetadataEditSection: View {
    @EnvironmentObject private var iconTransaction: IconAttachmentTransaction
    @Binding var fields: [DraftCustomField]
    let items: [VaultItem]
    let itemID: String
    @Binding var pendingIconData: Data?
    var isCreating = false
    /// False where the item's own form shows Sign in with beside the username and password.
    var showsSignIn = true
    @State private var tagInput = ""
    @FocusState private var tagInputFocused: Bool

    /// The controls shown: a feature switched off in Settings has no control here, and its
    /// field (if any) edits as an ordinary custom field instead.
    static func visibleFeatures(_ configuration: FieldIntegrationSettings) -> [FieldIntegrationSettings.Feature] {
        [.signIn, .icon, .related].filter { configuration[$0].isEnabled }
    }

    var body: some View {
        // One read per render: the configuration sits behind a lock.
        let configuration = FieldIntegrations.current
        let visible = Self.visibleFeatures(configuration).filter { $0 != .signIn || showsSignIn }
        // Always shown: tags need no feature switch.
        Section("Item Metadata") {
            #if os(iOS)
            VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) { tagControls() }
                .padding(.vertical, Spacing.formRowVertical)
            if visible.contains(.signIn) {
                SignInWithField(fields: $fields, items: items, itemID: itemID)
            }
            if visible.contains(.icon) {
                VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) { iconControls() }
                    .padding(.vertical, Spacing.formRowVertical)
            }
            if visible.contains(.related) {
                RelatedItemsField(fields: $fields, items: items, itemID: itemID)
            }
            #else
            // One form row per control, each with its label on the leading side and its field
            // or menu on the trailing side, as the rest of the sheet.
            Group {
                tagControls()
                if visible.contains(.signIn) { SignInWithField(fields: $fields, items: items, itemID: itemID) }
                if visible.contains(.icon) { iconControls() }
                if visible.contains(.related) { RelatedItemsField(fields: $fields, items: items, itemID: itemID) }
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

    /// The same icon editor as the sheet header and the detail pane (`ItemIconEditor`): upload,
    /// paste, drop, web address, symbol or remove. Uploads go through the sheet's transaction.
    @ViewBuilder
    private func iconControls() -> some View {
        let control = DraftItemIconControl(fields: $fields, pendingIconData: $pendingIconData, itemID: itemID,
                                           isCreating: isCreating, transaction: iconTransaction,
                                           item: items.first { $0.id == itemID }, fallbackSymbol: "photo",
                                           showsSummary: true)
        #if os(iOS)
        Text("Icon").font(Typography.fieldLabel).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
        control
        #else
        LabeledContent("Icon") { control }
        #endif
    }
}

#if DEBUG
#Preview("Item Metadata Edit Section", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[0]), isPresented: .constant(true))
    }
}
#endif
