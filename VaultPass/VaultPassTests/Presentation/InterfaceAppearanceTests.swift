import SwiftUI
import XCTest
@testable import VaultPass

/// Settings > Appearance: one scale for every token, density for list rows, themes whose
/// contrast is computed here, synced values that are validated, and defaults that look
/// exactly as before.
@MainActor
final class InterfaceAppearanceTests: XCTestCase {
    private var saved = InterfaceAppearance.Values()

    override func setUp() {
        super.setUp()
        saved = InterfaceAppearance.shared.values
    }

    override func tearDown() {
        InterfaceAppearance.shared.update(saved)
        super.tearDown()
    }

    // MARK: - Defaults

    func testArtworkTileUsesEntireTileAndContinuousCornerRatio() {
        XCTAssertEqual(ControlMetrics.artworkInset, 0)
        XCTAssertEqual(ControlMetrics.artworkCornerRadius(size: Spacing.itemRowIconSize),
                       ControlMetrics.monogramCornerRadius)
        XCTAssertEqual(ControlMetrics.artworkCornerRadius(size: Spacing.itemRowIconSize * 2),
                       ControlMetrics.monogramCornerRadius * 2)
    }

    func testDefaultsKeepTodaysSizes() {
        InterfaceAppearance.shared.update(.init())
        // macOS-native density (see `Spacing`).
        XCTAssertEqual(Spacing.pageMargin, 16)
        XCTAssertEqual(Spacing.rowVertical, 6)
        XCTAssertEqual(Spacing.tagGap, 6)
        XCTAssertEqual(ControlMetrics.listRowMinHeight, 44)
        XCTAssertEqual(ControlMetrics.editorMinWidth, 480)
        XCTAssertEqual(Spacing.listRowVertical, Spacing.small)
        XCTAssertEqual(Typography.fieldValue, .body, "default fonts are the system text styles, not fixed sizes")
        XCTAssertEqual(Typography.pageTitle, .largeTitle.bold())
        XCTAssertEqual(SettingsMetrics.minWidth, 720)
        XCTAssertNil(InterfaceSize.standard.controlSize, "the default leaves control sizes alone")
        XCTAssertNil(AppTheme.system.palette, "System keeps the user's accent color")
        XCTAssertEqual(AccentStyle.text, .accentColor, "System Accent text is unchanged")
    }

    func testDefaultSettingsMapToDefaultAppearance() {
        let values = InterfaceAppearance.Values(settings: AppSettings())
        XCTAssertEqual(values, InterfaceAppearance.Values())
    }

    // MARK: - Scale

    func testOneScaleDrivesEveryTokenFamily() {
        InterfaceAppearance.shared.update(.init(size: .large))
        XCTAssertEqual(Spacing.pageMargin, 16 * 1.15, accuracy: 0.001)
        XCTAssertEqual(ControlMetrics.editorMinWidth, 480 * 1.15, accuracy: 0.001)
        XCTAssertEqual(SettingsMetrics.minWidth, 720 * 1.15, accuracy: 0.001, "window minimums follow the scale")
        XCTAssertEqual(Spacing.tagGap, 6 * 1.15, accuracy: 0.001)
        XCTAssertNotEqual(Typography.fieldValue, .body)
        XCTAssertEqual(InterfaceSize.large.controlSize, .large)
        XCTAssertEqual(ControlMetrics.cardBorderWidth, 0.5, "hairlines stay hairlines")
    }

    func testSizesStepInOrderAndStopAtTheEnds() {
        XCTAssertEqual(InterfaceSize.allCases.map(\.scale), [0.9, 1, 1.15, 1.3])
        XCTAssertEqual(InterfaceSize.standard.larger, .large)
        XCTAssertEqual(InterfaceSize.standard.smaller, .small)
        XCTAssertNil(InterfaceSize.extraLarge.larger)
        XCTAssertNil(InterfaceSize.small.smaller)
    }

    func testDensityChangesOnlyListRows() {
        InterfaceAppearance.shared.update(.init(density: .compact))
        XCTAssertLessThan(ControlMetrics.listRowMinHeight, 44)
        XCTAssertLessThan(Spacing.listRowVertical, Spacing.small)
        XCTAssertEqual(Spacing.pageMargin, 16, "density leaves the rest of the window alone")
        InterfaceAppearance.shared.update(.init(density: .comfortable))
        XCTAssertGreaterThan(ControlMetrics.listRowMinHeight, 44)
    }

    /// Item rows have one fixed height: rows that sized themselves (a Korean name is taller than
    /// a Latin one, compact density was shorter than two lines) made the list jump while scrolling.
    func testItemRowsHaveOneHeightThatFitsTwoLines() {
        InterfaceAppearance.shared.update(.init())
        XCTAssertEqual(ControlMetrics.listRowHeight, 44)
        InterfaceAppearance.shared.update(.init(density: .compact))
        XCTAssertGreaterThanOrEqual(ControlMetrics.listRowHeight, ControlMetrics.listRowTwoLineHeight)
        XCTAssertLessThan(ControlMetrics.listRowHeight, 44)
        InterfaceAppearance.shared.update(.init(density: .comfortable))
        XCTAssertEqual(ControlMetrics.listRowHeight, ControlMetrics.listRowMinHeight)
        InterfaceAppearance.shared.update(.init())
    }

