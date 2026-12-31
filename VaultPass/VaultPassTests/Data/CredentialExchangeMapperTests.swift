import AuthenticationServices
import CryptoKit
import XCTest
@testable import VaultPass

final class CredentialExchangeMapperTests: XCTestCase {
    private func field(_ value: String, _ label: String? = nil) -> ASImportableEditableField {
        .init(id: nil, fieldType: .string, value: value, label: label)
    }
    private func item(_ credentials: [ASImportableCredential], urls: [URL] = [URL(string: "https://EXAMPLE.com/login")!]) -> ASImportableItem {
        .init(id: Data([1]), created: .distantPast, lastModified: .distantPast,
              title: "Fixture", scope: .init(urls: urls), credentials: credentials)
    }
    private func account(_ items: [ASImportableItem]) -> ASImportableAccount {
        .init(id: Data([2]), userName: "Fixture", email: "fixture@example.com", collections: [], items: items)
    }

    func testSubtitleAndWebsiteOfACardAreKept() throws {
        var source = item([.creditCard(.init(number: field("4242424242424242"), fullName: nil, cardType: nil, verificationNumber: nil,
                                             pin: nil, expiryDate: nil, validFrom: nil))])
        source.subtitle = "Travel card"
        guard case .card(let card)? = try CredentialExchangeMapper.importAccount(account([source])).drafts.first?.content else {
            return XCTFail("Expected card")
        }
        XCTAssertEqual(card.customFields.first { $0.name == "Subtitle" }?.value, "Travel card")
        XCTAssertEqual(card.customFields.first { $0.name == "Website" }?.value?.lowercased(), "https://example.com/login")
    }

    func testReceivedCustomFieldsKeepSectionAndType() throws {
        func typed(_ type: ASImportableEditableField.FieldType, _ value: String, _ label: String) -> ASImportableEditableField {
            .init(id: nil, fieldType: type, value: value, label: label)
        }
        let source = item([.basicAuthentication(.init(userName: field("alice"), password: field("pw"))),
                           .customFields(.init(id: nil, label: "Work", fields: [typed(.email, "a@example.com", "Mail"), typed(.date, "2030-01-02", "Until"),
                                                                              typed(.date, "someday", "Odd"), typed(.concealedString, "s", "Key")]))])
        guard case .login(let login)? = try CredentialExchangeMapper.importAccount(account([source])).drafts.first?.content else {
            return XCTFail("Expected login")
        }
        let storage = try XCTUnwrap(CustomFieldSections.storageIndex(in: login.customFields))
        let metadata = try CustomFieldSections.decode(try XCTUnwrap(login.customFields[storage].value))
        XCTAssertEqual(metadata.sections.map(\.name), ["Work"])
        XCTAssertEqual(metadata.sections.first?.fields.map(\.kind), [.email, .date, nil, nil])
        XCTAssertEqual(login.customFields.first { $0.name == "Key" }?.type, .hidden)
    }

    /// The same field in two sections, on item kinds that add fields of their own.
    func testIdenticalFieldsStayInTheirOwnSections() throws {
        func group(_ label: String, _ names: [String]) -> ASImportableCredential {
            .customFields(.init(id: nil, label: label, fields: names.map { field("same", $0) }))
        }
        let groups = [group("One", ["PIN", "A"]), group("Two", ["PIN"]), group("Three", ["B", "PIN"])]
        let card = ASImportableCredential.creditCard(.init(number: field("4242424242424242"), fullName: nil, cardType: nil,
            verificationNumber: nil, pin: field("same"), expiryDate: nil, validFrom: nil))
        let name = ASImportableCredential.personName(.init(title: nil, given: field("Ann"), givenInformal: nil, given2: nil,
            surnamePrefix: nil, surname: nil, surname2: nil, credentials: nil, generation: nil))
        for main in [card, name, .note(.init(content: field("n")))] {
            let draft = try XCTUnwrap(try CredentialExchangeMapper.importAccount(account([item([main] + groups, urls: [])])).drafts.first)
            let layout = CustomFieldSections.layout(draft.metadataFields.map(\.customField))
            XCTAssertNil(layout.problem)
            XCTAssertEqual(layout.names, ["One", "Two", "Three"])
            XCTAssertEqual(Array(layout.member.prefix(5)), [0, 0, 1, 2, 2])
            XCTAssertTrue(layout.member.dropFirst(5).allSatisfy { $0 == nil }, "The card's own PIN is in no section")
        }
    }

    func testSubtitleThatRepeatsTheUserNameIsNotAField() throws {
        var source = item([.basicAuthentication(.init(userName: field("alice"), password: field("pw")))])
        source.subtitle = "alice"
        guard case .login(let login)? = try CredentialExchangeMapper.importAccount(account([source])).drafts.first?.content else {
            return XCTFail("Expected login")
        }
        XCTAssertTrue(login.customFields.isEmpty)
        XCTAssertEqual(login.uris.count, 1)
    }

    func testExportSkipsBadFieldsAndNormalizesHost() throws {
        let login = LoginContent(username: "alice", password: "secret",
            uris: [.init(uri: "example.com/login", matchType: nil),
                   .init(uri: "ftp://example.com", matchType: nil)],
            totp: "otpauth://hotp/account?secret=INVALID", notes: nil, customFields: [])
        let source = VaultItem(id: "fixture", name: "Fixture", isFavorite: false, isDeleted: false,
            creationDate: .distantPast, revisionDate: .distantPast, content: .login(login))
        let result = try CredentialExchangeMapper.exportItems([source])
        XCTAssertEqual(result.account.items.count, 1)
        XCTAssertEqual(result.account.items.first?.scope?.urls.map(\.absoluteString), ["https://example.com/login"])
        XCTAssertEqual(result.skippedURLs, 1)
        XCTAssertEqual(result.skippedTOTPs, 1)
        XCTAssertEqual(result.skippedItems, 0)
    }

