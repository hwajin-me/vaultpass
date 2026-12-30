import SwiftUI

/// Chooses the symbol a folder shows in the sidebar, the item labels and the move menus.
struct FolderIconPicker: View {
    let folder: Folder
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss
    private let arrangement = ItemArrangement.shared

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: ControlMetrics.folderIconCell))], spacing: Spacing.headerGap) {
                    ForEach(symbols, id: \.self) { symbol in cell(symbol) }
                }
                .padding(Spacing.pageMargin)
                if symbols.isEmpty { ContentUnavailableView.search(text: query) }
            }
            .searchable(text: $query, prompt: "Search symbols")
            .navigationTitle("Icon for \(folder.name)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .destructiveAction) {
                    Button("Reset") { choose(nil) }
                        .help("Use the standard folder icon")
                        .accessibilityLabel("Use standard icon")
                        .disabled(arrangement.folderIcons[folder.id] == nil)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: ControlMetrics.layoutSheetSize.width, minHeight: ControlMetrics.layoutSheetSize.height)
        #endif
    }

    private var symbols: [String] { ItemIconSymbols.matching(query) }

    private func cell(_ symbol: String) -> some View {
        let isSelected = arrangement.folderSymbol(folder.id) == symbol
        return Button { choose(symbol) } label: {
            Image(systemName: symbol)
                .font(Typography.sectionHeader)
                .frame(width: ControlMetrics.folderIconCell, height: ControlMetrics.folderIconCell)
                .background(isSelected ? AnyShapeStyle(.tint.opacity(Opacity.folderIconSelection)) : AnyShapeStyle(.clear),
                            in: RoundedRectangle(cornerRadius: ControlMetrics.detailHeaderIconCornerRadius, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(ItemIconSymbols.spokenName(symbol))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func choose(_ symbol: String?) {
        arrangement.setIcon(symbol, forFolder: folder.id)
        dismiss()
    }
}

#if DEBUG
#Preview("Folder Icon Picker") {
    FolderIconPicker(folder: Folder(id: "work", name: "Work"))
}
#endif
