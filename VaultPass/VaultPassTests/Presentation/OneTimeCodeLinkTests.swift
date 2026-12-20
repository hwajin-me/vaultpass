import XCTest
@testable import VaultPass

@MainActor
final class OneTimeCodeLinkTests: XCTestCase {

    private let link = "otpauth://totp/GitHub:ada?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=GitHub"

    private func login(_ id: String, _ name: String, username: String? = nil, totp: String? = nil, reprompt: Int = 0) -> VaultItem {
        VaultItem(id: id, name: name, isFavorite: false, isDeleted: false, creationDate: .now, revisionDate: .now,
                  content: .login(LoginContent(username: username, password: nil, uris: [], totp: totp, notes: nil, customFields: [])),
                  reprompt: reprompt)
    }

    private final class Saver: CreateVaultItemUseCase, EditVaultItemUseCase {
        func execute(draft: DraftVaultItem) async throws -> VaultItem { throw VaultAccessError.readOnly }
    }

    private func model(_ items: [VaultItem]) -> AuthenticatorImportViewModel {
        let model = AuthenticatorImportViewModel(create: Saver(), edit: Saver())
        model.items = items
        return model
    }

    func testInboxAcceptsOnlySetupLinksAndHandsThemOutOnce() throws {
        let inbox = OneTimeCodeLinkInbox()
        XCTAssertFalse(inbox.receive(try XCTUnwrap(URL(string: "https://example.com"))))
        XCTAssertNil(inbox.take())
        XCTAssertTrue(inbox.receive(try XCTUnwrap(URL(string: link))))
        XCTAssertEqual(inbox.take(), link)
        XCTAssertNil(inbox.take())
    }

    func testInboxDropsALinkThatWaitedTooLong() throws {
        var time = Date(timeIntervalSince1970: 1_000)
        let inbox = OneTimeCodeLinkInbox(now: { time })
        inbox.receive(try XCTUnwrap(URL(string: link)))
        time += OneTimeCodeLinkInbox.lifetime
        XCTAssertNil(inbox.take())
    }

    func testLockDropsAWaitingLink() throws {
        let inbox = OneTimeCodeLinkInbox()
        inbox.receive(try XCTUnwrap(URL(string: link)))
        NotificationCenter.default.post(name: .vaultDidLock, object: nil)
        XCTAssertFalse(inbox.hasLink)
        XCTAssertNil(inbox.take())
    }

    func testSetupLinkSuggestsTheMatchingLoginAndKeepsItsExistingCode() throws {
        let sut = model([login("1", "GitHub", username: "ada", totp: "ABC"), login("2", "Other")])
        sut.add(setupLink: link)
        let entry = try XCTUnwrap(sut.entries.first)
        XCTAssertTrue(sut.isSetupLink)
        XCTAssertEqual(entry.destination, .existing("1"))
        XCTAssertFalse(entry.willImport, "an existing code is replaced only when the user asks for it")
    }

    func testSearchOffersOtherLoginsButNotRepromptOnes() throws {
        let sut = model([login("1", "Work account"), login("2", "Work vault", reprompt: 1)])
        sut.add(setupLink: link)
        let id = try XCTUnwrap(sut.entries.first?.id)
        XCTAssertEqual(sut.entries[0].destination, .newLogin)
        sut.search("work", entryID: id)
        XCTAssertEqual(sut.entries[0].candidates.map(\.id), ["1"])
        XCTAssertEqual(sut.entries[0].destination, .existing("1"))
    }

    func testItemsThatLoadLaterAreStillMatched() {
        let sut = model([])
        sut.add(setupLink: link)
        sut.items = [login("1", "GitHub")]
        sut.matchAgain()
        XCTAssertEqual(sut.entries.first?.destination, .existing("1"))
    }

    func testUnsupportedLinkSaysWhy() {
        let sut = model([])
        sut.add(setupLink: "otpauth://hotp/A?secret=GEZDGNBV&counter=1")
        XCTAssertTrue(sut.entries.isEmpty)
        XCTAssertTrue(sut.messageIsError)
    }