    func testImportAndExportLoginWithoutCredentialsOrURLs() throws {
        let imported = try CredentialExchangeMapper.importAccount(account([item([
            .basicAuthentication(.init(userName: nil, password: nil))
        ], urls: [])]))
        XCTAssertEqual(imported.drafts.count, 1)
        guard case .login(let login) = imported.drafts.first?.content else { return XCTFail("Expected login") }
        XCTAssertNil(login.username)
        XCTAssertNil(login.password)
        XCTAssertTrue(login.uris.isEmpty)
        let exported = try CredentialExchangeMapper.exportItems(imported.drafts.map(VaultItem.init))
        XCTAssertEqual(try CredentialExchangeMapper.importAccount(exported.account).drafts.count, 1)
    }

    func testLoginPreservesPasswordURLsTOTPAndUnknownFields() throws {
        let source = item([
            .basicAuthentication(.init(userName: field("alice"), password: field("fixture-password"))),
            .totp(.init(secret: Data("12345678901234567890".utf8), period: 30, digits: 6, userName: "alice", algorithm: .sha1)),
            .customFields(.init(fields: [field("answer", "Question")]))
        ])
        let batch = try CredentialExchangeMapper.importAccount(account([source]))
        let draft = try XCTUnwrap(batch.drafts.first)
        guard case .login(let login) = draft.content else { return XCTFail("Expected login") }
        XCTAssertEqual(login.username, "alice")
        XCTAssertEqual(login.password, "fixture-password")
        XCTAssertEqual(login.uris.map(\.uri), ["https://EXAMPLE.com/login"])
        XCTAssertEqual(try TOTPSeedParser.parse(XCTUnwrap(login.totp)).secret, Data("12345678901234567890".utf8))
        XCTAssertEqual(login.customFields.first?.name, "Question")
        XCTAssertEqual(login.customFields.first?.value, "answer")
    }

    func testCardAndNoteAndPasskeyAreNotSilentlyLost() throws {
        let card = item([.creditCard(.init(
            number: field("4111111111111111"), fullName: field("Alice"), cardType: field("Visa"),
            verificationNumber: field("123"), pin: field("4567", "PIN"),
            expiryDate: field("2030-09"), validFrom: nil
        ))])
        let note = item([.note(.init(content: field("Fixture note")))])
        let passkey = item([.passkey(.init(credentialID: Data([1]), relyingPartyIdentifier: "example.com", userName: "alice", userDisplayName: "Alice", userHandle: Data([2]), key: Data([3])))])
        let batch = try CredentialExchangeMapper.importAccount(account([card, note, passkey]))
        XCTAssertEqual(batch.drafts.count, 2)
        XCTAssertEqual(batch.pending.count, 1)
        XCTAssertEqual(batch.pending.first?.reason, PasskeyImportValidator.Failure.unsupportedKey.reason)
        guard case .card(let content) = batch.drafts[0].content else { return XCTFail("Expected card") }
        XCTAssertEqual(content.expYear, "2030")
        XCTAssertEqual(content.expMonth, "09")
        XCTAssertTrue(content.customFields.contains { $0.value == "4567" })
        guard case .secureNote(let content) = batch.drafts[1].content else { return XCTFail("Expected note") }
        XCTAssertEqual(content.notes, "Fixture note")
    }

    func testExportRoundTripsSupportedItems() throws {
        let source = account([item([.basicAuthentication(.init(userName: field("alice"), password: field("secret"))), .note(.init(content: field("notes")))])])
        let imported = try CredentialExchangeMapper.importAccount(source)
        let export = try CredentialExchangeMapper.exportItems(imported.drafts.map(VaultItem.init))
        let roundTrip = try CredentialExchangeMapper.importAccount(export.account)
        XCTAssertEqual(roundTrip.drafts.first?.content, imported.drafts.first?.content)
        XCTAssertEqual(export.skippedAttachments, 0)
    }

    func testExportListsEachFolderWithItsItemsInFolderOrder() throws {
        func note(_ id: String, folder: String?) -> VaultItem {
            VaultItem(id: id, name: id, isFavorite: false, isDeleted: false, creationDate: .distantPast,
                      revisionDate: .distantPast, content: .secureNote(SecureNoteContent(notes: id, customFields: [])),
                      folderId: folder)
        }
        let items = [note("a", folder: "f2"), note("b", folder: "f1"), note("c", folder: nil), note("d", folder: "f2")]
        let folders = [Folder(id: "f1", name: "One"), Folder(id: "f2", name: "Two"), Folder(id: "empty", name: "Empty")]
        let export = try CredentialExchangeMapper.exportItems(items, folders: folders)
        XCTAssertEqual(export.account.collections.map(\.title), ["One", "Two"], "Folders without exported items are left out")
        XCTAssertEqual(export.account.collections.map { $0.items.map { String(decoding: $0.item, as: UTF8.self) } },
                       [["b"], ["a", "d"]])
        XCTAssertEqual(export.account.items.count, 4)
    }

    func testExportReportsAttachmentsAndRoundTripsCardAndNote() throws {
        let card = item([.creditCard(.init(
            number: field("4111111111111111"), fullName: field("Alice"), cardType: nil,
            verificationNumber: field("123"), pin: nil, expiryDate: field("2030-09"), validFrom: nil
        ))])
        let note = item([.note(.init(content: field("Note body")))])
        let drafts = try CredentialExchangeMapper.importAccount(account([card, note])).drafts
        let original = VaultItem(drafts[0])
        let withAttachment = VaultItem(
            id: original.id, name: original.name, isFavorite: false, isDeleted: false,
            creationDate: original.creationDate, revisionDate: original.revisionDate, content: original.content,
            attachments: [.init(id: "attachment", fileName: "fixture.txt", encryptedKey: "", size: 12,
                                sizeName: "12 B", url: nil, isUploadIncomplete: false)]
        )
        let exported = try CredentialExchangeMapper.exportItems([withAttachment, VaultItem(drafts[1])])
        XCTAssertEqual(exported.skippedAttachments, 1)
        let roundTrip = try CredentialExchangeMapper.importAccount(exported.account)
        XCTAssertEqual(roundTrip.drafts.map(\.content), drafts.map(\.content))
    }

    func testUnknownCredentialIsPreservedAsConcealedCustomField() throws {
        let source = item([.generatedPassword(.init(password: "generated-fixture"))])
        let result = try CredentialExchangeMapper.importAccount(account([source]))
        guard case .secureNote(let note) = result.drafts.first?.content else { return XCTFail("Expected note") }
        let field = try XCTUnwrap(note.customFields.first)
        XCTAssertEqual(field.type, .hidden)
        let restored = try JSONDecoder().decode(ASImportableCredential.self, from: Data(XCTUnwrap(field.value).utf8))
        XCTAssertEqual(restored, source.credentials[0])
    }

