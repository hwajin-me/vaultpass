import SwiftUI

/// Settings > Appearance: interface size, list density, light or dark, accent theme, and the
/// categories the sidebar shows.
/// Every change applies at once to all windows (the preview below is the real design
/// system), syncs to the user's other Macs and reaches the AutoFill and Safari popovers.
struct AppearanceSettingsPane: View {
    @ObservedObject var viewModel: SettingsSyncViewModel

    private var values: InterfaceAppearance.Values { InterfaceAppearance.Values(settings: viewModel.settings) }

    private func set(_ change: (inout InterfaceAppearance.Values) -> Void) {
        var next = values
        change(&next)
        viewModel.edit { next.write(to: &$0) }
    }

    private var isDefault: Bool {
        values == InterfaceAppearance.Values() && viewModel.settings.appearance == .system
    }

    /// On when the category is shown; the setting stores the hidden ones.
    private func sidebarBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { !viewModel.settings.hiddenSidebarCategories.contains(key) },
            set: { shown in viewModel.edit { if shown { $0.hiddenSidebarCategories.remove(key) } else { $0.hiddenSidebarCategories.insert(key) } } }
        )
    }

    @State private var arrangesLayout = false

    var body: some View {
        Form {
            Section {
                Picker("Interface size", selection: Binding(get: { values.size }, set: { size in set { $0.size = size } })) {
                    ForEach(InterfaceSize.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("List density", selection: Binding(get: { values.density }, set: { density in set { $0.density = density } })) {
                    ForEach(ListDensity.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                AppearancePreview()
            } header: {
                Text("Size")
            } footer: {
                Text("Text, spacing, controls and window sizes follow the interface size. View › Increase Size (⌘+), Decrease Size (⌘−) and Actual Size (⌘0) change it from any window.")
            }

            Section {
                Picker("Appearance", selection: Binding(
                    get: { viewModel.settings.appearance }, set: { value in viewModel.edit { $0.appearance = value } }
                )) {
                    Text("System").tag(NonSecretSettings.Appearance.system)
                    Text("Light").tag(NonSecretSettings.Appearance.light)
                    Text("Dark").tag(NonSecretSettings.Appearance.dark)
                }
                LabeledContent("Item layout") { Button("Change Order…") { arrangesLayout = true } }
                    .sheet(isPresented: $arrangesLayout) { DetailLayoutSheet(type: .login, showsTypePicker: true) }
                Picker("Item detail background", selection: Binding(get: { viewModel.settings.detailCardStyle }, set: { value in viewModel.edit { $0.detailCardStyle = value } })) {
                    Text("System").tag("system")
                    Text("Tinted").tag("tinted")
                }
                Picker("Item detail color", selection: Binding(get: { viewModel.settings.detailCardAccent }, set: { value in viewModel.edit { $0.detailCardAccent = value } })) {
                    Text("Blue").tag("blue")
                    Text("Purple").tag("purple")
                    Text("Teal").tag("teal")
                    Text("Orange").tag("orange")
                }
                .disabled(viewModel.settings.detailCardStyle != "tinted")
                Picker("Accent", selection: Binding(get: { values.theme }, set: { theme in set { $0.theme = theme } })) {
                    ForEach(AppTheme.allCases) { theme in
                        HStack(spacing: Spacing.headerGap) {
                            ThemeSwatch(theme: theme)
                            Text(theme.title)
                        }
                        .tag(theme)
                        .accessibilityLabel(theme.title)
                    }
                }
                .pickerStyle(.radioGroup)
            } header: {
                Text("Color")
            } footer: {
                Text("Every theme keeps text readable in light and dark mode and is stronger with Increase Contrast. VaultPass also follows Reduce Transparency and Increase Contrast in System Settings › Accessibility.")
            }

            Section {
                ForEach(SidebarCategoryOption.all) { option in
                    Toggle(isOn: sidebarBinding(option.key)) {
                        Label(option.title, systemImage: option.symbol)
                    }
                    .accessibilityLabel("Show \(option.title) in the sidebar")
                }
                Button("Show All") { viewModel.edit { $0.hiddenSidebarCategories = [] } }
                    .modifier(FloatingActionStyle())
                    .disabled(viewModel.settings.hiddenSidebarCategories.isEmpty)
            } header: {
                Text("Sidebar")
            } footer: {
                Text("Hidden categories leave the sidebar only: their items stay in All Items and search. All Items, folders and Trash are always shown.")
            }

            Section {
                Button("Restore Defaults") {
                    viewModel.edit {
                        InterfaceAppearance.Values().write(to: &$0)
                        $0.appearance = .system
                    }
                }
                // Neutral glass: a reset is never the pane's primary action.
                .modifier(FloatingActionStyle())
                .disabled(isDefault)
            }
        }
    }
}

/// A list row and a field drawn with the live tokens, so the effect of a choice is visible
/// next to the control. Decorative and static: one element for VoiceOver.
private struct AppearancePreview: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            HStack(spacing: Spacing.itemRowGap) {
                SymbolTile(symbol: "key.fill", size: Spacing.itemRowIconSize)
                VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                    Text("Example Bank").font(Typography.listTitle)
                    Text("alex@example.com").font(Typography.listSubtitle).foregroundStyle(.secondary)
                }
                Spacer(minLength: Spacing.small)
                Image(systemName: "star.fill").imageScale(.small).foregroundStyle(AccentStyle.text)
            }
            .padding(.vertical, Spacing.listRowVertical)
            .frame(minHeight: ControlMetrics.listRowMinHeight)
            Divider()
            HStack {
                Text("Website").font(Typography.fieldValue)
                Spacer()
                Text("example.com").font(Typography.fieldValue.monospaced()).foregroundStyle(AccentStyle.text)
            }
            .padding(.vertical, Spacing.rowVertical)
        }
        .padding(.horizontal, Spacing.rowHorizontal)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preview of a list row and a field at this size")
    }
}

/// The theme's color for the current appearance; System shows the system accent.
private struct ThemeSwatch: View {
    let theme: AppTheme

    var body: some View {
        Circle()
            .fill(theme.palette.map { AnyShapeStyle($0.color) } ?? AnyShapeStyle(Color.accentColor))
            .frame(width: ControlMetrics.iconSmall, height: ControlMetrics.iconSmall)
            .overlay(Circle().strokeBorder(.separator, lineWidth: ControlMetrics.cardBorderWidth))
            .accessibilityHidden(true)
    }
}

#if DEBUG
#Preview("Appearance", traits: .fixedLayout(width: 880, height: 680)) {
    CanvasPreview { data in
        data.settings(.appearance)
    }
}
#endif
