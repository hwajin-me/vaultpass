import Combine
import SwiftUI
import OSLog

// MARK: - Model

/// Change History of one item: field changes recorded on this Mac (`ItemHistoryRepository`)
/// merged with the password history that syncs with the item.
///
/// Security: earlier values can be secrets. They are shown through `FieldRowView`, so concealed
/// values follow the re-prompt gate, the "show secrets by default" policy, the collection's
/// "hide passwords" rule and the shared clipboard owner. Everything is dropped on lock.
@MainActor
final class ItemHistoryViewModel: ObservableObject {

    nonisolated enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case passwords = "Passwords"
        case fields = "Other Fields"
        var id: String { rawValue }
    }

    nonisolated struct Row: Identifiable, Equatable {
        let id: String
        let fieldKey: String
        let label: String
        let value: String?
        let change: ItemFieldChange.Change
        let concealed: Bool
        let date: Date
        let source: String
        let truncated: Bool

        var isPassword: Bool { fieldKey == ItemHistoryList.passwordKey }
    }

    nonisolated struct DayGroup: Identifiable, Equatable {
        let id: Date
        let rows: [Row]
    }

    @Published var filter: Filter = .all { didSet { regroup() } }
    @Published private(set) var groups: [DayGroup] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var hasLocalHistory = false

    let itemID: String
    private var passwordHistory: [PasswordHistoryEntry]
    /// Bumped on lock; a load that started earlier must not publish what it read.
    private var generation = 0
    private var isForgotten = false
    private let repository: (any ItemHistoryRepository)?
    private var rows: [Row] = []
    private var lockObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: "com.vaultpass", category: "ItemHistory")

    var canClear: Bool { repository != nil && hasLocalHistory }

    init(itemID: String, passwordHistory: [PasswordHistoryEntry], repository: (any ItemHistoryRepository)?) {
        self.itemID = itemID
        self.passwordHistory = passwordHistory
        self.repository = repository
        lockObserver = NotificationCenter.default.addObserver(forName: .vaultDidLock, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.forget() }
        }
    }

    isolated deinit {
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }
    }

    func load() async {
        guard !isForgotten else { return }
        let started = generation
        isLoading = true
        defer { isLoading = false }
        var changes: [ItemFieldChange] = []
        if let repository {
            do {
                changes = try await repository.changes(for: itemID)
                guard started == generation else { return }
                errorMessage = nil
            } catch {
                guard started == generation else { return }
                // Only the type: history errors must not echo values.
                logger.error("Loading change history failed: \(String(describing: type(of: error)), privacy: .public)")
                errorMessage = (error as? LocalizedError)?.errorDescription ?? "Change history could not be loaded."
            }
        }
        hasLocalHistory = !changes.isEmpty
        rows = ItemHistoryList.rows(changes: changes, passwordHistory: passwordHistory)
        regroup()
    }

    func clearLocalHistory() async {
        guard let repository, !isForgotten else { return }
        do {
            try await repository.clear(itemID: itemID)
            await load()
        } catch {
            logger.error("Clearing change history failed: \(String(describing: type(of: error)), privacy: .public)")
            errorMessage = "Change history could not be cleared."
        }
    }

    private func regroup() {
        groups = ItemHistoryList.groups(rows, filter: filter)
    }

    /// Drops every earlier value, including the synced password history copied in at open.
    /// The model stays empty afterwards; the sheet is closed on lock anyway.
    func forget() {
        generation &+= 1
        isForgotten = true
        passwordHistory = []
        rows = []
        groups = []
        hasLocalHistory = false
        errorMessage = nil
    }
}

// MARK: - Pure logic

/// Merging, filtering and day grouping, kept out of the view model so it is unit-tested.
nonisolated enum ItemHistoryList {
    static let passwordKey = "login.password"

    static func rows(changes: [ItemFieldChange], passwordHistory: [PasswordHistoryEntry]) -> [ItemHistoryViewModel.Row] {
        var result = changes.map { change in
            ItemHistoryViewModel.Row(
                id: change.id.uuidString, fieldKey: change.fieldKey, label: InternalFieldName.label(change.label), value: change.oldValue,
                change: change.change, concealed: change.concealed, date: change.date,
                source: change.source == .thisMac ? "Changed on \(DeviceWording.thisDevice)" : "Changed on another device",
                truncated: change.truncated)
        }
        // The synced password history repeats passwords this Mac may already have recorded.
        let known = Set(changes.filter { $0.fieldKey == passwordKey }.compactMap(\.oldValue))
        for (index, entry) in passwordHistory.enumerated() where !known.contains(entry.password) {
            result.append(ItemHistoryViewModel.Row(
                id: "password-history-\(index)", fieldKey: passwordKey, label: "Password", value: entry.password,
                change: .changed, concealed: true, date: entry.lastUsedDate, source: "Password history (synced)",
                truncated: false))
        }
        return result.sorted { $0.date > $1.date }
    }

    static func groups(_ rows: [ItemHistoryViewModel.Row], filter: ItemHistoryViewModel.Filter,
                       calendar: Calendar = .current) -> [ItemHistoryViewModel.DayGroup] {
        let filtered = rows.filter { row in
            switch filter {
            case .all: true
            case .passwords: row.isPassword
            case .fields: !row.isPassword
            }
        }
        var order: [Date] = []
        var byDay: [Date: [ItemHistoryViewModel.Row]] = [:]
        for row in filtered {
            let day = calendar.startOfDay(for: row.date)
            if byDay[day] == nil { order.append(day) }
            byDay[day, default: []].append(row)
        }
        return order.map { ItemHistoryViewModel.DayGroup(id: $0, rows: byDay[$0] ?? []) }
    }

    static func changeText(_ change: ItemFieldChange.Change) -> String {
        switch change {
        case .changed: "Changed"
        case .added: "Added"
        case .removed: "Removed"
        }
    }
}