    private func vaultItem(_ content: ItemContent) -> VaultItem {
        VaultItem(id: UUID().uuidString, name: "Fixture", isFavorite: false, isDeleted: false,
                  creationDate: .distantPast, revisionDate: .distantPast, content: content)
    }

    func testLinkedFieldsAndBooleansPreserveValues() throws {
        let source = vaultItem(.login(.init(username: "alice", password: "secret", uris: [], totp: nil,
            notes: nil, customFields: [
                .init(name: "User", value: nil, type: .linked, linkedId: .loginUsername),
                .init(name: "Password", value: nil, type: .linked, linkedId: .loginPassword),
                .init(name: "Enabled", value: "true", type: .boolean, linkedId: nil)
            ])))
        let exported = try CredentialExchangeMapper.exportItems([source])
        let custom = try XCTUnwrap(exported.account.items[0].credentials.compactMap {
            if case .customFields(let value) = $0 { return value }; return nil
        }.first)
        XCTAssertEqual(custom.fields.map(\.value), ["alice", "secret", "true"])
        XCTAssertEqual(custom.fields[1].fieldType, .concealedString)
        XCTAssertEqual(custom.fields[2].fieldType, .boolean)
        let imported = try CredentialExchangeMapper.importAccount(exported.account)
        guard case .login(let login) = imported.drafts[0].content else { return XCTFail("Expected login") }
        XCTAssertEqual(login.customFields[2].type, .boolean)
    }

    func testCardExpiryNormalizesAndPreservesIncompleteValues() throws {
        for (month, year, expected) in [("9", "30", "2030-09"), ("12", "2031", "2031-12")] {
            let source = vaultItem(.card(.init(cardholderName: nil, brand: nil, number: nil,
                expMonth: month, expYear: year, code: nil, notes: nil, customFields: [])))
            let exported = try CredentialExchangeMapper.exportItems([source])
            guard case .creditCard(let card) = exported.account.items[0].credentials[0] else { return XCTFail("Expected card") }
            XCTAssertEqual(card.expiryDate?.value, expected)
        }
        for raw in ["2030-09", "09/30"] {
            let source = item([.creditCard(.init(number: nil, fullName: nil, cardType: nil,
                verificationNumber: nil, pin: nil, expiryDate: field(raw), validFrom: nil))])
            let batch = try CredentialExchangeMapper.importAccount(account([source]))
            guard case .card(let card) = batch.drafts[0].content else { return XCTFail("Expected card") }
            XCTAssertEqual(card.expMonth, "09")
            XCTAssertEqual(card.expYear, "2030")
        }
        for (month, year) in [(Optional("9"), nil), (nil, Optional("2030")), (Optional("13"), Optional("30"))] {
            let source = vaultItem(.card(.init(cardholderName: nil, brand: nil, number: nil,
                expMonth: month, expYear: year, code: nil, notes: nil, customFields: [])))
            let batch = try CredentialExchangeMapper.importAccount(CredentialExchangeMapper.exportItems([source]).account)
            guard case .card(let card) = batch.drafts[0].content else { return XCTFail("Expected card") }
            XCTAssertEqual(card.customFields.first { $0.name == "Expiry month" }?.value, month)
            XCTAssertEqual(card.customFields.first { $0.name == "Expiry year" }?.value, year)
        }
    }

    func testTOTPIssuerAndAccountSurviveBothDirections() throws {
        let source = vaultItem(.login(.init(username: "different-login", password: nil, uris: [],
            totp: "otpauth://totp/Example%20Co:otp%40example.com?secret=JBSWY3DPEHPK3PXP&issuer=Example%20Co",
            notes: nil, customFields: [])))
        let exported = try CredentialExchangeMapper.exportItems([source])
        func firstTOTP(_ credentials: [ASImportableCredential]) -> ASImportableCredential.TOTP? {
            for case .totp(let value) in credentials { return value }
            return nil
        }
        let totp = try XCTUnwrap(firstTOTP(exported.account.items[0].credentials))
        XCTAssertEqual(totp.userName, "otp@example.com")
        XCTAssertEqual(totp.issuer, "Example Co")
        let imported = try CredentialExchangeMapper.importAccount(exported.account)
        let again = try CredentialExchangeMapper.exportItems(imported.drafts.map(VaultItem.init))
        let roundTripped = try XCTUnwrap(firstTOTP(again.account.items[0].credentials))
        XCTAssertEqual(roundTripped, totp)
        guard case .login(let login) = imported.drafts[0].content else { return XCTFail("Expected login") }
        XCTAssertEqual(URLComponents(string: try XCTUnwrap(login.totp))?.path, "/Example Co:otp@example.com")
    }

    func testDuplicateNormalizationKeepsUsernameCaseAndChecksEveryHost() {
        XCTAssertEqual(CredentialImportIdentity.keys(urls: ["https://WWW.Example.com:443/a"], username: "alice"), CredentialImportIdentity.keys(urls: ["example.com"], username: "alice"))
        XCTAssertNotEqual(CredentialImportIdentity.keys(urls: ["example.com"], username: "Alice"), CredentialImportIdentity.keys(urls: ["example.com"], username: "alice"))
        XCTAssertTrue(CredentialImportIdentity.keys(urls: [], username: "alice").isEmpty)
    }
    func testStationNameAloneDoesNotInventSSID() throws {
        let source = item([.wifi(.init(ssid: nil, networkSecurityType: field("WPA2"), passphrase: field("pw"), hidden: nil)),
                           .customFields(.init(id: nil, label: "Router", fields: [
                            field("Lab", "base station name"), field("", "server / IP address"), field("abc", "AirPort ID")
                           ]))])
        let draft = try XCTUnwrap(CredentialExchangeMapper.importAccount(account([source])).drafts.first)
        let fields = VaultItem(draft).metadataFields
        XCTAssertNil(WiFiNetwork(template: .router, fields: fields))
        XCTAssertNil(ItemTemplate.router.value("ssid", in: fields))
        XCTAssertEqual(ItemTemplate.router.value("baseStation", in: fields), "Lab")
        XCTAssertFalse(fields.contains { $0.name == "server / IP address" })
        let index = try XCTUnwrap(CustomFieldSections.storageIndex(in: fields))
        let layout = try CustomFieldSections.decode(try XCTUnwrap(fields[index].value))
        XCTAssertEqual(layout.sections.first?.name, "Router")
        XCTAssertTrue(layout.sections.first?.fields.contains { $0.name == "AirPort ID" } == true)
    }

