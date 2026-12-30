import SwiftUI

struct MergeItemsSheet: View {
    @ObservedObject var model: VaultBrowserViewModel
    let items: [VaultItem]
    @Environment(\.dismiss) private var dismiss
    @State private var keeper = ""
    @State private var saving = false

    private var keptID: String { keeper.isEmpty ? ItemMerge.defaultKeeper(items) ?? "" : keeper }
    private var reason: String? { model.mergeReason(items, keeping: keptID) }

    @ViewBuilder private var preview: some View {
        switch previewResult {
        case .success(let draft):
            Text(draft.name)
            ForEach(Array(draft.metadataFields.enumerated()), id: \.offset) { _, field in
                Label(InternalFieldName.label(field.name), systemImage: field.type == .hidden ? "lock" : "text.alignleft")
            }
            if case .login(let login) = draft.content {
                Text("\(login.uris.count) websites")
            }
            Text("Secrets remain hidden in this preview.").foregroundStyle(.secondary)
        case .failure(let error): Text(error.localizedDescription).foregroundStyle(.secondary)
        }
    }

    private var previewResult: Result<DraftVaultItem, Error> {
        Result { try ItemMerge.merge(items, keeping: keptID) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Item to keep", selection: Binding(get: { keptID }, set: { keeper = $0 })) {
                        ForEach(items) { item in Text(item.name).tag(item.id) }
                    }
                } header: {
                    Label("Keep an Item", systemImage: "square.stack.3d.up")
                } footer: {
                    VStack(alignment: .leading, spacing: Spacing.headerGap) {
                        Text("The selected item keeps its identity, folder, collections, favorite status, attachments, passkeys and history.")
                        Text("Websites, fields, tags and notes are combined. Conflicting credentials become custom fields.")
                    }
                }
                if reason == nil {
                    Section("Merged preview") { preview }
                }
                Section {
                    let kept = keptID
                    ForEach(items.filter { $0.id != kept }) { item in Text(item.name) }
                } header: {
                    Label("Move to Trash after saving", systemImage: "trash")
                } footer: {
                    Text("These items remain recoverable in Trash.")
                }
                if let reason { InlineNotice(message: reason, isError: false) }
                if let error = model.actionError { InlineNotice(message: error, isError: true).accessibilityLabel("Merge error: \(error)") }
            }
            .formStyle(.grouped)
            .navigationTitle("Merge Items")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Merging…" : "Merge") {
                        saving = true
                        Task {
                            if await model.mergeItems(ids: items.map(\.id), keeping: keptID) { dismiss() }
                            saving = false
                        }
                    }.disabled(saving || reason != nil)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: ControlMetrics.editorMinWidth, idealWidth: ControlMetrics.editorIdealWidth, minHeight: ControlMetrics.editorMinHeight)
        .presentationSizing(.fitted)
        #endif
        .overlay(alignment: .top) { if saving, let work = model.itemWork { ItemWorkHUD(work: work) } }
        .interactiveDismissDisabled(saving)
    }
}

#if DEBUG
#Preview("Merge Items Sheet") {
    CanvasPreview { data in
        MergeItemsSheet(model: data.vault, items: Array(data.items.prefix(2)))
    }
}
#endif
