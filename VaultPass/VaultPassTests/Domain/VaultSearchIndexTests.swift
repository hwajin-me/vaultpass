import XCTest
@testable import VaultPass

/// Full-text vault search: every non-secret field, concealed values only on request,
/// ranking, operators, incremental rebuilds, cancellation and lock races.
final class VaultSearchIndexTests: XCTestCase {

    // 2027-01-15T08:00:00Z
    private static let date = Date(timeIntervalSince1970: 1_800_000_000)

    func testByteFoldingMatchesStringFoldingAcrossASCIIAndMixedScripts() {
        let ascii = String(decoding: Array(UInt8(0)...UInt8(127)), as: UTF8.self)
        for value in ["", ascii, "USER@EXAMPLE.COM", "ABC\u{1F}XYZ\r\n", "ABCİß", "ＡＢＣ",
                      "Hello 한글", "ｶﾞカード", "Cafe\u{301}", ascii + "É", "🔐A"] {
            XCTAssertEqual(SearchFolding.foldedBytes(value), Array(SearchFolding.fold(value).utf8))
        }
    }

    // MARK: - Fixtures

    private func item(_ id: String, _ name: String, _ content: ItemContent, favorite: Bool = false,
                      reprompt: Int = 0, folder: String? = nil, org: String? = nil, collections: [String] = [],
                      attachments: [String] = [], access: ItemAccess = .unrestricted) -> VaultItem {
        VaultItem(id: id, name: name, isFavorite: favorite, isDeleted: false, creationDate: Self.date,
                  revisionDate: Self.date, content: content, reprompt: reprompt,
                  attachments: attachments.enumerated().map { index, fileName in
                      Attachment(id: "\(id)-a\(index)", fileName: fileName, encryptedKey: "k", size: 1,
                                 sizeName: "1 B", url: nil, isUploadIncomplete: false)
                  },
                  folderId: folder, organizationId: org, collectionIds: collections, access: access)
    }

    private func login(_ id: String, _ name: String, username: String? = nil, password: String? = nil,
                       uris: [String] = [], totp: String? = nil, notes: String? = nil, fields: [CustomField] = [],
                       passkeys: [PasskeySummary] = [], history: [String] = [], favorite: Bool = false,
                       reprompt: Int = 0, folder: String? = nil, org: String? = nil, collections: [String] = [],
                       attachments: [String] = [], access: ItemAccess = .unrestricted) -> VaultItem {
        var content = LoginContent(username: username, password: password,
                                   uris: uris.map { LoginURI(uri: $0, matchType: nil) }, totp: totp,
                                   notes: notes, customFields: fields, passkeys: passkeys)
        content.passwordHistory = history.map { PasswordHistoryEntry(password: $0, lastUsedDate: Self.date) }
        return item(id, name, .login(content), favorite: favorite, reprompt: reprompt, folder: folder, org: org,
                    collections: collections, attachments: attachments, access: access)
    }

    private func text(_ name: String, _ value: String?) -> CustomField {
        CustomField(name: name, value: value, type: .text, linkedId: nil)
    }

    private func hidden(_ name: String, _ value: String?) -> CustomField {
        CustomField(name: name, value: value, type: .hidden, linkedId: nil)
    }

    private func card(_ id: String, number: String = "4111 1111 1111 4242", code: String = "987") -> VaultItem {
        item(id, "Travel Card", .card(CardContent(cardholderName: "Kim Minji", brand: "Visa", number: number,
                                                  expMonth: "3", expYear: "2027", code: code, notes: nil, customFields: [])))
    }

    private func identity(_ id: String, phone: String = "+82 10-1234-5678") -> VaultItem {
        item(id, "Home", .identity(IdentityContent(
            title: "Dr", firstName: "Ana", middleName: "M", lastName: "Silva", address1: "1 Rue Lafayette",
            address2: nil, address3: nil, city: "Paris", state: "IDF", postalCode: "75009", country: "FR",
            company: "Globex", email: "ana@acme.test", phone: phone, ssn: "123-45-6789", username: "asilva",
            passportNumber: "P7654321", licenseNumber: "DL-555-0199", notes: nil, customFields: [])))
    }

