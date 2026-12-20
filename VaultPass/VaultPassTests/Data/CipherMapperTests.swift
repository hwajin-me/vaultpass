import XCTest
@testable import VaultPass

/// Failing tests for CipherMapper (T017).
/// These tests will fail until CipherMapper + RawCipher are implemented (T020, T021).
@MainActor
final class CipherMapperTests: XCTestCase {

    private var sut: CipherMapper!
    private var mockKeys: CryptoKeys!

    override func setUp() async throws {
        try await super.setUp()
        sut = CipherMapper()
        mockKeys = CryptoKeys(
            encryptionKey: Data(repeating: 0xDE, count: 32),
            macKey:        Data(repeating: 0xAD, count: 32)
        )
    }

    func testDamagedCustomFieldKeepsItemAndBlocksSaving() throws {
        let name = try EncString.encrypt(data: Data("Example".utf8), keys: mockKeys).toString()
        let raw = makeRawCipher(type: 1, name: name, fields: [RawField(type: 0, name: name, value: "damaged", linkedId: nil)])
        let item = try sut.map(raw: raw, keys: mockKeys).item
        let state = try XCTUnwrap(item.content.updateContext?.state as? PreservedCipher)
        XCTAssertFalse(state.failedFieldNames.isEmpty)
        XCTAssertTrue(item.hasUnreadableFields)
        XCTAssertEqual(item.name, "Example")
        XCTAssertThrowsError(try sut.toRawCipher(DraftVaultItem(item), encryptedWith: mockKeys)) {
            XCTAssertEqual($0 as? CipherMapperError, .partiallyDecryptedReadOnly)
        }
    }

    /// Personal saves re-send attachments verbatim, so a damaged one must not lock the whole item.
    func testDamagedAttachmentStaysEditableKeepsWireCopyAndBlocksSharing() throws {
        let damaged = AttachmentDTO(id: "a1", fileName: try enc("a.txt"), key: "damaged", size: "1", sizeName: "1 B", url: nil)
        let raw = makeRawCipher(type: 1, name: try enc("Example"), attachments: [damaged])
        let item = try sut.map(raw: raw, keys: mockKeys).item

        XCTAssertNotEqual(item.access.edit, false)
        XCTAssertEqual(CipherMapper.partialFailure(raw: raw, item: item)?.failedFieldNames, ["attachment.key"])
        let saved = try sut.toRawCipher(DraftVaultItem(item), encryptedWith: mockKeys)
        XCTAssertEqual(saved.attachments?.map(\.key), ["damaged"])
        XCTAssertThrowsError(try sut.share(item: item, personalKeys: mockKeys, organizationKeys: mockKeys,
                                           organizationId: "org", collectionIds: ["c"])) {
            XCTAssertEqual($0 as? CipherMapperError, .partiallyDecryptedReadOnly)
        }
    }

