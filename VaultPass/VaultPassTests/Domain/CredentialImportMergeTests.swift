import CryptoKit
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


    func testImportTemplateMarkerUpdatesOrdinaryNote() throws {
        func note(_ id: String, _ fields: [CustomField]) -> VaultItem {
            VaultItem(id: id, name: "Tool", isFavorite: false, isDeleted: false, creationDate: t0, revisionDate: t0,
                content: .secureNote(SecureNoteContent(notes: "Keep", customFields: fields)))
        }
        let old = note("mine", [])
        let received = entry(note("other", ItemTemplate.softwareLicense.serialize([:], configuration: .init())))
        let changes = differences(old, received)
        let draft = try XCTUnwrap(CredentialImportMerge.applying(Set(changes.map(\.key)), of: changes,
                                                                  from: received, to: old, configuration: .init()))
        XCTAssertEqual(ItemTemplate.parse(draft.metadataFields.map(\.customField), configuration: .init()), .softwareLicense)
    }

    func testDuplicateKeysRespectAccountPathPortAndEmptyUser() {
        let original = CredentialImportIdentity.duplicateKeys(login(uris: ["https://a.example:9000/Work"]))
        XCTAssertFalse(original.isEmpty)
        XCTAssertTrue(original.isDisjoint(with: CredentialImportIdentity.duplicateKeys(login(uris: ["https://a.example:9000/work"]))))
        XCTAssertTrue(original.isDisjoint(with: CredentialImportIdentity.duplicateKeys(login(uris: ["https://a.example:9001/Work"]))))
        XCTAssertTrue(CredentialImportIdentity.duplicateKeys(login(username: nil)).isEmpty)
    }

    func testDuplicateSectionNamesAndFieldKindsSurviveMerge() throws {
        var layout = CustomFieldSectionDraft([])
        for value in ["one", "two"] {
            let index = layout.addSection(named: "Details")
            var custom = DraftCustomField(field("Value", value))
            custom.kind = .password
            layout.appendField(custom, section: index)
        }
        let old = login()
        let received = entry(login("other", fields: layout.fields().map(\.customField)))
        let changes = differences(old, received)
        let saved = try XCTUnwrap(CredentialImportMerge.applying(Set(changes.map(\.key)), of: changes,
                                                                  from: received, to: old, configuration: .init()))
        let result = CustomFieldSectionDraft(saved.metadataFields)
        XCTAssertEqual(result.sections, ["Details", "Details"])
        XCTAssertEqual(result.entries.compactMap(\.section), [0, 1])
        XCTAssertTrue(differences(VaultItem(saved), received).isEmpty)
    }

    func testUnreadableMiddleLayoutPreservesPositions() throws {
        let old = login(fields: [field("A", "1"), field(CustomFieldSections.fieldName, "{bad"), field("B", "2"), field("C", "3")])
        let incoming = entry(login("next", fields: [field("A", "1"), field("B", "changed")]))
        let changes = differences(old, incoming)
        let draft = try XCTUnwrap(CredentialImportMerge.applying(Set(changes.map(\.key)), of: changes,
                                                                  from: incoming, to: old, configuration: .init()))
        XCTAssertEqual(draft.metadataFields.map(\.value), ["1", "{bad", "changed"])
    }

    func testFileVerificationRequiresDistinctCompleteBlobs() {
        let file = CredentialImportAttachment(id: "a", fileName: "f", size: 16) { Data(count: 16) }
        let copy = CredentialImportAttachment(id: "b", fileName: "f", size: 16) { Data(count: 16) }
        let blob = Attachment(id: "x", fileName: "f", encryptedKey: "", size: 81, sizeName: "", url: nil, isUploadIncomplete: false)
        XCTAssertTrue(CredentialImportAttachment.missing([file], from: [blob], verified: ["a": "x"]).isEmpty)
        XCTAssertEqual(CredentialImportAttachment.missing([file, copy], from: [blob], verified: ["a": "x", "b": "x"]), [copy])
    }

    func testFailedFirstReplacementBlocksLaterSiblingDeletion() async throws {
        @MainActor final class Writer: CreateVaultItemUseCase {
            let store: MockVaultRepository
            init(_ store: MockVaultRepository) { self.store = store }
            func execute(draft: DraftVaultItem) async throws -> VaultItem {
                if draft.id == "first" { throw CredentialExchangeError.unavailable }
                return try await store.create(draft)
            }
        }
        let store = vault([login()])
        store.storesCreations = true
        let applier = CredentialImportApplier(vault: store, create: Writer(store), merger: nil, folders: [])
        let work = ["first", "second"].map { (entry: entry(login($0)), action: CredentialImportAction.replace(itemID: "mine")) }
        try await applier.apply(work, options: .init(), generation: store.sessionGeneration) { _ in }
        XCTAssertEqual(applier.result.failed, ["first"])
        XCTAssertEqual(applier.result.replaced, ["second"])
        XCTAssertEqual(store.deleteCallCount, 0)
    }

    func testAuditSection() throws {
        func make(_ names: [String]) -> [CustomField] {
            var layout = CustomFieldSectionDraft([])
            for name in names {
                let index = layout.addSection(named: name)
                layout.appendField(DraftCustomField(field("PIN", name == "Work" ? "11" : "22")), section: index)
            }
            return layout.fields().map(\.customField)
        }
        let old = login(fields: make(["Work", "Home"]))
        let src = entry(login("theirs", fields: make(["Home", "Work"])))
        let changes = differences(old, src)
        guard let out = CredentialImportMerge.applying(Set(changes.map(\.key)), of: changes, from: src, to: old, configuration: .init()) else { return }
        let layout = CustomFieldSectionDraft(out.metadataFields)
        let pairs = layout.entries.compactMap { e in e.section.map { layout.sections[$0] + "=" + (e.field.value ?? "") } }
        XCTAssertEqual(pairs.sorted(), ["Home=22", "Work=11"])
    }

    func testAuditIncompleteBlob() {
        let f = CredentialImportAttachment(id: "a", fileName: "report", size: 16, load: { Data(count: 16) })
        let old = Attachment(id: "x", fileName: "report", encryptedKey: "", size: 81, sizeName: "", url: nil, isUploadIncomplete: true)
        XCTAssertEqual(CredentialImportAttachment.missing([f], from: [old]).count, 1)
    }

    func testAuditPaddedSize() {
        let f = CredentialImportAttachment(id: "a", fileName: "report", size: 31, load: { Data(count: 31) })
        let old = Attachment(id: "x", fileName: "report", encryptedKey: "", size: CredentialImportAttachment.encryptedSize(16), sizeName: "", url: nil, isUploadIncomplete: false)
        XCTAssertEqual(CredentialImportAttachment.missing([f], from: [old]).count, 1)
    }
    func testContentsGiveEveryWebsiteAUniqueRowEvenForEquivalentURLs() {
        let incoming = entry(login(uris: ["https://a.example", "https://A.example:443/", "https://b.example"]))
        let rows = CredentialImportMerge.contents(of: incoming).filter { $0.label == "Website" }
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
    }

    func testFilesAndIconUploadBeforeResolvingForwardSignInLink() async throws {
        let store = vault([]), uploader = IconUploader()
        store.storesCreations = true
        var site = entry(login("site"), target: nil)
        site.origin.signInSourceID = "provider"
        site.origin.attachments = ["a.ovpn", "b.ovpn"].map { name in
            CredentialImportAttachment(id: name, fileName: name, size: 1) { Data([2]) }
        }
        site.origin.icon = CredentialImportAttachment(id: "i", fileName: "i.png", size: 1) { Data([1]) }
        var account = entry(login("account", name: "Provider"), key: "provider", target: nil)
        account.origin.sourceItemID = "provider"
        let applier = CredentialImportApplier(vault: store, create: CreateVaultItemUseCaseImpl(repository: store),
                                              merger: nil, uploader: uploader, processIcon: { $0 }, folders: [])
        try await applier.apply([(site, .create), (account, .create)], options: .init(), generation: store.sessionGeneration) { _ in }
        XCTAssertEqual(uploader.names, ["a.ovpn", "b.ovpn", "vaultpass-icon.png"])
        let saved = try await store.itemDetail(id: site.id)
        XCTAssertEqual(saved.itemMetadata(configuration: .init()).signInItemID, account.id)
        XCTAssertTrue(saved.metadataFields.contains { $0.value == "attachment:stored" })
    }

    func testLockWhileInflatingAttachmentStopsUpload() async throws {
        let store = vault([]), uploader = IconUploader()
        store.storesCreations = true
        var site = entry(login("site"), target: nil)
        site.origin.attachments = [CredentialImportAttachment(id: "a", fileName: "a.txt", size: 1) {
            // The attachment loader runs on a detached task. Finish the lock before returning bytes.
            DispatchQueue.main.sync { store.clearSession() }
            return Data([1])
        }]
        let applier = CredentialImportApplier(vault: store, create: CreateVaultItemUseCaseImpl(repository: store),
                                              merger: nil, uploader: uploader, folders: [])
        do {
            try await applier.apply([(site, .create)], options: .init(), generation: store.sessionGeneration) { _ in }
            XCTFail("Expected a lock")
        } catch VaultError.vaultLocked {}
        XCTAssertTrue(uploader.names.isEmpty)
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

    func testEquivalentTOTPDoesNotReportFalseDifference() throws {
        let mine = login(totp: "JBSWY3DPEHPK3PXP")
        let theirs = entry(login("theirs", totp: "otpauth://totp/Site:me?secret=JBSWY3DPEHPK3PXP&algorithm=SHA1&digits=6&period=30"))
        XCTAssertTrue(differences(mine, theirs).isEmpty)
        XCTAssertEqual(CredentialImportIdentity.signature(name: mine.name, content: mine.content),
                       CredentialImportIdentity.signature(name: theirs.draft.name, content: VaultItem(theirs.draft).content))
        let changed = entry(login("changed", totp: "otpauth://totp/Site:me?secret=GEZDGNBVGY3TQOJQ&algorithm=SHA1&digits=6&period=30"))
        XCTAssertEqual(differences(mine, changed).map(\.key), [.builtIn("totp")])
    }

    func testTagsMergeWithoutRemovingExistingTagsAndReplaceDeduplicates() throws {
        let mine = login(fields: [field("Tags", "Work, Personal")])
        var theirs = entry(login("theirs"))
        theirs.origin.tags = ["work", "Finance"]
        let found = differences(mine, theirs)
        XCTAssertEqual(found.map(\.key), [.tags])
        XCTAssertEqual(found.first?.received, "Finance")
        let merged = try XCTUnwrap(CredentialImportMerge.applying([.tags], of: found, from: theirs, to: mine, configuration: .init()))
        XCTAssertEqual(ItemTags.tags(in: merged.metadataFields.map(\.customField)), ["Work", "Personal", "Finance"])

        // arranged (used by .create and .replace) must also merge/deduplicate Tags rather than appending a second field.
        let replaced = CredentialImportApplier.arranged(theirs, draft: DraftVaultItem(login("new", fields: [field("Tags", "Work")])),
                                                        options: .init(), replacing: mine, folderID: nil)
        XCTAssertEqual(replaced.metadataFields.filter { $0.customField.isItemTagStorage }.count, 1)
        XCTAssertEqual(ItemTags.tags(in: replaced.metadataFields.map(\.customField)), ["Work", "Finance"])
    }

    func testUpdateWithEmptyChosenKeysDoesNotMutateFavorite() async throws {
        let mine = login(password: "old")
        var incoming = login("theirs", password: "new")
        incoming = VaultItem(id: incoming.id, name: incoming.name, isFavorite: true, isDeleted: false,
                             creationDate: t0, revisionDate: t0, content: incoming.content)
        var theirs = entry(incoming)
        theirs.prior = .init(itemID: "mine", receivedAt: t0, state: .unchanged, reviewedRevision: t0)
        let store = vault([mine])
        let result = try await apply(theirs, to: store, choice: .init(keys: [], isComplete: false), action: .update(itemID: "mine"))
        XCTAssertEqual(result.updated, [theirs.id])
        XCTAssertEqual(store.updateCallCount, 0)
        let updated = try await store.itemDetail(id: "mine")
        XCTAssertFalse(updated.isFavorite)
    }

    func testStrippingOneSiteKeepsOnlyTheOtherSitesMatchingSummary() throws {
        let id = Data([1, 2, 3])
        let sites = ["a.example", "b.example"]
        let credentials = sites.map { site in
            CryptoKitPasskeyCredential(id: id, rpId: site, userHandle: Data([1]), userName: "me",
                userDisplayName: "Me", counter: 0, discoverable: true, key: P256.Signing.PrivateKey())
        }
        let summaries = sites.map { PasskeySummary(rpId: $0, userName: "me", creationDate: nil, credentialId: id) }
        var content = ItemContent.login(LoginContent(username: "me", password: nil, uris: [], totp: nil, notes: nil,
                                                     customFields: [], passkeys: summaries))
        content.updateContext = CipherUpdateContext(state: ImportedPasskeys(credentials))
        var draft = DraftVaultItem(VaultItem(id: "site", name: "Site", isFavorite: false, isDeleted: false,
                                             creationDate: t0, revisionDate: t0, content: content))
        XCTAssertEqual(CredentialImportReview.stripPasskeys(&draft) { $0.rpId == sites[0] }, 1)
        guard case .login(let login) = draft.content else { return XCTFail("Expected login") }
        XCTAssertEqual(login.passkeys.compactMap(\.rpId), [sites[1]])
    }

    func testActivePasskeyOnDifferentHostIsDuplicateAndTrashedPasskeyIsNotStripped() async throws {
        let key = P256.Signing.PrivateKey()
        let credID = Data([10, 20, 30, 40])
        let pkSummary = PasskeySummary(rpId: "example.com", userName: "me", creationDate: nil, credentialId: credID, userHandle: Data([1]))
        let cred = CryptoKitPasskeyCredential(id: credID, rpId: "example.com", userHandle: Data([1]),
            userName: "me", userDisplayName: "Me", counter: 0, discoverable: true, key: key)

        // Active holder on a different host/subdomain still marks incoming as duplicate and offers holder as overwrite/replace target.
        var activeContent = ItemContent.login(LoginContent(username: "me", password: "old",
            uris: [LoginURI(uri: "https://login.example.com", matchType: nil)], totp: nil, notes: nil, customFields: [], passkeys: [pkSummary]))
        activeContent.updateContext = CipherUpdateContext(state: Preserved())
        let activeHolder = VaultItem(id: "holder", name: "Holder", isFavorite: false, isDeleted: false, creationDate: t0, revisionDate: t0, content: activeContent)

        var incomingContent = ItemContent.login(LoginContent(username: "me", password: "new",
            uris: [LoginURI(uri: "https://example.com", matchType: nil)], totp: nil, notes: nil, customFields: [], passkeys: [pkSummary]))
        incomingContent.updateContext = CipherUpdateContext(state: ImportedPasskeys([cred]))
        let incomingDraft = DraftVaultItem(VaultItem(id: "incoming", name: "Incoming", isFavorite: false, isDeleted: false,
            creationDate: t0, revisionDate: t0, content: incomingContent, reprompt: 1))

        let activeStore = vault([activeHolder])
        let activePreview = try await CredentialImportReview.preview(CredentialImportBatch(drafts: [incomingDraft], pending: []),
                                                                     vault: activeStore, generation: activeStore.sessionGeneration)
        let activeEntry = try XCTUnwrap(activePreview.entries.first)
        XCTAssertTrue(activeEntry.isDuplicate)
        XCTAssertFalse(activeEntry.isCreatedByDefault)
        XCTAssertEqual(activeEntry.overwriteTargets.map(\.itemID), ["holder"])
        XCTAssertNotNil(activeEntry.replacementDrafts["holder"])
        XCTAssertEqual(activeEntry.draft.reprompt, 1, "stripPasskeys must preserve reprompt")

        // Trashed holder must NOT strip the passkey from incoming import.
        let trashedHolder = VaultItem(id: "trashed", name: "Trashed", isFavorite: false, isDeleted: true, creationDate: t0, revisionDate: t0, content: activeContent)
        let trashStore = vault([trashedHolder])
        let trashPreview = try await CredentialImportReview.preview(CredentialImportBatch(drafts: [incomingDraft], pending: []),
                                                                    vault: trashStore, generation: trashStore.sessionGeneration)
        let trashEntry = try XCTUnwrap(trashPreview.entries.first)
        XCTAssertFalse(trashEntry.isDuplicate)
        XCTAssertEqual(trashEntry.origin.passkeyCount, 0) // origin.passkeyCount starts 0 in raw batch; check draft directly
        guard case .login(let keptLogin) = trashEntry.draft.content else { return XCTFail("Expected login") }
        XCTAssertEqual(keptLogin.passkeys.map(\.credentialId), [credID])
        XCTAssertNotNil(trashEntry.draft.updateContext?.state as? ImportedPasskeys)
    }

    func testURLLessLoginDuplicateDetectionAndMergeTargetSorting() async throws {
        let old = login("old", name: "Work VPN", username: "me", password: "old", uris: [])
        let newer = login("newer", name: "Work VPN", username: "me", password: "new", uris: [])
        let store = vault([old, VaultItem(id: newer.id, name: newer.name, isFavorite: false, isDeleted: false,
                                          creationDate: t0, revisionDate: t0.addingTimeInterval(60), content: newer.content)])
        let incoming = DraftVaultItem(login("incoming", name: "Work VPN", username: "me", password: "updated", uris: []))
        let preview = try await CredentialImportReview.preview(CredentialImportBatch(drafts: [incoming], pending: []),
                                                               vault: store, generation: store.sessionGeneration)
        let received = try XCTUnwrap(preview.entries.first)
        XCTAssertTrue(received.isDuplicate)
        XCTAssertEqual(received.overwriteTargets.first?.itemID, "newer")

        // Deterministic mergeTarget sorting (same name first, then newest revision).
        let otherName = VaultItem(id: "other", name: "Other", isFavorite: false, isDeleted: false,
                                  creationDate: t0, revisionDate: t0.addingTimeInterval(120),
                                  content: login("other", name: "Other", uris: ["https://s.example"]).content)
        let sameName = VaultItem(id: "same", name: "Exact", isFavorite: false, isDeleted: false,
                                 creationDate: t0, revisionDate: t0,
                                 content: login("same", name: "Exact", uris: ["https://s.example"]).content)
        let mergeStore = vault([otherName, sameName])
        var mergeBatch = CredentialImportBatch(drafts: [DraftVaultItem(login("pk", name: "Exact", uris: ["https://s.example"]))], pending: [])
        mergeBatch.origins[mergeBatch.drafts[0].id] = CredentialImportOrigin(passkeyCount: 1)
        let mergePreview = try await CredentialImportReview.preview(mergeBatch, vault: mergeStore, generation: mergeStore.sessionGeneration)
        XCTAssertEqual(mergePreview.entries.first?.mergeTarget?.itemID, "same")
    }
}
