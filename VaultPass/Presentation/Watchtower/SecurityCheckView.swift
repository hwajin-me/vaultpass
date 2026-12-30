import SwiftUI

/// Accessibility identifiers for UI tests.
enum SecurityCheckID {
    static let root = "securityCheck.root"
    static let list = "securityCheck.list"
    static let summary = "securityCheck.summary"
    static let breachButton = "securityCheck.breachButton"
    static let lockedState = "securityCheck.locked"
    static let loadingState = "securityCheck.loading"
}

/// Middle-column screen for the "Security Check" sidebar entry: a summary, the optional breach
/// check, then one section per finding category. Selecting a row opens the item in the detail
/// pane through `openItem`, which goes through the browser's normal selection path, so master
/// password re-prompt is enforced there before anything is revealed.
///
/// Inputs are deliberately plain: an async items provider (in `dependencies`), a way to open an
/// item by ID, and the vault access state. `revision` re-runs the analysis when it changes
/// (pass the browser's item list so edits and syncs are picked up).
struct SecurityCheckView: View {
    let access: SecurityCheckAccess
    let revision: AnyHashable
    let openItem: (String) -> Void
    /// Item IDs returned by the vault search field; nil shows every finding.
    var filterIDs: Set<String>? = nil

    @StateObject private var model: SecurityCheckViewModel
    @State private var selection: String?
    @Environment(\.colorSchemeContrast) private var contrast

    init(dependencies: SecurityCheckDependencies,
         access: SecurityCheckAccess,
         revision: AnyHashable = 0,
         filterIDs: Set<String>? = nil,
         openItem: @escaping (String) -> Void) {
        self.filterIDs = filterIDs
        self.access = access
        self.revision = revision
        self.openItem = openItem
        _model = StateObject(wrappedValue: SecurityCheckViewModel(dependencies: dependencies))
    }

    /// Lets tests and previews inject a prepared model.
    init(model: @autoclosure @escaping () -> SecurityCheckViewModel,
         access: SecurityCheckAccess,
         revision: AnyHashable = 0,
         filterIDs: Set<String>? = nil,
         openItem: @escaping (String) -> Void) {
        self.filterIDs = filterIDs
        self.access = access
        self.revision = revision
        self.openItem = openItem
        _model = StateObject(wrappedValue: model())
    }

    private nonisolated struct RefreshKey: Equatable {
        let access: SecurityCheckAccess
        let revision: AnyHashable
    }

    var body: some View {
        content
            .task(id: RefreshKey(access: access, revision: revision)) {
                model.update(access: access)
            }
            .onDisappear { model.cancelWork() }
            .onChange(of: selection) { _, id in
                guard let id, let row = model.row(withID: id) else { return }
                openItem(row.itemID)
            }
            .accessibilityIdentifier(SecurityCheckID.root)
    }

    // MARK: - States