    // MARK: Codes list

    func testOnlyRowsOnScreenGetCodesAndOnlyTheirSlotsChange() async {
        struct Generator: GenerateTOTPCodeUseCase {
            func execute(seed: String, at date: Date) async throws -> TOTPCode {
                TOTPCode(digits: "123456", period: 30, secondsRemaining: 20)
            }
        }
        let rows = ["a", "b", "c"].map { ItemListRow(item: login($0, $0, totp: "seed", reprompt: $0 == "c" ? 1 : 0), orgName: nil) }
        let tracker = VisibleCodesTracker(codes: TOTPCodesViewModel(generate: Generator()))
        tracker.rows = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let a = tracker.codes.slot(for: "a"), b = tracker.codes.slot(for: "b")
        tracker.resume()
        tracker.appeared("a")
        tracker.appeared("c")
        XCTAssertEqual(tracker.trackableItems.map(\.id), ["a"], "re-prompt items never get a code in the list")
        for _ in 0..<100 where a.state == nil { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(a.state)
        XCTAssertNil(b.state)
        tracker.stop()
        XCTAssertNil(a.state, "no code may stay behind once the list is gone")
    }

    // MARK: Card icons

    func testAStaleIconReferenceFallsBackToTheUploadedIcon() {
        func file(_ id: String, _ name: String) -> Attachment {
            Attachment(id: id, fileName: name, encryptedKey: "", size: 1, sizeName: "1 B", url: nil, isUploadIncomplete: false)
        }
        let files = [file("1", "statement.pdf"), file("2", "vaultpass-icon.png")]
        XCTAssertEqual(ItemIconAttachment.icon(metadata: .attachment("gone"), attachments: files), .attachment("2"))
        XCTAssertEqual(ItemIconAttachment.icon(metadata: .attachment("1"), attachments: files), .attachment("1"))
        XCTAssertNil(ItemIconAttachment.icon(metadata: nil, attachments: files), "an upload that was never saved is not the icon")
    }

    func testACustomCardIconWinsOverTheIssuer() {
        let card = VaultItem(id: "1", name: "Hyundaicard NAVER", isFavorite: false, isDeleted: false, creationDate: .now, revisionDate: .now,
                             content: .card(CardContent(cardholderName: nil, brand: nil, number: nil, expMonth: nil, expYear: nil, code: nil, notes: nil,
                                customFields: [CustomField(name: "vaultpass:icon", value: "sf:star.fill", type: .text, linkedId: nil)])),
                             reprompt: 0)
        let row = ItemListRow(item: card, orgName: nil)
        XCTAssertEqual(row.customIcon, .symbol("star.fill"))
        XCTAssertEqual(row.automaticIcon, .website("hyundaicard.com"))
    }

    func testCardIssuerComesFromTheNameAsAWord() {
        XCTAssertEqual(CardBranding.issuerHost(cardName: "Hyundaicard NAVER"), "hyundaicard.com")
        XCTAssertEqual(CardBranding.issuerHost(cardName: "OKX Virtual Card"), "okx.com")
        XCTAssertEqual(CardBranding.issuerHost(cardName: "신한체크"), "shinhancard.com")
        XCTAssertNil(CardBranding.issuerHost(cardName: "Wiseman Gift Card"))
        XCTAssertNil(CardBranding.issuerHost(cardName: "My Card"))
    }

    func testCardNetworkComesFromTheNumber() {
        XCTAssertEqual(CardBranding.brand(number: "4111 1111 1111 1111"), "Visa")
        XCTAssertEqual(CardBranding.brand(number: "2221000000000009"), "Mastercard")
        XCTAssertEqual(CardBranding.brand(number: "378282246310005"), "Amex")
        XCTAssertNil(CardBranding.brand(number: "4111"))
        XCTAssertNil(CardBranding.brand(number: nil))
    }
}
