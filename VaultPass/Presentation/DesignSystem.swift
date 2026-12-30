import Observation
import SwiftUI
import Synchronization

#if os(macOS)
/// Extension targets copy the PNG as a loose resource, outside the app asset catalog.
struct VaultPassExtensionIcon: View {
    private static let logo = Bundle.main.url(forResource: "icon", withExtension: "png").flatMap { NSImage(contentsOf: $0) }
    var body: some View {
        Group {
            if let logo = Self.logo { Image(nsImage: logo).resizable().scaledToFit() }
            else { Image(systemName: "lock.shield").resizable().scaledToFit() }
        }
        .accessibilityHidden(true)
    }
}
#endif

// MARK: - Typography
//
// All font roles for the VaultPass Presentation layer.
//
// Use these constants instead of raw `.font(...)` values to keep
// the type scale consistent across every view. Change a role here
// and every consumer updates automatically.
//
// macOS type scale reference (approximate pt sizes at default size):
//   .largeTitle 26 · .title 22 · .title2 17 · .title3 15
//   .headline 13 semibold · .body 13 · .callout 12
//   .subheadline 11 · .footnote 10 · .caption 10
enum Typography {
    /// Item name in the detail pane — the largest text on screen.
    static var pageTitle: Font {
        #if os(iOS)
        .title2.bold()
        #else
        InterfaceAppearance.font(.largeTitle.bold(), points: 26, weight: .bold)
        #endif
    }

    /// The item title in a narrow detail pane, where the large title would wrap early.
    static var compactPageTitle: Font {
        InterfaceAppearance.font(.title2.bold(), points: 20, weight: .bold)
    }

    /// Card section headings ("Credentials", "Websites") — clearly above body text.
    static var sectionHeader: Font {
        #if os(iOS)
        .footnote
        #else
        InterfaceAppearance.font(.title3, points: 15)
        #endif
    }

    /// Primary field content — the value the user cares about.
    static var fieldValue: Font { InterfaceAppearance.font(.body, points: 13) }

    /// Verification code in the item's detail card: the one value read digit by digit and typed
    /// elsewhere, so it is larger than other values. Tabular digits keep the code from shifting
    /// width as it changes, without switching to a monospaced typeface.
    static var codeHero: Font { InterfaceAppearance.font(.title2, points: 17).monospacedDigit() }

    /// Small label rendered above a field value.
    static var fieldLabel: Font {
        #if os(iOS)
        .footnote.weight(.medium)
        #else
        InterfaceAppearance.font(.subheadline, points: 11)
        #endif
    }

    /// Utility text: COPY button, footer dates, metadata.
    static var utility: Font { InterfaceAppearance.font(.caption, points: 10) }

    /// Item name in the list pane.
    static var listTitle: Font { InterfaceAppearance.font(.body, points: 13) }

    /// Secondary subtitle in the list pane (username, last 4 digits, etc.).
    static var listSubtitle: Font { InterfaceAppearance.font(.subheadline, points: 11) }
    /// The letter that starts each alphabetical group of the item list.
    static var listSectionLetter: Font { listSubtitle.bold() }

    /// Status banner text (e.g. "This item is in Trash.") — slightly larger than utility/caption.
    static var bannerText: Font { InterfaceAppearance.font(.callout, points: 12) }
    /// The password generator's result: large and fixed-width, so each character is distinct.
    static var generatedValue: Font { InterfaceAppearance.font(.title3, points: 17, design: .monospaced) }
    /// The floating "Copied …" capsule: a step above banner text so it reads at a glance.
    static var copyNotice: Font { InterfaceAppearance.font(.body, points: 14, weight: .medium) }

    /// Prominent status label on loading/syncing screens (e.g. "Fetching vault…").
    /// Semibold weight distinguishes it from regular body copy in loading contexts.
    static var progressLabel: Font { InterfaceAppearance.font(.headline, points: 13, weight: .semibold) }

    /// Inline field label shown above a form input (e.g. "Authentication code").
    /// Slightly heavier than `fieldLabel` to visually separate it from body content.
    static var fieldLabelProminent: Font { InterfaceAppearance.font(.callout.weight(.medium), points: 12, weight: .medium) }

    /// Top-level sidebar rows (All Items, Favorites, item types, Trash).
    /// `.body` matches the system "Medium" sidebar size; VaultPass's own sidebar applies no font at
    /// all so the user's Sidebar icon size preference wins. Kept for other sidebars.
    static var sidebarRow: Font { InterfaceAppearance.font(.body, points: 13) }

    /// Child sidebar rows (user-created folders).
    static var sidebarChildRow: Font { InterfaceAppearance.font(.body, points: 13) }

    /// Large icon on the Login, TOTP, and Unlock screens (keyhole / app symbol).
    static var screenIcon: Font { InterfaceAppearance.font(.system(size: 48), points: 48) }

    /// Primary heading on the Login, TOTP, and Unlock screens ("Welcome to VaultPass").
    static var screenHeading: Font { InterfaceAppearance.font(.title.bold(), points: 22, weight: .bold) }

    /// Secondary body copy on the Login, TOTP, and Unlock screens.
    static var screenBody: Font { InterfaceAppearance.font(.callout, points: 12) }

    /// One character per cell in Large Type.
    static var largeType: Font { InterfaceAppearance.font(.system(size: 48, weight: .medium, design: .monospaced), points: 48, weight: .medium, design: .monospaced) }
}