    @ViewBuilder
    private var content: some View {
        if model.phase == .locked || access == .locked {
            ContentUnavailableView("Vault Locked", systemImage: "lock",
                                   description: Text("Unlock your vault to run Security Check."))
                .accessibilityIdentifier(SecurityCheckID.lockedState)
        } else if model.summary == nil, case .failed(let message) = model.phase {
            ContentUnavailableView {
                Label("Security Check Unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { model.refresh() }
            }
        } else if model.summary == nil {
            ProgressView("Checking your vault…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier(SecurityCheckID.loadingState)
        } else {
            list
        }
    }

    private var list: some View {
        List(selection: $selection) {
            Section {
                summaryView
                if access == .offline {
                    InlineNotice(message: "Your vault is offline and read-only. Local checks use the last synced copy.")
                }
                if case .failed(let message) = model.phase {
                    InlineNotice(message: message, isError: true)
                }
            }

            if model.sections.isEmpty {
                Section {
                    Label("No problems found", systemImage: "checkmark.shield")
                        .font(Typography.fieldValue)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, Spacing.rowVertical)
                }
            } else if filterIDs != nil, !model.sections.contains(where: { !visibleRows($0.rows).isEmpty }) {
                Section {
                    Label("No findings match your search", systemImage: "magnifyingglass")
                        .font(Typography.fieldValue)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, Spacing.rowVertical)
                }
            }

            if model.breachPhase != .unavailable {
                Section {
                    breachPanel
                } footer: {
                    Text("Optional: sends only five-character password hash prefixes to Have I Been Pwned. Passwords and full hashes stay on this device. Items requiring your master password are skipped.")
                }
            }

            #if os(iOS)
            Section("Recommendations") {
                ForEach(SecurityIssueKind.allCases, id: \.self) { kind in
                    let rows = visibleRows(model.sections.first(where: { $0.kind == kind })?.rows ?? [])
                    NavigationLink(value: VaultRoute.recommendation(
                        SecurityRecommendation(model: model, kind: kind, filterIDs: filterIDs)
                    )) {
                        HStack(spacing: Spacing.itemRowGap) {
                            Image(systemName: kind.symbol)
                                .foregroundStyle(kind.isInformational ? Color.blue : Color.orange)
                                .frame(width: ControlMetrics.iconRegular, height: ControlMetrics.iconRegular)
                                .background(.quaternary, in: .rect(cornerRadius: Spacing.headerGap))
                                .accessibilityHidden(true)
                            Text(kind.title).font(Typography.listTitle)
                            Spacer()
                            Text(rows.count, format: .number)
                                .font(Typography.listSubtitle.monospacedDigit())
                                .padding(.horizontal, Spacing.badgeHorizontal)
                                .padding(.vertical, Spacing.badgeVertical)
                                .background(.quaternary, in: .capsule)
                        }
                    }
                }
            }
            #else
            ForEach(model.sections) { section in
                let rows = visibleRows(section.rows)
                if !rows.isEmpty {
                    Section {
                        // In the section, not its header: a List header is one line tall and would
                        // cut the explanation off mid-sentence.
                        Text(section.kind.explanation)
                            .font(Typography.utility)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .selectionDisabled()
                        ForEach(rows) { row in
                            DeferredRow { issueRow(row) }.tag(row.id)
                        }
                    } header: {
                        header(for: section)
                    }
                }
            }

            #endif

            ignoredSection

            Section {
                Text("Security Check runs on \(DeviceWording.thisDevice). It doesn’t check which websites offer one-time codes, because that needs a third-party list of sites.")
                    .font(Typography.utility)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
        .environment(\.defaultMinListRowHeight, ControlMetrics.listRowMinHeight)
        .accessibilityIdentifier(SecurityCheckID.list)
    }

    /// Rows of items the search returned; every row without a search.
    private func visibleRows(_ rows: [SecurityCheckViewModel.Row]) -> [SecurityCheckViewModel.Row] {
        guard let filterIDs else { return rows }
        return rows.filter { filterIDs.contains($0.itemID) }
    }

    // MARK: - Summary

    private var summaryView: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            if let summary = model.summary {
                Image(systemName: summary.attentionCount == 0 ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    .font(Typography.largeType)
                    .foregroundStyle(summary.attentionCount == 0 ? Color.green : Color.orange)
                    .accessibilityHidden(true)
                Text(headline(summary))
                    .font(Typography.sectionHeader.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: Spacing.headerGap) {
                    Text("Last checked \(summary.generatedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(Typography.utility)
                        .foregroundStyle(.secondary)
                    if model.phase == .analyzing {
                        ProgressView().controlSize(.small).accessibilityLabel("Checking again")
                    }
                    Spacer(minLength: Spacing.headerGap)
                    // Neutral glass: re-running is a secondary action, the findings are the content.
                    Button("Check Again") { model.refresh() }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(model.phase == .analyzing)
                }
            }
        }
        .padding(.vertical, Spacing.rowVertical)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(SecurityCheckID.summary)
    }

    private func headline(_ summary: SecurityCheckViewModel.Summary) -> String {
        switch summary.attentionCount {
        case 0: "No items need attention among \(summary.itemCount) checked."
        case 1: "1 item needs attention."
        default: "\(summary.attentionCount) items need attention."
        }
    }

    // MARK: - Breach check

    @ViewBuilder
    private var breachPanel: some View {
        switch model.breachPhase {
        case .unavailable:
            EmptyView()
        case .notChecked:
            breachIntro(buttonTitle: "Check for Breached Passwords")
        case .checking(let completed, let total):
            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                if total > 0 {
                    ProgressView(value: Double(completed), total: Double(total)) {
                        Text("Checking for breached passwords…").font(Typography.fieldLabel)
                    }
                    .accessibilityValue("\(completed) of \(total) lookups")
                } else {
                    ProgressView { Text("Preparing breach check…").font(Typography.fieldLabel) }
                }
                Button("Cancel") { model.cancelBreachCheck() }
                    .modifier(FloatingActionStyle())
            }
            .padding(.vertical, Spacing.rowVertical)
        case .checked(let date, let passwords):
            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                Text("Breach check: \(passwords) unique passwords checked at \(date.formatted(date: .omitted, time: .shortened)).")
                    .font(Typography.fieldLabel)
                    .foregroundStyle(.secondary)
                if model.skippedProtectedCount > 0 {
                    Text(skippedText)
                        .font(Typography.utility)
                        .foregroundStyle(.secondary)
                }
                Button("Check Again") { model.startBreachCheck() }
                    .modifier(FloatingActionStyle())
                    .accessibilityLabel("Check for breached passwords again")
                    .accessibilityIdentifier(SecurityCheckID.breachButton)
            }
            .padding(.vertical, Spacing.rowVertical)
        case .failed(let message):
            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                InlineNotice(message: message, isError: true)
                breachIntro(buttonTitle: "Try Again")
            }
        }
    }

    private var skippedText: String {
        let count = model.skippedProtectedCount
        return count == 1
            ? "1 item that asks for your master password was not checked."
            : "\(count) items that ask for your master password were not checked."
    }

    private func breachIntro(buttonTitle: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            Button { model.startBreachCheck() } label: {
                Label(buttonTitle, systemImage: SecurityIssueKind.breached.symbol)
            }
                .buttonStyle(.borderless)
                .accessibilityLabel(buttonTitle == "Try Again" ? "Try the breach check again" : buttonTitle)
                .accessibilityIdentifier(SecurityCheckID.breachButton)
        }
        .padding(.vertical, Spacing.rowVertical)
    }

    // MARK: - Sections and rows

    private func header(for section: SecurityCheckViewModel.Section) -> some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            HStack(spacing: Spacing.headerGap) {
                Label(section.kind.title, systemImage: section.kind.symbol)
                    .font(Typography.fieldLabelProminent)
                Text("\(section.rows.count)")
                    .font(Typography.utility)
                    .padding(.horizontal, Spacing.badgeHorizontal)
                    .padding(.vertical, Spacing.badgeVertical)
                    .background(Color.secondary.opacity(Opacity.organizationBadge(contrast)), in: .capsule)
                    .accessibilityHidden(true)
                Spacer(minLength: Spacing.headerGap)
                Button("Ignore") { model.ignore(section.kind) }
                    .buttonStyle(.borderless)
                    .font(Typography.utility)
                    .help("Hide this category from Security Check")
                    .accessibilityLabel("Ignore \(section.kind.title)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(section.kind.title), \(section.rows.count) items")
        .accessibilityAddTraits(.isHeader)
    }

    private func issueRow(_ row: SecurityCheckViewModel.Row) -> some View {
        HStack(spacing: Spacing.itemRowGap) {
            Image(systemName: row.type.sfSymbol)
                .foregroundStyle(.secondary)
                .frame(width: ControlMetrics.iconSmall)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                Text(row.name).font(Typography.listTitle).lineLimit(1)
                Text(row.detail)
                    .font(Typography.listSubtitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: Spacing.headerGap)

        }
        .padding(.vertical, Spacing.small)
        .contentShape(.rect)
        .contextMenu { rowActions(row) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.accessibilityLabel)
        .accessibilityHint("Opens the item")
        .accessibilityAction(named: "Open Item") { openItem(row.itemID) }
        .accessibilityAction(named: "Ignore for Security Check") { model.ignore(row.issue) }
    }

    @ViewBuilder
    private func rowActions(_ row: SecurityCheckViewModel.Row) -> some View {
        Button("Open Item") { openItem(row.itemID) }
        Button("Ignore for Security Check") { model.ignore(row.issue) }
        Divider()
        Button("Ignore All \(row.issue.kind.title)") { model.ignore(row.issue.kind) }
    }

    @ViewBuilder
    private var ignoredSection: some View {
        let categories = model.ignoredCategories
        if !categories.isEmpty || !model.ignoredRows.isEmpty {
            Section {
                ForEach(categories) { entry in
                    HStack(spacing: Spacing.itemRowGap) {
                        Label(entry.kind.title, systemImage: entry.kind.symbol)
                            .font(Typography.listTitle)
                            .foregroundStyle(.secondary)
                        Text(entry.count == 1 ? "1 finding hidden" : "\(entry.count) findings hidden")
                            .font(Typography.listSubtitle)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: Spacing.headerGap)
                        Button("Show") { model.restore(entry.kind) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Show \(entry.kind.title) again")
                    }
                }
                ForEach(model.ignoredRows) { row in
                    HStack(spacing: Spacing.itemRowGap) {
                        Image(systemName: row.issue.kind.symbol)
                            .foregroundStyle(.secondary)
                            .frame(width: ControlMetrics.iconSmall)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                            Text(row.name).font(Typography.listTitle).lineLimit(1)
                            Text("\(row.issue.kind.title) · \(row.detail)")
                                .font(Typography.listSubtitle)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: Spacing.headerGap)
                        Button("Show") { model.restore(row.issue) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Show \(row.name) in \(row.issue.kind.title) again")
                    }
                }
                Button("Show All Ignored") { model.restoreAllIgnored() }
                    .buttonStyle(.borderless)
            } header: {
                Text("Ignored").font(Typography.fieldLabelProminent).accessibilityAddTraits(.isHeader)
            }
        }
    }
}

