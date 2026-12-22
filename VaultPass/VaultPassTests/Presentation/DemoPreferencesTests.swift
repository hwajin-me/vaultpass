import SwiftUI
import XCTest
@testable import VaultPass

/// Fix: sorting, filtering and other choices made in the demo were saved as the user's own.
@MainActor
final class DemoPreferencesTests: XCTestCase {
    private let sortKey = ItemListSort.defaultsKey
    private let widthKey = "demoPreferencesTests.width"

    override func tearDown() async throws {
        for key in [sortKey, widthKey] { AppDefaults.store.removeObject(forKey: key) }
    }

    @MainActor private final class Probe {
        var sort: Binding<ItemListSort>?
        var width: Binding<Double>?
    }

    private struct Screen: View {
        let probe: Probe
        @Preference(ItemListSort.defaultsKey) private var sort = ItemListSort.name
        @Preference("demoPreferencesTests.width") private var width: Double = 0

        var body: some View {
            probe.sort = $sort
            probe.width = $width
            return Text(sort.title)
        }
    }

    private func host(_ view: some View) -> NSHostingView<AnyView> {
        let hosting = NSHostingView(rootView: AnyView(view))
        hosting.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        hosting.layoutSubtreeIfNeeded()
        return hosting
    }

    private var otherSort: ItemListSort { ItemListSort.allCases.first { $0 != .name }! }

    func testDemoChoicesStayInTheDemo() throws {
        AppDefaults.store.set(300.0, forKey: widthKey)
        let demo = InMemoryDefaults()
        let probe = Probe()
        let view = host(Screen(probe: probe).demoPreferences(demo))
        XCTAssertEqual(try XCTUnwrap(probe.width).wrappedValue, 0, "The demo starts with the defaults")
        try XCTUnwrap(probe.sort).wrappedValue = otherSort
        try XCTUnwrap(probe.width).wrappedValue = 500
        XCTAssertEqual(demo.string(forKey: sortKey), otherSort.rawValue)
        XCTAssertEqual(demo.double(forKey: widthKey), 500)
        // Not `nil`: test processes that run side by side share this store and may save the default.
        XCTAssertNotEqual(AppDefaults.store.string(forKey: sortKey), otherSort.rawValue)
        XCTAssertEqual(AppDefaults.store.double(forKey: widthKey), 300)
        withExtendedLifetime(view) {}
    }

    func testOutsideTheDemoChoicesAreSavedAsBefore() throws {
        let probe = Probe()
        let view = host(Screen(probe: probe))
        try XCTUnwrap(probe.sort).wrappedValue = otherSort
        XCTAssertEqual(AppDefaults.store.string(forKey: sortKey), otherSort.rawValue)
        withExtendedLifetime(view) {}
    }

    func testDismissedFindingsOfTheDemoStayInItsContainer() {
        let demo = AppContainer(isolated: true)
        XCTAssertFalse(demo.makeSecurityCheckDependencies().defaults === AppDefaults.store)
    }
}