    private func sshKey(_ id: String) -> VaultItem {
        item(id, "Deploy", .sshKey(SSHKeyContent(
            privateKey: "-----BEGIN OPENSSH PRIVATE KEY-----\nzzprivatezz\n-----END OPENSSH PRIVATE KEY-----",
            publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI ci@build-host", keyFingerprint: "SHA256:qwErTy123",
            notes: nil, customFields: [])))
    }

    private func index(_ items: [VaultItem], folders: [Folder] = [], collections: [OrgCollection] = [],
                       organizations: [Organization] = []) -> VaultSearchIndex {
        var index = VaultSearchIndex()
        index.rebuild(items: items, folders: folders, collections: collections, organizations: organizations)
        return index
    }

    private func ids(_ text: String, in items: [VaultItem], index: VaultSearchIndex? = nil) throws -> [String] {
        try (index ?? self.index(items)).search(VaultSearchQuery(text), in: items).items.map(\.id)
    }

    private func match(_ text: String, _ id: String, in items: [VaultItem], index: VaultSearchIndex? = nil) throws -> VaultSearchMatch? {
        try (index ?? self.index(items)).search(VaultSearchQuery(text), in: items).matches[id]
    }

    // MARK: - Every non-secret field

    func testEqualTierFieldFollowsQueryOrderEvenWhenLongTermRunsFirst() throws {
        let items = [login("l", "Work", username: "octocat", uris: ["https://accounts.example.com"])]
        XCTAssertEqual(try match("octocat accounts.example", "l", in: items)?.field, .username)
        XCTAssertEqual(try match("accounts.example octocat", "l", in: items)?.field, .websiteHost)
    }

    func testAbbreviatedNamesMatchAfterRealMatches() throws {
        let items = [login("apple", "Apple"), login("github", "GitHub Enterprise"),
                     login("maple", "Maple Syrup Shop"), login("aplus", "Aplus Bank"),
                     login("mail", "Mail", username: "apl-user")]
        // A real match first (substring in a name or username), then names the term abbreviates.
        XCTAssertEqual(try ids("apl", in: items), ["aplus", "maple", "mail", "apple"])
        XCTAssertEqual(try ids("gthb", in: items), ["github"])
        // Letters must start a word and stay close together; two letters never abbreviate.
        XCTAssertEqual(try ids("ple", in: items), ["apple", "maple"])
        XCTAssertEqual(try ids("ap", in: items), ["apple", "aplus", "maple", "mail"])
        XCTAssertEqual(try ids("asp", in: items), [])
        XCTAssertTrue(VaultSearchIndex.abbreviates(Array("apl".utf8), name: Array("apple".utf8)))
        XCTAssertFalse(VaultSearchIndex.abbreviates(Array("apl".utf8), name: Array("a long way to plaza".utf8)))
        XCTAssertFalse(VaultSearchIndex.abbreviates(Array("pl".utf8), name: Array("apple".utf8)))
    }

    func testLoginFieldsAreSearchable() throws {
        let items = [login("l", "Work Mail", username: "octocat",
                           uris: ["https://accounts.example.com/sign-in?next=inbox", "androidapp://com.example.mail"],
                           notes: "Recovery desk on floor 7",
                           fields: [text("Department", "Platform team")],
                           passkeys: [PasskeySummary(rpId: "webauthn.example", userName: "octo.passkey", creationDate: nil)])]
        let expected: [(String, VaultSearchField)] = [
            ("octocat", .username), ("accounts.example", .websiteHost), ("sign-in?next", .website),
            ("com.example.mail", .websiteHost), ("floor 7", .notes), ("department", .customField("Department")),
            ("platform", .customField("Department")), ("webauthn.example", .passkeySite),
            ("octo.passkey", .passkeyUser), ("2027-01-15", .created),
        ]
        let built = index(items)
        for (query, field) in expected {
            XCTAssertEqual(try match(query, "l", in: items, index: built)?.field, field, query)
        }
        XCTAssertEqual(try match("floor 7", "l", in: items, index: built)?.summary, "Matched in Notes")
        XCTAssertNil(try match("work", "l", in: items, index: built)?.summary, "a name match needs no explanation")
    }