    func testNamedGroupSurvivesWhenLabelMatchesField() throws {
        let source = item([.customFields(.init(id: nil, label: "API", fields: [field("value", "API")]))])
        let draft = try XCTUnwrap(CredentialExchangeMapper.importAccount(account([source])).drafts.first)
        let fields = VaultItem(draft).metadataFields
        XCTAssertNotNil(CustomFieldSections.storageIndex(in: fields))
    }

    func testLicenseWithFlattenedLabelsKeepsSectionExtrasAndType() throws {
        let source = item([.customFields(.init(id: nil, label: nil, fields: [
            field("key", "Software License · license key"),
            field("Alice", "Software License · registered name"),
            field("abc", "Support · Agent")
        ]))])
        let batch = try CredentialExchangeMapper.importAccount(account([source]))
        let saved = VaultItem(try XCTUnwrap(batch.drafts.first))
        XCTAssertEqual(saved.template, .softwareLicense)
        XCTAssertEqual(ItemTemplate.softwareLicense.value("licensedTo", in: saved.metadataFields), "Alice")
        XCTAssertTrue(saved.metadataFields.contains { $0.type == .hidden && $0.value == "key" })
        let layout = CustomFieldSections.layout(saved.metadataFields, displayFallback: false)
        let index = try XCTUnwrap(saved.metadataFields.firstIndex { $0.value == "abc" })
        let section = try XCTUnwrap(layout.member[index])
        XCTAssertEqual(layout.names[section], "Support")
    }

    func testMixedKoreanLicenseAndLoginKeepDistinctFields() throws {
        let source = item([.basicAuthentication(.init(userName: field("alice"), password: field(" "))),
                           .customFields(.init(id: nil, label: "소프트웨어 라이선스", fields: [
                              field(" ab ", "라이선스 키"), field("1", "버전")]))])
        let drafts = try CredentialExchangeMapper.importAccount(account([source])).drafts
        XCTAssertEqual(drafts.count, 2)
        guard case .login(let login) = drafts.first?.content else { return XCTFail() }
        XCTAssertNil(login.password)
        XCTAssertFalse(login.customFields.contains { $0.value == " ab " })
        let license = VaultItem(try XCTUnwrap(drafts.last))
        XCTAssertEqual(license.template, .softwareLicense)
        XCTAssertEqual(ItemTemplate.softwareLicense.value("key", in: license.metadataFields), " ab ")
    }

    func testLicenseAndFederatedLoginMapping() throws {
        var provider = item([.basicAuthentication(.init(userName: field("alice"), password: field("pw")))],
                            urls: [URL(string: "https://accounts.google.com")!])
        provider.id = Data([9])
        let source = item([.customFields(.init(id: nil, label: nil, fields: [field("google", "sign in with"), field("  ", "empty")]))])
        let batch = try CredentialExchangeMapper.importAccount(account([source, provider]))
        let draft = try XCTUnwrap(batch.drafts.first)
        guard case .login(let login) = draft.content else { return XCTFail("Expected federated login") }
        XCTAssertFalse(login.customFields.contains { $0.name == "empty" })
        let target = try XCTUnwrap(batch.origins[draft.id]?.signInSourceID)
        XCTAssertEqual(target, batch.origins[batch.drafts[1].id]?.sourceItemID)
        let license = item([.customFields(.init(id: nil, label: nil, fields: [field(" abc ", "license key"), field("1", "version")]))])
        let mapped = VaultItem(try XCTUnwrap(CredentialExchangeMapper.importAccount(account([license])).drafts.first))
        XCTAssertEqual(mapped.template, .softwareLicense)
        XCTAssertEqual(ItemTemplate.softwareLicense.value("key", in: mapped.metadataFields), " abc ")
    }

    func testFlattenedSectionPathsAndAmbiguousSignIn() throws {
        let site = item([.customFields(.init(id: nil, label: nil, fields: [
            field("google", "sign in with · Sign-in provider"), field(" abc ", "API · Token"),
            field("  ", "API · Empty")
        ]))])
        func google(_ id: UInt8) -> ASImportableItem {
            var login = item([.basicAuthentication(.init(userName: field("user\(id)"), password: field("pw")))],
                             urls: [URL(string: "https://accounts.google.com")!])
            login.id = Data([id])
            return login
        }
        let batch = try CredentialExchangeMapper.importAccount(account([site, google(3), google(4)]))
        let draft = try XCTUnwrap(batch.drafts.first)
        guard case .login = draft.content else { return XCTFail("Expected login") }
        XCTAssertNil(batch.origins[draft.id]?.signInSourceID)
        let fields = VaultItem(draft).metadataFields
        let layout = CustomFieldSections.layout(fields, displayFallback: false)
        let index = try XCTUnwrap(fields.firstIndex { $0.value == " abc " })
        XCTAssertEqual(layout.names[try XCTUnwrap(layout.member[index])], "API")
        XCTAssertFalse(fields.contains { $0.name.contains("Empty") })
    }

    func testExplicitNetworkNameWinsOverStationAndBlankValues() throws {
        let fields = [CustomField(name: "SSID", value: " ", type: .text, linkedId: nil),
                      CustomField(name: "Network Name", value: "Guest", type: .text, linkedId: nil)]
        let router = ItemTemplate.router.serialize(["baseStation": "Gateway", "wifiPassword": "pw"], preserving: fields)
        XCTAssertEqual(WiFiNetwork(template: .router, fields: router)?.ssid, "Guest")
    }

