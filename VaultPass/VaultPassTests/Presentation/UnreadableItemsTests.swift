import XCTest
@testable import VaultPass

final class UnreadableItemsTests: XCTestCase {
    /// The row's title, reason and ID line each say one thing; nothing repeats between them.
    func testAnItemWithoutANameIsToldApartByTypeAndID() {
        let failure = CipherDecryptionFailure(cipherID: "0f3c9a2e-1111-2222", cipherType: 3, isOrganization: false,
                                              reason: "nameUndecryptable", failedFieldNames: ["name"])
        XCTAssertEqual(SyncAlertsSection.unnamedTitle(failure), "Unnamed Card")
        XCTAssertEqual(SyncIssueDiagnostics.itemType(failure), .card)
        XCTAssertEqual(SyncIssueDiagnostics.reason(failure), "Item name could not be decrypted")
        XCTAssertEqual(SyncIssueDiagnostics.affectedFields(failure), ["Name"])
        XCTAssertEqual(SyncAlertsSection.identityLine(failure), "ID 0f3c9a2e · Name")
        // Copied diagnostics keep every part.
        XCTAssertEqual(SyncIssueDiagnostics.text(failure),
                       "Card · 0f3c9a2e · Item name could not be decrypted\nAffected fields: Name")
    }
}