/// List asks for the content of every row to match tags with the selection, also far outside
/// the window. This keeps that cheap: the row with its menus is built only once it is shown.
private struct DeferredRow<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

#if os(iOS)
/// Observe the model inside the destination so ignoring and locking update an open category.
struct SecurityCategoryView: View {
    @ObservedObject var model: SecurityCheckViewModel
    let kind: SecurityIssueKind
    let filterIDs: Set<String>?
    let openItem: (String) -> Void

    private var rows: [SecurityCheckViewModel.Row] {
        (model.sections.first(where: { $0.kind == kind })?.rows ?? [])
            .filter { filterIDs?.contains($0.itemID) ?? true }
    }

    var body: some View {
        List {
            Section {
                ForEach(rows) { row in
                    Button { openItem(row.itemID) } label: {
                        HStack(spacing: Spacing.itemRowGap) {
                            Image(systemName: row.type.sfSymbol)
                                .frame(width: ControlMetrics.iconRegular, height: ControlMetrics.iconRegular)
                                .foregroundStyle(.secondary)
                                .background(.quaternary, in: .rect(cornerRadius: Spacing.headerGap))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                                Text(row.name).font(Typography.listTitle).lineLimit(1)
                                Text(row.detail).font(Typography.listSubtitle).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(row.accessibilityLabel)
                    .accessibilityHint("Opens the item")
                    .swipeActions {
                        Button("Ignore", systemImage: "eye.slash") { model.ignore(row.issue) }.tint(.orange)
                    }
                    .contextMenu {
                        Button("Open Item") { openItem(row.itemID) }
                        Button("Ignore for Security Check") { model.ignore(row.issue) }
                    }
                }
            } footer: { Text(kind.explanation) }
        }
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView(model.phase == .locked ? "Vault Locked" : "No Findings",
                                       systemImage: model.phase == .locked ? "lock" : "checkmark.shield")
            }
        }
        .navigationTitle(kind.title)
        .toolbar {
            Button("Ignore All") { model.ignore(kind) }.disabled(rows.isEmpty)
        }
    }
}
#endif

#if DEBUG
#Preview("Security Check View") {
    CanvasPreview(seed: true) { data in
        SecurityCheckView(dependencies: data.container.makeSecurityCheckDependencies(), access: SecurityCheckAccess(mode: data.vault.accessMode), openItem: { _ in })
    }
}
#endif