    func testWiFiImportsAsEditableTemplateAndExportsNatively() throws {
        let credential: ASImportableCredential = .wifi(.init(ssid: field("Guest"), networkSecurityType: field("WPA2"), passphrase: field("secret"), hidden: field("true")))
        let batch = try CredentialExchangeMapper.importAccount(account([item([credential])]))
        let vaultItem = VaultItem(try XCTUnwrap(batch.drafts.first))
        XCTAssertEqual(vaultItem.template, .router)
        XCTAssertEqual(ItemTemplate.router.value("wifiPassword", in: vaultItem.metadataFields), "secret")
        let exported = try CredentialExchangeMapper.exportItems([vaultItem])
        XCTAssertTrue(exported.account.items[0].credentials.contains { if case .wifi = $0 { return true }; return false })
    }

    func testP256PasskeyImportsWithItsKeyAndExportsBack() throws {
        let key = P256.Signing.PrivateKey()
        let source = item([.passkey(.init(credentialID: Data([9, 9]), relyingPartyIdentifier: "example.com",
            userName: "alice", userDisplayName: "Alice", userHandle: Data([1, 2]), key: key.derRepresentation))], urls: [])
        let batch = try CredentialExchangeMapper.importAccount(account([source]))
        XCTAssertTrue(batch.pending.isEmpty)
        let draft = try XCTUnwrap(batch.drafts.first)
        let imported = try XCTUnwrap(draft.updateContext?.state as? ImportedPasskeys)
        XCTAssertEqual(imported.credentials.first?.credentialId, Data([9, 9]))
        guard case .login(let login) = draft.content else { return XCTFail("Expected login") }
        XCTAssertEqual(login.uris.map(\.uri), ["https://example.com"])
        XCTAssertEqual(login.passkeys.first?.credentialId, Data([9, 9]))

        // The new item's cipher carries the key, encrypted; nothing else is written.
        let keys = CryptoKeys(encryptionKey: Data(repeating: 5, count: 32), macKey: Data(repeating: 6, count: 32))
        let raw = try CipherMapper().toRawCipher(draft, encryptedWith: keys)
        XCTAssertEqual(raw.login?.fido2Credentials?.count, 1)
        let item = try CipherMapper().map(raw: raw, vaultKeys: keys).item
        let material = ExportablePasskey(credentialID: Data([9, 9]), rpId: "example.com", userName: "alice",
                                         userDisplayName: "Alice", userHandle: Data([1, 2]), pkcs8: key.derRepresentation)
        let exported = try CredentialExchangeMapper.exportItems([item], passkeys: [item.id: [material]])
        XCTAssertEqual(exported.skippedPasskeys, 0)
        XCTAssertTrue(exported.account.items[0].credentials.contains {
            if case .passkey(let value) = $0 { return value.key == key.derRepresentation }; return false
        })
        XCTAssertEqual(try CredentialExchangeMapper.exportItems([item]).skippedPasskeys, 1)
    }

    func testIdentityRoundTripsThroughNativeCredentials() throws {
        let identity = IdentityContent(title: "Dr", firstName: "Mary", middleName: "Ann", lastName: "Smith",
            address1: "1 Road", address2: "Flat 2", address3: nil, city: "Town", state: "TS", postalCode: "123",
            country: "NZ", company: "Co", email: "m@example.com", phone: "555", ssn: "999",
            username: "mary", passportNumber: "P123", licenseNumber: "L456", notes: "n",
            customFields: ItemTemplate.passport.serialize(["expiry": "2030-01-02", "nationality": "NZ"]))
        let source = vaultItem(.identity(identity))
        let exported = try CredentialExchangeMapper.exportItems([source])
        let kinds = exported.account.items[0].credentials.map { credential -> String in
            switch credential {
            case .personName: return "name"
            case .address: return "address"
            case .passport: return "passport"
            case .driversLicense: return "license"
            case .identityDocument: return "document"
            case .note: return "note"
            case .customFields: return "fields"
            default: return "other"
            }
        }
        // The US SSN travels as a tagged identity document, never as the passport's national ID.
        XCTAssertEqual(Set(kinds), ["name", "address", "passport", "license", "document", "note", "fields"])
        let imported = try CredentialExchangeMapper.importAccount(exported.account)
        XCTAssertEqual(imported.drafts.count, 1)
        let item = VaultItem(try XCTUnwrap(imported.drafts.first))
        guard case .identity(let back) = item.content else { return XCTFail("Expected identity") }
        XCTAssertEqual([back.title, back.firstName, back.middleName, back.lastName], ["Dr", "Mary", "Ann", "Smith"])
        XCTAssertEqual([back.address1, back.address2, back.city, back.state, back.postalCode, back.country, back.phone],
                       ["1 Road", "Flat 2", "Town", "TS", "123", "NZ", "555"])
        XCTAssertEqual([back.company, back.email, back.username, back.ssn, back.passportNumber, back.licenseNumber],
                       ["Co", "m@example.com", "mary", "999", "P123", "L456"])
        XCTAssertEqual(item.template, .passport)
        XCTAssertEqual(ItemTemplate.passport.value("expiry", in: back.customFields), "2030-01-02")
        XCTAssertEqual(ItemTemplate.passport.value("nationality", in: back.customFields), "NZ")
    }

    func testEd25519SSHKeyRoundTripsThroughPKCS8() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pkcs8 = Data([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20])
            + key.rawRepresentation
        let source = item([.sshKey(.init(keyType: "ssh-ed25519", privateKey: pkcs8, keyComment: "me@host",
                                         creationDate: nil, expiryDate: nil, keyGenerationSource: nil))], urls: [])
        let batch = try CredentialExchangeMapper.importAccount(account([source]))
        guard case .sshKey(let ssh) = batch.drafts.first?.content else { return XCTFail("Expected SSH key") }
        XCTAssertTrue(ssh.privateKey?.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----") == true)
        XCTAssertTrue(ssh.publicKey?.hasPrefix("ssh-ed25519 ") == true)
        XCTAssertTrue(ssh.publicKey?.hasSuffix(" me@host") == true)
        let exported = try CredentialExchangeMapper.exportItems(batch.drafts.map(VaultItem.init))
        guard case .sshKey(let back) = exported.account.items[0].credentials[0] else { return XCTFail("Expected SSH key") }
        XCTAssertEqual(back.privateKey, pkcs8)
        XCTAssertEqual(back.keyComment, "me@host")
        XCTAssertEqual(back.keyType, "ssh-ed25519")

        let p256 = P256.Signing.PrivateKey()
        let converted = try XCTUnwrap(OpenSSHKeyCodec.imported(keyType: "ecdsa-sha2-nistp256", pkcs8: p256.derRepresentation, comment: nil))
        XCTAssertEqual(OpenSSHKeyCodec.exportable(privateKey: converted.privateKey)?.pkcs8, p256.derRepresentation)
        XCTAssertNil(OpenSSHKeyCodec.imported(keyType: "ssh-rsa", pkcs8: Data([1, 2, 3]), comment: nil))
    }