    func testKeysMatchNamesOnlyEvenWithConcealedSearch() throws {
        let api = ItemTemplate.apiCredential.serialize(["key": "secretToken", "hostname": "hiddenEndpoint"])
        let cert = ItemTemplate.certificate.serialize(["subject": "hiddenSubject", "digest": "hiddenDigest"])
            + CertificateFile.chunks(Data("sample".utf8))
        let items = [sshKey("s"),
                     item("a", "Service", .secureNote(SecureNoteContent(notes: "apiBody", customFields: api))),
                     item("c", "Signing", .secureNote(SecureNoteContent(notes: "certBody", customFields: cert)),
                          attachments: ["attachedKey.pem"])]
        let built = index(items)
        for value in items {
            XCTAssertEqual(try ids(value.name, in: items, index: built), [value.id])
            XCTAssertTrue(VaultConcealedSearch.concealedValues(of: value).isEmpty)
            XCTAssertEqual(built.indexedText(for: value.id)?.trimmingCharacters(in: .whitespaces), value.name.lowercased())
        }
        for term in ["qwerty123", "build-host", "zzprivatezz", "secretToken", "hiddenEndpoint", "apiBody",
                     "hiddenSubject", "hiddenDigest", "certBody", "attachedKey", "c2FtcGxl"] {
            XCTAssertTrue(try ids(term, in: items, index: built).isEmpty, term)
            XCTAssertTrue(try concealedSearch(term, items).items.isEmpty, term)
        }
    }

    func testKeySearchPolicySurvivesDisabledIntegrationAndIncrementalUpdates() throws {
        var settings = FieldIntegrationSettings()
        settings.itemType.fieldName = "Custom Kind"
        settings.itemType.isEnabled = false
        let ordinary = item("record", "Workspace", .secureNote(SecureNoteContent(notes: "ordinaryBody", customFields: [])))
        let key = item("record", "Workspace", .secureNote(SecureNoteContent(
            notes: "ordinaryBody", customFields: [text("Custom Kind", String(repeating: " ", count: 90) + "api-credential"),
                                                   text("Value", "excludedText"), hidden("Token", "excludedSecret")])))
        var built = VaultSearchIndex()
        built.rebuild(items: [ordinary], folders: [], collections: [], organizations: [],
                      configuration: settings, integrationsRevision: 1)
        XCTAssertEqual(try ids("ordinaryBody", in: [ordinary], index: built), ["record"])
        XCTAssertTrue(built.update(key, configuration: settings, integrationsRevision: 1))
        XCTAssertTrue(try ids("ordinaryBody", in: [key], index: built).isEmpty)
        XCTAssertTrue(VaultConcealedSearch.concealedValues(of: key, configuration: settings).isEmpty)
        XCTAssertTrue(try ids("excludedText", in: [key], index: built).isEmpty)
        XCTAssertEqual(try ids("type:api-credential Workspace", in: [key], index: built), ["record"])
        XCTAssertTrue(built.update(ordinary, configuration: settings, integrationsRevision: 1))
        XCTAssertEqual(try ids("ordinaryBody", in: [ordinary], index: built), ["record"])
    }

    func testCardAndIdentityFieldsAreSearchable() throws {
        let items = [card("c"), identity("i"), sshKey("s")]
        let built = index(items)
        let expected: [(String, String, VaultSearchField)] = [
            ("kim minji", "c", .cardholderName), ("visa", "c", .cardBrand), ("4242", "c", .cardNumberEnding),
            ("03/27", "c", .cardExpiry), ("2027-03", "c", .cardExpiry),
            ("\"ana m silva\"", "i", .identity("Full Name")), ("lafayette", "i", .identity("Address")),
            ("paris", "i", .identity("City")), ("75009", "i", .identity("Postal Code")),
            ("globex", "i", .identity("Company")), ("ana@acme", "i", .email), ("asilva", "i", .username),
        ]
        for (query, id, field) in expected {
            XCTAssertEqual(try ids(query, in: items, index: built), [id], query)
            XCTAssertEqual(try match(query, id, in: items, index: built)?.field, field, query)
        }
    }