    /// The editor shows importer JSON as plain text. Saving another field must send the stored
    /// ciphertext back untouched, and an edit of the field itself must reach the server.
    func testUntouchedLegacyJSONFieldKeepsItsCiphertextOnSave() throws {
        let field = RawField(type: 0, name: try enc("email"), value: try enc(#"{"email_address":"a@b.com","provider":null}"#), linkedId: nil)
        let raw = makeRawCipher(type: 1, name: try enc("Example"), fields: [field])
        var draft = DraftVaultItem(try sut.map(raw: raw, keys: mockKeys).item)
        draft.name = "Renamed"
        XCTAssertEqual(try sut.toRawCipher(draft, encryptedWith: mockKeys).fields?.map(\.value), [field.value])

        guard case .login(var login) = draft.content else { return XCTFail("Expected login") }
        XCTAssertEqual(login.customFields.first?.value, "a@b.com")
        login.customFields[0].value = "new@b.com"
        draft.content = .login(login)
        let saved = try XCTUnwrap(try sut.toRawCipher(draft, encryptedWith: mockKeys).fields?.first?.value)
        XCTAssertEqual(try EncString(string: saved).decrypt(keys: mockKeys), Data("new@b.com".utf8))
    }

    func testDamagedNameAndFutureTypeHaveDistinctReasons() throws {
        let raw = makeRawCipher(type: 1, name: "damaged")
        XCTAssertThrowsError(try sut.map(raw: raw, keys: mockKeys)) {
            XCTAssertEqual(CipherMapper.failure(raw: raw, error: $0).reason, "nameUndecryptable")
        }
        let future = makeRawCipher(type: 999, name: "damaged")
        XCTAssertThrowsError(try sut.map(raw: future, keys: mockKeys)) {
            XCTAssertEqual(CipherMapper.failure(raw: future, error: $0).reason, "unsupportedCipherType(999)")
        }
    }

    // MARK: - Helpers

    /// Returns a minimal RawCipher with only required fields set.
    private func makeRawCipher(
        id:             String    = "uuid-test",
        organizationId: String?   = nil,
        folderId:       String?   = nil,
        type:           Int,
        name:           String,
        notes:          String?   = nil,
        favorite:       Bool      = false,
        deletedDate:    String?   = nil,
        login:          RawLoginData?      = nil,
        card:           RawCardData?       = nil,
        identity:       RawIdentityData?   = nil,
        secureNote:     RawSecureNoteData? = nil,
        sshKey:         RawSSHKeyData?     = nil,
        fields: [RawField]? = nil,
        attachments: [AttachmentDTO]? = nil
    ) -> RawCipher {
        RawCipher(
            id:             id,
            organizationId: organizationId,
            folderId:       folderId,
            type:           type,
            name:           name,
            notes:          notes,
            favorite:       favorite,
            reprompt:       nil,
            deletedDate:    deletedDate,
            creationDate:   nil,
            revisionDate:   nil,
            login:          login,
            card:           card,
            identity:       identity,
            secureNote:     secureNote,
            sshKey:         sshKey,
            fields:         fields ?? [],
            key:            nil,
            attachments:    attachments
        )
    }

    /// Builds a minimal encrypted string for a known plaintext using mockKeys.
    private func enc(_ plaintext: String) throws -> String {
        let data = plaintext.data(using: .utf8)!
        return try EncString.encrypt(data: data, keys: mockKeys).toString()
    }

    // MARK: - Login cipher

    func testMapLoginCipher() throws {
        let raw = makeRawCipher(
            id:   "uuid-login",
            type: 1,
            name: try enc("My Login"),
            login: RawLoginData(
                username: try enc("alice@example.com"),
                password: try enc("s3cr3t"),
                uris:     [RawURI(uri: try enc("https://example.com"), match: nil)],
                totp:     nil
            )
        )

        let (item, _) = try sut.map(raw: raw, keys: mockKeys)
        XCTAssertEqual(item.id, "uuid-login")
        XCTAssertEqual(item.name, "My Login")
        XCTAssertFalse(item.isFavorite)

        guard case .login(let login) = item.content else {
            return XCTFail("Expected .login content")
        }
        XCTAssertEqual(login.username, "alice@example.com")
        XCTAssertEqual(login.password, "s3cr3t")
        XCTAssertEqual(login.uris.first?.uri, "https://example.com")
    }

    // MARK: - Secure Note cipher

    func testMapSecureNoteCipher() throws {
        let raw = makeRawCipher(
            id:         "uuid-note",
            type:       2,
            name:       try enc("My Note"),
            notes:      try enc("Top secret notes"),
            favorite:   true,
            secureNote: RawSecureNoteData(type: 0)
        )

        let (item, _) = try sut.map(raw: raw, keys: mockKeys)
        XCTAssertEqual(item.name, "My Note")
        XCTAssertTrue(item.isFavorite)

        guard case .secureNote(let note) = item.content else {
            return XCTFail("Expected .secureNote content")
        }
        XCTAssertEqual(note.notes, "Top secret notes")
    }

    // MARK: - Card cipher

    func testMapCardCipher() throws {
        let raw = makeRawCipher(
            id:   "uuid-card",
            type: 3,
            name: try enc("Visa"),
            card: RawCardData(
                cardholderName: try enc("Alice Smith"),
                brand:          try enc("Visa"),
                number:         try enc("4111111111111111"),
                expMonth:       try enc("12"),
                expYear:        try enc("2028"),
                code:           try enc("123")
            )
        )

        let (item, _) = try sut.map(raw: raw, keys: mockKeys)
        XCTAssertEqual(item.name, "Visa")

        guard case .card(let card) = item.content else {
            return XCTFail("Expected .card content")
        }
        XCTAssertEqual(card.cardholderName, "Alice Smith")
        XCTAssertEqual(card.number, "4111111111111111")
    }

    // MARK: - Identity cipher

    func testMapIdentityCipher() throws {
        let raw = makeRawCipher(
            id:       "uuid-id",
            type:     4,
            name:     try enc("My Identity"),
            identity: RawIdentityData(
                title:          nil,
                firstName:      try enc("Alice"),
                middleName:     nil,
                lastName:       try enc("Smith"),
                address1:       nil, address2: nil, address3: nil,
                city:           nil, state: nil, postalCode: nil, country: nil,
                company:        nil,
                email:          try enc("alice@example.com"),
                phone:          nil, ssn: nil, username: nil,
                passportNumber: nil, licenseNumber: nil
            )
        )

        let (item, _) = try sut.map(raw: raw, keys: mockKeys)
        XCTAssertEqual(item.name, "My Identity")

        guard case .identity(let identity) = item.content else {
            return XCTFail("Expected .identity content")
        }
        XCTAssertEqual(identity.firstName, "Alice")
        XCTAssertEqual(identity.lastName, "Smith")
        XCTAssertEqual(identity.email, "alice@example.com")
    }

    func testEveryIdentityFieldRoundTrips() throws {
        let raw = makeRawCipher(type: 4, name: try enc("Person"), identity: RawIdentityData(
            title: try enc("Dr"), firstName: try enc("First"), middleName: try enc("Middle"), lastName: try enc("Last"),
            address1: try enc("One"), address2: try enc("Two"), address3: try enc("Three"),
            city: try enc("City"), state: try enc("State"), postalCode: try enc("00123"), country: try enc("Country"),
            company: try enc("Company"), email: try enc("email@example.test"), phone: try enc("+123"),
            ssn: try enc("001-02-0003"), username: try enc("username"),
            passportNumber: try enc("P000123"), licenseNumber: try enc("L00123")))
        let (original, _) = try sut.map(raw: raw, keys: mockKeys)
        let encrypted = try sut.toRawCipher(DraftVaultItem(original), encryptedWith: mockKeys)
        let (restored, _) = try sut.map(raw: encrypted, keys: mockKeys)
        guard case .identity(let expected) = original.content, case .identity(let actual) = restored.content else {
            return XCTFail("Expected Identity")
        }
        let values: (IdentityContent) -> [String?] = { i in
            [i.title, i.firstName, i.middleName, i.lastName, i.address1, i.address2, i.address3,
             i.city, i.state, i.postalCode, i.country, i.company, i.email, i.phone, i.ssn,
             i.username, i.passportNumber, i.licenseNumber]
        }
        XCTAssertEqual(values(expected).compactMap { $0 }.count, 18)
        XCTAssertEqual(values(actual), values(expected))
        XCTAssertEqual(restored.richSubtitle, "email@example.test · Company")
        var draft = DraftVaultItem(restored)
        guard case .identity(var person) = draft.content else { return XCTFail("Expected Identity draft") }
        person.customFields = ItemTemplate.passport.serialize(["expiry": "2030-01-02"]).map(DraftCustomField.init)
        draft.content = .identity(person)
        let passport = VaultItem(draft)
        XCTAssertEqual(passport.template, .passport)
        XCTAssertEqual(passport.richSubtitle, "••••0123 · 2030-01-02")
    }

    // MARK: - SSH Key cipher

    func testMapSshKeyCipher() throws {
        let raw = makeRawCipher(
            id:     "uuid-ssh",
            type:   5,
            name:   try enc("My SSH Key"),
            sshKey: RawSSHKeyData(
                privateKey:     try enc("-----BEGIN OPENSSH PRIVATE KEY-----\n..."),
                publicKey:      try enc("ssh-ed25519 AAAA..."),
                keyFingerprint: try enc("SHA256:abc123")
            )
        )

        let (item, _) = try sut.map(raw: raw, keys: mockKeys)
        XCTAssertEqual(item.name, "My SSH Key")

        guard case .sshKey(let ssh) = item.content else {
            return XCTFail("Expected .sshKey content")
        }
        XCTAssertTrue((ssh.privateKey ?? "").hasPrefix("-----BEGIN"))
        XCTAssertTrue((ssh.publicKey ?? "").hasPrefix("ssh-ed25519"))
        XCTAssertEqual(ssh.keyFingerprint, "SHA256:abc123")
    }

    // MARK: - Organisation cipher filtered

    /// Ciphers belonging to an organisation must be filtered out (organizationId != nil).
    func testOrgCipherIsFiltered() throws {
        let raw = makeRawCipher(
            id:             "uuid-org",
            organizationId: "org-uuid-123",
            type:           1,
            name:           try enc("Org Login"),
            login: RawLoginData(username: try enc("user"), password: try enc("pass"),
                                uris: [], totp: nil)
        )

        XCTAssertThrowsError(try sut.map(raw: raw, keys: mockKeys)) { error in
            XCTAssertEqual(error as? CipherMapperError, .organisationCipherSkipped)
        }
    }

    // MARK: - Deleted cipher

    /// A cipher with a deletedDate must have isDeleted == true.
    func testDeletedCipherIsMarked() throws {
        let raw = makeRawCipher(
            id:          "uuid-del",
            type:        2,
            name:        try enc("Deleted Note"),
            deletedDate: "2025-01-01T00:00:00Z",
            secureNote:  RawSecureNoteData(type: 0)
        )

        let (item, _) = try sut.map(raw: raw, keys: mockKeys)
        XCTAssertTrue(item.isDeleted)
    }

    // MARK: - folderId pass-through

    func testMapCipher_folderIdPassedThrough() throws {
        let raw = makeRawCipher(
            id:       "uuid-folder",
            folderId: "folder-abc-123",
            type:     2,
            name:     try enc("Note in folder"),
            secureNote: RawSecureNoteData(type: 0)
        )
        let item = try sut.map(raw: raw, keys: mockKeys)
        XCTAssertEqual(item.item.folderId, "folder-abc-123")
    }

    func testMapCipher_nilFolderIdPassedThrough() throws {
        let raw = makeRawCipher(
            id:   "uuid-no-folder",
            type: 2,
            name: try enc("Unfoldered note"),
            secureNote: RawSecureNoteData(type: 0)
        )
        let item = try sut.map(raw: raw, keys: mockKeys)
        XCTAssertNil(item.item.folderId)
    }

    func testToRawCipher_folderIdIncluded() throws {
        let item = VaultItem(
            id: "uuid-rev", name: "Test", isFavorite: false, isDeleted: false,
            creationDate: Date(), revisionDate: Date(),
            content: .secureNote(SecureNoteContent(notes: nil, customFields: [])),
            folderId: "folder-xyz"
        )
        let draft = DraftVaultItem(item)
        let raw = try sut.toRawCipher(draft, encryptedWith: mockKeys)
        XCTAssertEqual(raw.folderId, "folder-xyz")
    }

    func testToRawCipher_nilFolderIdIncluded() throws {
        let item = VaultItem(
            id: "uuid-rev2", name: "Test", isFavorite: false, isDeleted: false,
            creationDate: Date(), revisionDate: Date(),
            content: .secureNote(SecureNoteContent(notes: nil, customFields: []))
        )
        let draft = DraftVaultItem(item)
        let raw = try sut.toRawCipher(draft, encryptedWith: mockKeys)
        XCTAssertNil(raw.folderId)
    }
}

final class CipherMapperIdentityEmailTests: XCTestCase {
    func testImportedJSONEmailReadsAsTheAddress() {
        XCTAssertEqual(CipherMapper.identityEmail(#"{"email_address":"a@example.com","provider":null}"#), "a@example.com")
        XCTAssertEqual(CipherMapper.identityEmail("a@example.com"), "a@example.com")
        XCTAssertEqual(CipherMapper.identityEmail(#"{"email_address":"a@example.com","provider":"x"}"#),
                       #"{"email_address":"a@example.com","provider":"x"}"#, "Other JSON stays as typed")
        XCTAssertNil(CipherMapper.identityEmail(nil))
    }
}