// MARK: - Spacing
//
// Named spacing tokens for the VaultPass Presentation layer.
//
// Prefer these over inline CGFloat literals so that layout rhythm
// stays consistent and tweaks propagate everywhere at once.
/// Values follow macOS-native density (Apple Passwords, 1Password 8 compact): an earlier pass
/// used roomier, iOS-like gaps that left little content on a laptop screen. They move together,
/// so proportions between margins, cards and rows stay as they were.
enum Spacing {
    static let none: CGFloat = 0
    /// Top and bottom padding of a vault list row; follows List density as well as size.
    static var listRowVertical: CGFloat { InterfaceAppearance.listPoints(4) }
    static var compact: CGFloat { InterfaceAppearance.points(2) }
    static var small: CGFloat { InterfaceAppearance.points(4) }
    static var compactControlGap: CGFloat { InterfaceAppearance.points(2) }
    static var pickerWidth: CGFloat { InterfaceAppearance.points(440) }
    static var pickerHeight: CGFloat { InterfaceAppearance.points(480) }
    static var pickerMinWidth: CGFloat { InterfaceAppearance.points(400) }
    // Includes the Mac picker's own search field and Cancel bar (Safari's sheet has no toolbar).
    static var pickerMinHeight: CGFloat { InterfaceAppearance.points(320) }
    /// Horizontal margin at the left and right edges of the detail pane.
    static var pageMargin: CGFloat { InterfaceAppearance.points(16) }
    /// Top padding above the item title / page header.
    static var pageTop: CGFloat { InterfaceAppearance.points(20) }
    /// Bottom padding below the item title before the first section card.
    static var pageHeaderBottom: CGFloat { InterfaceAppearance.points(8) }
    /// Vertical padding above a section card (between cards or from the top).
    static var cardTop: CGFloat { InterfaceAppearance.points(8) }
    /// Vertical padding below a section card. Equal to `cardTop`, so two cards read as one page
    /// rather than separate pages (design review, detail pane).
    static var cardBottom: CGFloat { InterfaceAppearance.points(8) }
    /// Gap between a section header label and the card below it.
    static var headerGap: CGFloat { InterfaceAppearance.points(6) }
    /// Vertical padding inside a field row (top and bottom).
    static var rowVertical: CGFloat { InterfaceAppearance.points(6) }
    /// Extra vertical padding for a row of a grouped Form. The Form already insets its rows, so
    /// `rowVertical` there would count twice.
    static var formRowVertical: CGFloat {
        #if os(iOS)
        0 // Grouped forms already inset the content on both sides of each row.
        #else
        InterfaceAppearance.points(1)
        #endif
    }
    /// Space between a field label and its value, shared by detail and edit rows.
    static var fieldLabelGap: CGFloat {
        #if os(iOS)
        3
        #else
        compact
        #endif
    }
    /// Horizontal padding inside a field row (left and right).
    static var rowHorizontal: CGFloat { InterfaceAppearance.points(10) }
    /// Uniform padding inside the item metadata footer (created / updated dates).
    static var footerPadding: CGFloat { InterfaceAppearance.points(10) }
    /// Horizontal padding inside status banners (sync error, trash banner).
    static var bannerHorizontal: CGFloat { InterfaceAppearance.points(10) }
    /// Horizontal padding for sidebar footer elements (e.g. sync status label).
    /// Matches the visual inset of sidebar section headers.
    static var sidebarHorizontal: CGFloat { InterfaceAppearance.points(20) }
    /// Bottom padding for the sidebar sync status label — slightly more than `rowVertical`
    /// to give the footer visual breathing room above the window edge.
    static var sidebarStatusBottom: CGFloat { InterfaceAppearance.points(10) }
    /// Space between an item icon and its text in the native list row.
    static var itemRowGap: CGFloat { InterfaceAppearance.points(8) }
    /// Favicon/type symbol dimension in the item list.
    static var itemRowIconSize: CGFloat { InterfaceAppearance.points(24) }
    /// Vertical gap between title and subtitle in an item row.
    static var itemRowTextGap: CGFloat { InterfaceAppearance.points(2) }
    /// Minimum space between an account name and its one-time code in the Codes list.
    static var codeNameGap: CGFloat { InterfaceAppearance.points(16) }
    /// Vertical padding inside status banners.
    static var bannerVertical: CGFloat { InterfaceAppearance.points(6) }
    /// Gap between wrapped tags (type, folder, collection) under the item title.
    nonisolated static var tagGap: CGFloat { InterfaceAppearance.points(6) }
    /// Inner padding for read-only display fields (e.g. the email chip on UnlockView).
    static var readOnlyField: CGFloat { InterfaceAppearance.points(6) }
    /// Horizontal inner padding for inline badge labels (e.g. org membership badge on item rows).
    static var badgeHorizontal: CGFloat { InterfaceAppearance.points(5) }
    /// Vertical inner padding for inline badge labels.
    static var badgeVertical: CGFloat { InterfaceAppearance.points(1) }
    /// Corner radius for inline badge labels.
    static var badgeCornerRadius: CGFloat { InterfaceAppearance.points(4) }
    /// Horizontal padding on full-screen auth/sync flows (Login, TOTP, Unlock, SyncProgress).
    static var screenHorizontal: CGFloat { InterfaceAppearance.points(32) }
    /// Width shared by the centered Login and Unlock cards, including their inner padding.
    static var authCardWidth: CGFloat { InterfaceAppearance.points(440) }
    /// Breathing room around the fields in centered authentication cards.
    static var authCardPadding: CGFloat { InterfaceAppearance.points(32) }
    /// Native-glass outline and opaque accessibility fallback use the same shape.
    static var authCardCornerRadius: CGFloat { InterfaceAppearance.points(28) }
    /// Vertical rhythm between authentication header, fields, errors, and actions.
    static var authCardGap: CGFloat { InterfaceAppearance.points(20) }
    /// Compact spacing inside an authentication header or loading indicator.
    static var authHeaderGap: CGFloat { InterfaceAppearance.points(6) }
    /// Width of the unlock password field and progress indicator.
    static var unlockFieldWidth: CGFloat { InterfaceAppearance.points(200) }
    /// Width of the sign-in fields and descriptive authentication text.
    static var authContentWidth: CGFloat { InterfaceAppearance.points(360) }
    /// App icon size on the unlock card.
    static var unlockIconSize: CGFloat { InterfaceAppearance.points(80) }
    /// Touch ID badge size and its offset from the app icon edge.
    static var biometricBadgeSize: CGFloat { InterfaceAppearance.points(32) }
    static var biometricBadgeOffset: CGFloat { InterfaceAppearance.points(6) }
    /// Minimum window dimensions for authentication flows.
    static var authWindowWidth: CGFloat { InterfaceAppearance.points(480) }
    static var authWindowHeight: CGFloat { InterfaceAppearance.points(400) }
}

