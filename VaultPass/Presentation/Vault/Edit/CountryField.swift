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
            Button { showsPicker = true } label: {
                PickerValueLabel(text: value.isEmpty ? "Choose a country" : display.text, isPlaceholder: value.isEmpty)
            }
            .buttonStyle(.plain)
            .help("Choose \(label)")
            .accessibilityLabel(label)
            .accessibilityValue(value.isEmpty ? "None" : display.name)
            .accessibilityHint("Opens a searchable list of countries and regions")
        }
        #if os(iOS)
        .labeledContentStyle(.vertical)
        #endif
        .font(Typography.fieldValue)
        .pickerPresentation(isPresented: $showsPicker, title: label, arrowEdge: .trailing) {
            CountryPicker(current: value) { chosen in
                value = chosen
                showsPicker = false
            }
        }
    }
}

/// The countries and calling codes the pickers list, by localized name.
nonisolated enum CountryPickerOptions {
    /// Clears the field. Not a region code, so it can never be stored.
    static let none = "none"

    static func countries(current: String, recent: [String], locale: Locale = .current) -> [PickerOptionSection] {
        let chosen = CountryRegion.code(current)
        var top = CountryRegion.suggested(recent: [chosen].compactMap { $0 } + recent, locale: locale)
            .map { option($0, locale: locale) }
        if !current.isEmpty { top.insert(PickerOption(id: none, title: "None", isSearchable: false), at: 0) }
        return [
            PickerOptionSection(id: "suggested", title: "Suggested", options: top),
            PickerOptionSection(id: "all", title: "All Countries and Regions",
                                options: CountryRegion.codesByName(locale: locale).map { option($0, locale: locale) }),
        ]
    }

    static func callingCodes(current: String?, recent: [String], locale: Locale = .current) -> [PickerOptionSection] {
        let codes = Dictionary(PhoneNumber.countries.map { ($0.region, $0.callingCode) }, uniquingKeysWith: { first, _ in first })
        func row(_ region: String) -> PickerOption? {
            codes[region].map { option(region, callingCode: $0, locale: locale) }
        }
        var top = CountryRegion.suggested(recent: [current].compactMap { $0 } + recent, locale: locale).compactMap(row)
        if current != nil { top.insert(PickerOption(id: none, title: "No Country Code", isSearchable: false), at: 0) }
        return [
            PickerOptionSection(id: "suggested", title: "Suggested", options: top),
            PickerOptionSection(id: "all", title: "All Countries and Regions",
                                options: CountryRegion.codesByName(locale: locale).compactMap(row)),
        ]
    }

    private static func option(_ region: String, callingCode: String? = nil, locale: Locale) -> PickerOption {
        PickerOption(id: region, title: CountryRegion.name(region, locale: locale) ?? region,
                     flag: CountryRegion.flag(region), detail: callingCode.map { "+" + $0 },
                     keywords: CountryRegion.searchNames(region))
    }
}

/// Countries chosen lately, offered first in both pickers.
enum RecentCountries {
    static let key = "countryPicker.recent"
    private static let limit = 5

    static func list(_ stored: String) -> [String] { stored.split(separator: ",").map(String.init) }
    static func adding(_ code: String, to stored: String) -> String {
        ([code] + list(stored).filter { $0 != code }).prefix(limit).joined(separator: ",")
    }
}

private struct CountryPicker: View {
    let current: String
    /// The value to store: a code, or "" to clear the field.
    let choose: (String) -> Void
    @Preference(RecentCountries.key) private var recent = ""

    var body: some View {
        OptionPickerList(prompt: "Search countries and regions",
                         selected: Set([CountryRegion.code(current)].compactMap { $0 }),
                         load: { CountryPickerOptions.countries(current: current, recent: RecentCountries.list(recent)) },
                         choose: { chosen in
                             guard let code = CountryRegion.code(chosen) else { return choose("") }
                             recent = RecentCountries.adding(code, to: recent)
                             choose(code)
                         }) { PickerOptionRow(option: $0) }
    }
}

/// Calling codes with their flags; found by country name, region code or number ("82").
struct CallingCodePicker: View {
    let region: String?
    /// The chosen region, or nil for no calling code.
    let choose: (String?) -> Void
    @Preference(RecentCountries.key) private var recent = ""

    var body: some View {
        OptionPickerList(prompt: "Search country or code", selected: Set([region].compactMap { $0 }),
                         load: { CountryPickerOptions.callingCodes(current: region, recent: RecentCountries.list(recent)) },
                         choose: { chosen in
                             guard chosen != CountryPickerOptions.none else { return choose(nil) }
                             recent = RecentCountries.adding(chosen, to: recent)
                             choose(chosen)
                         }) { PickerOptionRow(option: $0) }
    }
}

#if DEBUG
#Preview("Country Field") {
    CountryField(label: "Country", value: .constant("KR"))
}
#endif