    func testFolderCollectionOrganizationAndAttachmentNamesAreSearchable() throws {
        let items = [login("a", "Server", folder: "f1", org: "o1", collections: ["c1"], attachments: ["invoice-2026.pdf"]),
                     login("b", "Other")]
        let built = index(items, folders: [Folder(id: "f1", name: "Infrastructure")],
                          collections: [OrgCollection(id: "c1", organizationId: "o1", name: "Ops Team")],
                          organizations: [Organization(id: "o1", name: "Northwind", role: .user)])
        XCTAssertEqual(try match("infra", "a", in: items, index: built)?.field, .folder)
        XCTAssertEqual(try match("ops team", "a", in: items, index: built)?.field, .collection)
        XCTAssertEqual(try match("northwind", "a", in: items, index: built)?.field, .organization)
        XCTAssertEqual(try match("invoice", "a", in: items, index: built)?.field, .attachment)
        XCTAssertEqual(try ids("infra", in: items, index: built), ["a"])
    }

    func testTypeNamesLabelsAndLinkedSignInAreSearchable() throws {
        let items = [
            login("g", "Google Account"),
            login("y", "YouTube", fields: [text(ItemMetadata.signInName, "item:g")]),
            login("p", "Forum", fields: [text(ItemMetadata.signInName, "Apple")]),
            login("f", "Fav", totp: "JBSWY3DPEHPK3PXP",
                  passkeys: [PasskeySummary(rpId: "fav.example", userName: nil, creationDate: nil)],
                  favorite: true, org: "o1", attachments: ["x.txt"]),
            card("c"),
        ]
        let built = index(items)
        XCTAssertEqual(try match("google", "y", in: items, index: built)?.field, .signInWith)
        XCTAssertEqual(try match("apple", "p", in: items, index: built)?.field, .signInWith)
        XCTAssertEqual(try ids("カード", in: items, index: built), ["c"])
        XCTAssertEqual(try ids("credit card", in: items, index: built), ["c"])
        for label in ["favorite", "즐겨찾기", "shared", "passkey", "one-time code", "2fa", "attachment"] {
            XCTAssertEqual(try match(label, "f", in: items, index: built)?.field, .label, label)
        }
        XCTAssertNil(try match("vaultpass:sign-in-with", "y", in: items, index: built), "reserved metadata names are not content")
    }

    func testTemplateFieldsUseTheirLabelsAndKeepHiddenValuesOut() throws {
        let fields = ItemTemplate.bankAccount.serialize(["bankName": "Chase", "accountNumber": "987654321"])
        let items = [item("t", "Checking", .secureNote(SecureNoteContent(notes: nil, customFields: fields)))]
        let built = index(items)
        XCTAssertEqual(try match("chase", "t", in: items, index: built)?.summary, "Matched in Bank Name")
        XCTAssertEqual(try ids("type:bank", in: items, index: built), ["t"])
        XCTAssertEqual(try ids("\"은행 계좌\"", in: items, index: built), ["t"])
        XCTAssertEqual(try ids("987654321", in: items, index: built), [])
        XCTAssertEqual(try ids("account number", in: items, index: built), ["t"], "a hidden field's label is not secret")
    }

    // MARK: - Concealed values

    private func secretVault() -> [VaultItem] {
        [
            login("l", "GitHub", password: "hunter2-secret", totp: "JBSWY3DPEHPK3PXP",
                  fields: [hidden("PIN", "4321zz")], history: ["oldpass-77"]),
            card("c"), identity("i"), sshKey("s"),
        ]
    }

    func testConcealedValuesAreNeverIndexedOrMatchedByDefault() throws {
        let items = secretVault()
        let built = index(items)
        for secret in ["hunter2", "4321zz", "jbswy3dp", "oldpass", "4111", "987", "123-45-6789", "p7654321",
                       "dl-555", "zzprivatezz"] {
            XCTAssertEqual(try ids(secret, in: items, index: built), [], secret)
            for item in items {
                XCTAssertFalse(built.indexedText(for: item.id)?.contains(secret) ?? true, "\(secret) indexed in \(item.id)")
            }
        }
        XCTAssertEqual(try ids("4242", in: items, index: built), ["c"], "the last four digits are not secret")
    }

    private func concealedSearch(_ text: String, _ items: [VaultItem], collections: [OrgCollection] = []) throws -> VaultSearchResults {
        let query = VaultSearchQuery(text)
        let masks = try VaultConcealedSearch.matches(query, in: items, collections: collections)
        return try index(items, collections: collections).search(query, in: items, concealedMatches: masks)
    }