/// Authentication contains text fields, so its surface stays opaque and system-colored.
/// Reserve Liquid Glass for the separate navigation and action layer.
struct AuthCardSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.background(Color.platformWindowBackground,
                           in: RoundedRectangle(cornerRadius: Spacing.authCardCornerRadius))
    }
}

/// Floating actions keep familiar opaque button styles when glass is inaccessible.
struct FloatingActionStyle: ViewModifier {
    var prominent = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            if prominent { content.buttonStyle(.borderedProminent) }
            else { content.buttonStyle(.bordered) }
        } else {
            if prominent { content.buttonStyle(.glassProminent) }
            else { content.buttonStyle(.glass) }
        }
    }
}

/// Sensitive QR codes use the same bounded reveal policy throughout template details.
enum TemplateDisplay {
    static var qrSize: CGFloat { InterfaceAppearance.points(224) }
    static let secretRevealSeconds: Double = SecretDisplay.revealTimeoutSeconds
}

/// Shared default; callers may configure the reveal duration through AppStorage.
nonisolated enum SecretDisplay {
    static let revealTimeoutSeconds: Double = 30
}

/// Dimensions shared by native form accessories; controls otherwise size to system metrics.
enum ControlMetrics {
    /// Main window minimum: sidebar, list and a readable detail pane side by side.
    static var mainWindowMinWidth: CGFloat { InterfaceAppearance.points(900) }
    static var mainWindowMinHeight: CGFloat { InterfaceAppearance.points(560) }
    /// Key export sheet: a warning, one password field and an error line without scrolling.
    static var keyExportSheetWidth: CGFloat { InterfaceAppearance.points(420) }
    static var keyExportSheetHeight: CGFloat { InterfaceAppearance.points(230) }
    /// Widest the detail pane's content grows: on a wide window, row actions (copy, open) stay
    /// near their values instead of drifting to the far edge.
    static var detailContentMax: CGFloat { InterfaceAppearance.points(720) }
    /// Smallest size of the layout and folder icon sheets on macOS.
    static var layoutSheetSize: CGSize { CGSize(width: InterfaceAppearance.points(420), height: InterfaceAppearance.points(480)) }
    /// The Wi-Fi QR code inside its card; "Show Larger" opens a big one.
    static var wifiQRThumbnail: CGFloat { InterfaceAppearance.points(120) }
    /// Logo of the linked login in "Sign in with": list-icon sized, so the row keeps the height of
    /// the fields around it.
    static var signInLogo: CGFloat { Spacing.itemRowIconSize }
    /// One symbol in the folder icon grid; also a comfortable touch target.
    static var folderIconCell: CGFloat { InterfaceAppearance.points(44) }
    static var iconSmall: CGFloat { InterfaceAppearance.points(16) }
    static var iconRegular: CGFloat { InterfaceAppearance.points(32) }
    static var iconLarge: CGFloat { InterfaceAppearance.points(48) }
    /// The icon at the top of the icon editor.
    static var iconEditorPreview: CGFloat { InterfaceAppearance.points(72) }
    static var notesMinimumHeight: CGFloat { InterfaceAppearance.points(96) }
    static var previewWidth: CGFloat { InterfaceAppearance.points(480) }
    /// Menu bar quick access panel.
    static var quickAccessWidth: CGFloat { InterfaceAppearance.points(360) }
    static var quickAccessListHeight: CGFloat { InterfaceAppearance.points(320) }
    /// Item names longer than this take the compact title in the detail header.
    static let detailTitleLongLength = 24
    /// Safari toolbar popover: room for a long login name and its address, and five or more
    /// rows before the list scrolls.
    static var safariPopoverWidth: CGFloat { InterfaceAppearance.points(360) }
    static var safariPopoverListHeight: CGFloat { InterfaceAppearance.points(288) }
    /// Compact sheets and popovers (master password re-prompt, sync issues).
    static var compactSheetWidth: CGFloat { InterfaceAppearance.points(360) }
    /// Item editor sheet: wide enough for label + value rows, tall enough for a login.
    static var editorMinWidth: CGFloat { InterfaceAppearance.points(480) }
    static var editorIdealWidth: CGFloat { InterfaceAppearance.points(600) }
    static var editorMinHeight: CGFloat { InterfaceAppearance.points(520) }
    static var editorIdealHeight: CGFloat { InterfaceAppearance.points(760) }
    /// Item editor sheet: room for a label and a full-width value side by side, and resizable
    /// (the editor remembers the size the user chose; see `EditorSheetSize`).
    static var itemEditorMinWidth: CGFloat { InterfaceAppearance.points(560) }
    static var itemEditorIdealWidth: CGFloat { InterfaceAppearance.points(640) }
    static var itemEditorMinHeight: CGFloat { InterfaceAppearance.points(560) }
    static var itemEditorIdealHeight: CGFloat { InterfaceAppearance.points(720) }
    /// Grouped cards and drop zones share one corner radius.
    static var cardCornerRadius: CGFloat { InterfaceAppearance.points(10) }
    /// Hairline card border.
    static let cardBorderWidth: CGFloat = 0.5
    /// Outline of a drop zone while a file is dragged over it.
    static let dropOutlineWidth: CGFloat = 2
    /// Import & Export window: room for the review table and its toolbar.
    static var exchangeMinWidth: CGFloat { InterfaceAppearance.points(620) }
    static var exchangeMinHeight: CGFloat { InterfaceAppearance.points(460) }
    /// Import review table: a few rows visible before the window grows.
    static var reviewTableMinHeight: CGFloat { InterfaceAppearance.points(200) }
    /// Column with one small button in a review table.
    static var previewColumnWidth: CGFloat { InterfaceAppearance.points(80) }
    /// Checkbox column of a review table.
    static var checkColumnWidth: CGFloat { InterfaceAppearance.points(60) }
    /// Single-task sheets (attachment upload, share to organization).
    static var sheetMinWidth: CGFloat { InterfaceAppearance.points(440) }
    static var sheetIdealWidth: CGFloat { InterfaceAppearance.points(500) }
    static var sheetMinHeight: CGFloat { InterfaceAppearance.points(360) }
    /// Sheets holding a list (collections to share into).
    static var listSheetMinHeight: CGFloat { InterfaceAppearance.points(440) }
    static var listSheetIdealHeight: CGFloat { InterfaceAppearance.points(660) }
    /// File list of the batch upload sheet: shows a few rows, scrolls past a screenful.
    static var batchListMinHeight: CGFloat { InterfaceAppearance.points(80) }
    static var batchListMaxHeight: CGFloat { InterfaceAppearance.points(400) }
    /// Per-file progress bar and status column in the batch upload sheet.
    static var batchProgressWidth: CGFloat { InterfaceAppearance.points(120) }
    static var batchStatusMaxWidth: CGFloat { InterfaceAppearance.points(220) }
    /// Generated value preview: room for two monospaced lines without the row jumping.
    static var generatorPreviewMinHeight: CGFloat { InterfaceAppearance.points(40) }
    /// Full-window progress (first sync).
    static var progressWindowMinWidth: CGFloat { InterfaceAppearance.points(480) }
    static var progressWindowMinHeight: CGFloat { InterfaceAppearance.points(320) }
    /// Minimum height of a letter ("A") between groups of the item list.
    static var listLetterMinHeight: CGFloat { InterfaceAppearance.points(20) }
    /// Item list rows hold a 26 pt icon plus two text lines.
    static var listRowMinHeight: CGFloat { InterfaceAppearance.listPoints(44) }
    /// Two list text lines with room for CJK line heights, at the interface size.
    static var listRowTwoLineHeight: CGFloat { InterfaceAppearance.points(40) }
    /// The one height of every item list row. Fixed, not a minimum: rows that sized themselves
    /// (taller CJK lines, compact density shorter than two lines) differed from the List's
    /// estimates, so the list stuttered and its scroll position drifted.
    static var listRowHeight: CGFloat { max(listRowMinHeight, listRowTwoLineHeight) }
    /// Room a sidebar row's name leaves for its "…" actions button while it shows.
    static var sidebarRowMenuWidth: CGFloat { InterfaceAppearance.points(20) }
    /// Middle column. Codes rows carry name, code and countdown on one line, so they need more.
    static var listColumnMin: CGFloat { InterfaceAppearance.points(220) }
    static var listColumnIdeal: CGFloat { InterfaceAppearance.points(280) }
    static var codesColumnMin: CGFloat { InterfaceAppearance.points(360) }
    static var codesColumnIdeal: CGFloat { InterfaceAppearance.points(420) }
    static var sidebarColumnMin: CGFloat { InterfaceAppearance.points(180) }
    static var sidebarColumnIdeal: CGFloat { InterfaceAppearance.points(210) }
    /// Sidebar symbols sit in one fixed column, so labels and counts line up across rows.
    static var sidebarSymbolWidth: CGFloat { InterfaceAppearance.points(18) }
    /// Countdown ring next to a one-time code in the codes list.
    static var countdownRing: CGFloat { InterfaceAppearance.points(28) }
    /// Countdown ring in the detail pane's code row: larger, so the seconds inside stay legible.
    static var countdownRingDetail: CGFloat { InterfaceAppearance.points(30) }
    /// The address map preview: a glance at the area, not a map to use.
    static var addressMapHeight: CGFloat { InterfaceAppearance.points(140) }
    /// Below this detail pane width the header labels move under the icon and title.
    static var detailHeaderNarrowWidth: CGFloat { InterfaceAppearance.points(480) }
    /// Item icon in the detail header. 40, not `iconLarge` (48): the title leads the header.
    static var detailHeaderIcon: CGFloat {
        #if os(iOS)
        60
        #else
        InterfaceAppearance.points(40)
        #endif
    }
    /// Continuous corner radius of the detail header icon (a quarter of its size).
    static var detailHeaderIconCornerRadius: CGFloat {
        #if os(iOS)
        15
        #else
        InterfaceAppearance.points(10)
        #endif
    }
    /// Square hit area of a trailing row action (reveal, copy, open), so the actions of every
    /// row type line up in one column.
    static var rowAction: CGFloat { InterfaceAppearance.points(22) }
    static var rowActionCornerRadius: CGFloat { InterfaceAppearance.points(5) }
    /// Keyboard focus ring drawn around a row action.
    static let focusRingWidth: CGFloat = 2
    /// Minimum cell width in Large Type.
    static var largeTypeCell: CGFloat { InterfaceAppearance.points(44) }
    /// One- or two-character inputs (password separator).
    static var shortFieldWidth: CGFloat { InterfaceAppearance.points(60) }
    /// Count fields (e.g. a Send's access limit): wide enough for "1,000,000" at body size.
    static var countFieldWidth: CGFloat { InterfaceAppearance.points(96) }
    /// Monogram tile corner radius, proportional to the 24 pt list icon (as 6 was to 26).
    static let artworkInset: CGFloat = 0
    static func artworkCornerRadius(size: CGFloat) -> CGFloat {
        size * monogramCornerRadius / Spacing.itemRowIconSize
    }
    static var monogramCornerRadius: CGFloat { InterfaceAppearance.points(5.5) }
}

