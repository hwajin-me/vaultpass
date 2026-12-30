import SwiftUI

// One searchable list for every "choose from many" control: items, countries, calling codes,
// currencies. The editor re-renders on every keystroke, so choices are never drawn inside the
// form; they live in their own lazy list, opened from a single row.

/// One row of a picker. `searchText` is folded once here, not on every keystroke.
nonisolated struct PickerOption: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String?
    /// Flag emoji before the title.
    let flag: String?
    /// Short trailing text, such as a calling code.
    let detail: String?
    let searchText: String

    /// - Parameter isSearchable: false for rows like "None", which only make sense unfiltered.
    init(id: String, title: String, subtitle: String? = nil, flag: String? = nil, detail: String? = nil,
         keywords: [String] = [], isSearchable: Bool = true) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.flag = flag
        self.detail = detail
        searchText = isSearchable
            ? SearchFolding.fold(([title, subtitle, detail].compactMap { $0 } + keywords).joined(separator: " ")) : ""
    }
}

nonisolated struct PickerOptionSection: Identifiable, Equatable, Sendable {
    let id: String
    var title: String?
    var options: [PickerOption]
}

nonisolated enum PickerSearch {
    /// Every word must match. An option listed in two sections (suggested and all) is found once.
    static func filter(_ sections: [PickerOptionSection], query: String) -> [PickerOptionSection] {
        let words = SearchFolding.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return sections.filter { !$0.options.isEmpty } }
        var seen = Set<String>()
        return sections.compactMap { section in
            let options = section.options.filter { option in
                words.allSatisfy { option.searchText.contains($0) } && seen.insert(option.id).inserted
            }
            return options.isEmpty ? nil : PickerOptionSection(id: section.id, title: section.title, options: options)
        }
    }
}

/// The searchable, lazily drawn list. On macOS ↓ moves from the search field into the list and
/// Return chooses; on iOS the search field sits in the navigation bar.
struct OptionPickerList<Row: View>: View {
    let prompt: String
    var selected: Set<String> = []
    /// Called once, when the list opens: building thousands of options per render would stall it.
    let load: () -> [PickerOptionSection]
    let choose: (String) -> Void
    @ViewBuilder let row: (PickerOption) -> Row

    @State private var sections: [PickerOptionSection] = []
    @State private var shown: [PickerOptionSection] = []
    @State private var loaded = false
    @State private var query = ""
    #if os(macOS)
    @State private var highlighted: String?
    @FocusState private var searchFocused: Bool
    @FocusState private var listFocused: Bool
    #endif

    var body: some View {
        content
            .onAppear {
                guard !loaded else { return }
                sections = load()
                shown = PickerSearch.filter(sections, query: query)
                loaded = true
            }
            .onChange(of: query) {
                shown = PickerSearch.filter(sections, query: query)
                #if os(macOS)
                // Return must never choose a row the search has hidden.
                highlighted = nil
                #endif
            }
    }

    @ViewBuilder private var content: some View {
        #if os(iOS)
        List { rows }
            .overlay { emptyState }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(prompt))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .scrollDismissesKeyboard(.immediately)
        #else
        VStack(spacing: Spacing.headerGap) {
            TextField(prompt, text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .accessibilityLabel(prompt)
                // Only for a search: with nothing typed the first row can be "None".
                .onSubmit {
                    guard !query.allSatisfy(\.isWhitespace), let first = shown.first?.options.first else { return }
                    choose(first.id)
                }
                .onKeyPress(.downArrow) {
                    highlighted = highlighted ?? shown.first?.options.first?.id
                    listFocused = true
                    return .handled
                }
            List(selection: $highlighted) { rows }
                .focused($listFocused)
                .onKeyPress(keys: [.return, .space]) { _ in
                    guard let highlighted else { return .ignored }
                    choose(highlighted)
                    return .handled
                }
                .overlay { emptyState }
        }
        .padding(Spacing.rowHorizontal)
        .frame(width: ControlMetrics.compactSheetWidth, height: Spacing.pickerHeight)
        .onAppear { searchFocused = true }
        #endif
    }

    private var rows: some View {
        ForEach(shown) { section in
            Section {
                ForEach(section.options) { option in optionButton(option) }
            } header: {
                if let title = section.title { Text(title) }
            }
        }
    }

