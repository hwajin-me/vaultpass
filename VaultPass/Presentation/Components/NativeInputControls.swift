import SwiftUI

/// Native labeled input. Supply an example as prompt and a localized validation message.
struct LabeledTextInput: View {
    @FocusState private var inputFocused: Bool
    let title: String
    @Binding var text: String
    var example = ""
    var error: String?
    var submitted = false
    @State private var edited = false
    private var input: some View {
        TextField(title, text: $text, prompt: Text(example)).labelsHidden()
            .accessibilityLabel(title)
            .onChange(of: text) { edited = true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            #if os(iOS)
            VStack(alignment: .leading, spacing: Spacing.fieldLabelGap) {
                Text(title).font(Typography.fieldLabel).foregroundStyle(.secondary)
                input.focused($inputFocused)
            }
            .editorFocusArea($inputFocused)
            #else
            LabeledContent(title) { input }
            #endif
            if FieldValidation(edited: edited, submitted: submitted).shows(error) {
                InlineNotice(message: error ?? "", isError: true)
            }
        }
    }
}

/// Secret editor with optional generator and caller-provided strength assessment.
/// Reveals expire and clear when the scene becomes inactive or the editor disappears.
struct SecretInput: View {
    @FocusState private var inputFocused: Bool
    let title: String
    @Binding var text: String
    var strength: SecretStrength?
    var generate: (() -> Void)?
    /// Whether the field may be left empty; only changes the hint inside the field.
    var isOptional = false
    @State private var revealed = SecretVisibility.initiallyRevealed(
        visibleByDefault: AppDefaults.store.bool(forKey: SecretVisibility.defaultsKey))
    @Environment(\.scenePhase) private var phase
    @AppStorage("secretRevealTimeoutSeconds", store: AppDefaults.store) private var timeout = SecretDisplay.revealTimeoutSeconds
    @AppStorage(SecretVisibility.defaultsKey, store: AppDefaults.store) private var visibleByDefault = false
    /// Short hint inside the empty field, like the "Required" hint of the Name row; the title is
    /// already the row's label, so repeating it would read twice.
    private var placeholder: String { isOptional ? "Optional" : "Required" }

    var body: some View {
        LabeledContent(title) {
            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                HStack {
                    Group {
                        // LabeledContent shows the title; a Form would draw the field's own title
                        // as a second label beside it.
                        if revealed { TextField(text: $text, prompt: Text(placeholder)) { Text(title) } }
                        else { SecureField(text: $text, prompt: Text(placeholder)) { Text(title) } }
                    }
                    .labelsHidden()
                    .focused($inputFocused)
                    .accessibilityLabel(title)
                    Button { revealed.toggle() } label: {
                        Image(systemName: revealed ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.inputAccessory)
                    .help(revealed ? "Hide" : "Reveal")
                    .accessibilityLabel(ControlLabels.action(revealed ? "Hide" : "Reveal", field: title))
                    if let generate {
                        Button(action: generate) { Image(systemName: "dice") }
                            .buttonStyle(.inputAccessory)
                            .help("Generate")
                            .accessibilityLabel(ControlLabels.action("Generate", field: title))
                    }
                }
                if let strength { Text("Strength: \(strength.rawValue)").font(Typography.utility) }
            }
        }
        #if os(iOS)
        .labeledContentStyle(.vertical)
        .editorFocusArea($inputFocused)
        #endif
        .task(id: revealed) {
            guard revealed, let delay = SecretVisibility.autoHideDelay(visibleByDefault: visibleByDefault, timeout: timeout) else { return }
            do { try await Task.sleep(for: .seconds(delay)); revealed = false }
            catch { return }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in revealed = false }
        .onChange(of: phase) { if phase != .active { revealed = SecretVisibility.initiallyRevealed(visibleByDefault: visibleByDefault) } }
        .onChange(of: visibleByDefault) { revealed = SecretVisibility.initiallyRevealed(visibleByDefault: visibleByDefault) }
        .onDisappear { revealed = false }
    }
}

/// Multiline notes use the system editor and retain a visible label.
struct NotesInput: View {
    @FocusState private var inputFocused: Bool
    let title: String
    @Binding var text: String
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            #if !os(iOS)
            Text(title).font(Typography.fieldLabel)
            #endif
            TextEditor(text: $text).scrollContentBackground(.hidden)
                .frame(minHeight: ControlMetrics.notesMinimumHeight)
                .focused($inputFocused)
                .accessibilityLabel(title)
        }
        #if os(iOS)
        .editorFocusArea($inputFocused)
        #endif
    }
}

/// Menu and radio selection share typed values and native keyboard behavior.
struct NativeSelection<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    var radio = false
    var body: some View {
        if radio { picker.pickerStyle(.radioGroup) }
        else { picker.pickerStyle(.menu) }
    }
    private var picker: some View {
        Picker(title, selection: $selection) {
            ForEach(options, id: \.value) { option in Text(option.label).tag(option.value) }
        }
    }
}

