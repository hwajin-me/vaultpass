import AppKit
import Observation
import SwiftUI

/// The popover's look: Settings > Appearance as the app published it, adjusted by the Safari
/// settings (`SafariDisplayPreferences`): its own light or dark choice and text size when
/// set, the font design and the icons. Read before the first frame and again at each opening.
enum SafariPopoverDisplay {
    struct Loaded: Equatable {
        var preferences = SafariDisplayPreferences()
        var colorScheme: ColorScheme?
    }

    /// Applies the size to this process's tokens (so every `Typography` and `Spacing` token
    /// scales) and returns the rest for the view.
    @MainActor
    static func load(from store: UserDefaults? = SharedPreferences.store) -> Loaded {
        let app = InterfaceAppearance.sharedChoices(in: store)
        let preferences = SafariDisplayPreferences.load(from: store)
        var values = app.values
        if let size = preferences.textSize.flatMap({ InterfaceSize(rawValue: $0.rawValue) }) { values.size = size }
        InterfaceAppearance.shared.update(values)
        let scheme: ColorScheme? = switch preferences.appearance {
        case nil: app.colorScheme
        case .system?: nil
        case .light?: .light
        case .dark?: .dark
        }
        return Loaded(preferences: preferences, colorScheme: scheme)
    }
}

extension EnvironmentValues {
    @Entry var safariDisplay = SafariDisplayPreferences()
}

/// The popover root's counterpart of `SharedInterfaceAppearanceModifier`: the same tokens and
/// accent (`interfaceAppearance()`), with the Safari settings on top.
struct SafariPopoverAppearanceModifier<Trigger: Equatable>: ViewModifier {
    let trigger: Trigger
    @State private var display = SafariPopoverDisplay.load()

    func body(content: Content) -> some View {
        content
            .interfaceAppearance()
            .preferredColorScheme(display.colorScheme)
            .environment(\.safariDisplay, display.preferences)
            .onChange(of: trigger) { display = SafariPopoverDisplay.load() }
    }
}

extension View {
    /// Attach once, at the popover root; `trigger` changes at each opening.
    func safariPopoverAppearance<Trigger: Equatable>(reloadingOn trigger: Trigger) -> some View {
        modifier(SafariPopoverAppearanceModifier(trigger: trigger))
    }

    /// Selection and pointer hover of a popover row. See `SafariRowGlass`.
    func safariRowGlass(selected: Bool, hovered: Bool) -> some View {
        modifier(SafariRowGlass(selected: selected, hovered: hovered))
    }
}

/// The highlighted row (arrow keys) is accent-tinted glass, as before (`GlassRowHighlight`);
/// the row under the pointer gets plain glass, lighter than a selection. Rows sit in one
/// `GlassEffectContainer`, so the glass moves from row to row as one shape. With Reduce
/// Transparency or Increase Contrast both become opaque fills.
struct SafariRowGlass: ViewModifier {
    let selected: Bool
    let hovered: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Spacing.headerGap, style: .continuous)
        if selected || !hovered {
            content.glassRowHighlight(selected)
        } else if reduceTransparency || contrast == .increased {
            content.background(.quaternary, in: shape)
        } else {
            content.glassEffect(Glass.regular.interactive(), in: shape)
        }
    }
}

/// Icons VaultPass already holds for listed items, by item ID. Filled by `loader`, which asks the
/// app for what its icon cache has; the extension never fetches an icon from the network.
/// Emptied when the popover closes and on the vault signal, like the rows.
@MainActor
@Observable
final class SafariIconStore {
    nonisolated struct Icons: Sendable {
        var custom: Data?
        var favicon: Data?
    }

    static let shared = SafariIconStore()

    private(set) var custom: [String: NSImage] = [:]
    private(set) var favicons: [String: NSImage] = [:]
    /// The bytes behind the images, for the page's inline menu (`SafariRowIconChoice.inlineFields`).
    @ObservationIgnored private(set) var data: [String: Icons] = [:]
    /// The app's answer for these items; nil while the app offers no icons to the extension,
    /// and then every row shows the fallback.
    @ObservationIgnored var loader: (@MainActor ([String]) async -> [String: Icons])?
    @ObservationIgnored private var generation: UInt64 = 0

    /// Asks for the items not asked for yet. Images over 64 KB are ignored: an icon is small.
    func load(itemIDs: [String]) async {
        guard let loader else { return }
        let missing = itemIDs.filter { custom[$0] == nil && favicons[$0] == nil }
        guard !missing.isEmpty else { return }
        let start = generation
        let answer = await loader(missing)
        guard generation == start else { return }
        for (id, icons) in answer {
            var kept = Icons()
            if let bytes = icons.custom, bytes.count <= 65_536, let image = NSImage(data: bytes) { custom[id] = image; kept.custom = bytes }
            if let bytes = icons.favicon, bytes.count <= 65_536, let image = NSImage(data: bytes) { favicons[id] = image; kept.favicon = bytes }
            data[id] = kept
        }
    }

    func clear() {
        generation &+= 1
        custom.removeAll()
        favicons.removeAll()
        data.removeAll()
    }

    /// An inline-menu row's fields under the current Safari display settings.
    func inlineFields(for row: SafariPopoverModel.Row, store: UserDefaults? = SharedPreferences.store) -> [String: String] {
        SafariRowIconChoice.inlineFields(SafariDisplayPreferences.load(from: store), kind: row.kind, title: row.title,
                                         customIcon: data[row.itemID]?.custom, favicon: data[row.itemID]?.favicon)
    }
}

/// The icon in front of a popover row's name (`SafariRowIconChoice`).
struct SafariRowIconView: View {
    let row: SafariPopoverModel.Row
    var store = SafariIconStore.shared
    @Environment(\.safariDisplay) private var display

    /// Monogram colors, as the app's list (`MonogramTile.palette`).
    static let palette: [Color] = [.blue, .indigo, .purple, .pink, .red, .orange, .green, .teal]

    var body: some View {
        let size = Spacing.itemRowIconSize
        let custom = store.custom[row.itemID], favicon = store.favicons[row.itemID]
        switch SafariRowIconChoice.resolve(display, kind: row.kind, title: row.title,
                                           hasCustomIcon: custom != nil, hasFavicon: favicon != nil) {
        case .none:
            EmptyView()
        case .customIcon:
            artwork(custom, size: size)
        case .favicon:
            artwork(favicon, size: size)
        case .symbol(let name):
            Image(systemName: name)
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        case .monogram(let letter, let tint):
            RoundedRectangle(cornerRadius: ControlMetrics.monogramCornerRadius, style: .continuous)
                .fill(Self.palette[tint % Self.palette.count].gradient)
                .overlay {
                    // Proportional to the tile, as in the app's list; the tile size is already scaled.
                    Text(letter)
                        .font(.system(size: size * 0.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                }
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func artwork(_ image: NSImage?, size: CGFloat) -> some View {
        if let image {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .iconTile(size: size)
                .accessibilityHidden(true)
        }
    }
}

#if DEBUG
extension SafariPopoverModel.Row {
    static let canvas = Self(id: "sample", itemID: "sample", kind: .login, title: "Atlas",
                             subtitle: "alex@example.com", requestID: "sample", favorite: true)
}

#Preview("Site icon") {
    SafariRowIconView(row: .canvas)
}
#endif
