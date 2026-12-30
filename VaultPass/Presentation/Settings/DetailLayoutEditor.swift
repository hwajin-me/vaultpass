import SwiftUI

/// Changes the order of the sections and fields in the item detail view, per item type. Used by
/// Settings (all types) and by "Change Order…" under an item (that item's type).
struct DetailLayoutEditor: View {
    @State var type: ItemType
    var showsTypePicker = true
    private let arrangement = ItemArrangement.shared

    private var parts: [DetailPart] { DetailLayout.parts(for: type, in: arrangement.orders) }

    var body: some View {
        List {
            if showsTypePicker {
                Picker("Item type", selection: $type) {
                    ForEach(ItemType.allCases) { Text($0.displayName).tag($0) }
                }
            }
            Section {
                let parts = parts
                ForEach(parts, id: \.self) { part in
                    OrderRow(title: DetailLayout.title(of: part, for: type), index: parts.firstIndex(of: part) ?? 0,
                             count: parts.count) { moveParts(IndexSet(integer: $0), $1) }
                }
                .onMove(perform: moveParts)
                #if os(macOS)
                note(Self.sectionsNote)
                #endif
            } header: { Text("Sections") } footer: {
                #if os(iOS)
                Text(Self.sectionsNote)
                #endif
            }
            ForEach(parts.filter { !DetailLayout.fields(for: type, in: $0).isEmpty }, id: \.self) { part in
                let fields = DetailLayout.fields(for: type, in: part, orders: arrangement.orders)
                Section("\(DetailLayout.title(of: part, for: type)) Fields") {
                    ForEach(fields, id: \.self) { field in
                        OrderRow(title: field, index: fields.firstIndex(of: field) ?? 0, count: fields.count) {
                            moveFields(in: part, IndexSet(integer: $0), $1)
                        }
                    }
                    .onMove { moveFields(in: part, $0, $1) }
                }
            }
            Section {
                Button("Use Standard Order") { arrangement.setOrders(DetailLayout.resetting(type, in: arrangement.orders)) }
                    .disabled(!DetailLayout.isCustomized(type, in: arrangement.orders))
                #if os(macOS)
                note(Self.customNote)
                #endif
            } footer: {
                #if os(iOS)
                Text(Self.customNote)
                #endif
            }
        }
        .disabled(!arrangement.canEdit)
        .accessibilityIdentifier(AccessibilityID.Settings.detailLayout)
        #if os(iOS)
        .environment(\.editMode, .constant(.active))
        #endif
    }

    private static let sectionsNote = "Drag to change the order. A section appears only when an item has something to show in it."
    private static let customNote = "Custom fields and their sections are ordered in each item: edit the item and drag them."

    #if os(macOS)
    /// A row, because a macOS `List` cuts section footers off after one line.
    private func note(_ text: String) -> some View {
        Text(text).font(Typography.utility).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .listRowSeparator(.hidden)
    }
    #endif

    private func moveParts(_ source: IndexSet, _ destination: Int) {
        var next = parts
        next.move(fromOffsets: source, toOffset: destination)
        arrangement.setOrders(DetailLayout.setting(next, for: type, in: arrangement.orders))
    }

    private func moveFields(in part: DetailPart, _ source: IndexSet, _ destination: Int) {
        var next = DetailLayout.fields(for: type, in: part, orders: arrangement.orders)
        next.move(fromOffsets: source, toOffset: destination)
        arrangement.setOrders(DetailLayout.setting(next, for: type, in: part, orders: arrangement.orders))
    }
}

/// A draggable row that can also be moved from its context menu and with VoiceOver actions.
private struct OrderRow: View {
    let title: String
    let index: Int
    let count: Int
    /// Source index and destination offset, as `move(fromOffsets:toOffset:)` expects them.
    let move: (Int, Int) -> Void

    var body: some View {
        HStack {
            Text(title).font(Typography.fieldValue)
            Spacer()
            #if os(macOS)
            Image(systemName: "line.3.horizontal").foregroundStyle(.secondary).accessibilityHidden(true)
            #endif
        }
        .contentShape(Rectangle())
        .contextMenu { buttons }
        .accessibilityElement(children: .combine)
        .accessibilityValue("\(index + 1) of \(count)")
        .accessibilityActions { buttons }
    }

    @ViewBuilder private var buttons: some View {
        if index > 0 { Button("Move Up", systemImage: "arrow.up") { move(index, index - 1) } }
        if index < count - 1 { Button("Move Down", systemImage: "arrow.down") { move(index, index + 2) } }
    }
}

/// The editor as a sheet of its own.
struct DetailLayoutSheet: View {
    let type: ItemType
    var showsTypePicker = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            DetailLayoutEditor(type: type, showsTypePicker: showsTypePicker)
                .navigationTitle(showsTypePicker ? "Item Layout" : "\(type.displayName) Layout")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        #if os(macOS)
        .frame(minWidth: ControlMetrics.layoutSheetSize.width, minHeight: ControlMetrics.layoutSheetSize.height)
        #endif
    }
}

#if DEBUG
#Preview("Login sections") { Form { DetailLayoutEditor(type: .login) } }
#Preview("Card sections") { Form { DetailLayoutEditor(type: .card) } }
#endif