/// Secondary text that stays readable: labels above values and footer dates in detail cards.
///
/// The system secondary label colour is black or white at about 50 % alpha, roughly 4:1 on a
/// light grouped card, under WCAG 1.4.3's 4.5:1 for small text. These alphas give about 5.7:1
/// (light, 60 % black on white) and 7:1 (dark, 70 % white on the dark card); Increase
/// Contrast uses the primary label colour.
enum TextContrast {
    static let lightSecondaryAlpha = 0.6
    static let darkSecondaryAlpha = 0.7

    static func secondary(scheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased { return .primary }
        return scheme == .dark ? Color.white.opacity(darkSecondaryAlpha) : Color.black.opacity(lightSecondaryAlpha)
    }
}

private struct SecondaryTextModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        content.foregroundStyle(TextContrast.secondary(scheme: scheme, contrast: contrast))
    }
}

/// Resting strength of a row action that is not hovered or focused: visible enough to find
/// without a pointer, quiet enough not to compete with the value.
enum RowActionOpacity {
    static func resting(_ contrast: ColorSchemeContrast) -> Double { contrast == .increased ? 0.75 : 0.4 }
}

/// Strength of the accent behind a keyboard-highlighted row (Quick Access, the Safari popover).
/// Light enough that primary text on it keeps its contrast; stronger with Increase Contrast.
/// Lives here rather than in `Opacity` because the Safari extension compiles this file only.
enum RowHighlightOpacity {
    static func tint(_ contrast: ColorSchemeContrast) -> Double { contrast == .increased ? 0.4 : 0.25 }
}

