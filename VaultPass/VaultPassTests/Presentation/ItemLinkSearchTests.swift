import XCTest
@testable import VaultPass

/// The searchable pickers behind "Sign in with", "Related items", countries and calling codes.
@MainActor
final class ItemLinkSearchTests: XCTestCase {
    private func login(_ id: String, _ name: String, username: String? = nil, uri: String? = nil, deleted: Bool = false) -> VaultItem {
        VaultItem(id: id, name: name, isFavorite: false, isDeleted: deleted, creationDate: Date(), revisionDate: Date(),
                  content: .login(LoginContent(username: username, password: nil,
                                               uris: uri.map { [LoginURI(uri: $0, matchType: nil)] } ?? [], totp: nil,
                                               notes: nil, customFields: [])),
                  reprompt: 0)
    }
    private func ids(_ sections: [PickerOptionSection]) -> [String] { sections.flatMap { $0.options.map(\.id) } }

    func testPickerListsEveryItemByNameWithoutDeletedAndExcluded() {
        let items = [login("self", "Mail"), login("gone", "Mail", deleted: true)] + (0..<2_000).map { login("\($0)", "Login \($0)") }
        let options = ItemPickerOptions.options(items, excluding: ["self"], loginsOnly: true)
        XCTAssertEqual(options.count, 2_000, "no limit: the list scrolls through all of them")
        XCTAssertEqual(options.prefix(3).map(\.title), ["Login 0", "Login 1", "Login 2"])
    }

    func testSameNamesAreToldApartByAccountThenWebsite() {
        let options = ItemPickerOptions.options([login("a", "Shop", username: "ann@example.com"),
                                                 login("b", "Shop", username: "", uri: "https://shop.example.com/x")], excluding: [])
        XCTAssertEqual(Set(options.map(\.subtitle)), ["ann@example.com", "shop.example.com"])
    }

    func testSearchMatchesEveryWordInNameAccountOrWebsiteFolded() {
        let sections = ItemPickerOptions.signIn([login("a", "Café Login", username: "ann", uri: "https://shop.example.com")],
                                                itemID: "x", current: "")
        XCTAssertEqual(ids(PickerSearch.filter(sections, query: "cafe ann")), ["item:a"])
        XCTAssertEqual(ids(PickerSearch.filter(sections, query: "shop.example")), ["item:a"])
        XCTAssertTrue(PickerSearch.filter(sections, query: "cafe bank").isEmpty)
        XCTAssertEqual(ids(PickerSearch.filter(sections, query: "goog")), ["provider:Google"])
    }

    func testSignInValuesRoundTripAndUnknownProviderStaysListed() {
        for value in ["item:abc", "Google", "Some SSO"] {
            XCTAssertEqual(ItemPickerOptions.signInOption(value).map(ItemPickerOptions.signInValue), value)
        }
        XCTAssertNil(ItemPickerOptions.signInOption(""))
        XCTAssertTrue(ids(ItemPickerOptions.signIn([], itemID: "x", current: "Some SSO")).contains("provider:Some SSO"))
    }

    func testRelatedItemsAlreadyChosenComeFirstOnce() {
        let sections = ItemPickerOptions.related([login("a", "A"), login("b", "B"), login("x", "X")], itemID: "x", current: ["b"])
        XCTAssertEqual(sections.map { $0.options.map(\.id) }, [["item:b"], ["item:a"]])
    }

    func testLinksKeepOrderDropDuplicatesAndMarkUnavailable() {
        let links = ItemLinks.resolve(["b", "missing", "a", "b"], in: [login("a", "A"), login("b", "B")])
        XCTAssertEqual(links.map(\.id), ["b", "missing", "a"])
        XCTAssertEqual(links.map { $0.item?.name }, ["B", nil, "A"])
    }

    // MARK: Countries

    private let english = Locale(identifier: "en_KR")

    func testCountriesAreSortedByNameAndSuggestTheCurrentOneAndRegion() throws {
        let sections = CountryPickerOptions.countries(current: "JP", recent: ["US"], locale: english)
        XCTAssertEqual(sections[0].options.map(\.id), [CountryPickerOptions.none, "JP", "US", "KR"])
        let titles = sections[1].options.map(\.title)
        XCTAssertEqual(titles.first, "Afghanistan", "by name, not by code (AC, AD, AE)")
        XCTAssertNil(CountryRegion.code(CountryPickerOptions.none))
    }

    func testCallingCodesAreFoundByNumberNameAndRegionOnce() {
        let sections = CountryPickerOptions.callingCodes(current: nil, recent: [], locale: english)
        for query in ["+82", "82", "korea south", "kr"] {
            XCTAssertEqual(ids(PickerSearch.filter(sections, query: query)).filter { $0 == "KR" }, ["KR"], query)
        }
        XCTAssertFalse(ids(PickerSearch.filter(sections, query: "no")).contains(CountryPickerOptions.none))
    }
}