    func testConcealedOptionMatchesButNeverNamesTheField() throws {
        let items = secretVault()
        for (secret, id) in [("hunter2", "l"), ("4321zz", "l"), ("oldpass", "l"), ("jbswy3dp", "l"),
                             ("4111 1111", "c"), ("987", "c"), ("123456789", "i"), ("p7654321", "i")] {
            let results = try concealedSearch(secret, items)
            XCTAssertEqual(results.items.map(\.id), [id], secret)
            XCTAssertEqual(results.matches[id], VaultSearchMatch(field: nil, inHiddenField: true), secret)
            XCTAssertEqual(results.matches[id]?.summary, "Matched in a hidden field")
        }
        let mixed = try concealedSearch("github hunter2", items)
        XCTAssertEqual(mixed.items.map(\.id), ["l"], "terms AND across visible and concealed fields")
        XCTAssertTrue(mixed.matches["l"]?.inHiddenField ?? false)
    }

    func testConcealedOptionSkipsRepromptAndPasswordHiddenItems() throws {
        let collection = OrgCollection(id: "c1", organizationId: "o1", name: "Restricted", hidePasswords: true)
        let items = [
            login("r", "Reprompt", password: "hunter2", reprompt: 1),
            login("h", "Hidden by collection", password: "hunter2", org: "o1", collections: ["c1"]),
            login("v", "Hidden by server", password: "hunter2", org: "o1", access: ItemAccess(viewPassword: false)),
            login("ok", "Visible", password: "hunter2"),
        ]
        XCTAssertEqual(try concealedSearch("hunter2", items, collections: [collection]).items.map(\.id), ["ok"])
    }

    func testRestrictedDetailsStayOutOfTheIndex() throws {
        let collection = OrgCollection(id: "c1", organizationId: "o1", name: "Restricted", hidePasswords: true)
        let items = [
            login("k", "Passkey", passkeys: [PasskeySummary(rpId: "secret-rp.example", userName: "hidden-user", creationDate: nil)],
                  org: "o1", collections: ["c1"]),
            item("n", "Locked note", .secureNote(SecureNoteContent(notes: "launch codes", customFields: [])), reprompt: 1),
        ]
        let built = index(items, collections: [collection])
        XCTAssertEqual(try ids("secret-rp", in: items, index: built), [])
        XCTAssertEqual(try ids("hidden-user", in: items, index: built), [])
        XCTAssertEqual(try ids("launch", in: items, index: built), [], "a re-prompt note's body is its secret")
        XCTAssertEqual(try ids("has:passkey", in: items, index: built), ["k"], "the badge is already visible")
    }

    func testNationalNumbersStoredAsTextAreConcealed() throws {
        let numberField = ItemTemplate.idCard.prefix + "number"
        XCTAssertTrue(ItemTemplate.isNationalNumberField(numberField))
        let fields = [text("vaultpass:template", ItemTemplate.idCard.rawValue), text(numberField, "900101-1234567")]
        let items = [item("d", "ID", .identity(IdentityContent(
            title: nil, firstName: nil, middleName: nil, lastName: nil, address1: nil, address2: nil, address3: nil,
            city: nil, state: nil, postalCode: nil, country: nil, company: nil, email: nil, phone: nil, ssn: nil,
            username: nil, passportNumber: nil, licenseNumber: nil, notes: nil, customFields: fields)))]
        let built = index(items)
        XCTAssertEqual(try ids("900101", in: items, index: built), [])
        XCTAssertEqual(try ids("9001011234567", in: items, index: built), [])
        XCTAssertFalse(built.indexedText(for: "d")?.contains("900101") ?? true)
        XCTAssertEqual(try ids("\"id number\"", in: items, index: built), ["d"], "the label is not secret")
        XCTAssertEqual(try concealedSearch("9001011234567", items).matches["d"]?.inHiddenField, true)
    }

    func testRepromptNotesAndUnviewableNoteBodiesAreNotIndexed() throws {
        let items = [
            login("r", "Mail", notes: "backup codes", reprompt: 1),
            item("n", "Team Note", .secureNote(SecureNoteContent(notes: "vault body", customFields: [text("Location", "HQ")])),
                 org: "o1", access: ItemAccess(viewPassword: false)),
        ]
        let built = index(items)
        XCTAssertEqual(try ids("backup", in: items, index: built), [], "notes sit behind re-prompt in every detail view")
        XCTAssertEqual(try ids("mail", in: items, index: built), ["r"])
        XCTAssertEqual(try ids("vault body", in: items, index: built), [])
        XCTAssertEqual(try ids("team hq", in: items, index: built), ["n"], "other visible fields stay searchable")
        XCTAssertEqual(try concealedSearch("vault body", items).items, [], "no option reveals an unviewable body")
    }