extension View {
    /// `TextContrast.secondary` for this appearance.
    func secondaryText() -> some View { modifier(SecondaryTextModifier()) }
}

/// Transient feedback (the "Copied" capsule) shown over the window content.
enum FeedbackTiming {
    static let copiedVisible: Duration = .milliseconds(1500)
    static let inlineCopied: Duration = .milliseconds(800)
}

#if canImport(AppKit)
// SwiftUI has no titlebarSeparatorStyle modifier
// for a view (including sheet windows). Keep this small AppKit bridge shared by
// production scenes and the offscreen window tests.
@MainActor
enum VaultPassWindowChrome {
    static func apply(to window: NSWindow) {
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarSeparatorStyle = .none
        // Only the top bar region drags the window. Dragging from content would steal
        // text selection and attachment drops.
        window.isMovableByWindowBackground = false
    }
}

private struct VaultPassWindowAccessor: NSViewRepresentable {
    final class WindowView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { VaultPassWindowChrome.apply(to: window) }
        }
    }
    func makeNSView(context: Context) -> WindowView { WindowView() }
    func updateNSView(_ view: WindowView, context: Context) {
        if let window = view.window { VaultPassWindowChrome.apply(to: window) }
    }
}
#endif

extension Color {
    /// The system window background of each platform.
    static var platformWindowBackground: Color {
        #if canImport(AppKit)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemGroupedBackground)
        #endif
    }
    static var platformControlBackground: Color {
        #if canImport(AppKit)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemBackground)
        #endif
    }
    static var platformSeparator: Color {
        #if canImport(AppKit)
        Color(nsColor: .separatorColor)
        #else
        Color(uiColor: .separator)
        #endif
    }
}

extension View {
    func vaultpassWindowChrome() -> some View {
        #if canImport(AppKit)
        self.background { VaultPassWindowAccessor().frame(width: 0, height: 0) }
            .toolbar(removing: .title)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            // Every window and sheet root passes here, so Settings > Appearance reaches all of them.
            .interfaceAppearance()
        #else
        // iOS has no window chrome to adjust; sheets and scenes still follow the appearance.
        self.interfaceAppearance()
        #endif
    }
}

extension View {
    /// The size of a sheet's window on macOS. iOS sheets take the screen: a minimum width made
    /// for a window is wider than an iPhone, and the content was cut off on both sides.
    @ViewBuilder func sheetFrame(minWidth: CGFloat, idealWidth: CGFloat? = nil, minHeight: CGFloat? = nil,
                                 idealHeight: CGFloat? = nil) -> some View {
        #if os(iOS)
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        #else
        frame(minWidth: minWidth, idealWidth: idealWidth, minHeight: minHeight, idealHeight: idealHeight)
        #endif
    }

    /// A sheet's Cancel and Save live in its toolbar. macOS draws that along the sheet's edge by
    /// itself; iOS draws it only inside a navigation container.
    @ViewBuilder func sheetNavigation() -> some View {
        #if os(iOS)
        NavigationStack { self }
        #else
        self
        #endif
    }
}

// MARK: - Interface appearance
//
// Settings > Appearance. Every token above is computed from one shared scale, so a size
// change reaches every window at once: SwiftUI records the read of `InterfaceAppearance`
// in each body that uses a token (Observation) and redraws exactly those views. At the
// default size the tokens return today's values and the system text styles unchanged.
//
// This file is compiled into the app, the AutoFill provider and the Safari extension. The
// extensions read the app's choices from the App Group (`InterfaceAppearance.sharedChoices`).

/// Interface size. macOS ignores Dynamic Type for text styles, so the design system scales.
nonisolated enum InterfaceSize: String, CaseIterable, Identifiable, Sendable {
    case small
    case standard = "default"
    case large
    case extraLarge

    var id: Self { self }

    var scale: CGFloat {
        switch self {
        case .small: 0.9
        case .standard: 1
        case .large: 1.15
        case .extraLarge: 1.3
        }
    }

    var title: String {
        switch self {
        case .small: "Small"
        case .standard: "Default"
        case .large: "Large"
        case .extraLarge: "Extra Large"
        }
    }

    /// Native control size to pair with the text size; nil keeps the default untouched.
    var controlSize: ControlSize? {
        switch self {
        case .small: .small
        case .standard: nil
        case .large: .large
        case .extraLarge: .extraLarge
        }
    }

    var larger: InterfaceSize? { Self.allCases.firstIndex(of: self).flatMap { Self.allCases.indices.contains($0 + 1) ? Self.allCases[$0 + 1] : nil } }
    var smaller: InterfaceSize? { Self.allCases.firstIndex(of: self).flatMap { $0 > 0 ? Self.allCases[$0 - 1] : nil } }
}

