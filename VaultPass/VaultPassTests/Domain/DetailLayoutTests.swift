import XCTest
@testable import VaultPass

final class DetailLayoutTests: XCTestCase {
    func testStandardOrderIsUsedUntilChanged() {
        XCTAssertEqual(DetailLayout.parts(for: .login, in: [:]), DetailLayout.parts(for: .login))
        XCTAssertEqual(DetailLayout.parts(for: .login).prefix(3), [.signIn, .related, .main])
    }

    func testMovedSectionsAndFieldsStayPerType() {
        var orders = DetailLayout.setting([.notes] + DetailLayout.parts(for: .login).filter { $0 != .notes }, for: .login, in: [:])
        orders = DetailLayout.setting(["Password", "Username"], for: .login, in: .main, orders: orders)
        XCTAssertEqual(DetailLayout.parts(for: .login, in: orders).first, .notes)
        XCTAssertEqual(DetailLayout.fields(for: .login, in: .main, orders: orders), ["Password", "Username"])
        XCTAssertEqual(DetailLayout.parts(for: .card, in: orders), DetailLayout.parts(for: .card))
        XCTAssertTrue(DetailLayout.isCustomized(.login, in: orders))
        XCTAssertEqual(DetailLayout.resetting(.login, in: orders), [:])
    }

    /// Synced from another device: never trust names, and never lose a section.
    func testUnknownAndRepeatedNamesAreDroppedAndMissingSectionsReturn() {
        let orders = DetailLayout.bounded(["login": ["history", "My Bank", "history", "main"], "login.main": ["Username", "Password"],
                                           "other": ["x"]])
        XCTAssertEqual(Set(orders.keys), ["login"], "A standard order and unknown keys are not stored")
        let parts = DetailLayout.parts(for: .login, in: orders)
        XCTAssertEqual(Set(parts), Set(DetailLayout.parts(for: .login)))
        XCTAssertEqual(parts.count, DetailLayout.parts(for: .login).count)
        XCTAssertLessThan(parts.firstIndex(of: .history)!, parts.firstIndex(of: .main)!)
    }

    func testFolderIconsKeepOnlySymbolNames() {
        let icons = FolderIcons.bounded(["a-1": "star.fill", "b": "My Bank", "c": "folder", "../d": "star", "": "star"])
        XCTAssertEqual(icons, ["a-1": "star.fill"])
        XCTAssertEqual(FolderIcons.symbol(for: "a-1", in: icons), "star.fill")
        XCTAssertEqual(FolderIcons.symbol(for: "b", in: icons), "folder")
    }

    func testOldAndDamagedSettingsDecode() throws {
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).detailOrders, [:])
        let damaged = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"detailOrders":5,"folderIcons":{"a":"x y","b":"star"}}"#.utf8))
        XCTAssertEqual(damaged.detailOrders, [:])
        XCTAssertEqual(damaged.folderIcons, ["b": "star"])
        var settings = AppSettings()
        settings.detailOrders = DetailLayout.setting(["Password", "Username"], for: .login, in: .main, orders: [:])
        settings.folderIcons = ["b": "star"]
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)), settings)
        XCTAssertNoThrow(try settings.validate())
        settings.folderIcons = ["b": "x y"]
        XCTAssertThrowsError(try settings.validate())
    }
}