/// Native checkbox or switch; label remains visible and accessible.
struct NativeToggle: View {
    let title: String
    @Binding var isOn: Bool
    var switchStyle = false
    var body: some View {
        if switchStyle { Toggle(title, isOn: $isOn).toggleStyle(.switch) }
        else { Toggle(title, isOn: $isOn).toggleStyle(.checkbox) }
    }
}

/// System calendar field with locale-aware date formatting.
struct NativeDateInput: View {
    let title: String
    @Binding var date: Date
    var body: some View { DatePicker(title, selection: $date, displayedComponents: .date) }
}

private struct InputControlsPreview: View {
    @State private var text = ""
    @State private var enabled = false
    @State private var selection = 0
    @State private var date = Date()
    var body: some View {
        Form {
            LabeledTextInput(title: "Username", text: $text, example: "name@example.com")
            SecretInput(title: "Password", text: $text, strength: .good, generate: {})
            NotesInput(title: "Notes", text: $text)
            NativeSelection(title: "Vault", selection: $selection, options: [(0, "Personal"), (1, "Work")])
            NativeSelection(title: "Type", selection: $selection, options: [(0, "Login"), (1, "Note")], radio: true)
            NativeToggle(title: "Favorite", isOn: $enabled)
            NativeToggle(title: "Enabled", isOn: $enabled, switchStyle: true)
            NativeDateInput(title: "Expires", date: $date)
        }.formStyle(.grouped).frame(width: ControlMetrics.previewWidth)
    }
}
#Preview("Inputs · Light") { InputControlsPreview().preferredColorScheme(.light) }
#Preview("Inputs · Dark") { InputControlsPreview().preferredColorScheme(.dark) }

/// Concealed input for the master password.
///
/// It has no `.password` content type on purpose: macOS then opened its "Passwords…" menu by
/// itself as soon as the unlock screen focused the field, over the window and in the way of
/// VoiceOver. Edit > AutoFill still offers other password managers.
struct AuthSecretInput: View {
    let title: String
    @Binding var text: String
    var body: some View {
        SecureField(title, text: $text)
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel(title)
    }
}

struct AuthPrimaryLabel: View {
    let title: String
    let loading: Bool
    var body: some View {
        Text(title).opacity(loading ? 0 : 1)
            .frame(maxWidth: .infinity, minHeight: 20)
            .overlay { if loading { ProgressView().controlSize(.small) } }
            .accessibilityLabel(loading ? "Please wait" : title)
    }
}

// MARK: - Phone numbers

/// Editing state for one phone field: an optional calling code and the rest as typed.
///
/// A stored value is only split when it starts with "+<calling code>"; anything else (national
/// numbers, "00" prefixes, text the parser cannot read) stays in `local` exactly as typed, and
/// an untouched field is never rewritten.
nonisolated struct PhoneEntry: Equatable {
    var callingCode: String?
    var local: String

    init(callingCode: String?, local: String) {
        self.callingCode = callingCode
        self.local = local
    }

    init(stored: String) {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("+"), let code = PhoneNumber(parsing: trimmed)?.callingCode,
              trimmed.dropFirst().hasPrefix(code) else {
            self.init(callingCode: nil, local: stored)
            return
        }
        let rest = trimmed.dropFirst(1 + code.count)
        self.init(callingCode: code, local: String(rest.drop { $0 == " " || $0 == "-" || $0 == "." || $0 == "\u{00A0}" }))
    }

    /// "+82 10-1234-5678", or the local text alone when there is no calling code.
    var stored: String {
        guard let callingCode, !local.isEmpty else { return local }
        return "+\(callingCode) \(local)"
    }
}

/// Countries for the calling-code menu: the current region first, then by localized name.
@MainActor
enum PhoneCountries {
    nonisolated struct Entry: Identifiable, Hashable {
        let region: String
        let callingCode: String
        let title: String
        var id: String { region }
    }