/// Row height of vault lists (items, codes, Trash, Security Check, quick access).
nonisolated enum ListDensity: String, CaseIterable, Identifiable, Sendable {
    case compact
    case standard = "default"
    case comfortable

    var id: Self { self }

    var factor: CGFloat {
        switch self {
        case .compact: 0.75
        case .standard: 1
        case .comfortable: 1.25
        }
    }

    var title: String {
        switch self {
        case .compact: "Compact"
        case .standard: "Default"
        case .comfortable: "Comfortable"
        }
    }
}

/// Accent theme. System keeps the accent color chosen in System Settings.
nonisolated enum AppTheme: String, CaseIterable, Identifiable, Sendable {
    case system, graphite, blue, indigo, green, orange, rose

    var id: Self { self }

    var title: String {
        switch self {
        case .system: "System Accent"
        case .graphite: "Graphite"
        case .blue: "Blue"
        case .indigo: "Indigo"
        case .green: "Green"
        case .orange: "Orange"
        case .rose: "Rose"
        }
    }

    /// Two roles per appearance. Text: accent-colored text and icons reach 4.5:1 on window and
    /// content backgrounds (7:1 with Increase Contrast). Fill: white labels on prominent
    /// buttons and selection reach 4.5:1 (7:1 with Increase Contrast). In light mode one value
    /// does both; dark mode needs a darker fill. `InterfaceAppearanceTests` computes each ratio.
    var palette: ThemePalette? {
        switch self {
        case .system: nil
        case .graphite: ThemePalette(light: 0x646975, dark: 0x969CA6, increasedLight: 0x494D55, increasedDark: 0xBEC1C8,
                                       darkFill: 0x6E7581, increasedDarkFill: 0x535862)
        case .blue: ThemePalette(light: 0x1067CB, dark: 0x559EF1, increasedLight: 0x0C4C95, increasedDark: 0x9AC5F7,
                                       darkFill: 0x1272E0, increasedDarkFill: 0x0E55A7)
        case .indigo: ThemePalette(light: 0x5858D5, dark: 0x9595E4, increasedLight: 0x3333CC, increasedDark: 0xBEBEEF,
                                       darkFill: 0x6666D9, increasedDarkFill: 0x4343D0)
        case .green: ThemePalette(light: 0x1E783C, dark: 0x2CB159, increasedLight: 0x16582C, increasedDark: 0x62D889,
                                       darkFill: 0x218542, increasedDarkFill: 0x196432)
        case .orange: ThemePalette(light: 0xA55109, dark: 0xF37B12, increasedLight: 0x793C06, increasedDark: 0xF8B377,
                                       darkFill: 0xB85B0A, increasedDarkFill: 0x8A4407)
        case .rose: ThemePalette(light: 0xC7234C, dark: 0xE77994, increasedLight: 0x961A39, increasedDark: 0xF1B1C1,
                                       darkFill: 0xDA2F5A, increasedDarkFill: 0xA91E41)
        }
    }
}