// MARK: - View

struct ItemHistoryView: View {
    /// States the real retention (`ItemHistoryRetention`), which the store enforces.
    static var emptyDescription: String {
        "No changes recorded on \(DeviceWording.thisDevice) yet. Changes made here are kept for \(ItemHistoryRetention.days) days."
    }

    @ObservedObject var model: ItemHistoryViewModel
    let itemName: String
    let onCopy: (String) -> Void
    /// Nil when the item cannot be edited; Restore is hidden.
    var onRestore: ((ItemHistoryViewModel.Row) -> Void)?

    @Environment(\.secretGate) private var gate
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsClear = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Show", selection: $model.filter) {
                        ForEach(ItemHistoryViewModel.Filter.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                } footer: {
                    Text("Change history is kept only on \(DeviceWording.thisDevice). Password history syncs with your vault.")
                }
                if let error = model.errorMessage { InlineNotice(message: error, isError: true) }
                if model.groups.isEmpty, !model.isLoading, model.errorMessage == nil {
                    ContentUnavailableView("No Changes", systemImage: "clock.arrow.circlepath",
                                           description: Text(ItemHistoryView.emptyDescription))
                }
                ForEach(model.groups) { group in
                    Section {
                        ForEach(group.rows) { row in historyRow(row) }
                    } header: {
                        Text(group.id, format: .dateTime.weekday(.wide).day().month(.wide).year())
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Change History")
            .navigationSubtitle(itemName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .destructiveAction) {
                    Button("Clear History…", systemImage: "trash", role: .destructive) { confirmsClear = true }
                        #if os(iOS)
                        .labelStyle(.iconOnly)
                        #endif
                        .disabled(!model.canClear)
                        .help("Delete this item's change history on \(DeviceWording.thisDevice)")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
            .overlay { if model.isLoading { ProgressView() } }
        }
        #if os(macOS)
        .frame(minWidth: ControlMetrics.editorMinWidth, idealWidth: ControlMetrics.editorIdealWidth,
               minHeight: ControlMetrics.editorMinHeight)
        #endif
        .task { await model.load() }
        .confirmationDialog("Clear this item's change history?", isPresented: $confirmsClear) {
            Button("Clear History", role: .destructive) { Task { await model.clearLocalHistory() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Earlier values recorded on \(DeviceWording.thisDevice) are deleted. Password history is part of the item and stays.")
        }
    }

    @ViewBuilder
    private func historyRow(_ row: ItemHistoryViewModel.Row) -> some View {
        let time = row.date.formatted(date: .omitted, time: .shortened)
        VStack(alignment: .leading, spacing: Spacing.none) {
            if let value = row.value {
                FieldRowView(label: "\(row.label) · \(time)", value: value, itemId: row.id,
                             isMasked: row.concealed, isMultiLine: !row.concealed && value.contains("\n"),
                             isSecret: row.concealed, onCopy: onCopy)
            } else {
                LabeledContent("\(row.label) · \(time)", value: "No earlier value")
                    .padding(.vertical, Spacing.rowVertical)
            }
            HStack(spacing: Spacing.headerGap) {
                Text("\(ItemHistoryList.changeText(row.change)) · \(row.source)\(row.truncated ? " · Shortened" : "")")
                    .font(Typography.utility)
                    .secondaryText()
                Spacer()
                if let onRestore, let value = row.value, !value.isEmpty, canRestore(row) {
                    Button("Restore This Value") {
                        if gate.isLocked { gate.unlock? { finishRestore(row, onRestore) } } else { finishRestore(row, onRestore) }
                    }
                    .buttonStyle(.borderless)
                    .font(Typography.utility)
                    .help("Open the editor with this value filled in")
                    .accessibilityLabel("Restore earlier \(row.label)")
                    .vaultMutationControl()
                }
            }
            .padding(.bottom, Spacing.rowVertical)
        }
    }

    /// Hidden passwords cannot be restored: that would reveal them in the editor.
    private func canRestore(_ row: ItemHistoryViewModel.Row) -> Bool {
        !row.concealed || gate.hiddenReason == nil
    }

    /// The caller opens the editor from this sheet's `onDismiss`, so the sheets never race.
    private func finishRestore(_ row: ItemHistoryViewModel.Row, _ onRestore: (ItemHistoryViewModel.Row) -> Void) {
        onRestore(row)
        dismiss()
    }
}

#if DEBUG
#Preview("Item History View") {
    ItemHistoryView(model: .init(itemID: "sample", passwordHistory: [.init(password: "Sample", lastUsedDate: .now)], repository: nil), itemName: "Atlas", onCopy: { _ in })
}
#endif