    static let all: [Entry] = {
        let current = Locale.current.region?.identifier
        let entries = PhoneNumber.countries.map { country in
            Entry(region: country.region, callingCode: country.callingCode,
                  title: "\(Locale.current.localizedString(forRegionCode: country.region) ?? country.region) (+\(country.callingCode))")
        }
        return entries.sorted { lhs, rhs in
            if lhs.region == current { return true }
            if rhs.region == current { return false }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }()

    /// A region for a calling code shared by several countries (+1, +7, +44): prefer the
    /// user's own region, else the first listed.
    static func region(for callingCode: String?) -> String? {
        guard let callingCode else { return nil }
        if let current = Locale.current.region?.identifier,
           all.contains(where: { $0.region == current && $0.callingCode == callingCode }) { return current }
        return all.first { $0.callingCode == callingCode }?.region
    }
}

/// Phone input: a calling-code menu (type a country name to jump) beside the number.
/// Pasting "+82 10-1234-5678" into the number field moves "+82" into the menu.
struct PhoneNumberField: View {
    @FocusState private var inputFocused: Bool
    let title: String
    @Binding var value: String?
    @State private var entry = PhoneEntry(callingCode: nil, local: "")
    @State private var region: String?
    @State private var loaded = false

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: Spacing.headerGap) {
                Picker("Country calling code for \(title)", selection: Binding(
                    get: { region },
                    set: { newRegion in
                        region = newRegion
                        entry.callingCode = PhoneCountries.all.first { $0.region == newRegion }?.callingCode
                        write()
                    })) {
                    Text("No Code").tag(String?.none)
                    Divider()
                    ForEach(PhoneCountries.all) { country in
                        Text(country.title).tag(Optional(country.region))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                TextField(title, text: Binding(
                    get: { entry.local },
                    set: { text in
                        if text.trimmingCharacters(in: .whitespaces).hasPrefix("+") {
                            let pasted = PhoneEntry(stored: text)
                            if pasted.callingCode != nil {
                                entry = pasted
                                region = PhoneCountries.region(for: pasted.callingCode)
                                write()
                                return
                            }
                        }
                        entry.local = text
                        write()
                    }), prompt: Text("Phone number"))
                    .labelsHidden()
                    .focused($inputFocused)
                    .accessibilityLabel(title)
            }
        }
        #if os(iOS)
        .labeledContentStyle(.vertical)
        .editorFocusArea($inputFocused)
        #endif
        .onAppear(perform: load)
        .onChange(of: value) { if !loaded || value != (entry.stored.isEmpty ? nil : entry.stored) { load() } }
    }

    private func load() {
        entry = PhoneEntry(stored: value ?? "")
        region = PhoneCountries.region(for: entry.callingCode)
        loaded = true
    }

    /// Only called from user edits, so an untouched value round-trips unchanged.
    private func write() {
        let stored = entry.stored
        value = stored.isEmpty ? nil : stored
    }
}

/// Read-only phone presentation: formatted when the parser understands the value, otherwise
/// the stored text unchanged.
nonisolated enum PhoneDisplay {
    static func text(_ raw: String) -> String {
        PhoneNumber(parsing: raw)?.formatted ?? raw
    }

    /// `tel:` link with the E.164 number, or the national digits when no calling code is stored.
    static func telURL(_ raw: String) -> URL? {
        guard let parsed = PhoneNumber(parsing: raw) else { return nil }
        let number = parsed.e164 ?? parsed.national
        guard !number.isEmpty else { return nil }
        return URL(string: "tel:" + number)
    }
}

// MARK: - Buttons inside inputs

/// Icon buttons that sit inside an input row (reveal, generate, copy, clear): plain and
/// secondary, with a quiet circle while hovered or pressed. Not Liquid Glass: glass is for the
/// toolbar and floating controls above content (Apple HIG, "Materials"); a glass capsule inside
/// a text field reads as a second control stacked on the field.
struct InputAccessoryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        InputAccessoryButtonBody(configuration: configuration)
    }
}

extension ButtonStyle where Self == InputAccessoryButtonStyle {
    static var inputAccessory: InputAccessoryButtonStyle { InputAccessoryButtonStyle() }
}

/// A view, so it can track hover and read `isEnabled` (custom styles are not dimmed by the
/// system when disabled).
private struct InputAccessoryButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    private var foreground: AnyShapeStyle {
        if !isEnabled { return AnyShapeStyle(HierarchicalShapeStyle.tertiary) }
        if configuration.role == .destructive { return AnyShapeStyle(Color.red) }
        return isHovered ? AnyShapeStyle(HierarchicalShapeStyle.primary) : AnyShapeStyle(HierarchicalShapeStyle.secondary)
    }

    var body: some View {
        configuration.label
            .labelStyle(.iconOnly)
            .imageScale(.medium)
            .foregroundStyle(foreground)
            .frame(width: ControlMetrics.rowAction, height: ControlMetrics.rowAction)
            .background {
                Circle()
                    .fill(HierarchicalShapeStyle.quaternary)
                    .opacity(isEnabled && (isHovered || configuration.isPressed) ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .contentShape(Circle())
            .onHover { isHovered = $0 }
    }
}

#if os(iOS)
extension View {
    /// Include the label and whitespace in the hit area without covering accessory buttons.
    func editorFocusArea(_ focus: FocusState<Bool>.Binding) -> some View {
        frame(maxWidth: .infinity, minHeight: MobileMetrics.touchTarget, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { focus.wrappedValue = true }
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    }
}
#endif