/// One accent in its four system appearances (sRGB, 0xRRGGBB): `light`, `dark` and the
/// `increased` values are the text role; the fill role differs only in dark mode.
nonisolated struct ThemePalette: Equatable, Sendable {
    let light: UInt32
    let dark: UInt32
    let increasedLight: UInt32
    let increasedDark: UInt32
    let darkFill: UInt32
    let increasedDarkFill: UInt32

    var lightFill: UInt32 { light }
    var increasedLightFill: UInt32 { increasedLight }

    /// Window (#ECECEC) and content (#FFFFFF) backgrounds in light mode.
    static let lightBackgrounds: [UInt32] = [0xECECEC, 0xFFFFFF]
    /// Window (#323232) and content (#1E1E1E) backgrounds in dark mode.
    static let darkBackgrounds: [UInt32] = [0x323232, 0x1E1E1E]

    /// Fill role (the window tint: prominent buttons, selection, switches), resolved by AppKit
    /// for the current appearance including Increase Contrast.
    var color: Color {
        Self.dynamic(light: lightFill, dark: darkFill, increasedLight: increasedLightFill, increasedDark: increasedDarkFill)
    }

    /// Text role: accent-colored text and icons (`AccentStyle.text`).
    var textColor: Color {
        Self.dynamic(light: light, dark: dark, increasedLight: increasedLight, increasedDark: increasedDark)
    }

    private static func dynamic(light: UInt32, dark: UInt32, increasedLight: UInt32, increasedDark: UInt32) -> Color {
        #if canImport(AppKit)
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                                    .accessibilityHighContrastDarkAqua])
            let value = switch match {
            case .darkAqua?: dark
            case .accessibilityHighContrastAqua?: increasedLight
            case .accessibilityHighContrastDarkAqua?: increasedDark
            default: light
            }
            return ThemePalette.nsColor(value)
        })
        #else
        Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let value = traits.accessibilityContrast == .high
                ? (isDark ? increasedDark : increasedLight) : (isDark ? dark : light)
            return UIColor(red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                           blue: CGFloat(value & 0xFF) / 255, alpha: 1)
        })
        #endif
    }

    #if canImport(AppKit)
    static func nsColor(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
    #endif

    /// WCAG 2.2 contrast ratio between two sRGB colors (1...21).
    static func contrast(_ first: UInt32, _ second: UInt32) -> Double {
        let a = luminance(first), b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// WCAG 2.2 relative luminance.
    static func luminance(_ value: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let c = Double((value >> shift) & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }
}

/// The shared appearance every token reads. Observable by hand (not `@Observable`) so it can
/// be read from any thread: `tagGap` is used by nonisolated layout code.
nonisolated final class InterfaceAppearance: Observable, Sendable {
    nonisolated struct Values: Equatable, Sendable {
        var size: InterfaceSize = .standard
        var density: ListDensity = .standard
        var detailCardStyle = "system"
        var detailCardAccent = "blue"
        var theme: AppTheme = .system

        init(size: InterfaceSize = .standard, density: ListDensity = .standard, theme: AppTheme = .system) {
            self.size = size
            self.density = density
            self.theme = theme
        }
    }

    static let shared = InterfaceAppearance()

    private let registrar = ObservationRegistrar()
    private let state = Mutex(Values())

    /// Reading this inside a view body makes the view follow changes.
    var values: Values {
        registrar.access(self, keyPath: \.values)
        return state.withLock { $0 }
    }

    /// Redraws the views that read a token; a no-op when nothing changed.
    func update(_ next: Values) {
        guard state.withLock({ $0 }) != next else { return }
        registrar.withMutation(of: self, keyPath: \.values) {
            state.withLock { $0 = next }
        }
    }

    // MARK: Token helpers

    static func points(_ base: CGFloat) -> CGFloat {
        #if os(iOS)
        return base
        #else
        let scale = shared.values.size.scale
        return scale == 1 ? base : (base * scale).rounded(toPlaces: 1)
        #endif
    }

    static func listPoints(_ base: CGFloat) -> CGFloat {
        let values = shared.values
        let factor = values.size.scale * values.density.factor
        return factor == 1 ? base : (base * factor).rounded(toPlaces: 1)
    }

    /// The system text style at the default size (exactly as before); a fixed size scaled
    /// from the style's macOS point size otherwise.
    static func font(_ base: Font, points: CGFloat, weight: Font.Weight? = nil, design: Font.Design? = nil) -> Font {
        // iOS text follows Dynamic Type. The interface size is a Mac setting that syncs, and
        // must not shrink text on an iPhone.
        #if os(iOS)
        return base
        #else
        let scale = shared.values.size.scale
        guard scale != 1 else { return base }
        return .system(size: (points * scale).rounded(toPlaces: 1), weight: weight ?? .regular, design: design ?? .default)
        #endif
    }

    // MARK: Sharing with the extensions

    /// App Group keys; the extensions cannot read the synced settings.
    nonisolated enum SharedKey {
        static let size = "appearance.interfaceSize"
        static let density = "appearance.listDensity"
        static let theme = "appearance.theme"
        static let colorScheme = "appearance.colorScheme"
    }

    /// App only: publishes the choices for the AutoFill provider and the Safari popover.
    static func publish(_ values: Values, colorScheme: String, to store: UserDefaults? = SharedPreferences.store) {
        guard let store else { return }
        store.set(values.size.rawValue, forKey: SharedKey.size)
        store.set(values.density.rawValue, forKey: SharedKey.density)
        store.set(values.theme.rawValue, forKey: SharedKey.theme)
        store.set(colorScheme, forKey: SharedKey.colorScheme)
    }

    /// What the app published; unknown or missing values fall back to the defaults.
    static func sharedChoices(in store: UserDefaults? = SharedPreferences.store) -> (values: Values, colorScheme: ColorScheme?) {
        guard let store else { return (Values(), nil) }
        let values = Values(size: store.string(forKey: SharedKey.size).flatMap(InterfaceSize.init(rawValue:)) ?? .standard,
                            density: store.string(forKey: SharedKey.density).flatMap(ListDensity.init(rawValue:)) ?? .standard,
                            theme: store.string(forKey: SharedKey.theme).flatMap(AppTheme.init(rawValue:)) ?? .system)
        let scheme: ColorScheme? = switch store.string(forKey: SharedKey.colorScheme) {
        case "light": .light
        case "dark": .dark
        default: nil
        }
        return (values, scheme)
    }
}

private extension CGFloat {
    /// Keeps scaled sizes on tenths of a point so layout does not jitter.
    nonisolated func rounded(toPlaces places: Int) -> CGFloat {
        let factor = pow(10, CGFloat(places))
        return (self * factor).rounded() / factor
    }
}

/// Root modifier for every window, panel, popover and sheet root: default font and control
/// size for views without a token, and the theme accent. At the default size and System
/// accent it changes nothing.
struct InterfaceAppearanceModifier: ViewModifier {
    func body(content: Content) -> some View {
        let values = InterfaceAppearance.shared.values
        // At the default size the environment is left untouched. Writing the font or control
        // size at a window root, even back to the value it had, reaches the toolbar too and
        // overrides the size the toolbar gives its own items: icon-only Liquid Glass buttons
        // then come out as tall ovals instead of circles (macOS 26).
        // Control size is not set at all for the same reason; the size setting reaches
        // controls through the scaled tokens and the font.
        if values.size == .standard {
            content.tint(values.theme.palette?.color)
        } else {
            content
                .font(Typography.fieldValue)
                .tint(values.theme.palette?.color)
        }
    }
}

/// Accent-colored text and icons. The window tint is the theme's fill role, which is too
/// dark for text on dark backgrounds, so text uses this instead of `.tint`. System Accent:
/// the system accent color, as before.
enum AccentStyle {
    static var text: Color { InterfaceAppearance.shared.values.theme.palette?.textColor ?? .accentColor }
}

extension InterfaceSize {
    /// Sidebar rows use the system's own small/medium/large row sizes (text, icon and height
    /// together). `nil` at the default size: the user's Sidebar icon size in System Settings wins.
    var sidebarRowSize: SidebarRowSize? {
        switch self {
        case .small: .small
        case .standard: nil
        case .large, .extraLarge: .large
        }
    }
}

extension View {
    /// Makes a sidebar list follow Settings > Appearance > Interface size.
    func interfaceSidebar() -> some View {
        transformEnvironment(\.sidebarRowSize) { size in
            if let preferred = InterfaceAppearance.shared.values.size.sidebarRowSize { size = preferred }
        }
    }

    /// Edge-to-edge artwork with continuous corners and a separating hairline.
    func iconTile(size: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: ControlMetrics.artworkCornerRadius(size: size),
                                     style: .continuous)
        return padding(ControlMetrics.artworkInset)
            .frame(width: size, height: size)
            .background(Color.white, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.separator, lineWidth: ControlMetrics.cardBorderWidth) }
    }

    /// An icon button in a section header: a full 44-point square to tap on iPhone and iPad
    /// (the bare icon was about 22 points), unchanged on the Mac.
    func headerActionTarget() -> some View {
        #if os(iOS)
        frame(minWidth: ControlMetrics.listRowMinHeight, minHeight: ControlMetrics.listRowMinHeight)
            .contentShape(Rectangle())
        #else
        self
        #endif
    }

    /// Keep empty space inside the button label's hit target.
    func detailActionTarget() -> some View {
        #if os(iOS)
        frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        #else
        self
        #endif
    }

    /// A text-only button in the theme's accent. `.link` always draws the system link blue.
    func accentLinkButton() -> some View {
        buttonStyle(.borderless).tint(AccentStyle.text).foregroundStyle(AccentStyle.text)
    }

    /// Applies Settings > Appearance; attach once per window root.
    func interfaceAppearance() -> some View { modifier(InterfaceAppearanceModifier()) }

    /// Extension roots (AutoFill provider, Safari popover): the app's choices from the App
    /// Group, read when the view is made and again whenever `trigger` changes.
    func sharedInterfaceAppearance<Trigger: Equatable>(reloadingOn trigger: Trigger) -> some View {
        modifier(SharedInterfaceAppearanceModifier(trigger: trigger))
    }
}

