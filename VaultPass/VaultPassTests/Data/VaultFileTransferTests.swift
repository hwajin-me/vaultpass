import CommonCrypto
import CryptoKit
import XCTest
@testable import VaultPass

/// Vault file import (Bitwarden JSON, encrypted Bitwarden JSON, Bitwarden CSV, browser CSV)
/// and export. Synthetic data only; files live in a per-test temporary directory.
@MainActor
final class VaultFileTransferTests: XCTestCase {
    private var directory: URL!
    /// Cheap on purpose: the tests check the format, not the cost. Production uses Argon2id.
    private let fastKdf = KdfParams(type: .pbkdf2, iterations: 5_000, memory: nil, parallelism: nil)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vaultpass-vault-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Fixtures

    private func write(_ text: String, name: String = "file") throws -> URL {
        try write(Data(text.utf8), name: name)
    }

    private func write(_ data: Data, name: String = "file") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private func item(_ name: String, _ batch: CredentialImportBatch) -> VaultItem? {
        batch.drafts.first { $0.name == name }.map(VaultItem.init)
    }

    private func login(_ item: VaultItem?) -> LoginContent? {
        guard case .login(let login)? = item?.content else { return nil }
        return login
    }

    private func fields(_ item: VaultItem?) -> [CustomField] {
        switch item?.content {
        case .login(let c)?: c.customFields
        case .card(let c)?: c.customFields
        case .identity(let c)?: c.customFields
        case .secureNote(let c)?: c.customFields
        case .sshKey(let c)?: c.customFields
        case nil: []
        }
    }

    private func vaultItem(_ id: String, _ name: String, _ content: ItemContent, folder: String? = nil,
                           organization: String? = nil, deleted: Bool = false, favorite: Bool = false,
                           reprompt: Int = 0, attachments: [Attachment] = []) -> VaultItem {
        VaultItem(id: id, name: name, isFavorite: favorite, isDeleted: deleted, creationDate: Date(timeIntervalSince1970: 1_600_000_000),
                  revisionDate: Date(timeIntervalSince1970: 1_700_000_000), content: content, reprompt: reprompt,
                  attachments: attachments, folderId: folder, organizationId: organization)
    }

    private var sampleItems: [VaultItem] {
        let attachment = Attachment(id: "att", fileName: "scan.pdf", encryptedKey: "k", size: 1, sizeName: "1 B",
                                    url: nil, isUploadIncomplete: false)
        return [
            vaultItem("1", "Mail", .login(LoginContent(username: "alice", password: "s3cret-Pa55",
                uris: [LoginURI(uri: "https://mail.example.com", matchType: .host), LoginURI(uri: "https://example.org", matchType: nil)],
                totp: "otpauth://totp/Example?secret=JBSWY3DPEHPK3PXP", notes: "login note",
                customFields: [CustomField(name: "PIN", value: "1234", type: .hidden, linkedId: nil),
                               CustomField(name: "Remember", value: "true", type: .boolean, linkedId: nil)])),
                      folder: "f1", favorite: true, reprompt: 1, attachments: [attachment]),
            vaultItem("2", "Visa", .card(CardContent(cardholderName: "Alice Example", brand: "Visa", number: "4111111111111111",
                expMonth: "4", expYear: "2031", code: "123", notes: nil, customFields: []))),
            vaultItem("3", "Me", .identity(IdentityContent(title: "Ms", firstName: "Alice", middleName: nil, lastName: "Example",
                address1: "1 Main St", address2: nil, address3: nil, city: "Springfield", state: "ST", postalCode: "12345",
                country: "US", company: nil, email: "alice@example.com", phone: "555-0100", ssn: nil, username: "alice",
                passportNumber: nil, licenseNumber: nil, notes: nil, customFields: []))),
            vaultItem("4", "Note", .secureNote(SecureNoteContent(notes: "multi\nline \"quoted\"", customFields: []))),
            vaultItem("5", "Key", .sshKey(SSHKeyContent(privateKey: "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----",
                publicKey: "ssh-ed25519 AAAA", keyFingerprint: "SHA256:abc", notes: nil, customFields: []))),
            vaultItem("6", "Shared", .secureNote(SecureNoteContent(notes: "org", customFields: [])), organization: "org-1"),
            vaultItem("7", "Gone", .secureNote(SecureNoteContent(notes: "trash", customFields: [])), deleted: true)
        ]
    }

    private func populatedVault() -> MockVaultRepository {
        let vault = MockVaultRepository()
        vault.populate(items: sampleItems, folders: [Folder(id: "f1", name: "Work")], organizations: [],
                       collections: [], syncedAt: Date())
        return vault
    }