    func testUnsupportedSSHKeyIsKeptAndCounted() throws {
        let source = vaultItem(.sshKey(.init(privateKey: "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----",
            publicKey: "ssh-rsa AAAA", keyFingerprint: "SHA256:x", notes: nil, customFields: [])))
        let exported = try CredentialExchangeMapper.exportItems([source])
        XCTAssertEqual(exported.notExported.values.reduce(0, +), 1)
        let custom = exported.account.items[0].credentials.compactMap { if case .customFields(let v) = $0 { return v }; return nil }
        XCTAssertEqual(custom.first?.fields.first?.fieldType, .concealedString)
    }

    func testAPIKeyTemplateMapsBothWays() throws {
        let fields = ItemTemplate.apiCredential.serialize(["key": "k-123", "username": "svc", "hostname": "api.example",
                                                           "clientID": "client"])
        let source = vaultItem(.secureNote(.init(notes: nil, customFields: fields)))
        let exported = try CredentialExchangeMapper.exportItems([source])
        let apiKey = try XCTUnwrap(exported.account.items[0].credentials.compactMap { if case .apiKey(let v) = $0 { return v }; return nil }.first)
        XCTAssertEqual(apiKey.key?.value, "k-123")
        XCTAssertEqual(apiKey.key?.fieldType, .concealedString)
        let imported = VaultItem(try XCTUnwrap(CredentialExchangeMapper.importAccount(exported.account).drafts.first))
        XCTAssertEqual(imported.template, .apiCredential)
        for key in ["key", "username", "hostname", "clientID"] {
            XCTAssertEqual(ItemTemplate.apiCredential.value(key, in: imported.metadataFields),
                           ItemTemplate.apiCredential.value(key, in: fields), key)
        }
    }

    func testUnusablePasskeyDoesNotStopTheRestOfTheImport() throws {
        let bad = item([.passkey(.init(credentialID: Data(), relyingPartyIdentifier: "example.com", userName: "a",
                                       userDisplayName: "A", userHandle: Data([1]), key: Data([1])))])
        let good = item([.note(.init(content: field("fine")))])
        let batch = try CredentialExchangeMapper.importAccount(account([bad, good]))
        XCTAssertEqual(batch.drafts.count, 1)
        XCTAssertEqual(batch.pending.count, 1)
    }

    // MARK: - Identity documents

    private func identity(_ fields: [CustomField], licence: String? = nil, ssn: String? = nil) -> VaultItem {
        vaultItem(.identity(IdentityContent(title: nil, firstName: "Hana", middleName: nil, lastName: "Kim",
            address1: nil, address2: nil, address3: nil, city: nil, state: nil, postalCode: nil, country: nil,
            company: nil, email: nil, phone: nil, ssn: ssn, username: nil, passportNumber: nil, licenseNumber: licence,
            notes: nil, customFields: fields)))
    }

    private func roundTrip(_ item: VaultItem) throws -> (credentials: [ASImportableCredential], back: VaultItem) {
        let exported = try CredentialExchangeMapper.exportItems([item])
        let imported = try CredentialExchangeMapper.importAccount(exported.account)
        return (exported.account.items[0].credentials, VaultItem(try XCTUnwrap(imported.drafts.first)))
    }

    func testIDCardTemplatesTravelAsIdentityDocumentsWithTheirNationalNumber() throws {
        for (template, key) in [(ItemTemplate.idCard, "number"), (.jpMyNumberCard, "individualNumber"),
                                (.jpResidenceCard, "cardNumber"), (.krResidentRegistrationCard, "residentNumber")] {
            let source = identity(template.serialize([key: "900101-1234567", "issuedOn": "2020-02-03"]))
            let (credentials, back) = try roundTrip(source)
            let document = credentials.compactMap { credential -> ASImportableCredential.IdentityDocument? in
                if case .identityDocument(let value) = credential { return value }; return nil
            }.first
            XCTAssertEqual(document?.identificationNumber?.value, "900101-1234567", "\(template)")
            XCTAssertEqual(document?.identificationNumber?.fieldType, .concealedString, "\(template)")
            if template.fields.contains(where: { $0.key == "issuedOn" }) {
                XCTAssertEqual(document?.issueDate?.value, "2020-02-03", "\(template)")
            }
            XCTAssertEqual(back.template, template, "\(template)")
            guard case .identity(let content) = back.content else { return XCTFail("Expected identity") }
            XCTAssertEqual(template.value(key, in: content.customFields), "900101-1234567", "\(template)")
            XCTAssertNil(content.ssn, "A national number must never land in ssn")
        }
    }

    func testLicenceTemplatesTravelAsDriversLicences() throws {
        for template in [ItemTemplate.driversLicense, .jpDriversLicense, .krDriversLicense] {
            let source = identity(template.serialize(["classes": "B", "expiry": "2031-04-05"]), licence: "DL-1")
            let (credentials, back) = try roundTrip(source)
            let licence = credentials.compactMap { credential -> ASImportableCredential.DriversLicense? in
                if case .driversLicense(let value) = credential { return value }; return nil
            }.first
            XCTAssertEqual(licence?.licenseNumber?.value, "DL-1")
            XCTAssertEqual(licence?.licenseClass?.value, "B")
            XCTAssertEqual(licence?.expiryDate?.value, "2031-04-05")
            XCTAssertEqual(back.template, template, "\(template)")
            guard case .identity(let content) = back.content else { return XCTFail("Expected identity") }
            XCTAssertEqual(content.licenseNumber, "DL-1")
            XCTAssertEqual(template.value("classes", in: content.customFields), "B")
        }
    }

