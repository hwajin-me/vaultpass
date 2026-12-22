import SwiftUI

/// A country row: the current value (flag and localized name, or free text as written by
/// another client) opens a searchable list. Choosing a country stores its ISO 3166-1 alpha-2
/// code (`CountryRegion`); free text already stored is left untouched until a country is chosen.
struct CountryField: View {
    let label: String
    /// The stored value: a code, free text, or "" for none.
    @Binding var value: String
    @State private var showsPicker = false

    var body: some View {
        let display = CountryRegion.display(value)
        LabeledContent(label) {
            Button {
                showsPicker = true
            } label: {
                HStack(spacing: Spacing.headerGap) {
                    Text(value.isEmpty ? "Choose…" : display.text)
                        .foregroundStyle(value.isEmpty ? .secondary : .primary)
                    Image(systemName: "chevron.up.chevron.down").foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            .buttonStyle(.borderless)
            .help("Choose \(label)")
            .accessibilityLabel(label)
            .accessibilityValue(value.isEmpty ? "None" : display.name)
            .accessibilityHint("Opens a searchable list of countries and regions")
            .popover(isPresented: $showsPicker, arrowEdge: .trailing) {
                CountryPickerList(current: value) { chosen in
                    if let chosen { value = chosen }
                    showsPicker = false
                }
            }
        }
        .font(Typography.fieldValue)
    }
}

/// The searchable list. The search field has focus; ↓ moves into the list, Return or a double
/// click chooses, Esc closes without a change.
private struct CountryPickerList: View {
    let current: String
    /// The value to store, or nil to keep the current one.
    let choose: (String?) -> Void
    @State private var query = ""
    @State private var selection: String?
    @FocusState private var searchFocused: Bool
    @FocusState private var listFocused: Bool
    @Preference(Self.recentKey) private var recentStorage = ""

    private static let recentKey = "countryPicker.recent"
    private static let recentLimit = 5
    /// Row value that clears the field.
    private static let none = "\u{0}none"
    /// Row value that keeps free text another client stored.
    private static let keep = "\u{0}keep"

    private var recent: [String] { recentStorage.split(separator: ",").map(String.init) }
    private var isFreeText: Bool { !current.isEmpty && CountryRegion.code(current) == nil }

    var body: some View {
        let matches = CountryRegion.search(query)
        let suggested = query.isEmpty ? CountryRegion.suggested(recent: recent) : []
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            TextField("Search countries and regions", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .accessibilityLabel("Search countries and regions")
                .onSubmit { if let first = matches.first { commit(first) } }
                .onKeyPress(.downArrow) {
                    selection = selection ?? (suggested.first ?? matches.first)
                    listFocused = true
                    return .handled
                }
            List(selection: $selection) {
                if query.isEmpty {
                    Section {
                        if isFreeText {
                            Text("Keep “\(current)”").tag(Optional(Self.keep))
                        }
                        if !current.isEmpty {
                            Text("None").tag(Optional(Self.none))
                        }
                        ForEach(suggested, id: \.self) { row($0) }
                    } header: {
                        Text("Suggested")
                    }
                }
                Section {
                    ForEach(matches, id: \.self) { row($0) }
                } header: {
                    Text(query.isEmpty ? "All Countries and Regions" : "Matches")
                }
            }
            .focused($listFocused)
            .contextMenu(forSelectionType: String.self, menu: { _ in }, primaryAction: { chosen in
                if let first = chosen.first { commit(first) }
            })
            .onKeyPress(.return) {
                guard let selection else { return .ignored }
                commit(selection)
                return .handled
            }
            .accessibilityLabel("Countries and regions")
            if matches.isEmpty {
                Text("No country or region matches “\(query)”.")
                    .font(Typography.fieldLabel)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.rowHorizontal)
        .frame(width: ControlMetrics.compactSheetWidth, height: ControlMetrics.quickAccessListHeight)
        .onAppear {
            selection = CountryRegion.code(current)
            searchFocused = true
        }
        .onExitCommand { choose(nil) }
    }

    private func row(_ code: String) -> some View {
        let name = CountryRegion.name(code) ?? code
        return HStack(spacing: Spacing.headerGap) {
            Text(CountryRegion.flag(code)).accessibilityHidden(true)
            Text(name)
            Spacer()
            Text(code).font(Typography.utility).foregroundStyle(.secondary).accessibilityHidden(true)
        }
        .tag(Optional(code))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(name)
    }

    private func commit(_ row: String) {
        switch row {
        case Self.keep: choose(nil)
        case Self.none: choose("")
        default:
            guard let code = CountryRegion.code(row) else { return choose(nil) }
            recentStorage = ([code] + recent.filter { $0 != code }).prefix(Self.recentLimit).joined(separator: ",")
            choose(code)
        }
    }
}
