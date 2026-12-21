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