    func testPassportNationalNumberUsesThePassportFieldAndSSNStaysSSN() throws {
        let source = identity(ItemTemplate.passport.serialize(["personalNumber": "P-NAT-1"]), ssn: "123-45-6789")
        let (credentials, back) = try roundTrip(source)
        let passport = credentials.compactMap { credential -> ASImportableCredential.Passport? in
            if case .passport(let value) = credential { return value }; return nil
        }.first
        XCTAssertEqual(passport?.nationalIdentificationNumber?.value, "P-NAT-1")
        guard case .identity(let content) = back.content else { return XCTFail("Expected identity") }
        XCTAssertEqual(content.ssn, "123-45-6789")
        XCTAssertEqual(ItemTemplate.passport.value("personalNumber", in: content.customFields), "P-NAT-1")
    }

    func testForeignIdentityDocumentBecomesAnIDCard() throws {
        let document = ASImportableCredential.IdentityDocument(issuingCountry: field("KR"), documentNumber: field("D-7"),
            identificationNumber: .init(id: nil, fieldType: .concealedString, value: "NAT-9"), nationality: field("KR"),
            fullName: field("Hana Kim"), birthDate: nil, birthPlace: nil, sex: nil, issueDate: nil, expiryDate: nil,
            issuingAuthority: nil)
        let batch = try CredentialExchangeMapper.importAccount(account([item([.identityDocument(document)], urls: [])]))
        let back = VaultItem(try XCTUnwrap(batch.drafts.first))
        XCTAssertEqual(back.template, .idCard)
        guard case .identity(let content) = back.content else { return XCTFail("Expected identity") }
        XCTAssertNil(content.ssn)
        XCTAssertEqual(ItemTemplate.idCard.value("number", in: content.customFields), "NAT-9")
        XCTAssertEqual(ItemTemplate.idCard.value("issuingCountry", in: content.customFields), "KR")
        XCTAssertEqual(content.customFields.first { $0.name == "Document number" }?.value, "D-7")
        XCTAssertEqual([content.firstName, content.lastName], ["Hana", "Kim"])
    }

    // MARK: - Source neutral receiving

    @available(macOS 26.1, *)
    func testReceivedDataNamesTheSenderAndKeysItemsBySource() throws {
        let key = P256.Signing.PrivateKey()
        let passkey = ASImportableCredential.passkey(.init(credentialID: Data(repeating: 7, count: 16),
            relyingPartyIdentifier: "example.com", userName: "a", userDisplayName: "A", userHandle: Data([1]),
            key: key.derRepresentation))
        let first = ASImportableItem(id: Data([1]), title: "One", credentials: [passkey])
        let repeated = ASImportableItem(id: Data([2]), title: "Two", credentials: [passkey])
        let collection = ASImportableCollection(id: Data([9]), created: nil, lastModified: nil, title: "Work",
            items: [.init(item: Data([1]))],
            subcollections: [.init(id: Data([8]), created: nil, lastModified: nil, title: "Servers", items: [.init(item: Data([2]))])])
        let data = ASExportedCredentialData(accounts: [.init(id: Data([3]), userName: "", email: "", collections: [collection],
                                                              items: [first, repeated])],
                                            formatVersion: .v1, exporterRelyingPartyIdentifier: "com.example.vault",
                                            exporterDisplayName: "Example Vault", timestamp: Date())
        let batch = try CredentialExchangeServiceImpl.prepare(data)
        XCTAssertEqual(batch.source.displayName, "Example Vault")
        XCTAssertEqual(batch.drafts.count, 2)
        let origins = batch.drafts.compactMap { batch.origins[$0.id] }
        XCTAssertEqual(origins.map(\.folderPath), ["Work", "Work/Servers"])
        XCTAssertEqual(Set(origins.compactMap(\.sourceKey)).count, 2)
        // The same credential ID twice in one transfer is imported once.
        XCTAssertEqual(origins.map(\.passkeyCount), [1, 0])
        XCTAssertTrue(batch.pending.contains { $0.reason.contains("repeated in this transfer") })
        // A second transfer of the same item gives the same key.
        XCTAssertEqual(try CredentialExchangeServiceImpl.prepare(data).origins.values.compactMap(\.sourceKey).sorted(),
                       origins.compactMap(\.sourceKey).sorted())
    }

    func testInvalidTOTPsAreReportedAndAdditionalTOTPsKeepOneTimePasswordKind() throws {
        let secret = Data("12345678901234567890".utf8)
        let badEmpty = ASImportableCredential.totp(.init(secret: Data(), period: 30, digits: 6, userName: "a", algorithm: .sha1))
        let badDigits = ASImportableCredential.totp(.init(secret: secret, period: 30, digits: 5, userName: "a", algorithm: .sha1))
        let badPeriod = ASImportableCredential.totp(.init(secret: secret, period: 0, digits: 6, userName: "a", algorithm: .sha1))
        let good1 = ASImportableCredential.totp(.init(secret: secret, period: 30, digits: 6, userName: "otp1", algorithm: .sha1))
        let good2 = ASImportableCredential.totp(.init(secret: Data("ABCDEFGHIJKLMNOPQRST".utf8), period: 30, digits: 6, userName: "otp2", algorithm: .sha1))
        let source = item([badEmpty, badDigits, badPeriod, good1, good2], urls: [URL(string: "https://example.com")!])
        let batch = try CredentialExchangeMapper.importAccount(account([source]))
        XCTAssertEqual(batch.pending.count, 3)
        let draft = try XCTUnwrap(batch.drafts.first)
        guard case .login(let login) = draft.content else { return XCTFail("Expected login") }
        XCTAssertNotNil(login.totp)
        XCTAssertEqual(try TOTPSeedParser.parse(XCTUnwrap(login.totp)).secret, secret)
        XCTAssertEqual(login.customFields.filter { $0.name == "Additional TOTP" }.count, 1)
        let storedFields = draft.metadataFields.map(\.customField)
        let storage = try XCTUnwrap(CustomFieldSections.storageIndex(in: storedFields))
        let metadata = try CustomFieldSections.decode(try XCTUnwrap(storedFields[storage].value))
        let otpKind = metadata.ungrouped.first { $0.name == "Additional TOTP" }?.kind
            ?? metadata.sections.flatMap(\.fields).first { $0.name == "Additional TOTP" }?.kind
        XCTAssertEqual(otpKind, .oneTimePassword)
    }