    /// Bitwarden's derivation, written independently: KDF over the salt *string* as given,
    /// then HKDF-Expand (no extract) with "enc" and "mac".
    private func referenceKeys(password: String, salt: String, iterations: Int) -> CryptoKeys {
        var master = [UInt8](repeating: 0, count: 32)
        let saltBytes = Array(salt.utf8)
        _ = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count, saltBytes, saltBytes.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &master, 32)
        func expand(_ info: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(info.utf8) + Data([1]), using: SymmetricKey(data: Data(master))))
        }
        return CryptoKeys(encryptionKey: expand("enc"), macKey: expand("mac"))
    }

    // MARK: CSV parser

    private func csv(_ text: String) throws -> (item: VaultItem, origin: CredentialImportOrigin) {
        let batch = try CSVVaultFileMapper.batch(data: Data(text.utf8))
        let draft = try XCTUnwrap(batch.drafts.first)
        return (VaultItem(draft), batch.origins[draft.id] ?? CredentialImportOrigin())
    }

    func testLastPassCSVMapsKnownColumns() throws {
        let batch = try CSVVaultFileMapper.batch(data: Data("""
        url,username,password,totp,extra,name,grouping,fav
        https://a.example,alice,\" pw \",JBSWY3DP,memo,Site,Work\\Mail,1
        http://sn,,,,only text,Secret note,,0
        """.utf8))
        let site = try XCTUnwrap(item("Site", batch)), content = try XCTUnwrap(login(site))
        XCTAssertEqual([content.username, content.password, content.totp, content.notes], ["alice", " pw ", "JBSWY3DP", "memo"])
        XCTAssertTrue(site.isFavorite)
        XCTAssertTrue(content.customFields.isEmpty)
        XCTAssertEqual(batch.origins[site.id]?.folderPath, "Work/Mail")
        guard case .secureNote(let note)? = item("Secret note", batch)?.content else { return XCTFail("Expected note") }
        XCTAssertEqual(note.notes, "only text")
    }

    func testUnknownColumnsBecomeCustomFields() throws {
        let row = try csv("Title,Url,Username,Password,OTPAuth,Favorite,Archived,Tags,Notes,Branch,Card PIN,Username2\n"
            + "Bank,https://b.example,bob,pw,,true,true,\"home, money\",,Seoul,1234,robert\n")
        XCTAssertEqual(fields(row.item).map(\.name), ["Branch", "Card PIN", "Username2"])
        XCTAssertEqual(fields(row.item).map(\.type), [.text, .hidden, .text])
        XCTAssertEqual(row.origin.tags, ["home", "money"])
        XCTAssertTrue(row.origin.isArchived)
        XCTAssertTrue(row.item.isFavorite)
    }

    func testRepeatedVerificationCodeColumnStaysHidden() throws {
        let row = try csv("name,url,username,password,totp,otp\nA,https://a.example,u,p,JBSWY3DP,GEZDGNBV\n")
        XCTAssertEqual(fields(row.item).map(\.type), [.hidden])
    }

    func testKeePassRoboFormAndNoteExports() throws {
        let keePass = try csv("Account,Login Name,Password,Web Site,Comments\nMail,amy,pw,https://m.example,hi\n")
        XCTAssertEqual(keePass.item.name, "Mail")
        XCTAssertEqual(login(keePass.item)?.username, "amy")
        XCTAssertTrue(fields(keePass.item).isEmpty)
        let roboForm = try csv("Name,Url,MatchUrl,Login,Pwd,Note,Folder,RfFieldsV2\nR,https://r.example,https://r.example,rob,pw,,Home,\n")
        XCTAssertEqual(login(roboForm.item)?.password, "pw")
        XCTAssertEqual(fields(roboForm.item).map(\.name), ["MatchUrl"])
        let both = try csv("Account,Title,Url,Username,Password\n0042,Bank,https://b.example,bob,pw\n")
        XCTAssertEqual(both.item.name, "Bank")
        XCTAssertEqual(fields(both.item).map(\.value), ["0042"])
        let note = try csv("title,note\nIdea,text\n")
        guard case .secureNote(let content) = note.item.content else { return XCTFail("Expected note") }
        XCTAssertEqual(content.notes, "text")
    }

    func testKoreanHeadersEmailAndCommaInAnAddress() throws {
        let korean = try csv("이름,웹사이트,사용자 이름,비밀번호,메모\n포털,\"https://p.example/a,b\",hong,pw,메모\n")
        XCTAssertEqual(korean.item.name, "포털")
        XCTAssertEqual(login(korean.item)?.uris.map(\.uri), ["https://p.example/a,b"])
        XCTAssertEqual(login(korean.item)?.password, "pw")
        let proton = try csv("type,name,url,email,username,password,note,totp,createTime,modifyTime,vault\n"
            + "login,P,\"https://a.example, https://b.example\",a@example.com,,pw,,,1,2,Personal\n")
        XCTAssertEqual(login(proton.item)?.username, "a@example.com")
        XCTAssertEqual(login(proton.item)?.uris.count, 2)
        XCTAssertEqual(proton.origin.folderPath, "Personal")
        XCTAssertTrue(fields(proton.item).isEmpty)
    }

    func testCardRowBecomesACard() throws {
        let row = try csv("name,url,username,password,note,cardholdername,cardnumber,cvc,expirydate,zipcode\nVisa,,,,,A B,4242424242424242,123,02/28,04524\n")
        guard case .card(let card) = row.item.content else { return XCTFail("Expected card") }
        XCTAssertEqual([card.cardholderName, card.number, card.code, card.expMonth, card.expYear], ["A B", "4242424242424242", "123", "02", "2028"])
        XCTAssertEqual(card.customFields.map(\.name), ["zipcode"])
    }

    func testVaultPassLinksInAFileAreMadeAgainAndMissingIconsDropped() throws {
        let icon = FieldIntegrationSettings().icon.fieldName, signIn = FieldIntegrationSettings().signIn.fieldName
        func raw(_ id: String, _ fields: [[String: Any]]) -> [String: Any] {
            ["id": id, "type": 1, "name": id, "login": ["username": id], "fields": fields]
        }
        let batch = try BitwardenExportMapper.batch(root: ["encrypted": false, "items": [
            raw("a", [["name": signIn, "value": "item:b", "type": 0], ["name": icon, "value": "attachment:x", "type": 0]]),
            raw("b", [["name": signIn, "value": "item:gone", "type": 0], ["name": icon, "value": "sf:star", "type": 0]]),
            raw("c", [["name": FieldIntegrationSettings().related.fieldName, "value": "a,gone", "type": 0]])
        ]])
        let a = try XCTUnwrap(item("a", batch)), b = try XCTUnwrap(item("b", batch))
        XCTAssertTrue(fields(a).isEmpty && a.metadataFields.isEmpty)
        XCTAssertNotNil(batch.origins[a.id]?.signInSourceID)
        XCTAssertEqual(batch.origins[a.id]?.signInSourceID, batch.origins[b.id]?.sourceItemID)
        XCTAssertEqual(b.metadataFields.map(\.value), ["item:gone", "sf:star"])
        let c = try XCTUnwrap(item("c", batch))
        let target = try XCTUnwrap(batch.origins[a.id]?.sourceItemID)
        XCTAssertEqual(batch.origins[c.id]?.relatedSourceIDs, [target])
        XCTAssertEqual(c.metadataFields.map(\.value), ["gone"])
    }

    func testCSVParserHandlesQuotesEscapesCRLFMultilineAndBOM() {
        let text = "\u{FEFF}a,b,c\r\n\"x, y\",\"say \"\"hi\"\"\",\"line1\nline2\"\r\n\r\nlast,,\n"
        let records = CSVRecordParser.parse(Array(text.utf8))
        XCTAssertEqual(records.map(\.fields), [["a", "b", "c"], ["x, y", "say \"hi\"", "line1\nline2"], ["last", "", ""]])
        XCTAssertEqual(records.map(\.line), [1, 2, 5])
        XCTAssertFalse(records.contains { $0.unterminated })
    }

    func testCSVParserFlagsUnterminatedQuote() {
        let records = CSVRecordParser.parse(Array("a,b\n\"open,1\n".utf8))
        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(records[1].unterminated)
    }

    // MARK: Bitwarden CSV

    func testBitwardenCSVImportsLoginsAndNotesAndReportsBadRowsByLine() throws {
        let csv = """
        folder,favorite,type,name,notes,fields,reprompt,login_uri,login_username,login_password,login_totp
        Work,1,login,Mail,hello,"PIN: 1234
        Colour: blue: dark",1,"https://mail.example.com,https://example.org",alice,s3cret,JBSWY3DPEHPK3PXP
        ,,note,Plans,secret plan,,0,,,,
        ,,card,Visa,,,0,,,,
        ,,login,Short row
        ,,login,,,,,,,,
        """
        let batch = try CSVVaultFileMapper.batch(data: Data(csv.utf8))
        XCTAssertEqual(batch.drafts.map(\.name), ["Mail", "Plans"])
        let mail = item("Mail", batch)
        XCTAssertEqual(login(mail)?.username, "alice")
        XCTAssertEqual(login(mail)?.password, "s3cret")
        XCTAssertEqual(login(mail)?.totp, "JBSWY3DPEHPK3PXP")
        XCTAssertEqual(login(mail)?.uris.map(\.uri), ["https://mail.example.com", "https://example.org"])
        XCTAssertEqual(login(mail)?.notes, "hello")
        // Bitwarden splits a field line at its last ": ".
        XCTAssertEqual(fields(mail).map(\.name), ["PIN", "Colour: blue"])
        XCTAssertEqual(fields(mail).map(\.value), ["1234", "dark"])
        XCTAssertEqual(mail?.isFavorite, true)
        XCTAssertEqual(mail?.reprompt, 1)
        let mailDraft = try XCTUnwrap(batch.drafts.first { $0.name == "Mail" })
        XCTAssertEqual(batch.origins[mailDraft.id]?.folderPath, "Work")
        guard case .secureNote(let note)? = item("Plans", batch)?.content else { return XCTFail("Plans is a note") }
        XCTAssertEqual(note.notes, "secret plan")
        // One entry per refused row, named by its line in the file; the good rows still import.
        XCTAssertEqual(batch.pending.count, 3)
        XCTAssertTrue(batch.pending.contains { $0.title.hasPrefix("Line 5") && $0.reason.contains("card") })
        XCTAssertTrue(batch.pending.contains { $0.title.hasPrefix("Line 6") && $0.reason.contains("columns") })
        XCTAssertTrue(batch.pending.contains { $0.title.hasPrefix("Line 7") && $0.reason.contains("nothing") })
        XCTAssertEqual(batch.source.identifier, "bitwarden-csv")
    }

    // MARK: Browser CSV

    func testChromeSafariAndFirefoxPasswordExports() throws {
        let chrome = try CSVVaultFileMapper.batch(data: Data("""
        name,url,username,password,note
        Example,https://example.com/login,bob,pw1,from chrome
        """.utf8))
        XCTAssertEqual(chrome.drafts.map(\.name), ["Example"])
        XCTAssertEqual(login(item("Example", chrome))?.notes, "from chrome")
        XCTAssertEqual(chrome.source.displayName, "Chrome passwords file")

        let safari = try CSVVaultFileMapper.batch(data: Data("""
        Title,URL,Username,Password,Notes,OTPAuth
        Shop,https://shop.example,carol,pw2,,otpauth://totp/Shop?secret=JBSWY3DPEHPK3PXP
        """.utf8))
        XCTAssertEqual(login(item("Shop", safari))?.totp, "otpauth://totp/Shop?secret=JBSWY3DPEHPK3PXP")
        XCTAssertEqual(safari.source.displayName, "Safari passwords file")

        let firefox = try CSVVaultFileMapper.batch(data: Data("""
        "url","username","password","httpRealm","formActionOrigin","guid","timeCreated","timeLastUsed","timePasswordChanged"
        "https://www.news.example:8443","dave","pw3",,"https://www.news.example","{guid}","1700000000000","1700000000000","1700000000000"
        """.utf8))
        // Firefox has no title column: the host names the item.
        XCTAssertEqual(firefox.drafts.map(\.name), ["news.example"])
        XCTAssertEqual(login(item("news.example", firefox))?.password, "pw3")
        XCTAssertEqual(firefox.source.displayName, "Firefox passwords file")
    }

    func testCSVWithoutCredentialColumnsIsRefused() {
        XCTAssertThrowsError(try CSVVaultFileMapper.batch(data: Data("colour,size\nred,big\n".utf8))) {
            XCTAssertEqual($0 as? VaultFileImportError, .unsupportedFormat)
        }
        XCTAssertThrowsError(try CSVVaultFileMapper.batch(data: Data([0xFF, 0xFE, 0x00, 0xD8]))) {
            XCTAssertEqual($0 as? VaultFileImportError, .unreadableFile)
        }
    }

    // MARK: Bitwarden JSON

    func testBitwardenJSONMapsEveryTypeFoldersHistoryAndSkipsTrash() throws {
        let root: [String: Any] = [
            "encrypted": false,
            "folders": [["id": "f1", "name": "Work"]],
            "items": [
                ["id": "a", "type": 1, "name": "Mail", "folderId": "f1", "favorite": true, "reprompt": 0, "notes": NSNull(),
                 "fields": [["name": "PIN", "value": "1234", "type": 1, "linkedId": NSNull()],
                            ["name": "User", "value": NSNull(), "type": 3, "linkedId": 100]],
                 "login": ["uris": [["match": 1, "uri": "https://mail.example.com"]], "username": "alice", "password": "pw",
                           "totp": NSNull(), "fido2Credentials": [["credentialId": "b64.AAEC", "rpId": "example.com", "keyValue": "not-a-key"]]],
                 "passwordHistory": [["lastUsedDate": "2024-01-02T03:04:05.000Z", "password": "old-pw"]],
                 "revisionDate": "2024-05-01T00:00:00.000Z", "creationDate": "2023-05-01T00:00:00Z", "deletedDate": NSNull()],
                ["id": "b", "type": 3, "name": "Visa", "card": ["cardholderName": "A", "brand": "Visa", "number": "4111", "expMonth": "4",
                                                                "expYear": "2031", "code": "123"]],
                ["id": "c", "type": 4, "name": "Me", "identity": ["firstName": "Alice", "email": "a@example.com", "passportNumber": "P1"]],
                ["id": "d", "type": 2, "name": "Note", "notes": "body", "secureNote": ["type": 0]],
                ["id": "e", "type": 5, "name": "Key", "sshKey": ["privateKey": "PRIV", "publicKey": "PUB", "keyFingerprint": "FP"]],
                ["id": "f", "type": 2, "name": "Old", "notes": "x", "deletedDate": "2024-01-01T00:00:00.000Z"],
                ["id": "g", "type": 9, "name": "Future kind"],
                "not an object"
            ]
        ]
        let batch = try BitwardenExportMapper.batch(root: root)
        XCTAssertEqual(batch.drafts.map(\.name), ["Mail", "Visa", "Me", "Note", "Key"])
        let mail = item("Mail", batch)
        XCTAssertEqual(login(mail)?.uris.first?.matchType, .host)
        XCTAssertEqual(mail?.isFavorite, true)
        XCTAssertEqual(fields(mail).first, CustomField(name: "PIN", value: "1234", type: .hidden, linkedId: nil))
        XCTAssertEqual(fields(mail)[1].linkedId, .loginUsername)
        XCTAssertTrue(fields(mail).contains { $0.type == .hidden && $0.value == "old-pw" && $0.name.hasPrefix("Previous password") })
        let mailDraft = try XCTUnwrap(batch.drafts.first { $0.name == "Mail" })
        XCTAssertEqual(batch.origins[mailDraft.id]?.folderPath, "Work")
        XCTAssertNotNil(batch.origins[mailDraft.id]?.sourceKey)
        // A passkey whose key cannot be used is reported, never stored.
        XCTAssertTrue(login(mail)?.passkeys.isEmpty ?? false)
        XCTAssertTrue(batch.pending.contains { $0.title == "Mail" })
        guard case .card(let card)? = item("Visa", batch)?.content else { return XCTFail("Visa is a card") }
        XCTAssertEqual(card.number, "4111")
        guard case .identity(let identity)? = item("Me", batch)?.content else { return XCTFail("Me is an identity") }
        XCTAssertEqual(identity.passportNumber, "P1")
        guard case .sshKey(let key)? = item("Key", batch)?.content else { return XCTFail("Key is an SSH key") }
        XCTAssertEqual(key.publicKey, "PUB")
        XCTAssertTrue(batch.pending.contains { $0.reason.contains("trash") })
        XCTAssertTrue(batch.pending.contains { $0.title == "Future kind" })
        XCTAssertTrue(batch.pending.contains { $0.title == "Item 8" })
    }

    func testBitwardenJSONTooManyItemsIsRefused() throws {
        let items = Array(repeating: ["type": 2, "name": "n", "notes": "x"] as [String: Any],
                          count: CredentialExchangeLimits.maximumImportItems + 1)
        XCTAssertThrowsError(try BitwardenExportMapper.batch(root: ["encrypted": false, "items": items])) {
            XCTAssertEqual(($0 as? BitwardenExportMapper.Failure), .tooManyItems(CredentialExchangeLimits.maximumImportItems))
        }
    }

    // MARK: Password-protected envelope

    func testEnvelopeMatchesBitwardensDerivationWithAMixedCaseSalt() throws {
        // The salt is a string used exactly as written; lowercasing it (as the email salt is) would break this.
        let salt = "QmFzZTY0U2FsdFZhbHVlIQ=="
        let keys = referenceKeys(password: "file password", salt: salt, iterations: 5_000)
        let inner = try json(["encrypted": false, "folders": [], "items": [["type": 2, "name": "From Bitwarden", "notes": "n"]]])
        let envelope: [String: Any] = [
            "encrypted": true, "passwordProtected": true, "salt": salt, "kdfType": 0, "kdfIterations": 5_000,
            "kdfMemory": NSNull(), "kdfParallelism": NSNull(),
            "encKeyValidation_DO_NOT_EDIT": try EncString.encrypt(data: Data(UUID().uuidString.utf8), keys: keys).toString(),
            "data": try EncString.encrypt(data: inner, keys: keys).toString()
        ]
        let opened = try PasswordProtectedExportCrypto.open(envelope, password: Data("file password".utf8))
        XCTAssertEqual(opened, inner)
        XCTAssertEqual(try PasswordProtectedExportCrypto.deriveKeys(password: Data("file password".utf8), salt: salt,
                                                                   kdf: fastKdf).toData(), keys.toData())
    }

    func testEnvelopeRoundTripWrongPasswordTamperingAndArgon2() throws {
        let plain = Data("{\"encrypted\":false,\"items\":[]}".utf8)
        let sealed = try PasswordProtectedExportCrypto.seal(plain, password: Data("correct horse".utf8), kdf: fastKdf)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sealed) as? [String: Any])
        XCTAssertEqual(object["encrypted"] as? Bool, true)
        XCTAssertEqual(object["passwordProtected"] as? Bool, true)
        XCTAssertEqual(object["kdfType"] as? Int, 0)
        XCTAssertEqual(object["kdfIterations"] as? Int, 5_000)
        XCTAssertNotNil(object["encKeyValidation_DO_NOT_EDIT"] as? String)
        XCTAssertEqual(try PasswordProtectedExportCrypto.open(object, password: Data("correct horse".utf8)), plain)
        XCTAssertThrowsError(try PasswordProtectedExportCrypto.open(object, password: Data("wrong".utf8))) {
            XCTAssertEqual($0 as? PasswordProtectedExportCrypto.Failure, .wrongPassword)
        }
        var tampered = object
        tampered["data"] = try EncString.encrypt(data: plain, keys: CryptoKeys(encryptionKey: Data(repeating: 1, count: 32),
                                                                              macKey: Data(repeating: 2, count: 32))).toString()
        XCTAssertThrowsError(try PasswordProtectedExportCrypto.open(tampered, password: Data("correct horse".utf8))) {
            XCTAssertEqual($0 as? PasswordProtectedExportCrypto.Failure, .malformed)
        }
        var weak = object
        weak["kdfIterations"] = 1
        XCTAssertThrowsError(try PasswordProtectedExportCrypto.open(weak, password: Data("correct horse".utf8))) {
            XCTAssertEqual($0 as? PasswordProtectedExportCrypto.Failure, .unsupportedKdf)
        }
        let argon = KdfParams(type: .argon2id, iterations: 2, memory: 16, parallelism: 1)
        let sealedArgon = try PasswordProtectedExportCrypto.seal(plain, password: Data("pw".utf8), kdf: argon)
        let argonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: sealedArgon) as? [String: Any])
        XCTAssertEqual(argonObject["kdfMemory"] as? Int, 16)
        XCTAssertEqual(try PasswordProtectedExportCrypto.open(argonObject, password: Data("pw".utf8)), plain)
    }

    // MARK: Import use case

    func testEncryptedFileAsksForPasswordThenRejectsWrongOneThenImports() async throws {
        let inner = try json(["encrypted": false, "items": [["type": 2, "name": "Secret note", "notes": "n"]]])
        let url = try write(try PasswordProtectedExportCrypto.seal(inner, password: Data("right".utf8), kdf: fastKdf), name: "v.json")
        let importer = VaultFileImportUseCaseImpl(vault: MockVaultRepository(), crypto: VaultPassCryptoServiceImpl())
        do {
            _ = try await importer.execute(fileURL: url, password: nil)
            XCTFail("An encrypted file needs its password")
        } catch { XCTAssertEqual(error as? VaultFileImportError, .passwordRequired) }
        do {
            _ = try await importer.execute(fileURL: url, password: Data("wrong".utf8))
            XCTFail("A wrong password must be refused")
        } catch { XCTAssertEqual(error as? VaultFileImportError, .wrongPassword) }
        let result = try await importer.execute(fileURL: url, password: Data("right".utf8))
        XCTAssertTrue(result.fileIsEncrypted)
        XCTAssertEqual(result.preview.entries.map(\.draft.name), ["Secret note"])
    }

    func testAccountRestrictedMalformedAndReadOnlyAreRefused() async throws {
        let vault = MockVaultRepository()
        let importer = VaultFileImportUseCaseImpl(vault: vault, crypto: VaultPassCryptoServiceImpl())
        let restricted = try write(try json(["encrypted": true, "encKeyValidation_DO_NOT_EDIT": "2.x|y|z", "items": []]), name: "r.json")
        do { _ = try await importer.execute(fileURL: restricted, password: nil); XCTFail("Account-restricted export") }
        catch { XCTAssertEqual(error as? VaultFileImportError, .accountRestricted) }
        let broken = try write("{\"encrypted\": false, \"items\": [", name: "b.json")
        do { _ = try await importer.execute(fileURL: broken, password: nil); XCTFail("Broken JSON") }
        catch { XCTAssertEqual(error as? VaultFileImportError, .malformedData) }
        vault.offlineReadOnly = true
        let csv = try write("name,url,username,password\nA,https://a.example,u,p\n", name: "a.csv")
        do { _ = try await importer.execute(fileURL: csv, password: nil); XCTFail("Read-only vault") }
        catch { XCTAssertTrue(error is VaultAccessError) }
        XCTAssertEqual(vault.createCallCount, 0)
    }

    func testOversizedFileIsRefusedBeforeReading() throws {
        let url = try write(Data(repeating: 0x20, count: 2_048), name: "big.csv")
        XCTAssertThrowsError(try VaultFileImportUseCaseImpl.read(url, password: nil, crypto: VaultPassCryptoServiceImpl(), maximumBytes: 1_024)) {
            XCTAssertEqual($0 as? VaultFileImportError, .tooLarge)
        }
    }

    // MARK: Export use case

    func testEncryptedExportRoundTripsAndHoldsNoPlaintext() async throws {
        let destination = directory.appendingPathComponent("export.json")
        let exporter = VaultFileExportUseCaseImpl(vault: populatedVault(), crypto: VaultPassCryptoServiceImpl(), kdf: fastKdf)
        let summary = try await exporter.execute(to: destination, format: .passwordProtectedJSON, password: Data("file pass 123".utf8))
        XCTAssertEqual(summary.exportedItems, 5)
        XCTAssertEqual(summary.skippedOrganizationItems, 1)
        XCTAssertEqual(summary.skippedAttachments, 1)
        let bytes = try Data(contentsOf: destination)
        // Each probe holds a character outside the base64 alphabet, so ciphertext cannot match it by chance.
        for secret in ["s3cret-Pa55", "alice@example.com", "1 Main St", "login note", "555-0100"] {
            XCTAssertNil(bytes.range(of: Data(secret.utf8)), "Plaintext leaked into the encrypted export")
        }
        let permissions = try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
        // Nothing else (no temporary plaintext copy) is left next to the export.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["export.json"])

        let importer = VaultFileImportUseCaseImpl(vault: MockVaultRepository(), crypto: VaultPassCryptoServiceImpl())
        let result = try await importer.execute(fileURL: destination, password: Data("file pass 123".utf8))
        let byName = Dictionary(uniqueKeysWithValues: result.preview.entries.map { ($0.draft.name, VaultItem($0.draft)) })
        XCTAssertEqual(Set(byName.keys), ["Mail", "Visa", "Me", "Note", "Key"])
        let original = sampleItems
        for name in byName.keys {
            let source = try XCTUnwrap(original.first { $0.name == name })
            XCTAssertEqual(byName[name]?.content, source.content, "\(name) changed in the round trip")
            XCTAssertEqual(byName[name]?.isFavorite, source.isFavorite)
            XCTAssertEqual(byName[name]?.reprompt, source.reprompt)
        }
        let mail = try XCTUnwrap(result.preview.entries.first { $0.draft.name == "Mail" })
        XCTAssertEqual(mail.origin.folderPath, "Work")

        do {
            _ = try await importer.execute(fileURL: destination, password: Data("file pass 124".utf8))
            XCTFail("Wrong password")
        } catch { XCTAssertEqual(error as? VaultFileImportError, .wrongPassword) }
    }

    func testPlainExportNeedsNoPasswordAndEncryptedExportRequiresOne() async throws {
        let exporter = VaultFileExportUseCaseImpl(vault: populatedVault(), crypto: VaultPassCryptoServiceImpl(), kdf: fastKdf)
        let plain = directory.appendingPathComponent("plain.json")
        _ = try await exporter.execute(to: plain, format: .plainJSON, password: nil)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: plain)) as? [String: Any])
        XCTAssertEqual(object["encrypted"] as? Bool, false)
        XCTAssertEqual((object["items"] as? [Any])?.count, 5)
        XCTAssertEqual((object["folders"] as? [[String: Any]])?.first?["name"] as? String, "Work")
        let permissions = try FileManager.default.attributesOfItem(atPath: plain.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)

        let missing = directory.appendingPathComponent("missing.json")
        do {
            _ = try await exporter.execute(to: missing, format: .passwordProtectedJSON, password: nil)
            XCTFail("An encrypted export needs a file password")
        } catch { XCTAssertEqual(error as? VaultFileExportError, .passwordRequired) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testExportReimportsThroughBitwardenMapperWithFieldsAndURIs() throws {
        let (object, _) = BitwardenExportMapper.export(items: sampleItems.filter { $0.organizationId == nil && !$0.isDeleted },
                                                       folders: [Folder(id: "f1", name: "Work")])
        let items = try XCTUnwrap(object["items"] as? [[String: Any]])
        let mail = try XCTUnwrap(items.first { $0["name"] as? String == "Mail" })
        XCTAssertEqual(mail["type"] as? Int, 1)
        XCTAssertEqual(mail["folderId"] as? String, "f1")
        XCTAssertEqual(((mail["login"] as? [String: Any])?["uris"] as? [[String: Any]])?.first?["match"] as? Int, 1)
        XCTAssertEqual((mail["fields"] as? [[String: Any]])?.first?["type"] as? Int, 1)
        let batch = try BitwardenExportMapper.batch(root: object)
        XCTAssertEqual(login(item("Mail", batch))?.customFields, login(sampleItems[0])?.customFields)
    }

    func testExportStopsWithoutWritingWhenTheVaultLocksDuringPreparation() async throws {
        let vault = populatedVault()
        let destination = directory.appendingPathComponent("locked.json")
        let exporter = VaultFileExportUseCaseImpl(vault: vault, crypto: VaultPassCryptoServiceImpl(), kdf: fastKdf)
        let export = Task {
            try await exporter.execute(to: destination, format: .passwordProtectedJSON, password: Data("file pass 123".utf8))
        }
        // Let the export reach its background preparation, then lock.
        await Task.yield()
        await vault.clearVault()
        do {
            _ = try await export.value
            XCTFail("A lock during the export must stop it")
        } catch {
            XCTAssertTrue(error is VaultError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testCancelledExportWritesNothing() async throws {
        let destination = directory.appendingPathComponent("cancelled.json")
        let vault = populatedVault()
        // Cancel during the read, before the exporter can commit the destination.
        // Yielding to a tiny export can let the whole operation finish first.
        vault.duringFolders = { withUnsafeCurrentTask { $0?.cancel() } }
        let exporter = VaultFileExportUseCaseImpl(vault: vault, crypto: VaultPassCryptoServiceImpl(), kdf: fastKdf)
        let export = Task { try await exporter.execute(to: destination, format: .plainJSON, password: nil) }
        do {
            _ = try await export.value
            XCTFail("A cancelled export must not finish")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testFailedPlainExportLeavesADestinationItCouldNotOpenAlone() async throws {
        // A folder at the chosen path cannot be opened for writing; it is still the user's.
        let folder = directory.appendingPathComponent("Existing.json", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let kept = folder.appendingPathComponent("keep.txt")
        try Data("mine".utf8).write(to: kept)
        let before = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        let exporter = VaultFileExportUseCaseImpl(vault: populatedVault(), crypto: VaultPassCryptoServiceImpl(), kdf: fastKdf)
        do {
            _ = try await exporter.execute(to: folder, format: .plainJSON, password: nil)
            XCTFail("A folder is not a file to export into")
        } catch {
            XCTAssertEqual(error as? VaultFileExportError, .writeFailed)
        }
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, before)
        XCTAssertEqual(try Data(contentsOf: kept), Data("mine".utf8))
    }

    func testCSVUsernamesKeepTheirSpaces() throws {
        let chrome = try CSVVaultFileMapper.batch(data: Data("""
        name,url,username,password,note
        A,https://a.example, bob ,pw1,
        B,https://b.example,   ,pw2,
        """.utf8))
        XCTAssertEqual(login(item("A", chrome))?.username, " bob ")
        XCTAssertEqual(login(item("B", chrome))?.username, "   ")
        let bitwarden = try CSVVaultFileMapper.batch(data: Data("""
        folder,favorite,type,name,notes,fields,reprompt,login_uri,login_username,login_password,login_totp
        ,,login,C,,,0,https://c.example,  carol  ,pw3,
        """.utf8))
        XCTAssertEqual(login(item("C", bitwarden))?.username, "  carol  ")
    }

    // MARK: View model

    func testViewModelAsksForFilePasswordAndKeepsItOutOfTheReview() async throws {
        let files = VaultFileFixture()
        files.results = [.failure(VaultFileImportError.passwordRequired),
                         .failure(VaultFileImportError.wrongPassword),
                         .success(VaultFileImport(preview: CredentialImportPreview(entries: [], pending: []), fileIsEncrypted: true))]
        let model = makeModel(files: files)
        let url = directory.appendingPathComponent("v.json")
        model.open(.vaultFile)
        model.importVaultFile(url)
        await settle(model)
        XCTAssertEqual(model.mode, .vaultFile)
        XCTAssertTrue(model.filePasswordNeeded)
        model.importVaultFile(url, password: Data("wrong".utf8))
        await settle(model)
        XCTAssertEqual(model.filePasswordError, VaultFileImportError.wrongPassword.localizedDescription)
        model.importVaultFile(url, password: Data("right".utf8))
        await settle(model)
        await settle(model)
        XCTAssertEqual(model.mode, .importing)
        // An encrypted file is not offered for the Trash: it holds nothing readable.
        XCTAssertNil(model.importedFile)
        XCTAssertEqual(files.passwords, [nil, "wrong", "right"])
    }

    func testPlainExportNeedsConfirmationThenMasterPasswordBeforeTheSavePanel() async throws {
        let exporter = VaultExportFixture()
        let verifier = VerifierSpy()
        var panelShown = 0
        let destination = directory.appendingPathComponent("out.json")
        let model = makeModel(export: exporter, verify: verifier)
        model.chooseExportDestination = { _ in panelShown += 1; return destination }
        model.open(.vaultExport)
        model.vaultExportFormat = .plainJSON
        model.beginVaultExport(filePassword: Data(), confirmation: Data())
        XCTAssertTrue(model.confirmingPlainExport)
        XCTAssertFalse(model.needsMasterPassword)
        model.confirmPlainExport()
        XCTAssertTrue(model.needsMasterPassword)
        XCTAssertEqual(panelShown, 0)
        verifier.error = VaultError.vaultLocked
        model.verifyMasterPasswordAndExportVault(Data("bad".utf8))
        await settle(model)
        XCTAssertNotNil(model.masterPasswordError)
        XCTAssertEqual(panelShown, 0)
        XCTAssertEqual(exporter.calls.count, 0)
        verifier.error = nil
        model.verifyMasterPasswordAndExportVault(Data("good".utf8))
        await settle(model)
        XCTAssertEqual(panelShown, 1)
        XCTAssertEqual(exporter.calls.first?.0, destination)
        XCTAssertEqual(exporter.calls.first?.1, .plainJSON)
        XCTAssertNotNil(model.message)
    }

    func testEncryptedExportChecksFilePasswordBeforeAskingForMasterPassword() {
        let model = makeModel(export: VaultExportFixture(), verify: VerifierSpy())
        model.chooseExportDestination = { _ in nil }
        model.open(.vaultExport)
        model.beginVaultExport(filePassword: Data("short".utf8), confirmation: Data("short".utf8))
        XCTAssertEqual(model.exportPasswordError,
                       VaultFileExportError.passwordTooShort(VaultFilePolicy.minimumPasswordLength).localizedDescription)
        model.beginVaultExport(filePassword: Data("long enough password".utf8), confirmation: Data("long enough passwerd".utf8))
        XCTAssertEqual(model.exportPasswordError, VaultFileExportError.passwordsDoNotMatch.localizedDescription)
        XCTAssertFalse(model.needsMasterPassword)
        model.beginVaultExport(filePassword: Data("long enough password".utf8), confirmation: Data("long enough password".utf8))
        XCTAssertNil(model.exportPasswordError)
        XCTAssertTrue(model.needsMasterPassword)
    }

    private func makeModel(files: VaultFileFixture? = nil, export: VaultExportFixture? = nil,
                           verify: VerifierSpy? = nil) -> CredentialExchangeViewModel {
        let vault = MockVaultRepository()
        var verifyPassword: (@MainActor (Data) async throws -> Void)?
        if let verify { verifyPassword = { try await verify.verify($0) } }
        return CredentialExchangeViewModel(vault: vault, importer: NoTransfer(), exporter: NoTransfer(),
            create: CreateVaultItemUseCaseImpl(repository: vault),
            verifyPassword: verifyPassword, vaultFiles: files, vaultExport: export)
    }

    private func settle(_ model: CredentialExchangeViewModel, timeout: TimeInterval = 2) async {
        for _ in 0..<Int(timeout * 100) {
            await Task.yield()
            if !model.busy { try? await Task.sleep(for: .milliseconds(10)); if !model.busy { return } }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
private final class VaultFileFixture: ImportVaultFileUseCase {
    var results: [Result<VaultFileImport, Error>] = []
    var passwords: [String?] = []
    func execute(fileURL: URL, password: Data?) async throws -> VaultFileImport {
        passwords.append(password.map { String(decoding: $0, as: UTF8.self) })
        return try results.removeFirst().get()
    }
    func moveToTrash(fileURL: URL) async throws {}
}

@MainActor
private final class VaultExportFixture: ExportVaultFileUseCase {
    var calls: [(URL, VaultExportFormat)] = []
    func execute(to destination: URL, format: VaultExportFormat, password: Data?) async throws -> VaultExportSummary {
        calls.append((destination, format))
        return VaultExportSummary(exportedItems: 1)
    }
}

@MainActor
private final class VerifierSpy {
    var error: Error?
    func verify(_ password: Data) async throws { if let error { throw error } }
}

@MainActor
private struct NoTransfer: ImportCredentialsUseCase, ExportCredentialsUseCase {
    func execute(token: UUID) async throws -> CredentialImportPreview { throw CredentialExchangeError.unavailable }
    func execute(itemIDs: Set<String>, repromptVerified: Bool) async throws -> CredentialExportSummary {
        throw CredentialExchangeError.unavailable
    }
}
