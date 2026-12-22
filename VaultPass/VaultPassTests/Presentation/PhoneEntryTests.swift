import XCTest
@testable import VaultPass

final class PhoneEntryTests: XCTestCase {
    func testInternationalValueSplitsIntoCodeAndTypedRest() {
        let entry = PhoneEntry(stored: "+82 10-1234-5678")
        XCTAssertEqual(entry.callingCode, "82")
        XCTAssertEqual(entry.local, "10-1234-5678")
        XCTAssertEqual(entry.stored, "+82 10-1234-5678", "round-trips unchanged")
    }

    func testValuesWithoutPlusStayExactlyAsTyped() {
        for raw in ["010-1234-5678", "0082 10 1234 5678", "call the office", "  (415) 555-2671 "] {
            let entry = PhoneEntry(stored: raw)
            XCTAssertNil(entry.callingCode, raw)
            XCTAssertEqual(entry.stored, raw)
        }
    }

    func testEmptyNumberWithCodeStoresNothing() {
        XCTAssertEqual(PhoneEntry(callingCode: "1", local: "").stored, "")
    }

    func testDisplayFallsBackToStoredText() {
        XCTAssertEqual(PhoneDisplay.text("call the office"), "call the office")
        XCTAssertNil(PhoneDisplay.telURL("call the office"))
        XCTAssertEqual(PhoneDisplay.telURL("+82 10-1234-5678")?.absoluteString, "tel:+821012345678")
    }

    /// Typed one character at a time, as on a phone keyboard.
    private func typed(_ text: String, into start: PhoneEntry = PhoneEntry(callingCode: nil, local: "")) -> PhoneEntry {
        text.reduce(start) { $0.typing($0.local + String($1)) }
    }

    func testTypingPlusAndCodeChoosesTheCountryAsSoonAsItIsComplete() {
        XCTAssertEqual(typed("+8"), PhoneEntry(callingCode: nil, local: "+8"))
        XCTAssertEqual(typed("+82"), PhoneEntry(callingCode: "82", local: ""))
        XCTAssertEqual(typed("+82 10-1234-5678").stored, "+82 10-1234-5678")
        XCTAssertEqual(typed("+14155552671"), PhoneEntry(callingCode: "1", local: "4155552671"))
        XCTAssertEqual(typed("+971501234567").callingCode, "971")
    }

    func testTypingWithoutPlusKeepsTheChosenCountryAndText() {
        XCTAssertEqual(typed("010-12"), PhoneEntry(callingCode: nil, local: "010-12"))
        XCTAssertEqual(typed("10", into: PhoneEntry(callingCode: "82", local: "")), PhoneEntry(callingCode: "82", local: "10"))
        XCTAssertEqual(PhoneEntry(callingCode: "82", local: "").typing("+81 90"), PhoneEntry(callingCode: "81", local: "90"))
        XCTAssertEqual(PhoneEntry(callingCode: nil, local: "").typing("+999").callingCode, nil)
    }
}