extension InterfaceAppearance {
    /// Applies the published choices to this process and returns the light or dark choice.
    @discardableResult
    static func loadShared(from store: UserDefaults? = SharedPreferences.store) -> ColorScheme? {
        let choices = sharedChoices(in: store)
        shared.update(choices.values)
        return choices.colorScheme
    }
}

struct SharedInterfaceAppearanceModifier<Trigger: Equatable>: ViewModifier {
    let trigger: Trigger
    // Read before the first frame, so the popover opens at the right size.
    @State private var colorScheme: ColorScheme? = InterfaceAppearance.loadShared()

    func body(content: Content) -> some View {
        content
            .interfaceAppearance()
            .preferredColorScheme(colorScheme)
            .onChange(of: trigger) { colorScheme = InterfaceAppearance.loadShared() }
    }
}

// MARK: - Lock and sign-in screens

/// Tokens for the full-window lock, sign-in, two-step and sync screens, which follow the
/// macOS Passwords lock screen: no card, the app icon, a large title, one pill field.
extension Typography {
    /// "VaultPass Is Locked" / "Sign In to Your Vault".
    static var lockTitle: Font { InterfaceAppearance.font(.largeTitle.bold(), points: 26, weight: .bold) }
    /// The single red line under a lock-screen field.
    static var lockError: Font { InterfaceAppearance.font(.callout, points: 12) }
    /// Text typed into a lock-screen pill field (control size large).
    static var lockField: Font { InterfaceAppearance.font(.title3, points: 15) }
    /// Initials inside an account avatar of `diameter` points. Size-dependent on purpose: one
    /// avatar is drawn at several sizes (sidebar row, lock screen) and its initials must fill
    /// the same share of the circle at each. `diameter` already comes from a Spacing token
    /// scaled by the interface size, so it is not scaled again here.
    static func avatarInitials(diameter: CGFloat) -> Font {
        .system(size: diameter * 0.42, weight: .semibold)
    }

    /// The six-digit two-step code, monospaced so the digits do not shift while typing.
    static var lockCode: Font { InterfaceAppearance.font(.title3.monospacedDigit(), points: 15) }
}

extension Spacing {
    /// The real app icon at the top of the lock-screen stack.
    static var lockIconSize: CGFloat { InterfaceAppearance.points(96) }
    /// Width of the pill field, the Touch ID button and the sign-in group.
    static var lockFieldWidth: CGFloat { authContentWidth }
    /// Height of the pill field (control size large).
    static var lockFieldHeight: CGFloat { InterfaceAppearance.points(36) }
    /// Inner leading padding of the pill field and of the grouped sign-in rows.
    static var lockFieldInset: CGFloat { InterfaceAppearance.points(14) }
    /// The circular submit arrow inside the trailing edge of the pill field.
    static var lockSubmitSize: CGFloat { InterfaceAppearance.points(26) }
    /// Space between the submit arrow and the field's trailing edge.
    static var lockSubmitInset: CGFloat { InterfaceAppearance.points(5) }
    /// Corner radius of the grouped sign-in fields.
    static var lockGroupCornerRadius: CGFloat { lockFieldHeight / 2 }
    /// Height of one grouped sign-in row.
    static var lockGroupRowHeight: CGFloat { lockFieldHeight }
    /// Avatar in the account line under the lock title.
    static var lockAvatarSize: CGFloat { InterfaceAppearance.points(20) }
    /// How far the field moves sideways when a password is rejected.
    static var lockShakeTravel: CGFloat { InterfaceAppearance.points(8) }
    /// Border width of the pill field; doubled while focused or in error.
    static var lockFieldBorder: CGFloat { InterfaceAppearance.points(1) }
}

/// Detail surfaces use adaptive system colors; text keeps its existing contrast.
enum DetailCardPalette {
    static func accent(_ name: String) -> Color {
        switch name { case "purple": .purple; case "teal": .teal; case "orange": .orange; default: .blue }
    }
    /// nil for the system style.
    static var tintedAccent: Color? {
        let values = InterfaceAppearance.shared.values
        return values.detailCardStyle == "tinted" ? accent(values.detailCardAccent) : nil
    }
}

#if DEBUG && os(macOS)
#Preview("Design System") {
    VaultPassExtensionIcon()
}
#endif