    func testNumberWordsANDAcrossVisibleAndConcealedFields() throws {
        let items = [login("p", "Locker", username: "2026", fields: [hidden("PIN", "987")]),
                     login("q", "Other", username: "2026")]
        XCTAssertEqual(try ids("2026 987", in: items), [])
        let results = try concealedSearch("2026 987", items)
        XCTAssertEqual(results.items.map(\.id), ["p"])
        XCTAssertEqual(results.matches["p"]?.summary, "Matched in a hidden field")
    }

    func testConcealedScanStopsWhenCancelled() async {
        let items = (0..<500).map { login("\($0)", "Item \($0)", password: "pw\($0)") }
        let query = VaultSearchQuery("pw1")
        let task = Task.detached { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try VaultConcealedSearch.matches(query, in: items, collections: [])
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
    }

    // MARK: - Matching rules

    func testKoreanInitialConsonantsAndSyllables() throws {
        let items = [login("k", "국민은행"), login("g", "각문서"), login("s", "신한카드")]
        XCTAssertEqual(try ids("ㄱㅁ", in: items), ["k", "g"])
        XCTAssertEqual(try ids("국ㅁ", in: items), ["k"])
        XCTAssertEqual(try ids("ㅇㅎ", in: items), ["k"])
        XCTAssertEqual(try ids("은행", in: items), ["k"])
        XCTAssertEqual(try ids("ㅅㅎㅋㄷ", in: items), ["s"])
    }

    func testJapaneseKanaAndWidth() throws {
        let items = [login("j", "パスワード管理"), login("e", "ＥＸＡＭＰＬＥ")]
        XCTAssertEqual(try ids("ぱすわーど", in: items), ["j"])
        XCTAssertEqual(try ids("ﾊﾟｽﾜｰﾄﾞ", in: items), ["j"])
        XCTAssertEqual(try ids("example", in: items), ["e"])
    }

    func testPhoneNumbersIgnoreSeparatorsAndCallingCodeForm() throws {
        let items = [identity("intl"), identity("local", phone: "010-1234-5678")]
        let built = index(items)
        for query in ["010 1234 5678", "01012345678", "+82 10 1234 5678", "+82-10-1234-5678", "1234-5678"] {
            XCTAssertEqual(Set(try ids(query, in: items, index: built)), ["intl", "local"], query)
        }
        XCTAssertEqual(try match("01012345678", "intl", in: items, index: built)?.field, .phone)
    }

    func testWordsAreANDAcrossFieldsAndPhrasesAreExact() throws {
        let items = [login("a", "Bank", username: "kim", notes: "branch seoul"), login("b", "Bank", notes: "seoul branch")]
        XCTAssertEqual(try ids("bank kim seoul", in: items), ["a"])
        XCTAssertEqual(try ids("\"branch seoul\"", in: items), ["a"])
        XCTAssertEqual(try ids("seoul branch", in: items), ["a", "b"])
        XCTAssertEqual(try ids("bank nowhere", in: items), [])
    }

    func testOperatorsFilter() throws {
        let items = [
            login("a", "Alpha", username: "octo", uris: ["https://github.com"], totp: "JBSWY3DPEHPK3PXP",
                  favorite: true, folder: "w", attachments: ["a.txt"]),
            login("b", "Beta", username: "other", uris: ["https://gitlab.com"],
                  passkeys: [PasskeySummary(rpId: "gitlab.com", userName: "u", creationDate: nil)], org: "o1"),
            card("c"),
        ]
        let built = index(items, folders: [Folder(id: "w", name: "Work")])
        XCTAssertEqual(try ids("type:card", in: items, index: built), ["c"])
        XCTAssertEqual(try ids("type:로그인", in: items, index: built), ["a", "b"])
        XCTAssertEqual(try ids("folder:work", in: items, index: built), ["a"])
        XCTAssertEqual(try ids("url:github", in: items, index: built), ["a"])
        XCTAssertEqual(try ids("user:octo", in: items, index: built), ["a"])
        XCTAssertEqual(try ids("has:otp", in: items, index: built), ["a"])
        XCTAssertEqual(try ids("has:passkey", in: items, index: built), ["b"])
        XCTAssertEqual(try ids("has:attachment", in: items, index: built), ["a"])
        XCTAssertEqual(try ids("is:favorite", in: items, index: built), ["a"])
        XCTAssertEqual(try ids("is:shared", in: items, index: built), ["b"])
        XCTAssertEqual(try ids("is:shared git", in: items, index: built), ["b"])
        XCTAssertEqual(try ids("url:octo", in: items, index: built), [], "url: only searches websites")
        XCTAssertEqual(try ids("color:blue", in: items, index: built), [], "unknown operator is text")
    }

    func testTagOperatorMatchesTheTagAndItsChildren() throws {
        let items = [
            login("clients", "A", fields: [text("Tags", "Work/Clients, Personal")]),
            login("work", "B", fields: [text("tags", "Work")]),
            login("shop", "C", fields: [text("Tags", "Workshop")]),
            login("home", "D", fields: [text("Tags", "Home Stuff, Café")]),
            login("hiddenTag", "E", fields: [hidden("Tags", "Work")]),
        ]
        let built = index(items)
        XCTAssertEqual(try ids("tag:work", in: items, index: built), ["clients", "work"])
        XCTAssertEqual(try ids("tag:Work/Clients", in: items, index: built), ["clients"])
        XCTAssertEqual(try ids("tag:\"home stuff\"", in: items, index: built), ["home"])
        XCTAssertEqual(try ids("tag:café", in: items, index: built), ["home"])
        XCTAssertEqual(try ids("tag:work b", in: items, index: built), ["work"], "AND with text")
        XCTAssertEqual(try ids("tag:nothing", in: items, index: built), [])
    }

    func testWordStartsOutrankInfixEvenWhenTheFirstOccurrenceIsInternal() throws {
        let rows = [login("middle", "Embankment"), login("later", "Embankment Bank"),
                    login("word", "Atlas-Bank"), login("prefix", "Banking")]
        XCTAssertEqual(try ids("bank", in: rows), ["prefix", "later", "word", "middle"])
    }

    func testRankingNamePrefixThenNameThenUserThenOther() throws {
        let items = [
            login("notes", "Groceries", notes: "buy apple"),
            login("user", "Mail", username: "apple.fan"),
            login("contains", "Pineapple"),
            login("prefix2", "Apple Music"),
            login("prefix1", "Apple Store"),
        ]
        XCTAssertEqual(try ids("apple", in: items), ["prefix2", "prefix1", "contains", "user", "notes"],
                       "ties keep the caller's name order")
    }

    // MARK: - Lifecycle

    func testRebuildRefoldsOnlyChangedItems() {
        let items = (0..<20).map { login("\($0)", "Item \($0)", notes: "note \($0)") }
        var built = VaultSearchIndex()
        XCTAssertEqual(built.rebuild(items: items, folders: [], collections: [], organizations: []), 20)
        XCTAssertEqual(built.rebuild(items: items, folders: [], collections: [], organizations: []), 0)
        var changed = items
        changed[3] = changed[3].with(isFavorite: true)
        changed[7] = login("7", "Renamed", notes: "note 7")
        XCTAssertEqual(built.rebuild(items: changed, folders: [], collections: [], organizations: []), 2)
        XCTAssertEqual(built.rebuild(items: Array(changed.dropLast()), folders: [], collections: [], organizations: []), 0)
        XCTAssertEqual(built.count, 19)
    }

    func testSingleItemUpdateAndRemovalMatchARebuild() throws {
        let items = [login("g", "Google Account"),
                     login("y", "YouTube", fields: [text(ItemMetadata.signInName, "item:g")]),
                     login("n", "Journal", notes: "alpha")]
        var built = index(items)
        var edited = items
        edited[2] = login("n", "Journal", notes: "beta")
        XCTAssertTrue(built.update(edited[2]))
        XCTAssertEqual(try ids("beta", in: edited, index: built), ["n"])
        XCTAssertEqual(try ids("alpha", in: edited, index: built), [])
        XCTAssertEqual(try ids("beta", in: edited, index: built), try ids("beta", in: edited, index: index(edited)))

        built.remove(id: "y")
        XCTAssertEqual(built.count, 2)
        XCTAssertNil(built.indexedText(for: "y"))
        XCTAssertTrue(built.update(items[1]))
        XCTAssertEqual(try match("google", "y", in: edited, index: built)?.field, .signInWith,
                       "the linked sign-in reference returns with the item")
    }

    func testFolderRenameNeedsNoItemRefold() throws {
        let items = [login("a", "Server", folder: "f")]
        var built = index(items, folders: [Folder(id: "f", name: "Old")])
        XCTAssertEqual(built.rebuild(items: items, folders: [Folder(id: "f", name: "Renamed")], collections: [], organizations: []), 0)
        XCTAssertEqual(try ids("renamed", in: items, index: built), ["a"])
        XCTAssertEqual(try ids("old", in: items, index: built), [])
    }

    func testRemoveAllDropsEverything() {
        var built = index(secretVault())
        built.removeAll()
        XCTAssertEqual(built.count, 0)
        XCTAssertNil(built.indexedText(for: "l"))
    }

    func testSearchStopsWhenCancelled() async {
        let items = (0..<1_000).map { login("\($0)", "Item \($0)") }
        let built = index(items)
        let task = Task.detached { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try built.search(VaultSearchQuery("item"), in: items)
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
    }

    /// Mirrors the vault store: the index lives on an actor and is emptied with the items on lock.
    private actor Store {
        private var index = VaultSearchIndex()
        private var items: [VaultItem] = []

        func load(_ items: [VaultItem]) {
            self.items = items
            index.rebuild(items: items, folders: [], collections: [], organizations: [])
        }

        func lock() {
            items = []
            index.removeAll()
        }

        func search(_ text: String) throws -> [String] {
            try index.search(VaultSearchQuery(text), in: items).items.map(\.id)
        }
    }

    func testSearchesRacingALockSeeAWholeVaultOrNothing() async throws {
        let items = (0..<300).map { login("\($0)", "Shared name \($0)") }
        let store = Store()
        await store.load(items)
        let results = try await withThrowingTaskGroup(of: [String].self, returning: [[String]].self) { group in
            for round in 0..<40 {
                if round == 20 { group.addTask { await store.lock(); return [] } }
                group.addTask { try await store.search("shared") }
            }
            var all: [[String]] = []
            for try await result in group { all.append(result) }
            return all
        }
        for result in results { XCTAssertTrue(result.isEmpty || result.count == items.count) }
        let afterLock = try await store.search("shared")
        XCTAssertEqual(afterLock, [])
    }

    // MARK: - Performance

    func testFiveThousandItemsWithLongNotes() throws {
        let notes = String(repeating: "Lorem ipsum dolor sit amet, 서울 지점 메모, カード番号は別. ", count: 50)
        let items = (0..<5_000).map { index in
            login("\(index)", "Item \(index) 국민", username: "user\(index)@example.com",
                  uris: ["https://site\(index).example.com/login"], notes: notes + " marker-\(index)")
        }
        var built = VaultSearchIndex()
        let clock = ContinuousClock()
        let buildTime = clock.measure {
            built.rebuild(items: items, folders: [], collections: [], organizations: [])
        }
        var changed = items
        changed[42] = changed[42].with(isFavorite: true)
        var refolded = 0
        let updateTime = clock.measure {
            refolded = built.rebuild(items: changed, folders: [], collections: [], organizations: [])
        }
        XCTAssertEqual(refolded, 1)
        XCTAssertLessThan(updateTime, buildTime, "a single change must not cost a full rebuild")

        var found: [String] = []
        let queryTime = try clock.measure {
            found = try built.search(VaultSearchQuery("marker-4999"), in: changed).items.map(\.id)
        }
        XCTAssertEqual(found, ["4999"])
        // The keystroke budget is ~16 ms in Release; Debug test builds get a generous ceiling.
        XCTAssertLessThan(queryTime, .milliseconds(250))

        let snapshot = built
        measure(metrics: [XCTClockMetric()]) {
            _ = try? snapshot.search(VaultSearchQuery("ㄱㅁ 서울 user12"), in: changed)
        }
    }
}
