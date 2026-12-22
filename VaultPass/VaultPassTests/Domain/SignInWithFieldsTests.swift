import XCTest
@testable import VaultPass

/// Imported 1Password "sign in with" sections become one row in the Credentials card.
final class SignInWithFieldsTests: XCTestCase {
    private func field(_ name: String, _ value: String?) -> CustomField {
        CustomField(name: name, value: value, type: .text, linkedId: nil)
    }

    func testImportedSectionGivesProviderAndAccount() {
        let fields = [field("Note", "keep"),
                      field("sign in with · Sign-in provider", "Google"),
                      field("sign in with · Account", "user@example.com")]
        let found = SignInWithFields.entries(in: fields)
        XCTAssertEqual(found, [SignInWithFields(provider: "Google", account: "user@example.com", fieldIndices: [1, 2])])
        XCTAssertEqual(SignInWithFields.fieldIndices(in: fields), [1, 2])
    }

    func testManagedIndicesCoverProviderAndAnyAccountButNotOtherFields() {
        let fields = [CustomField(name: "sign in with · Sign-in provider", value: "Google", type: .text, linkedId: nil),
                      CustomField(name: "sign in with · Sign-in account reference", value: "ref", type: .hidden, linkedId: nil),
                      CustomField(name: "sign in with · notes", value: "keep", type: .text, linkedId: nil),
                      CustomField(name: "Migration reference", value: "x", type: .hidden, linkedId: nil)]
        XCTAssertEqual(SignInWithFields.managedIndices(in: fields), [0, 1])
        // A hidden provider is not recognised, so nothing is managed (or removed).
        let hiddenProvider = [CustomField(name: "sign in with · Sign-in provider", value: "Google", type: .hidden, linkedId: nil),
                              CustomField(name: "sign in with · account", value: "a", type: .text, linkedId: nil)]
        XCTAssertTrue(SignInWithFields.managedIndices(in: hiddenProvider).isEmpty)
    }

    func testNestedPathAndCaseAreAccepted() {
        let fields = [field("Saved on example.com · Sign In With · Provider", "Apple (Korea, Republic of)"),
                      field("Saved on example.com · Sign In With · Username", "user@icloud.com")]
        XCTAssertEqual(SignInWithFields.entries(in: fields).first?.provider, "Apple (Korea, Republic of)")
        XCTAssertEqual(SignInWithFields.entries(in: fields).first?.account, "user@icloud.com")
    }

    func testSingleProviderFieldWithoutAccount() {
        let fields = [field("sign in with · Sign-in provider", "GitHub")]
        XCTAssertEqual(SignInWithFields.entries(in: fields), [SignInWithFields(provider: "GitHub", account: nil, fieldIndices: [0])])
    }

    func testTwoProvidersInOneSectionPairWithTheirAccounts() {
        let fields = [field("sign in with · Provider", "Google"), field("sign in with · Account", "a@example.com"),
                      field("sign in with · Provider", "Apple"), field("sign in with · Account", "b@example.com")]
        XCTAssertEqual(SignInWithFields.entries(in: fields).map(\.provider), ["Google", "Apple"])
        XCTAssertEqual(SignInWithFields.entries(in: fields).map(\.account), ["a@example.com", "b@example.com"])
    }

    func testOtherSectionsAndEmptyProvidersAreIgnored() {
        let fields = [field("Bank · Provider", "Google"), field("sign in with · Provider", "  "),
                      field("sign in with · Notes", "x"), field("sign in with", "Google")]
        XCTAssertEqual(SignInWithFields.entries(in: fields), [])
        XCTAssertEqual(SignInWithFields.fieldIndices(in: fields), [])
    }

    func testProviderDomainGuess() {
        XCTAssertEqual(SignInWithFields.providerDomain("Google"), "google.com")
        XCTAssertEqual(SignInWithFields.providerDomain("Apple (Korea, Republic of)"), "apple.com")
        XCTAssertEqual(SignInWithFields.providerDomain("Sign in with Microsoft"), "microsoft.com")
        XCTAssertEqual(SignInWithFields.providerDomain("X"), "x.com")
        XCTAssertNil(SignInWithFields.providerDomain("My Company SSO"))
    }

    /// A hidden field stays masked and gated in the custom field list, never in plain text.
    func testHiddenFieldsAreNotShownInTheCard() {
        let fields = [CustomField(name: "sign in with · Provider", value: "Google", type: .hidden, linkedId: nil),
                      field("sign in with · Provider", "Apple"),
                      CustomField(name: "sign in with · Account", value: "secret@example.com", type: .hidden, linkedId: nil)]
        XCTAssertEqual(SignInWithFields.entries(in: fields), [SignInWithFields(provider: "Apple", account: nil, fieldIndices: [1])])
    }
}

/// Which logins a "Sign in with" row opens.
final class SignInWithLoginsTests: XCTestCase {
    private func login(_ id: String, _ name: String, _ username: String?, _ uri: String, password: String? = "p") -> VaultItem {
        VaultItem(id: id, name: name, isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: .distantPast,
                  content: .login(LoginContent(username: username, password: password, uris: [LoginURI(uri: uri, matchType: nil)],
                                               totp: nil, notes: nil, customFields: [])))
    }

    private func ids(_ provider: String, account: String? = nil, likely: String? = nil, _ items: [VaultItem]) -> [String] {
        SignInWithFields.logins(provider: provider, account: account, likelyAccount: likely, excluding: "self", in: items).map(\.id)
    }

    func testFindsTheProviderLoginByAccount() {
        let items = [login("1", "Google A", "a@example.com", "https://accounts.google.com"),
                     login("2", "Google B", "b@example.com", "google.com"),
                     login("3", "Other", "b@example.com", "https://notgoogle.com"),
                     login("self", "Google C", "b@example.com", "https://google.com")]
        XCTAssertEqual(ids("Google", account: "B@example.com", items), ["2"])
        XCTAssertEqual(ids("Sign in with Google", likely: "a@example.com", items), ["1"])
        XCTAssertEqual(ids("Google", likely: "nobody", items), ["1", "2"], "Several logins are offered, none is guessed")
        XCTAssertEqual(ids("Google", account: "other@example.com", items), [], "Another account is never opened instead")
    }

    func testUnknownProviderMatchesByNameAndLinkedLoginsAreSkipped() {
        let items = [login("1", "Company SSO", nil, "https://sso.example"),
                     login("2", "Uses Google", nil, "https://google.com", password: nil)]
        XCTAssertEqual(ids("company sso", items), ["1"])
        XCTAssertEqual(ids("Google", items), [])
    }
}
