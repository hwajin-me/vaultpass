import SwiftUI

/// Settings > Custom Fields: which custom fields drive VaultPass features, and their names.
struct CustomFieldSettingsPane: View {
    @ObservedObject var viewModel: SettingsSyncViewModel

    var body: some View {
        Form {
            Section {
                Text(Self.introduction).foregroundStyle(.secondary)
            }
            ForEach(FieldIntegrationSettings.Feature.allCases) { feature in
                FieldIntegrationSection(viewModel: viewModel, feature: feature)
            }
        }
        .formStyle(.grouped)
    }

    static let introduction = """
        VaultPass reads these custom fields to show extra features. They are ordinary text fields, \
        so other Bitwarden apps keep them and you can fill them by hand. Renaming a field does \
        not change your items: values saved under earlier names keep working, and an item moves \
        to the new name the next time you save it.
        """
}

/// Help text and an example of the value format each feature accepts.
nonisolated enum FieldIntegrationHelp {
    static func summary(_ feature: FieldIntegrationSettings.Feature) -> String {
        switch feature {
        case .signIn:
            "Shows how you sign in to this login. Accepts a provider name such as Google or Apple, or item:<item ID> to link another item in this vault."
        case .icon:
            "Shows a custom icon. Accepts an https image address, sf:<SF Symbol name>, or attachment:<attachment ID> for an image uploaded to the item."
        case .related:
            "Lists other items under Related Items. Accepts item IDs separated by commas."
        case .itemType:
            "Shows the item as a passport, licence or another type with its own fields. Accepts a type name such as "
                + ItemTemplate.allCases.prefix(4).map(\.rawValue).joined(separator: ", ")
                + ". The type's own fields keep names starting with vaultpass:<type>."
        case .expiry:
            "Security Check warns when this date passes. Accepts a date as YYYY-MM-DD. Names such as Expiry date and Valid until are recognised as well."
        case .priority:
            "Logins with a higher number are offered first on their site. Accepts a whole number; logins without one count as 0."
        }
    }

    static func example(_ feature: FieldIntegrationSettings.Feature) -> String {
        switch feature {
        case .signIn: "Google"
        case .icon: "https://example.com/logo.png  or  sf:key.fill"
        case .related: "1d5e…, 8a0c…"
        case .itemType: ItemTemplate.allCases.first?.rawValue ?? "passport"
        case .expiry: "2027-03-31"
        case .priority: "10"
        }
    }
}

private struct FieldIntegrationSection: View {
    @ObservedObject var viewModel: SettingsSyncViewModel
    let feature: FieldIntegrationSettings.Feature
    @State private var draft = ""
    @State private var edited = false
    /// Shown after a save that took a name from another feature's earlier names.
    @State private var notice: String?

    private var integration: FieldIntegrationSettings.Integration { viewModel.settings.fieldIntegrations[feature] }

    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var problem: String? {
        edited ? viewModel.settings.fieldIntegrations.renameProblem(feature, to: trimmedDraft) : nil
    }

    var body: some View {
        Section {
            Toggle("Use \(feature.title)", isOn: Binding(
                get: { integration.isEnabled },
                set: { enabled in viewModel.edit { $0.fieldIntegrations[feature].isEnabled = enabled } }
            ))
            TextField("Field name", text: Binding(get: { draft }, set: { draft = $0; edited = true }))
                .onSubmit(save)
                .accessibilityLabel("\(feature.title) field name")
                .accessibilityHint("Press Return to save.")
            if let problem { InlineNotice(message: problem, isError: true) }
            if let notice { InlineNotice(message: notice, isError: false) }
            if !integration.previousNames.isEmpty {
                LabeledContent("Also reads") { Text(verbatim: integration.previousNames.joined(separator: ", ")) }
                    .accessibilityLabel("\(feature.title) also reads earlier names")
            }
            HStack {
                Button("Save Name", action: save)
                    .modifier(FloatingActionStyle(prominent: true))
                    .disabled(!edited || problem != nil || trimmedDraft == integration.fieldName)
                    .accessibilityLabel("Save \(feature.title) field name")
                Button("Reset to Default") {
                    draft = feature.defaultName
                    edited = true
                    save()
                }
                .modifier(FloatingActionStyle())
                .disabled(integration.fieldName == feature.defaultName)
                .accessibilityLabel("Reset \(feature.title) field name to \(feature.defaultName)")
            }
            LabeledContent("Example value") { Text(verbatim: FieldIntegrationHelp.example(feature)).textSelection(.enabled) }
        } header: {
            Text(feature.title)
        } footer: {
            Text(FieldIntegrationHelp.summary(feature)
                 + (integration.isEnabled ? "" : " Off: the field shows and edits as an ordinary custom field; nothing is deleted."))
        }
        .onAppear { draft = integration.fieldName; edited = false }
        // Follow changes from another Mac unless the user is typing.
        .onChange(of: integration.fieldName) { _, name in if !edited { draft = name } }
    }

    private func save() {
        let current = viewModel.settings.fieldIntegrations
        guard current.renameProblem(feature, to: trimmedDraft) == nil else { edited = true; return }
        let (next, notice) = current.renaming(feature, to: trimmedDraft)
        draft = trimmedDraft
        edited = false
        self.notice = notice
        if next != current { viewModel.edit { $0.fieldIntegrations = next } }
    }
}

#if DEBUG
#Preview("CustomFieldSettings") {
    CanvasPreview { data in
        CustomFieldSettingsPane(viewModel: data.container.settingsSyncViewModel)
    }
}
#endif