    private func optionButton(_ option: PickerOption) -> some View {
        let isSelected = selected.contains(option.id)
        return Button { choose(option.id) } label: {
            HStack(spacing: Spacing.itemRowGap) {
                row(option)
                Spacer(minLength: Spacing.none)
                if isSelected {
                    Image(systemName: "checkmark").font(Typography.fieldLabelProminent)
                        .foregroundStyle(AccentStyle.text).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tag(option.id)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder private var emptyState: some View {
        if loaded, shown.isEmpty {
            if query.isEmpty { ContentUnavailableView("Nothing to Choose", systemImage: "tray") }
            else { ContentUnavailableView.search(text: query) }
        }
    }
}

/// Flag, title and trailing detail: the row of the country, calling-code and currency pickers.
struct PickerOptionRow: View {
    let option: PickerOption

    var body: some View {
        HStack(spacing: Spacing.itemRowGap) {
            if let flag = option.flag {
                Text(flag).font(Typography.sectionHeader).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                Text(option.title).font(Typography.listTitle)
                if let subtitle = option.subtitle {
                    Text(subtitle).font(Typography.listSubtitle).secondaryText()
                }
            }
            Spacer(minLength: Spacing.none)
            if let detail = option.detail {
                Text(detail).font(Typography.listTitle.monospacedDigit()).secondaryText()
            }
        }
    }
}

/// The button a picker opens from: its current value and a chevron that says it opens a list.
struct PickerValueLabel: View {
    let text: String
    var isPlaceholder = false

    var body: some View {
        HStack(spacing: Spacing.headerGap) {
            Text(text).foregroundStyle(isPlaceholder ? .secondary : .primary).multilineTextAlignment(.leading)
            #if os(iOS)
            Spacer(minLength: Spacing.none)
            #endif
            PickerChevron()
        }
        .detailActionTarget()
    }
}

struct PickerChevron: View {
    var body: some View {
        Image(systemName: "chevron.up.chevron.down").font(Typography.utility)
            .foregroundStyle(.secondary).accessibilityHidden(true)
    }
}

extension View {
    /// A popover on macOS. On iOS a popover becomes a bare sheet: no title, no way to close it
    /// but a swipe, and macOS-sized content floating in the middle. There this is a sheet with
    /// a navigation bar instead.
    /// - Parameter closeTitle: "Done" when changes apply as they are made, "Cancel" otherwise.
    func pickerPresentation<Content: View>(isPresented: Binding<Bool>, title: String, closeTitle: String = "Cancel",
                                           arrowEdge: Edge = .bottom,
                                           @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(iOS)
        sheet(isPresented: isPresented) {
            NavigationStack {
                content().closableNavigationBar(title, closeTitle: closeTitle) { isPresented.wrappedValue = false }
            }
        }
        #else
        popover(isPresented: isPresented, arrowEdge: arrowEdge) {
            content().onExitCommand { isPresented.wrappedValue = false }
        }
        #endif
    }

    /// On iOS a sheet's title and its two actions go in a navigation bar, always in the same
    /// place and never below the fold. On macOS the sheet draws its own heading and button row.
    @ViewBuilder func sheetActions<Cancel: View, Confirm: View>(title: String, cancel: Cancel, confirm: Confirm) -> some View {
        #if os(iOS)
        NavigationStack {
            navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { cancel }
                    ToolbarItem(placement: .confirmationAction) { confirm }
                }
        }
        #else
        self
        #endif
    }

    /// Side margin for text beside a form: on iOS the form runs to the sheet's edges, on macOS
    /// the whole sheet is padded.
    func sheetTextInset() -> some View {
        #if os(iOS)
        padding(.horizontal, Spacing.pageMargin)
        #else
        self
        #endif
    }

    #if os(iOS)
    /// Inline title and one button that closes the sheet.
    func closableNavigationBar(_ title: String, closeTitle: String = "Done", close: @escaping () -> Void) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: closeTitle == "Cancel" ? .cancellationAction : .confirmationAction) {
                    Button(closeTitle, action: close)
                }
            }
    }
    #endif
}

#if DEBUG
#Preview("Option Picker") {
    PickerValueLabel(text: "Work")
}
#endif