    func testChangingTheSizeDoesNotRebuildListRows() {
        let item = VaultItem(id: "1", name: "Bank", isFavorite: false, isDeleted: false,
                             creationDate: .now, revisionDate: .now,
                             content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
        let cache = ItemListRowCache()
        let first = cache.prepare(collections: [], configurationRevision: 0, itemCount: 1)
        _ = ItemListBuilder.sections(for: [item], cache: first)
        InterfaceAppearance.shared.update(.init(size: .extraLarge))
        let second = cache.prepare(collections: [], configurationRevision: 0, itemCount: 1)
        XCTAssertNotNil(second.row(for: item, orgName: nil), "rows hold data, not sizes")
    }

    // MARK: - Sync and sharing

    func testSyncedValuesAreValidated() throws {
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(
            #"{"interfaceSize":"huge","listDensity":"comfortable","theme":"<script>"}"#.utf8))
        XCTAssertEqual(decoded.interfaceSize, "default")
        XCTAssertEqual(decoded.listDensity, "comfortable")
        XCTAssertEqual(decoded.theme, "system")
        var invalid = AppSettings()
        invalid.theme = "neon"
        XCTAssertThrowsError(try invalid.validate())
    }

    func testOptionListsMatchThePresentationEnums() {
        XCTAssertEqual(AppSettings.interfaceSizeOptions, Set(InterfaceSize.allCases.map(\.rawValue)))
        XCTAssertEqual(AppSettings.listDensityOptions, Set(ListDensity.allCases.map(\.rawValue)))
        XCTAssertEqual(AppSettings.themeOptions, Set(AppTheme.allCases.map(\.rawValue)))
    }

    func testSettingsRoundTripThroughValues() {
        var settings = AppSettings()
        InterfaceAppearance.Values(size: .extraLarge, density: .compact, theme: .rose).write(to: &settings)
        XCTAssertEqual(settings.interfaceSize, "extraLarge")
        XCTAssertEqual(settings.listDensity, "compact")
        XCTAssertEqual(settings.theme, "rose")
        XCTAssertEqual(InterfaceAppearance.Values(settings: settings),
                       .init(size: .extraLarge, density: .compact, theme: .rose))
    }

    func testExtensionsReadTheSharedChoices() {
        let store = AppDefaults.ephemeral()
        XCTAssertEqual(InterfaceAppearance.sharedChoices(in: store).values, .init(), "nothing published yet")
        InterfaceAppearance.publish(.init(size: .large, density: .comfortable, theme: .green), colorScheme: "dark", to: store)
        let read = InterfaceAppearance.sharedChoices(in: store)
        XCTAssertEqual(read.values, .init(size: .large, density: .comfortable, theme: .green))
        XCTAssertEqual(read.colorScheme, .dark)
        store.set("gigantic", forKey: InterfaceAppearance.SharedKey.size)
        XCTAssertEqual(InterfaceAppearance.sharedChoices(in: store).values.size, .standard, "unknown values fall back")
        XCTAssertNil(InterfaceAppearance.sharedChoices(in: nil).colorScheme)
    }

    // MARK: - Theme contrast (WCAG 2.2 relative luminance)

    func testThemeTextAndControlContrast() {
        let light = ThemePalette.lightBackgrounds, dark = ThemePalette.darkBackgrounds
        for theme in AppTheme.allCases {
            guard let palette = theme.palette else { continue }
            for background in light {
                XCTAssertGreaterThanOrEqual(ThemePalette.contrast(palette.light, background), 4.5, "\(theme) light text")
                XCTAssertGreaterThanOrEqual(ThemePalette.contrast(palette.increasedLight, background), 7, "\(theme) light, Increase Contrast")
            }
            for background in dark {
                XCTAssertGreaterThanOrEqual(ThemePalette.contrast(palette.dark, background), 4.5, "\(theme) dark text")
                XCTAssertGreaterThanOrEqual(ThemePalette.contrast(palette.increasedDark, background), 7, "\(theme) dark, Increase Contrast")
            }
            // Fill role: white labels on prominent buttons and selection, in every appearance.
            XCTAssertGreaterThanOrEqual(ThemePalette.contrast(0xFFFFFF, palette.lightFill), 4.5, "\(theme) light fill")
            XCTAssertGreaterThanOrEqual(ThemePalette.contrast(0xFFFFFF, palette.darkFill), 4.5, "\(theme) dark fill")
            XCTAssertGreaterThanOrEqual(ThemePalette.contrast(0xFFFFFF, palette.increasedLightFill), 7, "\(theme) light fill, Increase Contrast")
            XCTAssertGreaterThanOrEqual(ThemePalette.contrast(0xFFFFFF, palette.increasedDarkFill), 7, "\(theme) dark fill, Increase Contrast")
            // A filled control still stands out from its background (3:1 for non-text).
            for background in light {
                XCTAssertGreaterThanOrEqual(ThemePalette.contrast(palette.lightFill, background), 3, "\(theme) light fill edge")
            }
            XCTAssertGreaterThanOrEqual(ThemePalette.contrast(palette.darkFill, 0x1E1E1E), 3, "\(theme) dark fill edge")
        }
    }

    func testContrastFormula() {
        XCTAssertEqual(ThemePalette.contrast(0x000000, 0xFFFFFF), 21, accuracy: 0.01)
        XCTAssertEqual(ThemePalette.contrast(0x777777, 0xFFFFFF), 4.48, accuracy: 0.01)
        XCTAssertEqual(ThemePalette.contrast(0xFFFFFF, 0x777777), ThemePalette.contrast(0x777777, 0xFFFFFF))
    }

    func testSidebarRowSizeLeavesTheSystemPreferenceAtDefaultSize() {
        XCTAssertNil(InterfaceSize.standard.sidebarRowSize)
        XCTAssertEqual(InterfaceSize.small.sidebarRowSize, .small)
        XCTAssertEqual(InterfaceSize.large.sidebarRowSize, .large)
        XCTAssertEqual(InterfaceSize.extraLarge.sidebarRowSize, .large)
    }
}