    func testBasicAuthFallsBackToPasskeyURIAndUsernameAndMultiDraftsHaveDistinctSourceKeys() throws {
        let key = P256.Signing.PrivateKey()
        let passkey = ASImportableCredential.passkey(.init(credentialID: Data([1, 2, 3, 4]),
            relyingPartyIdentifier: "passkey.example", userName: "pkuser", userDisplayName: "PK",
            userHandle: Data([9]), key: key.derRepresentation))
        let totp = ASImportableCredential.totp(.init(secret: Data("12345678901234567890".utf8),
            period: 30, digits: 6, userName: "totpuser", algorithm: .sha1))
        let card = ASImportableCredential.creditCard(.init(number: field("4242424242424242"), fullName: nil,
            cardType: nil, verificationNumber: nil, pin: nil, expiryDate: nil, validFrom: nil))
        let multiLogin = item([
            .basicAuthentication(.init(userName: nil, password: field("pw1"))),
            .basicAuthentication(.init(userName: field("second"), password: field("pw2"))),
            totp, passkey, card
        ], urls: [])
        let batch = try CredentialExchangeMapper.importAccount(account([multiLogin]), exporter: "com.apple.Passwords")
        XCTAssertEqual(batch.drafts.count, 3)
        let keys = batch.drafts.compactMap { batch.origins[$0.id]?.sourceKey }
        XCTAssertEqual(Set(keys).count, 3, "Multi-draft items must not collide on sourceKey")
        guard case .login(let first) = batch.drafts[0].content,
              case .login(let second) = batch.drafts[1].content else { return XCTFail("Expected two logins") }
        XCTAssertEqual(first.username, "totpuser")
        XCTAssertEqual(first.uris.map(\.uri), ["https://passkey.example"])
        XCTAssertNotNil(first.totp)
        XCTAssertNil(second.totp, "TOTP must not duplicate onto secondary logins")
        XCTAssertEqual(second.username, "second")

        // Reordering sibling logins preserves each login's sourceKey; ambiguous siblings disable linking.
        let ordered = item([
            .basicAuthentication(.init(userName: field("alice"), password: field("pw1"))),
            .basicAuthentication(.init(userName: field("bob"), password: field("pw2"))),
            card
        ], urls: [URL(string: "https://example.com")!])
        let reordered = item([
            .basicAuthentication(.init(userName: field("bob"), password: field("pw2"))),
            .basicAuthentication(.init(userName: field("alice"), password: field("pw1"))),
            card
        ], urls: [URL(string: "https://example.com")!])
        let orderedBatch = try CredentialExchangeMapper.importAccount(account([ordered]), exporter: "com.apple.Passwords")
        let reorderedBatch = try CredentialExchangeMapper.importAccount(account([reordered]), exporter: "com.apple.Passwords")
        XCTAssertNotNil(orderedBatch.origins[orderedBatch.drafts[0].id]?.sourceKey)
        XCTAssertEqual(reorderedBatch.origins[reorderedBatch.drafts[0].id]?.sourceKey,
                       orderedBatch.origins[orderedBatch.drafts[1].id]?.sourceKey)
        XCTAssertEqual(reorderedBatch.origins[reorderedBatch.drafts[1].id]?.sourceKey,
                       orderedBatch.origins[orderedBatch.drafts[0].id]?.sourceKey)
        XCTAssertEqual(reorderedBatch.origins[reorderedBatch.drafts[2].id]?.sourceKey,
                       orderedBatch.origins[orderedBatch.drafts[2].id]?.sourceKey)

        let ambiguous = item([
            .basicAuthentication(.init(userName: field("same"), password: field("pw1"))),
            .basicAuthentication(.init(userName: field("same"), password: field("pw2")))
        ], urls: [URL(string: "https://example.com")!])
        let ambiguousBatch = try CredentialExchangeMapper.importAccount(account([ambiguous]), exporter: "com.apple.Passwords")
        XCTAssertNil(ambiguousBatch.origins[ambiguousBatch.drafts[0].id]?.sourceKey)
        XCTAssertNil(ambiguousBatch.origins[ambiguousBatch.drafts[1].id]?.sourceKey)

        // Deleting a sibling keeps the remaining draft linked via fallback split key,
        // while single-draft items keep the item-ID base key across username/URL edits.
        let multi = item([
            .basicAuthentication(.init(userName: field("alice"), password: field("pw1"))),
            .basicAuthentication(.init(userName: field("bob"), password: field("pw2")))
        ], urls: [URL(string: "https://example.com")!])
        let single = item([
            .basicAuthentication(.init(userName: field("bob"), password: field("pw2")))
        ], urls: [URL(string: "https://example.com")!])
        let singleEdited = item([
            .basicAuthentication(.init(userName: field("bob-new"), password: field("pw2")))
        ], urls: [URL(string: "https://example.com")!])
        let multiBatch = try CredentialExchangeMapper.importAccount(account([multi]), exporter: "com.apple.Passwords")
        let singleBatch = try CredentialExchangeMapper.importAccount(account([single]), exporter: "com.apple.Passwords")
        let singleEditedBatch = try CredentialExchangeMapper.importAccount(account([singleEdited]), exporter: "com.apple.Passwords")
        let bobMultiKey = multiBatch.origins[multiBatch.drafts[1].id]?.sourceKey
        let bobSingleOrigin = try XCTUnwrap(singleBatch.origins[singleBatch.drafts[0].id])
        let bobEditedOrigin = try XCTUnwrap(singleEditedBatch.origins[singleEditedBatch.drafts[0].id])
        XCTAssertEqual(bobSingleOrigin.legacySourceKey, bobMultiKey)
        XCTAssertEqual(bobSingleOrigin.sourceKey, bobEditedOrigin.sourceKey, "Single-draft key stays stable across username edits")
        XCTAssertEqual(multiBatch.origins[multiBatch.drafts[0].id]?.legacySourceKey, bobSingleOrigin.sourceKey)
    }
}
