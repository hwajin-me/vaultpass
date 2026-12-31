import CryptoKit
import XCTest
@testable import VaultPass

/// Synthetic 1Password exports only. Files are written to a per-test temporary directory.
@MainActor
final class OnePasswordImportTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vaultpass-1pux-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testUnusualExpiryLongAddressAndCheckboxAreKept() throws {
        XCTAssertEqual(OnePasswordExportMapper.monthYear("12/2027")?.year, "2027")
        XCTAssertEqual(OnePasswordExportMapper.monthYear("2027-1")?.month, "01")
        XCTAssertEqual(OnePasswordExportMapper.monthYear("202701")?.month, "01")
        XCTAssertNil(OnePasswordExportMapper.monthYear("13/2027"))
        XCTAssertNil(OnePasswordExportMapper.monthYear("soon"))
        let result = try batch([
            item("002", "Card", details: ["sections": [["fields": [field("expiry", "Expires", ["string": "end of 2027"])]]]]),
            item("001", "Login", details: ["loginFields": [
                ["name": "remember", "value": "false", "type": "C"], ["name": "stay", "value": "✓", "fieldType": "C"]]])
        ])
        guard case .card(let card)? = content(result, "Card")?.0.content else { return XCTFail("Expected card") }
        XCTAssertNil(card.expMonth)
        XCTAssertEqual(card.customFields.first { $0.name == "Expires" }?.value, "end of 2027")
        let login = try XCTUnwrap(content(result, "Login")?.0)
        XCTAssertEqual(fields(login).map(\.value), ["false", "true"])
        XCTAssertEqual(Set(fields(login).map(\.type)), [.boolean])
    }

    private func kinds(_ item: VaultItem) throws -> [String: CustomFieldKind] {
        let all = fields(item), storage = try XCTUnwrap(CustomFieldSections.storageIndex(in: all))
        let metadata = try CustomFieldSections.decode(try XCTUnwrap(all[storage].value))
        return Dictionary((metadata.ungrouped + metadata.sections.flatMap(\.fields)).compactMap { field in field.kind.map { (field.name, $0) } },
                          uniquingKeysWith: { first, _ in first })
    }

    func testEveryFieldTypeKeepsItsValueAndKind() throws {
        let result = try batch([item("003", "All", details: ["sections": [["title": "S", "fields": [
            field("1", "Text", ["string": "a"]), field("2", "Long", ["string": "a\nb"]), field("3", "Secret", ["concealed": "s"]),
            field("cardpin", "Pin", ["concealed": "1234"]), field("4", "Card", ["creditCardNumber": "4111111111111111"]),
            field("5", "Card type", ["creditCardType": "mc"]), field("6", "Gender", ["gender": "female"]),
            field("7", "Month", ["monthYear": 203012]), field("8", "Site", ["url": "https://a.example"]),
            field("9", "Code", ["totp": "JBSWY3DPEHPK3PXP"]), field("10", "Home", ["address": ["street": "1 Road", "city": "Seoul", "country": "kr"]]),
            field("11", "Flag", ["toggle": true]), field("12", "Future", ["newKind": ["secret": "kept"]]), field("13", "Menu", ["menu": "x"])
        ]]]])])
        let item = try XCTUnwrap(content(result, "All")?.0)
        let values = Dictionary(fields(item).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(values["Card type"]?.value, "Mastercard")
        XCTAssertEqual(values["Gender"]?.value, "Female")
        XCTAssertEqual(values["Flag"]?.type, .boolean)
        XCTAssertEqual(values["Future"]?.value, "{\"secret\":\"kept\"}")
        XCTAssertEqual(values["Future"]?.type, .hidden)
        XCTAssertEqual(values["Home"]?.value?.contains("KR"), true)
        XCTAssertEqual(try kinds(item), ["Long": .multiline, "Secret": .password, "Pin": .pin, "Card": .creditCard, "Card type": .choice,
            "Gender": .choice, "Month": .monthYear, "Site": .url, "Code": .oneTimePassword, "Home": .address, "Flag": .toggle])
        let layout = CustomFieldSectionDraft(item.metadataFields.map { DraftCustomField($0) })
        XCTAssertTrue(layout.entries.first { $0.field.name == "Card type" }?.field.choices.contains("Visa") == true)
    }

    func testValuesOfAnUnexpectedShapeAreKept() throws {
        let result = try batch([item("003", "Odd", details: ["sections": [["fields": [
            field("1", "Date", ["date": "2027-01-01"]), field("2", "Month", ["monthYear": "2027-01"]), field("3", "Bad month", ["monthYear": 202_713]),
            field("4", "Huge", ["monthYear": 1e20]), field("5", "Far", ["date": 1e300]), field("6", "Secret", ["concealed": ["value": "x"]]),
            field("7", "No mail", ["email": ["email_address": "", "provider": NSNull()]]), field("8", "No address", ["address": ["street": ""]]),
            field("9", "No month", ["monthYear": 0]),
            field("10", "BC", ["date": -70_000_000_000]), field("11", "Part", ["monthYear": 202_501.5]), field("12", "Key", ["passkey": "text"])
        ]]]])])
        let item = try XCTUnwrap(content(result, "Odd")?.0)
        let values = Dictionary(fields(item).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(values["Date"]?.value, "2027-01-01")
        XCTAssertEqual(values["Bad month"]?.value, "202713")
        XCTAssertNotNil(values["Huge"])
        XCTAssertNotNil(values["Far"])
        XCTAssertEqual(values["BC"]?.value, "-70000000000")
        XCTAssertEqual(values["Part"]?.value, "202501.5")
        XCTAssertEqual(values["Key"]?.type, .hidden)
        XCTAssertEqual(OnePasswordExportMapper.templateValue("type", "other", of: .passport), "other")
        XCTAssertEqual(OnePasswordExportMapper.templateValue("type", "other", of: .apiCredential), "Other")
        XCTAssertEqual(values["Secret"]?.type, .hidden)
        XCTAssertEqual(try kinds(item), ["Date": .date, "Month": .monthYear])
        XCTAssertTrue(["No mail", "No address", "No month"].allSatisfy { values[$0] == nil })
    }

    func testBuiltInCodesBecomeNamesAndWebsitesAreKept() throws {
        let result = try batch([
            item("109", "Wi-Fi", details: ["sections": [["fields": [field("wireless_security", "Security", ["menu": "wpa2p"])]]]],
                 overview: ["urls": [["label": "Admin", "url": "http://192.168.0.1"]]]),
            item("101", "Bank", details: ["sections": [["fields": [field("accountType", "Type", ["menu": "savings"])]]]]),
            item("104", "Fishing", details: ["sections": [["fields": [field("name", "Full name", ["string": "Alice Example"]),
                field("expires", "Expires", ["date": 1_893_456_000]), field("country", "Country", ["string": "nz"]),
                field("game", "Approved wildlife", ["string": "Trout"])]]]]),
            item("002", "Card", details: ["sections": [["fields": [field("validFrom", "valid from", ["monthYear": 202501]),
                field("pin", "PIN", ["concealed": "9999"])]]]], overview: ["url": "https://bank.example"]),
            item("004", "Me", details: ["sections": [["fields": [field("reminderq", "reminder question", ["string": "Pet?"]),
                field("remindera", "reminder answer", ["string": "Rex"]), field("birthdate", "birth date", ["date": 0])]]]])
        ])
        let wifi = try XCTUnwrap(content(result, "Wi-Fi")?.0)
        XCTAssertEqual(ItemTemplate.router.value("security", in: fields(wifi)), "WPA2")
        XCTAssertEqual(fields(wifi).first { $0.name == "Admin" }?.value, "http://192.168.0.1")
        XCTAssertEqual(OnePasswordExportMapper.templateValue("security", "wpa2e"), "WPA2 Enterprise")
        XCTAssertEqual(ItemTemplate.bankAccount.value("accountType", in: fields(try XCTUnwrap(content(result, "Bank")?.0))), "Savings")
        let fishing = try XCTUnwrap(content(result, "Fishing")?.0)
        XCTAssertEqual(fishing.template, .idCard)
        XCTAssertEqual(ItemTemplate.idCard.value("expiry", in: fields(fishing)), "2030-01-01")
        XCTAssertEqual(ItemTemplate.idCard.value("issuingCountry", in: fields(fishing)), "NZ")
        XCTAssertEqual(fields(fishing).first { $0.name == "Approved wildlife" }?.value, "Trout")
        let card = try XCTUnwrap(content(result, "Card")?.0)
        XCTAssertEqual(try kinds(card), ["valid from": .monthYear, "PIN": .pin, "Website": .url])
        let me = try XCTUnwrap(content(result, "Me")?.0)
        XCTAssertEqual(try kinds(me), ["reminder question": .securityQuestion, "birth date": .date])
        XCTAssertEqual(fields(me).first { $0.name == "reminder question" }?.value, "Pet?\nRex")
        XCTAssertFalse(fields(me).contains { $0.name == "reminder answer" })
    }

    func testArchivePathsAndNestedFileReferences() throws {
        let data = try ZipFixture.onePux(export([
            item("003", "Files", details: ["notesPlain": "x", "sections": [["fields": [
                field("f", "Config", ["file": ["documentAttributes": ["documentId": "DOC", "fileName": "a.ovpn"]]])
            ]]]], overview: ["icons": ["detail": "files/icon.png"]])
        ]), files: ["icon.png": Data([1]), "DOC__a.ovpn": Data([2])])
        let result = try OnePasswordImportUseCaseImpl.read(try write(data), limits: .init())
        let origin = try XCTUnwrap(content(result, "Files")?.1)
        XCTAssertEqual(try origin.icon?.load(), Data([1]))
        XCTAssertEqual(try origin.attachments.first?.load(), Data([2]))
        XCTAssertEqual(result.attachmentsNotImported, 0)
    }

    func testReferencedFilesDoNotGuessBetweenDuplicateIdentifiers() throws {
        let data = try ZipFixture.onePux(export([
            item("003", "Files", details: ["notesPlain": "x", "sections": [["fields": [
                field("f", "Config", ["file": ["documentId": "DOC", "fileName": "a.ovpn"]]),
                field("g", "Other", ["file": ["documentId": "DOC", "fileName": "b.ovpn"]]),
                field("h", "Blank", ["concealed": "  "])
            ]]]])
        ]), files: ["DOC__a.ovpn": Data([1]), "DOC__b.ovpn": Data([2])])
        let result = try OnePasswordImportUseCaseImpl.read(try write(data), limits: .init())
        let origin = try XCTUnwrap(content(result, "Files")?.1)
        XCTAssertEqual(try origin.attachments.map { try $0.load() }, [Data([1]), Data([2])])
        XCTAssertFalse(VaultItem(result.drafts[0]).metadataFields.contains { $0.name == "Blank" })
    }

    func testCustomIconComesWithItsItem() throws {
        let data = try ZipFixture.onePux(export([
            item("003", "Note", details: ["notesPlain": "x"], overview: ["icons": ["detail": ["fileId": "ICON1"]]]),
            item("003", "Plain", details: ["notesPlain": "y"], overview: ["icons": ["detail": "unknown"]])
        ]), files: ["ICON1__icon.png": Data("picture".utf8)])
        let result = try OnePasswordImportUseCaseImpl.read(try write(data), limits: .init())
        XCTAssertEqual(try content(result, "Note")?.1.icon?.load(), Data("picture".utf8))
        XCTAssertNil(content(result, "Plain")?.1.icon)
        XCTAssertEqual(result.attachmentsNotImported, 0)
    }

    func testImportedSectionsPreserveOrderDuplicateNamesAndKinds() throws {
        let result = try batch([item("003", "Sections", details: [
            "loginFields": [["name": "Same", "value": "outside", "fieldType": "T"]],
            "sections": [
                ["title": "Personal", "fields": [field("a", "Same", ["concealed": "first"])]],
                ["title": "", "fields": [field("b", "Same", ["string": "ungrouped"])]],
                ["title": "Work", "fields": [field("c", "Same", ["string": "second"])]],
                ["title": "Personal", "fields": [field("d", "Other", ["string": "third"])]]
            ]])])
        let (item, _) = try XCTUnwrap(content(result, "Sections"))
        guard case .secureNote(let note) = item.content else { return XCTFail("Expected note") }
        let fields = note.customFields
        XCTAssertEqual(fields.prefix(5).map(\.value), ["outside", "first", "ungrouped", "second", "third"])
        XCTAssertEqual(fields.prefix(5).map(\.type), [.text, .hidden, .text, .text, .text])
        let layout = CustomFieldSections.layout(fields)
        XCTAssertNil(layout.problem)
        XCTAssertEqual(layout.names, ["Personal", "Work", "Personal"])
        XCTAssertEqual(Array(layout.member.prefix(5)), [nil, 0, nil, 1, 2])
        let storage = try XCTUnwrap(CustomFieldSections.storageIndex(in: fields))
        let metadata = try CustomFieldSections.decode(try XCTUnwrap(fields[storage].value))
        XCTAssertEqual(metadata.sections[0].fields.first?.occurrence, 1)
        XCTAssertEqual(metadata.sections[1].fields.first?.occurrence, 3)
        XCTAssertEqual(fields[storage].type, .text)
    }

    /// 1Password's field types become VaultPass kinds, inside a section or not; a value the
    /// kind would reject stays plain text.
    func testImportedFieldTypesKeepTheirKinds() throws {
        let result = try batch([item("003", "Kinds", details: ["sections": [
            ["title": "", "fields": [field("p", "Phone", ["phone": "+1 415 555 0100"]),
                                     field("e", "Mail", ["email": ["email_address": "a@example.com"]]),
                                     field("x", "Odd phone", ["phone": "call me"])]],
            ["title": "Card", "fields": [field("d", "Issued", ["date": 1_700_000_000]),
                                         field("m", "Type", ["menu": "Visa"])]]
        ]])])
        let (item, _) = try XCTUnwrap(content(result, "Kinds"))
        guard case .secureNote(let note) = item.content else { return XCTFail("Expected note") }
        let storage = try XCTUnwrap(CustomFieldSections.storageIndex(in: note.customFields))
        let metadata = try CustomFieldSections.decode(try XCTUnwrap(note.customFields[storage].value))
        XCTAssertEqual(metadata.ungrouped.map(\.name), ["Phone", "Mail"], "the odd phone stays plain text")
        XCTAssertEqual(metadata.ungrouped.map(\.kind), [.phone, .email])
        XCTAssertEqual(metadata.sections.first?.fields.map(\.kind), [.date, nil], "a menu stays text")
    }

    func testOversizedSectionMetadataFallsBackToOrdinaryFields() throws {
        let longName = String(repeating: "x", count: CustomFieldSections.maximumBytes)
        let result = try batch([item("003", "Large", details: ["sections": [
            ["title": "Section", "fields": [field("a", longName, ["string": "retained"])]]
        ]])])
        let (item, _) = try XCTUnwrap(content(result, "Large"))
        guard case .secureNote(let note) = item.content else { return XCTFail("Expected note") }
        XCTAssertNil(CustomFieldSections.storageIndex(in: note.customFields))
        XCTAssertEqual(note.customFields.map(\.name), [longName])
        XCTAssertEqual(note.customFields.first?.value, "retained")
    }

    func testNoTitledSectionsWritesNoMetadata() throws {
        for details: [String: Any] in [
            ["loginFields": [["name": "Extra", "value": "value", "fieldType": "T"]]],
            ["sections": [["fields": [field("a", "Extra", ["string": "value"])]]]]
        ] {
            let result = try batch([item("003", "Plain", details: details)])
            let (item, _) = try XCTUnwrap(content(result, "Plain"))
            guard case .secureNote(let note) = item.content else { return XCTFail("Expected note") }
            XCTAssertNil(CustomFieldSections.storageIndex(in: note.customFields))
            XCTAssertEqual(note.customFields.count, 1)
        }
    }

    // MARK: Fixture

    private func field(_ id: String, _ title: String, _ value: [String: Any]) -> [String: Any] {
        ["id": id, "title": title, "value": value]
    }

    private func item(_ category: String, _ title: String, details: [String: Any] = [:], overview: [String: Any] = [:],
                      state: String = "active", favorite: Bool = false, uuid: String = UUID().uuidString) -> [String: Any] {
        var view = overview
        view["title"] = title
        return ["uuid": uuid, "favIndex": favorite ? 1 : 0, "createdAt": 1_600_000_000, "updatedAt": 1_700_000_000,
                "state": state, "categoryUuid": category, "details": details, "overview": view]
    }

    private func export(_ items: [[String: Any]], vault: String = "Personal") -> [String: Any] {
        ["accounts": [["attrs": ["uuid": "ACCOUNT", "name": "Fixture"],
                       "vaults": [["attrs": ["uuid": "VAULT", "name": vault], "items": items]]]]]
    }

    private func batch(_ items: [[String: Any]]) throws -> CredentialImportBatch {
        try OnePasswordExportMapper.batch(exportData: JSONSerialization.data(withJSONObject: export(items)))
    }

    private func content(_ batch: CredentialImportBatch, _ name: String) -> (VaultItem, CredentialImportOrigin)? {
        guard let draft = batch.drafts.first(where: { $0.name == name }) else { return nil }
        return (VaultItem(draft), batch.origins[draft.id] ?? CredentialImportOrigin())
    }

    private func fields(_ item: VaultItem) -> [CustomField] {
        switch item.content {
        case .login(let c): c.customFields
        case .card(let c): c.customFields
        case .identity(let c): c.customFields
        case .secureNote(let c): c.customFields
        case .sshKey(let c): c.customFields
        }
    }

    // MARK: Mapping

    func testSecondCodeRetainsLabelSectionAndCaseSensitivePaths() throws {
        let record = item("001", "Login", details: ["sections": [["title": "Keys", "fields": [
            field("first", "Primary", ["totp": "JBSWY3DPEHPK3PXP"]),
            field("second", "Backup", ["totp": "JBSWY3DPEHPK3PXQ"])]]]],
            overview: ["urls": [["url": "https://a.example/Case"], ["url": "https://a.example/case"]]])
        let value = try XCTUnwrap(content(try batch([record]), "Login")?.0)
        guard case .login(let login) = value.content else { return XCTFail() }
        XCTAssertEqual(login.uris.count, 2)
        let layout = CustomFieldSectionDraft(DraftVaultItem(value).metadataFields)
        let backup = try XCTUnwrap(layout.entries.first { $0.field.name == "Backup" })
        XCTAssertEqual(backup.field.type, .hidden)
        XCTAssertEqual(backup.field.kind, .oneTimePassword)
        XCTAssertEqual(backup.section.map { layout.sections[$0] }, "Keys")
    }

    func testLoginKeepsEverythingThatHasAHome() throws {
        let login = item("001", "Mail", details: [
            "loginFields": [["value": "alice", "name": "username", "designation": "username", "fieldType": "T"],
                            ["value": "s3cret", "name": "password", "designation": "password", "fieldType": "P"],
                            ["value": "", "name": "submit", "fieldType": "B"]],
            "notesPlain": "Synthetic note",
            "sections": [["title": "Security", "fields": [
                field("otp", "One-time password", ["totp": "otpauth://totp/Mail:alice?secret=JBSWY3DPEHPK3PXP"]),
                field("recovery", "Recovery code", ["concealed": "R-1"]),
                field("since", "Member since", ["date": 1_577_836_800])]]],
            "passwordHistory": [["value": "old-1", "time": 1_600_000_000], ["value": "old-2", "time": 1_650_000_000]]],
            overview: ["url": "https://mail.example.com", "tags": ["Work", "Mail/Personal"],
                       "urls": [["label": "", "url": "https://mail.example.com"], ["label": "alt", "url": "https://webmail.example.com"]]],
            favorite: true)
        let result = try batch([login])
        let (vaultItem, origin) = try XCTUnwrap(content(result, "Mail"))
        guard case .login(let value) = vaultItem.content else { return XCTFail("Expected login") }
        XCTAssertEqual(value.username, "alice")
        XCTAssertEqual(value.password, "s3cret")
        XCTAssertEqual(value.uris.map(\.uri), ["https://mail.example.com", "https://webmail.example.com"])
        XCTAssertEqual(value.totp, "otpauth://totp/Mail:alice?secret=JBSWY3DPEHPK3PXP")
        XCTAssertEqual(value.notes, "Synthetic note")
        XCTAssertTrue(vaultItem.isFavorite)
        XCTAssertEqual(value.customFields.first { $0.name == "Recovery code" }?.type, .hidden)
        XCTAssertEqual(value.customFields.first { $0.name == "Member since" }?.value, "2020-01-01")
        // Previous passwords become concealed fields, newest first; nothing claims to be history.
        let previous = value.customFields.filter { $0.name.hasPrefix("Previous password") }
        XCTAssertEqual(previous.map(\.value), ["old-2", "old-1"])
        XCTAssertEqual(result.notConverted["previous passwords"], 2)
        XCTAssertEqual(origin.tags, ["Work", "Mail/Personal"])
        XCTAssertEqual(origin.folderPath, "Personal")
        XCTAssertNotNil(origin.sourceKey)
        // Tags are applied in review, not baked into the item.
        XCTAssertFalse(value.customFields.contains { $0.name == "Tags" })
    }

    func testCategoryPreservationAndAmbiguousFields() throws {
        let cases: [(String, ItemTemplate)] = [("006", .document), ("107", .rewardProgram), ("113", .medicalRecord), ("115", .cryptoWallet)]
        for (code, template) in cases {
            let result = try batch([item(code, "Record", details: ["notesPlain": "synthetic"])])
            XCTAssertEqual(content(result, "Record")?.0.template, template)
        }
        let result = try batch([
            item("100", "App", details: ["sections": [
                ["title": "A", "fields": [field("reg_code", "Serial", ["concealed": "one"])]],
                ["title": "B", "fields": [field("reg_code", "Serial", ["concealed": "two"]),
                                          field("company", "Company", ["concealed": "hidden"])]]]]),
            item("1", "Login", details: ["password": "  ", "notesPlain": "note"])
        ])
        let app = try XCTUnwrap(content(result, "App")?.0)
        XCTAssertEqual(app.template, .softwareLicense)
        XCTAssertEqual(fields(app).filter { $0.type == .hidden }.compactMap(\.value), ["one", "two", "hidden"])
        guard case .login(let login) = content(result, "Login")?.0.content else { return XCTFail() }
        XCTAssertNil(login.password)
    }

    func testCategoriesMapToKindsAndTemplates() throws {
        let result = try batch([
            item("002", "Card", details: ["sections": [["fields": [
                field("cardholder", "Cardholder", ["string": "Alice Example"]),
                field("type", "Type", ["creditCardType": "visa"]),
                field("ccnum", "Number", ["creditCardNumber": "4111111111111111"]),
                field("cvv", "CVV", ["concealed": "123"]),
                field("expiry", "Expiry", ["monthYear": 203_012]),
                field("pin", "PIN", ["concealed": "9999"])]]]]),
            item("004", "Me", details: ["sections": [["fields": [
                field("firstname", "First", ["string": "Alice"]), field("lastname", "Last", ["string": "Example"]),
                field("address", "Address", ["address": ["street": "1 Road", "city": "Town", "zip": "123", "country": "nz"]]),
                field("email", "Email", ["email": ["email_address": "a@example.com", "provider": NSNull()]])]]]]),
            item("106", "Passport", details: ["sections": [["fields": [
                field("number", "Number", ["string": "P123"]), field("fullname", "Name", ["string": "Alice Example"]),
                field("nationality", "Nationality", ["string": "NZ"]),
                field("expiry_date", "Expires", ["date": 1_893_456_000])]]]]),
            item("103", "Licence", details: ["sections": [["fields": [
                field("number", "Number", ["string": "DL9"]), field("class", "Class", ["string": "B"]),
                field("state", "State", ["string": "CA"]), field("country", "Country", ["string": "US"])]]]]),
            item("105", "Gym", details: ["sections": [["fields": [
                field("org_name", "Group", ["string": "Gym Co"]), field("member_name", "Member", ["string": "Alice Example"]),
                field("membership_no", "Member ID", ["string": "M-7"])]]]]),
            item("109", "Router", details: ["sections": [["fields": [
                field("network_name", "Network", ["string": "Home"]),
                field("wireless_password", "Wi-Fi password", ["concealed": "wifi-pass"]),
                field("wireless_security", "Security", ["menu": "WPA2"])]]]]),
            item("112", "API", details: ["sections": [["fields": [
                field("credential", "Credential", ["concealed": "key-1"]), field("hostname", "Host", ["string": "api.example.com"])]]]]),
            item("108", "SSN", details: ["sections": [["fields": [
                field("name", "Name", ["string": "Alice Example"]), field("number", "Number", ["concealed": "123-45-6789"])]]]])
        ])
        guard case .card(let card)? = content(result, "Card")?.0.content else { return XCTFail("Expected card") }
        XCTAssertEqual([card.cardholderName, card.brand, card.number, card.code, card.expMonth, card.expYear],
                       ["Alice Example", "Visa", "4111111111111111", "123", "12", "2030"])
        XCTAssertEqual(card.customFields.first { $0.name == "PIN" }?.value, "9999")

        guard case .identity(let me)? = content(result, "Me")?.0.content else { return XCTFail("Expected identity") }
        XCTAssertEqual([me.firstName, me.lastName, me.address1, me.city, me.postalCode, me.country, me.email],
                       ["Alice", "Example", "1 Road", "Town", "123", "NZ", "a@example.com"])

        let passport = try XCTUnwrap(content(result, "Passport")?.0)
        XCTAssertEqual(passport.template, .passport)
        guard case .identity(let passportContent) = passport.content else { return XCTFail("Expected identity") }
        XCTAssertEqual(passportContent.passportNumber, "P123")
        XCTAssertEqual(ItemTemplate.passport.value("nationality", in: passportContent.customFields), "NZ")
        XCTAssertEqual(ItemTemplate.passport.value("expiry", in: passportContent.customFields), "2030-01-01")

        let licence = try XCTUnwrap(content(result, "Licence")?.0)
        XCTAssertEqual(licence.template, .driversLicense)
        guard case .identity(let licenceContent) = licence.content else { return XCTFail("Expected identity") }
        XCTAssertEqual(licenceContent.licenseNumber, "DL9")
        XCTAssertEqual(ItemTemplate.driversLicense.value("region", in: licenceContent.customFields), "CA")

        let gym = try XCTUnwrap(content(result, "Gym")?.0)
        XCTAssertEqual(gym.template, .idCard)
        XCTAssertEqual(ItemTemplate.idCard.value("documentType", in: fields(gym)), "Membership")
        // A membership number is not a national ID and must not land in that concealed field.
        XCTAssertNil(ItemTemplate.idCard.value("number", in: fields(gym)))
        XCTAssertEqual(fields(gym).first { $0.name == "Member ID" }?.value, "M-7")

        let router = try XCTUnwrap(content(result, "Router")?.0)
        XCTAssertEqual(router.template, .router)
        XCTAssertEqual(ItemTemplate.router.value("wifiPassword", in: fields(router)), "wifi-pass")
        XCTAssertEqual(ItemTemplate.apiCredential.value("key", in: fields(try XCTUnwrap(content(result, "API")?.0))), "key-1")

        guard case .identity(let ssn)? = content(result, "SSN")?.0.content else { return XCTFail("Expected identity") }
        XCTAssertEqual(ssn.ssn, "123-45-6789")
    }

    func testArchivedTrashedAttachmentsAndUnknownCategory() throws {
        let result = try batch([
            item("003", "Archived note", details: ["notesPlain": "x"], state: "archived"),
            item("003", "Trashed note", details: ["notesPlain": "y"], state: "deleted"),
            item("006", "Scan", details: ["documentAttributes": ["fileName": "scan.pdf", "documentId": "D1", "decryptedSize": 10]]),
            item("999", "Odd", details: ["sections": [["fields": [field("x", "Thing", ["string": "value"])]]]])
        ])
        XCTAssertEqual(content(result, "Archived note")?.1.isArchived, true)
        XCTAssertNil(content(result, "Trashed note"))
        XCTAssertTrue(result.pending.contains { $0.reason.contains("trash") })
        XCTAssertEqual(result.attachmentsNotImported, 1)
        XCTAssertTrue(result.pending.contains { $0.title == "Scan" && $0.reason.contains("attached file") })
        guard case .secureNote(let odd)? = content(result, "Odd")?.0.content else { return XCTFail("Expected note") }
        XCTAssertEqual(odd.customFields.first?.value, "value")
    }

    func testPasskeyWithoutPrivateKeyIsCountedNeverCreated() throws {
        let result = try batch([item("001", "Site", details: [
            "loginFields": [["value": "alice", "designation": "username", "fieldType": "T", "name": "username"]],
            "passkey": ["credentialId": "AQIDBAUGBwgJCgsMDQ4PEA", "rpId": "example.com", "userHandle": "AQ"]],
            overview: ["url": "https://example.com"])])
        XCTAssertEqual(result.passkeysNeedingTransfer, 1)
        XCTAssertTrue(result.pending.contains { $0.reason == OnePasswordExportMapper.movePasskeyReason })
        let draft = try XCTUnwrap(result.drafts.first)
        XCTAssertNil(draft.updateContext, "No passkey handle may be created without a key")
        guard case .login(let login) = VaultItem(draft).content else { return XCTFail("Expected login") }
        XCTAssertEqual(login.username, "alice")
        XCTAssertTrue(login.passkeys.isEmpty)
    }

    func testPasskeyWithValidKeyIsImported() throws {
        let key = P256.Signing.PrivateKey()
        let raw = key.publicKey.rawRepresentation
        let jwk: [String: Any] = ["kty": "EC", "crv": "P-256", "d": PasskeyImportValidatorTests.base64URL(key.rawRepresentation),
                                  "x": PasskeyImportValidatorTests.base64URL(raw.prefix(32)),
                                  "y": PasskeyImportValidatorTests.base64URL(raw.suffix(32))]
        let result = try batch([item("001", "Site", details: [
            "passkey": ["credentialId": "AQIDBAUGBwgJCgsMDQ4PEA", "rpId": "example.com", "userHandle": "AQ",
                        "userName": "alice", "privateKey": jwk]], overview: ["url": "https://example.com"])])
        let draft = try XCTUnwrap(result.drafts.first)
        let imported = try XCTUnwrap(draft.updateContext?.state as? ImportedPasskeys)
        XCTAssertEqual(imported.credentials.first?.userHandle, Data([1]))
        XCTAssertEqual(imported.credentials.first?.counter, 0)
        XCTAssertEqual(result.origins[draft.id]?.passkeyCount, 1)
        XCTAssertEqual(result.passkeysNeedingTransfer, 0)
    }

    func testEd25519SSHKeyConvertsToOpenSSH() throws {
        let key = Curve25519.Signing.PrivateKey()
        let der = Data([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20])
            + key.rawRepresentation
        let pem = "-----BEGIN PRIVATE KEY-----\n\(der.base64EncodedString())\n-----END PRIVATE KEY-----"
        let result = try batch([item("114", "Server key", details: ["sections": [["fields": [
            field("private_key", "private key", ["sshKey": ["privateKey": pem, "metadata": ["keyType": "ed25519"]]])]]]])])
        guard case .sshKey(let ssh)? = content(result, "Server key")?.0.content else { return XCTFail("Expected SSH key") }
        XCTAssertTrue(ssh.privateKey?.contains("BEGIN OPENSSH PRIVATE KEY") == true)
        XCTAssertTrue(ssh.publicKey?.hasPrefix("ssh-ed25519 ") == true)
    }

    func testMalformedJSONIsRefused() {
        for data in [Data("not json".utf8), Data(#"{"accounts": 5}"#.utf8), Data("[]".utf8)] {
            XCTAssertThrowsError(try OnePasswordExportMapper.batch(exportData: data)) { error in
                XCTAssertEqual(error as? OnePasswordExportMapper.Failure, .malformed)
            }
        }
    }

    // MARK: Files

    private func write(_ data: Data, name: String = "export.1pux") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func readError(_ data: Data) throws -> Error? {
        let url = try write(data)
        do { _ = try OnePasswordImportUseCaseImpl.read(url, limits: .init()); return nil } catch { return error }
    }

    func testFileRouteRefusesHostileAndWrongFiles() throws {
        XCTAssertEqual(try readError(Data("plain text".utf8)) as? OnePasswordImportError, .notOnePasswordExport)
        XCTAssertEqual(try readError(ZipFixture.archive([.init(name: "other.txt", data: Data("x".utf8))])) as? OnePasswordImportError,
                       .notOnePasswordExport)
        XCTAssertEqual(try readError(ZipFixture.archive([.init(name: "../export.data", data: Data("{}".utf8))])) as? OnePasswordImportError,
                       .unsafeArchive)
        XCTAssertEqual(try readError(ZipFixture.archive([.init(name: "export.data", data: Data(repeating: 32, count: 3_000_000))])) as? OnePasswordImportError,
                       .unsafeArchive)
        XCTAssertEqual(try readError(ZipFixture.archive([.init(name: "export.data", data: Data("{broken".utf8))])) as? OnePasswordImportError,
                       .malformedData)
    }

    func testFileRouteReadsInMemoryAndReportsAttachments() throws {
        let data = try ZipFixture.onePux(export([item("003", "Note", details: ["notesPlain": "hello"])]),
                                         files: ["D1__scan.pdf": Data("%PDF synthetic".utf8)])
        let url = try write(data)
        let before = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let result = try OnePasswordImportUseCaseImpl.read(url, limits: .init())
        XCTAssertEqual(result.drafts.map(\.name), ["Note"])
        XCTAssertEqual(result.attachmentsNotImported, 1)
        XCTAssertEqual(result.source, .onePasswordFile)
        // Reading never creates a file next to the export.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), before)
    }

    func testAttachedFilesAndDocumentsComeWithTheirItems() throws {
        let pdf = Data("%PDF synthetic".utf8), photo = Data("photo".utf8)
        let data = try ZipFixture.onePux(export([
            item("006", "Scan", details: ["documentAttributes": ["fileName": "scan.pdf", "documentId": "DOC1", "decryptedSize": pdf.count]]),
            item("003", "Note", details: ["notesPlain": "x", "sections": [["title": "", "fields": [
                field("f", "Photo", ["file": ["fileName": "photo.png", "documentId": "DOC2", "decryptedSize": photo.count]]),
                field("g", "Lost", ["file": ["fileName": "lost.png", "documentId": "DOC3"]])]]]])
        ]), files: ["DOC1___scan.pdf": pdf, "DOC2__photo.png": photo])
        let result = try OnePasswordImportUseCaseImpl.read(try write(data), limits: .init())
        let scan = try XCTUnwrap(content(result, "Scan")).1.attachments
        XCTAssertEqual(scan.map(\.fileName), ["scan.pdf"])
        XCTAssertEqual(try scan.first?.load(), pdf)
        let note = try XCTUnwrap(content(result, "Note")).1.attachments
        XCTAssertEqual(note.map(\.fileName), ["photo.png"])
        XCTAssertEqual(try note.first?.load(), photo)
        XCTAssertEqual(result.attachmentsNotImported, 1, "Only the file missing from the archive is reported")
        XCTAssertTrue(result.pending.contains { $0.title == "Note" })
        XCTAssertFalse(result.pending.contains { $0.title == "Scan" })
    }

    func testAnAttachedFileOverTheLimitIsReportedNotFatal() throws {
        let data = try ZipFixture.onePux(export([
            item("003", "Note", details: ["notesPlain": "x", "documentAttributes": ["fileName": "big", "documentId": "DOC1"]])
        ]), files: ["DOC1___big": Data(repeating: 1, count: 100)])
        var limits = SafeZipArchive.Limits()
        limits.maximumAttachmentBytes = 99
        let result = try OnePasswordImportUseCaseImpl.read(try write(data), limits: limits)
        XCTAssertEqual(result.drafts.map(\.name), ["Note"])
        XCTAssertTrue(try XCTUnwrap(content(result, "Note")).1.attachments.isEmpty)
        XCTAssertGreaterThan(result.attachmentsNotImported, 0)
    }

    func testSignInWithAndReferencesBecomeLinks() throws {
        let google = "abcdefghijklmnopqrstuvwx12", other = "zyxwvutsrqponmlkjihgfedc34"
        let result = try batch([
            item("001", "Site", details: ["sections": [["title": "", "fields": [
                field("sso", "sign in with", ["ssoLogin": ["provider": "google", "item": ["vaultUuid": other, "itemUuid": google]]]),
                field("ref", "Related", ["reference": other])]]]], overview: ["url": "https://site.example"]),
            item("001", "Google", overview: ["url": "https://google.com"], uuid: google)
        ])
        let (site, origin) = try XCTUnwrap(content(result, "Site"))
        XCTAssertEqual(ItemMetadata(fields: fields(site), configuration: .init()).signInWith, "Google")
        XCTAssertEqual(origin.signInSourceID, content(result, "Google")?.1.sourceItemID)
        XCTAssertEqual(origin.relatedSourceIDs.count, 1)
        XCTAssertFalse(fields(site).contains { $0.value == other }, "An internal ID is not shown as a value")
        XCTAssertTrue(result.notConverted.isEmpty)
    }

    func testSignInItemWithoutAProviderKeepsItsName() throws {
        let sso = "abcdefghijklmnopqrstuvwx12"
        let result = try batch([
            item("001", "Site", details: ["sections": [["fields": [field("sso", "sign in with", ["ssoLogin": ["item": ["itemUuid": sso]]])]]]]),
            item("001", "Company account", details: ["notesPlain": "x"], state: "deleted", uuid: sso)])
        XCTAssertEqual(ItemMetadata(fields: fields(try XCTUnwrap(content(result, "Site")).0), configuration: .init()).signInWith, "Company account")
    }

    func testLinksToAnAmbiguousItemIDAreNotGuessed() throws {
        let id = "abcdefghijklmnopqrstuvwx12"
        let result = try batch([
            item("001", "Site", details: ["sections": [["fields": [field("sso", "sign in with", ["ssoLogin": ["provider": "google", "item": id]])]]]]),
            item("003", "One", details: ["notesPlain": "1"], uuid: id), item("003", "Two", details: ["notesPlain": "2"], uuid: id)])
        XCTAssertNil(content(result, "One")?.1.sourceItemID)
        XCTAssertNil(content(result, "Two")?.1.sourceItemID)
        XCTAssertNil(content(result, "One")?.1.sourceKey, "An ambiguous source must not drive an automatic update")
        XCTAssertNil(content(result, "Two")?.1.sourceKey)
        XCTAssertNotNil(content(result, "Site")?.1.sourceKey)
        XCTAssertNotNil(content(result, "Site")?.1.signInSourceID, "The link stays and is reported as not made")
    }

    func testItemsOfUnnamedAccountsDoNotShareLinkIDs() throws {
        let id = "abcdefghijklmnopqrstuvwx12"
        func account(_ title: String) -> [String: Any] {
            ["vaults": [["attrs": [:], "items": [item("003", title, details: ["notesPlain": title], uuid: id)]]]]
        }
        let data = try JSONSerialization.data(withJSONObject: ["accounts": [account("A"), account("B")]])
        let result = try OnePasswordExportMapper.batch(exportData: data)
        XCTAssertEqual(Set(result.origins.values.compactMap(\.sourceItemID)).count, 2)
        XCTAssertTrue(result.origins.values.allSatisfy { $0.sourceKey == nil })
    }

    func testMissingItemIDsNeverCreateARepeatTransferKey() throws {
        var first = item("003", "Missing", details: ["notesPlain": "x"])
        first["uuid"] = nil
        let result = try batch([first, item("003", "Empty", details: ["notesPlain": "y"], uuid: "")])
        XCTAssertEqual(result.drafts.count, 2)
        XCTAssertTrue(result.origins.values.allSatisfy { $0.sourceKey == nil && $0.sourceItemID == nil })
    }

    func testWebsiteLabelsWrittenByTheUserAreKept() throws {
        let result = try batch([item("001", "Site", overview: ["url": "https://a.example", "urls": [
            ["label": "website", "url": "https://a.example"], ["label": "Admin", "url": "https://b.example"]]])])
        let (site, _) = try XCTUnwrap(content(result, "Site"))
        XCTAssertEqual(fields(site).map(\.name), ["Admin"])
        XCTAssertEqual(fields(site).first?.value, "https://b.example")
    }

    func testPreviewDropsPasskeysAlreadyInTheVaultAndRepeatedOnes() async throws {
        let key = P256.Signing.PrivateKey()
        let raw = key.publicKey.rawRepresentation
        let jwk: [String: Any] = ["kty": "EC", "crv": "P-256", "d": PasskeyImportValidatorTests.base64URL(key.rawRepresentation),
                                  "x": PasskeyImportValidatorTests.base64URL(raw.prefix(32)),
                                  "y": PasskeyImportValidatorTests.base64URL(raw.suffix(32))]
        func passkeyItem(_ title: String, _ id: String) -> [String: Any] {
            item("001", title, details: ["passkey": ["credentialId": id, "rpId": "example.com", "userHandle": "AQ", "privateKey": jwk]],
                 overview: ["url": "https://example.com/\(title)"])
        }
        let stored = VaultItem(id: "stored", name: "Stored", isFavorite: false, isDeleted: false, creationDate: .distantPast,
            revisionDate: .distantPast, content: .login(LoginContent(username: nil, password: nil, uris: [], totp: nil,
                notes: nil, customFields: [], passkeys: [PasskeySummary(rpId: "example.com", userName: nil, creationDate: nil,
                    credentialId: Data(base64Encoded: "AQIDBAUGBwgJCgsMDQ4PEA==")!, userHandle: nil)])))
        let vault = MockVaultRepository()
        vault.populate(items: [stored], folders: [], organizations: [], collections: [], syncedAt: Date())
        let url = try write(try ZipFixture.onePux(export([
            passkeyItem("A", "AQIDBAUGBwgJCgsMDQ4PEA"),   // already in the vault
            passkeyItem("B", "ERERERERERERERERERERER"),   // new
            passkeyItem("C", "ERERERERERERERERERERER")    // repeated in the file
        ]), files: [:]))
        let preview = try await OnePasswordImportUseCaseImpl(vault: vault).execute(fileURL: url)
        let counts = Dictionary(uniqueKeysWithValues: preview.entries.map { ($0.draft.name, $0.origin.passkeyCount) })
        XCTAssertEqual(counts, ["A": 0, "B": 1, "C": 0])
        XCTAssertTrue(preview.pending.contains { $0.title == "A" && $0.reason.contains("already in your vault") })
        XCTAssertTrue(preview.pending.contains { $0.title == "C" && $0.reason.contains("repeated") })
        XCTAssertEqual(vault.createCallCount, 0)
    }

    func testLockDuringFileReadDiscardsThePreview() async throws {
        let vault = MockVaultRepository()
        let url = try write(try ZipFixture.onePux(export([item("003", "Note", details: ["notesPlain": "x"])])))
        vault.lockAfterNextSnapshot = true
        do {
            _ = try await OnePasswordImportUseCaseImpl(vault: vault).execute(fileURL: url)
            XCTFail("A lock during the read must discard the preview")
        } catch {
            XCTAssertTrue(vault.clearVaultCalled)
            guard case VaultError.vaultLocked = error else { return XCTFail("Expected vault lock") }
        }
    }
}
