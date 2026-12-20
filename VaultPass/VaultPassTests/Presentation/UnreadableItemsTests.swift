import XCTest
@testable import VaultPass

final class UnreadableItemsTests: XCTestCase {
    func testAnItemWithoutANameIsToldApartByTypeAndID() {
        let failure = CipherDecryptionFailure(cipherID: "0f3c9a2e-1111-2222", cipherType: 3, isOrganization: false,
                                              reason: "nameUndecryptable", failedFieldNames: ["name"])
        XCTAssertEqual(SyncAlertsSection.unnamedTitle(failure), "Unreadable Card · 0f3c9a2e")
    }
}
