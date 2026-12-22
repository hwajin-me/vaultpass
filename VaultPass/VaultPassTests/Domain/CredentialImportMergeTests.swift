import XCTest
@testable import VaultPass

/// Overwriting an existing item from an import, field by field.
@MainActor
final class CredentialImportMergeTests: XCTestCase {
    private final class Preserved: CipherPreservedState { let hasUnreadableFields = false }
    private let t0 = Date(timeIntervalSinceReferenceDate: 100)
    private typealias Key = CredentialImportField.Key

    private func field(_ name: String, _ value: String, _ type: CustomFieldType = .text) -> CustomField {
        CustomField(name: name, value: value, type: type, linkedId: nil)
    }

    private func login(_ id: String = "mine", name: String = "Site", username: String? = "me", password: String? = "old",
                       uris: [String] = ["https://a.example"], totp: String? = nil, notes: String? = nil,
                       fields: [CustomField] = []) -> VaultItem {
        var content = ItemContent.login(LoginContent(username: username, password: password,
            uris: uris.map { LoginURI(uri: $0, matchType: nil) }, totp: totp, notes: notes, customFields: fields))
        content.updateContext = CipherUpdateContext(state: Preserved())
        return VaultItem(id: id, name: name, isFavorite: false, isDeleted: false, creationDate: t0, revisionDate: t0, content: content)
    }

    private func entry(_ item: VaultItem, key: String? = "k", target: String? = "mine") -> CredentialImportEntry {
        var entry = CredentialImportEntry(draft: DraftVaultItem(item), isDuplicate: true, origin: CredentialImportOrigin(sourceKey: key))
        if let target { entry.overwriteTargets = [.init(itemID: target, name: "Site", reviewedRevision: t0)] }
        return entry
    }

    private func differences(_ existing: VaultItem, _ entry: CredentialImportEntry) -> [CredentialImportField] {
        CredentialImportMerge.differences(existing: existing, entry: entry, configuration: .init(), links: .init())
    }

    private func content(_ draft: DraftVaultItem?) -> LoginContent? {
        guard let draft, case .login(let login) = VaultItem(draft).content else { return nil }
        return login
    }

    @MainActor private final class IconUploader: UploadAttachmentUseCase {
        private(set) var names: [String] = []
        var onUpload: () -> Void = {}
        var discarded: [String] = []
        func execute(cipherId: String, fileName: String, data: Data) async throws -> Attachment {
            names.append(fileName)
            onUpload()
            return Attachment(id: "stored", fileName: fileName, encryptedKey: "", size: data.count, sizeName: "", url: nil, isUploadIncomplete: false)
        }
    }

