import XCTest
@testable import VaultPass

final class DetailRevealTests: XCTestCase {
    func testNoSelectionIsNeverPending() {
        XCTAssertFalse(DetailReveal.isPending(selectedID: nil, shownID: nil))
        XCTAssertFalse(DetailReveal.isPending(selectedID: nil, shownID: "a"))
    }

    func testANewSelectionWaitsForItsDetail() {
        XCTAssertTrue(DetailReveal.isPending(selectedID: "a", shownID: nil))
        XCTAssertTrue(DetailReveal.isPending(selectedID: "b", shownID: "a"))
    }

    func testTheShownItemUpdatesInPlace() {
        // An edit or sync of the open item keeps its detail; only a different item waits.
        XCTAssertFalse(DetailReveal.isPending(selectedID: "a", shownID: "a"))
    }
}
