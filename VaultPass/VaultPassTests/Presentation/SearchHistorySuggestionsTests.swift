import XCTest
@testable import VaultPass

final class SearchHistorySuggestionsTests: XCTestCase {
    func testHistorySuggestionsAreOffByDefault() {
        let defaults = UserDefaults(suiteName: "SearchHistorySuggestionsTests-\(UUID().uuidString)")!
        XCTAssertFalse(SearchHistorySuggestions.isEnabled(in: defaults))
    }

    func testHistorySuggestionsFollowTheStoredPreference() {
        let suite = "SearchHistorySuggestionsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SearchHistorySuggestions.defaultsKey)
        XCTAssertTrue(SearchHistorySuggestions.isEnabled(in: defaults))
    }

    func testHistoryIsOnlyOfferedForAnEmptyQueryWhenEnabled() {
        XCTAssertFalse(SearchHistorySuggestions.shows(enabled: false, query: ""))
        XCTAssertFalse(SearchHistorySuggestions.shows(enabled: true, query: "git"))
        XCTAssertTrue(SearchHistorySuggestions.shows(enabled: true, query: ""))
    }
}