    private func runIcon(_ vault: MockVaultRepository, _ uploader: IconUploader, fails: Bool = false) async throws -> CredentialImportResult {
        var theirs = entry(login("theirs", password: "new"))
        theirs.origin.icon = CredentialImportAttachment(id: "i", fileName: "i.png", size: 1) { Data([1]) }
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault), merger: nil,
            uploader: uploader, processIcon: { if fails { throw URLError(.cannotDecodeRawData) }; return $0 },
            discardIcon: { _, id in uploader.discarded.append(id) }, folders: [])
        try await applier.apply([(entry: theirs, action: .overwrite(itemID: "mine"))], options: .init(), generation: vault.sessionGeneration) { _ in }
        return applier.result
    }

    func testReceivedIconIsSetOnceAndNeverReplacesOne() async throws {
        let vault = vault([login()]), uploader = IconUploader()
        _ = try await runIcon(vault, uploader)
        XCTAssertEqual(uploader.names, ["vaultpass-icon.png"])
        let stored = try await vault.itemDetail(id: "mine")
        XCTAssertEqual(stored.metadataFields.map(\.value), ["attachment:stored"])
        var again = entry(login("theirs", password: "new"))
        again.origin.icon = CredentialImportAttachment(id: "i", fileName: "i.png", size: 1) { Data([1]) }
        XCTAssertFalse(differences(stored, again).contains { $0.key == .icon })
        _ = try await runIcon(vault, uploader)
        XCTAssertEqual(uploader.names.count, 1)
    }

    func testIconChosenDuringTheUploadWinsAndTheUploadIsRemoved() async throws {
        var chosen = DraftVaultItem(login())
        ItemMetadata.set(FieldIntegrationSettings().icon.fieldName, value: "sf:star", in: &chosen.metadataFields, configuration: .init())
        let vault = vault([login()]), uploader = IconUploader(), edited = VaultItem(chosen)
        uploader.onUpload = { vault.populate(items: [edited], folders: [], organizations: [], collections: [], syncedAt: Date()) }
        _ = try await runIcon(vault, uploader)
        XCTAssertEqual(uploader.discarded, ["stored"])
        let stored = try await vault.itemDetail(id: "mine")
        XCTAssertEqual(stored.metadataFields.map(\.value), ["sf:star"])
    }

    func testAPictureIsKeptWhenTheSaveMayHaveReachedTheServer() async throws {
        let vault = vault([login()]), uploader = IconUploader()
        uploader.onUpload = { vault.stubbedUpdateError = URLError(.networkConnectionLost) }
        let result = try await runIcon(vault, uploader)
        XCTAssertTrue(uploader.discarded.isEmpty)
        XCTAssertEqual(result.attachmentFailures.count, 1)
    }

    func testAHiddenFieldNeverBecomesVisibleAndAVisibleOneCanBeHidden() throws {
        func item(_ id: String, _ value: String, _ type: CustomFieldType) -> VaultItem {
            VaultItem(id: id, name: "Site", isFavorite: false, isDeleted: false, creationDate: t0, revisionDate: t0,
                content: .secureNote(SecureNoteContent(notes: nil, customFields: [CustomField(name: "Code", value: value, type: type, linkedId: nil)])))
        }
        for (mine, theirs, count) in [(item("mine", "1", .text), item("theirs", "1", .hidden), 1),
                                      (item("mine", "1", .hidden), item("theirs", "2", .text), 1),
                                      (item("mine", "1", .hidden), item("theirs", "1", .text), 0)] {
            let source = entry(theirs), found = differences(mine, source)
            XCTAssertEqual(found.count, count)
            guard count > 0 else { continue }
            XCTAssertTrue(found[0].isSecret)
            let merged = try XCTUnwrap(CredentialImportMerge.applying(Set(found.map(\.key)), of: found, from: source, to: mine, configuration: .init()))
            XCTAssertEqual(merged.metadataFields.first?.type, .hidden)
            XCTAssertTrue(differences(VaultItem(merged), source).isEmpty, "A second import finds nothing to do")
        }
    }

    func testUnreadableIconIsReportedAndTheItemStaysImported() async throws {
        let vault = vault([login()]), uploader = IconUploader()
        let result = try await runIcon(vault, uploader, fails: true)
        XCTAssertTrue(uploader.names.isEmpty)
        XCTAssertEqual(result.attachmentFailures.map(\.fileName), ["Custom icon"])
        XCTAssertEqual(result.overwritten.count, 1)
    }

    func testOnlyRealDifferencesAreListedAndOverwritingRemovesNothingByDefault() {
        let mine = login(notes: "keep", fields: [field("PIN", "1", .hidden), field("Only mine", "x"), field("Tags", "work")])
        let theirs = entry(login("theirs", name: "Site (1Password)", password: "new", uris: ["https://a.example/", "https://b.example"],
                                 totp: "SEED", fields: [field("PIN", "2", .hidden), field("New", "n")]))
        let found = differences(mine, theirs)
        XCTAssertEqual(Set(found.map(\.key)), [.name, .builtIn("password"), .builtIn("totp"), .builtIn("notes"), .website("https://b.example"),
            .custom(name: "PIN", occurrence: 0), .custom(name: "New", occurrence: 0), .custom(name: "Only mine", occurrence: 0)])
        XCTAssertEqual(CredentialImportMerge.defaults(found, action: .overwrite(itemID: "mine")),
                       [.builtIn("password"), .builtIn("totp"), .website("https://b.example"),
                        .custom(name: "PIN", occurrence: 0), .custom(name: "New", occurrence: 0)])
        XCTAssertEqual(CredentialImportMerge.defaults(found, action: .update(itemID: "mine")).count, found.count)
        XCTAssertTrue(found.first { $0.key == .custom(name: "PIN", occurrence: 0) }?.isSecret == true)
    }

    func testChosenFieldsAreWrittenAndTheRestStays() {
        let mine = login(notes: "keep", fields: [field("A", "1"), field("A", "2"), field("B", "b")])
        let theirs = entry(login("theirs", name: "Other", password: "new", uris: ["https://b.example"], notes: "theirs",
                                 fields: [field("A", "1"), field("A", "3")]))
        let found = differences(mine, theirs)
        let keys: Set<Key> = [.custom(name: "A", occurrence: 1), .custom(name: "B", occurrence: 0), .website("https://b.example")]
        let merged = CredentialImportMerge.applying(keys, of: found, from: theirs, to: mine, configuration: .init())
        let result = content(merged)
        XCTAssertEqual(merged?.id, "mine")
        XCTAssertEqual(merged?.name, "Site")
        XCTAssertEqual(result?.password, "old")
        XCTAssertEqual(result?.notes, "keep")
        XCTAssertEqual(result?.uris.map(\.uri), ["https://a.example", "https://b.example"])
        XCTAssertEqual(result?.customFields.map(\.value), ["1", "3"])
        XCTAssertNotNil(merged?.updateContext, "Passkeys and history stay with the item")
    }

    func testChoosingEverythingLeavesNoDifference() {
        let mine = login(totp: "A", notes: "keep", fields: [field("A", "1"), field("B", "b")])
        let theirs = entry(login("theirs", name: "Other", username: "you", password: "new", uris: ["https://b.example"], notes: nil,
                                 fields: [field("B", "c"), field("C", "d")]))
        let found = differences(mine, theirs)
        let merged = CredentialImportMerge.applying(Set(found.map(\.key)), of: found, from: theirs, to: mine, configuration: .init())
        XCTAssertEqual(merged.map { differences(VaultItem($0), theirs) }, [])
    }

    func testVaultPassDataIsNeverOfferedForRemoval() {
        let own = FieldIntegrationSettings.Feature.allCases.map { field($0.defaultName, "value") }
        let found = differences(login(fields: own), entry(login("theirs")))
        XCTAssertEqual(found.map(\.key), [.custom(name: FieldIntegrationSettings.Feature.signIn.defaultName, occurrence: 0)],
                       "A provider's name is text the source has too; the rest is VaultPass's own")
    }

    func testAddedFieldsKeepTheirSectionAndUnreadableLayoutsStay() throws {
        var received = DraftVaultItem(login("theirs"))
        var layout = CustomFieldSectionDraft([])
        layout.appendField(DraftCustomField(field("Account", "7")), section: layout.addSection(named: "Bank"))
        received.metadataFields = layout.fields()
        var source = entry(login("theirs"))
        source.draft = received
        func merged(into mine: VaultItem) throws -> DraftVaultItem {
            let found = differences(mine, source)
            XCTAssertEqual(found.map(\.key), [.custom(name: "Account", occurrence: 0)])
            return try XCTUnwrap(CredentialImportMerge.applying(Set(found.map(\.key)), of: found, from: source, to: mine, configuration: .init()))
        }
        let stored = CustomFieldSectionDraft(try merged(into: login()).metadataFields)
        XCTAssertEqual(stored.sections, ["Bank"])
        XCTAssertEqual(stored.section(of: 0), 0)
        let damaged = try merged(into: login(fields: [field(CustomFieldSections.fieldName, "{broken")]))
        XCTAssertEqual(damaged.metadataFields.map(\.value), ["{broken", "7"])
    }

    /// Codex round 1: the addition replaced the linked field, which the preview does not list.
    func testAnAdditionNeverReplacesALinkedFieldOfTheSameName() throws {
        let linked = CustomField(name: "Account", value: nil, type: .linked, linkedId: .loginUsername)
        let mine = login(fields: [linked]), theirs = entry(login("theirs", fields: [field("Account", "7")]))
        let found = differences(mine, theirs)
        XCTAssertEqual(found.map(\.change), [.added])
        let merged = try XCTUnwrap(CredentialImportMerge.applying(Set(found.map(\.key)), of: found, from: theirs, to: mine, configuration: .init()))
        XCTAssertEqual(merged.metadataFields.map(\.customField), [linked, field("Account", "7")])
        XCTAssertEqual(differences(VaultItem(merged), theirs), [])
    }

    func testAChangedPublicKeyIsADifference() {
        func key(_ id: String, _ publicKey: String?) -> VaultItem {
            VaultItem(id: id, name: "Key", isFavorite: false, isDeleted: false, creationDate: t0, revisionDate: t0,
                content: .sshKey(SSHKeyContent(privateKey: "P", publicKey: publicKey, keyFingerprint: nil, notes: nil, customFields: [])))
        }
        XCTAssertEqual(differences(key("mine", "old"), entry(key("theirs", "new"))).map(\.key), [.builtIn("key")])
        XCTAssertEqual(differences(key("mine", "same"), entry(key("theirs", "same"))), [])
    }

    func testCardExpiryAndKeyPairAreReplacedAsOne() throws {
        func card(_ id: String, _ month: String?, _ year: String?) -> VaultItem {
            VaultItem(id: id, name: "Card", isFavorite: false, isDeleted: false, creationDate: t0, revisionDate: t0,
                content: .card(CardContent(cardholderName: nil, brand: nil, number: "4242", expMonth: month, expYear: year, code: nil, notes: nil, customFields: [])))
        }
        let mine = card("mine", "1", "2027"), theirs = entry(card("theirs", "2", "2030"))
        let found = differences(mine, theirs)
        XCTAssertEqual(found.map(\.key), [.builtIn("expiry")])
        let merged = try XCTUnwrap(CredentialImportMerge.applying([.builtIn("expiry")], of: found, from: theirs, to: mine, configuration: .init()))
        guard case .card(let result) = merged.content else { return XCTFail("kind") }
        XCTAssertEqual([result.expMonth, result.expYear, result.number], ["2", "2030", "4242"])
    }

    // MARK: Import run

    private func apply(_ entry: CredentialImportEntry, to vault: MockVaultRepository, choice: CredentialImportFieldChoice? = nil,
                       action: CredentialImportAction = .overwrite(itemID: "mine")) async throws -> CredentialImportResult {
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault), merger: nil, folders: [])
        var options = CredentialImportOptions()
        options.fields[entry.id] = choice
        try await applier.apply([(entry: entry, action: action)], options: options, generation: vault.sessionGeneration) { _ in }
        return applier.result
    }

    private func vault(_ items: [VaultItem]) -> MockVaultRepository {
        let vault = MockVaultRepository()
        vault.storesUpdates = true
        vault.populate(items: items, folders: [], organizations: [], collections: [], syncedAt: t0)
        return vault
    }

    func testAPartialOverwriteIsNotRecordedAsACopy() async throws {
        let theirs = entry(login("theirs", password: "new", notes: "n"))
        let partial = try await apply(theirs, to: vault([login()]), choice: .init(keys: [.builtIn("notes")], isComplete: false))
        XCTAssertEqual(partial.overwritten, [theirs.id])
        XCTAssertEqual(partial.marks.map(\.sourceKey), [nil], "The next import would replace the password kept here")
        let full = try await apply(theirs, to: vault([login()]))
        XCTAssertEqual(full.marks.map(\.sourceKey), ["k"])
    }

    func testAnItemChangedAfterTheReviewIsNotOverwritten() async throws {
        var theirs = entry(login("theirs", password: "new"))
        theirs.overwriteTargets[0].reviewedRevision = t0.addingTimeInterval(-1)
        let store = vault([login()])
        let result = try await apply(theirs, to: store)
        XCTAssertEqual(result.changedDuringReview, [theirs.id])
        XCTAssertEqual(store.updateCallCount, 0)
    }

    /// Codex round 3: the item was written, but the history did not know it.
    func testACancelledPasskeyStepKeepsTheRecordOfTheOverwrite() async throws {
        final class Cancelled: CredentialImportPasskeyMerging {
            func mergeImportedPasskeys(from draft: DraftVaultItem, into itemID: String) async throws -> VaultItem { throw CancellationError() }
        }
        var theirs = entry(login("theirs", password: "new"))
        theirs.origin.passkeyCount = 1
        let store = vault([login()])
        let applier = CredentialImportApplier(vault: store, create: CreateVaultItemUseCaseImpl(repository: store), merger: Cancelled(), folders: [])
        do {
            try await applier.apply([(entry: theirs, action: .overwrite(itemID: "mine"))], options: .init(), generation: store.sessionGeneration) { _ in }
            XCTFail("must stop")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(applier.result.marks, [.init(itemID: "mine", revision: t0.addingTimeInterval(1), sourceKey: "k")])
    }

    func testNothingChosenWritesNothing() async throws {
        let store = vault([login()])
        let result = try await apply(entry(login("theirs", password: "new")), to: store, choice: .init(keys: [], isComplete: false))
        XCTAssertEqual(store.updateCallCount, 0)
        XCTAssertEqual(result.overwritten.count, 1)
        XCTAssertTrue(result.failed.isEmpty)
    }

    // MARK: Targets

    func testReviewOffersEditableItemsOfTheSameAccount() async throws {
        var trashed = login("trashed")
        trashed = VaultItem(id: "trashed", name: "Site", isFavorite: false, isDeleted: true, creationDate: t0, revisionDate: t0, content: trashed.content)
        let hidden = VaultItem(id: "hidden", name: "Site", isFavorite: false, isDeleted: false, creationDate: t0, revisionDate: t0,
                               content: login().content, organizationId: "org", access: ItemAccess(edit: true, viewPassword: false))
        let store = vault([login("other name", name: "Another"), login(), login("other user", username: "you"), trashed, hidden])
        var batch = CredentialImportBatch(drafts: [DraftVaultItem(login("theirs", password: "new"))], pending: [])
        batch.origins = [:]
        let preview = try await CredentialImportReview.preview(batch, vault: store, generation: store.sessionGeneration)
        XCTAssertEqual(preview.entries.first?.overwriteTargets.map(\.itemID), ["mine", "other name"], "Same name first")
    }

    /// Codex round 4: such a card was created a second time and missing from the duplicates menu.
    func testACardWithAKnownNumberIsADuplicateAndTargetsAreToldApart() async throws {
        func card(_ id: String, name: String, number: String, year: String) -> VaultItem {
            var content = ItemContent.card(CardContent(cardholderName: nil, brand: nil, number: number, expMonth: "1", expYear: year,
                                                       code: nil, notes: nil, customFields: []))
            content.updateContext = CipherUpdateContext(state: Preserved())
            return VaultItem(id: id, name: name, isFavorite: false, isDeleted: false, creationDate: t0, revisionDate: t0, content: content)
        }
        let store = vault([card("a", name: "Visa", number: "4242 4242 4242 4242", year: "2027"),
                           card("b", name: "Visa", number: "4000 0000 0000 0002", year: "2028"),
                           card("c", name: "Visa", number: "4000 0000 0000 0002", year: "2028")])
        let batch = CredentialImportBatch(drafts: [DraftVaultItem(card("x", name: "Visa", number: "4242424242424242", year: "2031"))], pending: [])
        let preview = try await CredentialImportReview.preview(batch, vault: store, generation: store.sessionGeneration)
        let received = try XCTUnwrap(preview.entries.first)
        XCTAssertTrue(received.isDuplicate)
        XCTAssertEqual(received.overwriteTargets.first?.itemID, "a", "The same number comes before the same name")
        let titles = received.overwriteTargets.map { CredentialExchangeViewModel.targetTitle($0.itemID, in: received) }
        XCTAssertEqual(Set(titles).count, 3)
        XCTAssertTrue(titles[0].contains("4242"))
        XCTAssertFalse(titles.contains { $0.contains("42424242") }, "Never the full number")
    }
}
