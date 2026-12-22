import XCTest
@testable import VaultPass

@MainActor
final class CredentialTransferHistoryTests: XCTestCase {
    private func note(_ id: String, revision: Date, deleted: Bool = false) -> VaultItem {
        VaultItem(id: id, name: id, isFavorite: false, isDeleted: deleted, creationDate: .distantPast,
                  revisionDate: revision, content: .secureNote(SecureNoteContent(notes: "n", customFields: [])))
    }

    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
    private let t1 = Date(timeIntervalSinceReferenceDate: 2_000)

    // MARK: Planner

    func testExportStatusSeparatesNeverSentUnchangedAndChanged() {
        let sent = CredentialTransferRecord(date: t1, direction: .sent, counterpart: "x", outcome: .handedOff,
                                            marks: [.init(itemID: "same", revision: t0), .init(itemID: "edited", revision: t0)])
        let unknown = CredentialTransferRecord(date: t1, direction: .sent, counterpart: "x", outcome: .resultUnknown,
                                               marks: [.init(itemID: "unsure", revision: t0)])
        let received = CredentialTransferRecord(date: t1, direction: .received, counterpart: "x", outcome: .completed,
                                                marks: [.init(itemID: "fresh", revision: t0)])
        let status = CredentialTransferPlanner.exportStatus(
            items: [note("same", revision: t0), note("edited", revision: t1), note("unsure", revision: t0), note("fresh", revision: t0)],
            records: [sent, unknown, received])
        XCTAssertEqual(status["same"], .unchanged(since: t1, outcome: .handedOff))
        XCTAssertEqual(status["edited"], .changed(since: t1))
        XCTAssertEqual(status["unsure"], .unchanged(since: t1, outcome: .resultUnknown))
        // Receiving an item is not sending it.
        XCTAssertEqual(status["fresh"], .neverSent)
    }

    func testLinksFindTheItemASourceItemWentIntoAndDetectConflicts() {
        let record = CredentialTransferRecord(date: t0, direction: .received, counterpart: "Passwords", outcome: .completed,
            marks: [.init(itemID: "a", revision: t0, sourceKey: "k-a"), .init(itemID: "b", revision: t0, sourceKey: "k-b"),
                    .init(itemID: "c", revision: t0, sourceKey: "k-c"), .init(itemID: "d", revision: t0, sourceKey: "k-d")])
        let links = CredentialTransferPlanner.links(sourceKeys: ["k-a", "k-b", "k-c", "k-d", "k-new"], records: [record],
            items: [note("a", revision: t0), note("b", revision: t1), note("d", revision: t0, deleted: true)])
        XCTAssertEqual(links["k-a"]?.state, .unchanged)
        XCTAssertEqual(links["k-b"]?.state, .changedInVaultPass)
        XCTAssertEqual(links["k-c"]?.state, .missing)
        XCTAssertEqual(links["k-d"]?.state, .missing)
        XCTAssertNil(links["k-new"])
    }

    // MARK: Store

    func testStoreKeepsRecordsPerScopeOnlyOnDiskInTheGivenDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vaultpass-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CredentialTransferHistoryStoreImpl(directory: directory)
        let record = CredentialTransferRecord(date: t0, direction: .sent, counterpart: "the app chosen in macOS",
                                              outcome: .handedOff, marks: [.init(itemID: "item-1", revision: t0)])
        try await store.append(record, scope: "https://vault.example.com\nuser-1")
        let mine = try await store.records(scope: "https://vault.example.com\nuser-1")
        let other = try await store.records(scope: "https://vault.example.com\nuser-2")
        XCTAssertEqual(mine, [record])
        XCTAssertEqual(other, [])
        // A fresh store reads the same file.
        let reread = try await CredentialTransferHistoryStoreImpl(directory: directory).records(scope: "https://vault.example.com\nuser-1")
        XCTAssertEqual(reread, [record])
        let file = try String(contentsOf: directory.appendingPathComponent("credential-transfer-history.json"), encoding: .utf8)
        XCTAssertFalse(file.contains("vault.example.com"), "The server and account appear only as a digest")
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("credential-transfer-history.json").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        try await store.clear(scope: "https://vault.example.com\nuser-1")
        let cleared = try await store.records(scope: "https://vault.example.com\nuser-1")
        XCTAssertEqual(cleared, [])
    }

    func testDamagedHistoryIsReportedAndClearingRecovers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vaultpass-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: directory.appendingPathComponent("credential-transfer-history.json"))
        let store = CredentialTransferHistoryStoreImpl(directory: directory)
        do { _ = try await store.records(scope: "s"); XCTFail("Expected a read failure") } catch {}
        try await store.clear(scope: "s")
        let recovered = try await store.records(scope: "s")
        XCTAssertEqual(recovered, [])
    }

    // MARK: Applier

    private func entry(_ name: String, tags: [String] = [], folder: String? = nil, key: String? = nil) -> CredentialImportEntry {
        var draft = DraftVaultItem.blank(type: .secureNote)
        draft.name = name
        return CredentialImportEntry(draft: draft, isDuplicate: false,
                                     origin: CredentialImportOrigin(sourceKey: key, folderPath: folder, tags: tags))
    }

    func testApplierRecreatesFoldersOnceAndAddsTags() async throws {
        let vault = MockVaultRepository()
        vault.populate(items: [], folders: [Folder(id: "existing", name: "Work")], organizations: [], collections: [], syncedAt: Date())
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault),
                                              merger: nil, folders: try await vault.folders())
        let work = [entry("a", folder: "work"), entry("b", folder: "Home"), entry("c", tags: ["x", "y"], folder: "Home")]
        try await applier.apply(work.map { (entry: $0, action: .create) },
                                options: .init(recreateSourceFolders: true), generation: vault.sessionGeneration) { _ in }
        XCTAssertEqual(applier.result.created.count, 3)
        XCTAssertEqual(applier.result.foldersCreated, 1, "Existing folders are reused case-insensitively")
        XCTAssertEqual(applier.createdFolders.map(\.name), ["Home"])
        guard case .secureNote(let last)? = vault.lastCreatedDraft?.content else { return XCTFail("Expected note") }
        XCTAssertEqual(last.customFields.first { $0.name == "Tags" }?.value, "x, y")
        XCTAssertEqual(applier.result.marks.count, 3)
    }

    private final class Uploader: UploadAttachmentUseCase {
        var error: Error?
        private(set) var uploads: [(cipherID: String, name: String, data: Data)] = []
        func execute(cipherId: String, fileName: String, data: Data) async throws -> Attachment {
            uploads.append((cipherId, fileName, data))
            if let error { throw error }
            return Attachment(id: UUID().uuidString, fileName: fileName, encryptedKey: "", size: data.count,
                              sizeName: "", url: nil, isUploadIncomplete: false)
        }
    }

    private func file(_ name: String) -> CredentialImportAttachment {
        CredentialImportAttachment(id: name, fileName: name, size: 1) { Data(name.utf8) }
    }

    func testApplierUploadsAttachedFilesToTheCreatedItem() async throws {
        let vault = MockVaultRepository(), uploader = Uploader()
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault),
                                              merger: nil, uploader: uploader, folders: [])
        var note = entry("a")
        note.origin.attachments = [file("one"), file("two")]
        try await applier.apply([(entry: note, action: .create)], options: .init(), generation: vault.sessionGeneration) { _ in }
        XCTAssertEqual(uploader.uploads.map(\.name), ["one", "two"])
        XCTAssertEqual(uploader.uploads.first?.data, Data("one".utf8))
        XCTAssertEqual(applier.result.marks.map(\.itemID), [uploader.uploads[0].cipherID])
        XCTAssertEqual(applier.result.attachmentsAdded, 2)
    }

    func testAccountWithoutAttachmentsKeepsItemsAndStopsTrying() async throws {
        let vault = MockVaultRepository(), uploader = Uploader()
        uploader.error = AttachmentError.premiumRequired
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault),
                                              merger: nil, uploader: uploader, folders: [])
        var note = entry("a")
        note.origin.attachments = [file("one"), file("two")]
        try await applier.apply([(entry: note, action: .create)], options: .init(), generation: vault.sessionGeneration) { _ in }
        XCTAssertEqual(uploader.uploads.count, 1)
        XCTAssertEqual(applier.result.created.count, 1)
        XCTAssertTrue(applier.result.failed.isEmpty)
        XCTAssertEqual(applier.result.attachmentFailures.map(\.fileName), ["one", "two"])
    }

    func testAddingAPasskeyLeavesTheExistingLoginOtherwiseAlone() async throws {
        final class Merger: CredentialImportPasskeyMerging {
            func mergeImportedPasskeys(from draft: DraftVaultItem, into itemID: String) async throws -> VaultItem { VaultItem(draft) }
        }
        let vault = MockVaultRepository(), uploader = Uploader()
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault),
                                              merger: Merger(), uploader: uploader, folders: [])
        var login = entry("a")
        login.origin.attachments = [file("one")]
        login.origin.relatedSourceIDs = ["X"]
        try await applier.apply([(entry: login, action: .addPasskeys(itemID: "mine"))],
                                options: .init(knownItems: ["X": "x"]), generation: vault.sessionGeneration) { _ in }
        XCTAssertTrue(uploader.uploads.isEmpty)
        XCTAssertEqual(vault.updateCallCount, 0)
        XCTAssertEqual(applier.result.attachmentFailures.count, 1, "The file left out is reported")
    }

    /// Fix: a link added in the source to an item that was new there too was never made.
    func testLinksToImportedNewAndUnknownItems() {
        func changed(signIn: String? = nil, related: [String] = [], stored: String? = nil, storedRelated: Set<String> = []) -> Bool {
            var origin = CredentialImportOrigin()
            origin.signInSourceID = signIn
            origin.relatedSourceIDs = related
            return CredentialImportIdentity.linksChanged(origin, itemID: "me", signIn: stored, related: storedRelated,
                                                         imported: ["A": "1", "B": "2", "Self": "me"], new: ["N"])
        }
        XCTAssertFalse(changed())
        XCTAssertFalse(changed(signIn: "A", related: ["B", "Self"], stored: "1", storedRelated: ["2"]))
        XCTAssertFalse(changed(related: ["not in the file"]))
        XCTAssertTrue(changed(related: ["N"]))
        XCTAssertTrue(changed(signIn: "N"))
        XCTAssertTrue(changed(related: ["B"]))
        XCTAssertTrue(changed(signIn: "B", stored: "1"))
        XCTAssertTrue(changed(stored: "1"))
    }

    /// Fix: an item deleted here and created again was not known as a link target.
    func testNewAndDeletedItemsAreCreatedByDefault() {
        func created(_ state: CredentialTransferLink.State?, archived: Bool = false, duplicate: Bool = false) -> Bool {
            var item = CredentialImportEntry(draft: entry("x").draft, isDuplicate: duplicate)
            item.origin.isArchived = archived
            item.prior = state.map { CredentialTransferLink(itemID: "1", receivedAt: .distantPast, state: $0) }
            return item.isCreatedByDefault
        }
        XCTAssertTrue(created(nil))
        XCTAssertTrue(created(.missing))
        XCTAssertTrue(created(.missing, archived: true))
        XCTAssertFalse(created(nil, archived: true))
        XCTAssertFalse(created(.missing, duplicate: true))
        XCTAssertFalse(created(.unchanged))
        XCTAssertFalse(created(.changedInVaultPass))
    }

    func testANamedProviderCountsAsContentAndALinkDoesNot() {
        func site(_ value: String) -> VaultItem {
            var draft = entry("site").draft
            draft.metadataFields = [DraftCustomField(CustomField(name: "vaultpass:sign-in-with", value: value, type: .text, linkedId: nil))]
            return VaultItem(draft)
        }
        func fields(_ value: String, keep: Bool) -> Int {
            guard case .secureNote(let note) = CredentialImportIdentity.withoutLinks(site(value), configuration: .init(), keepingSignIn: keep) else { return -1 }
            return note.customFields.count
        }
        XCTAssertEqual(fields("Google", keep: true), 1)
        XCTAssertEqual(fields("item:1", keep: false), 0)
    }

    func testMissingFilesAreFoundByNameSizeAndCount() {
        func stored(_ name: String, _ size: Int) -> Attachment {
            Attachment(id: UUID().uuidString, fileName: name, encryptedKey: "", size: size, sizeName: "", url: nil, isUploadIncomplete: false)
        }
        func received(_ id: String, _ name: String, _ size: Int) -> CredentialImportAttachment {
            CredentialImportAttachment(id: id, fileName: name, size: size) { Data() }
        }
        let files = [received("1", "scan.pdf", 100), received("2", "scan.pdf", 200)]
        let encrypted = CredentialImportAttachment.encryptedSize(100)
        XCTAssertEqual(CredentialImportAttachment.missing(files, from: [stored("scan.pdf", encrypted)]).map(\.id), ["2"])
        XCTAssertEqual(CredentialImportAttachment.missing([files[0], files[0]], from: [stored("scan.pdf", encrypted)]).count, 1)
        XCTAssertEqual(CredentialImportAttachment.missing([files[0]], from: [stored("scan.pdf", 100)]).count, 1, "A plain size is another file")
        XCTAssertEqual(CredentialImportAttachment.missing(files, from: []).count, 2)
    }

    func testApplierLinksItemsCreatedLaterInTheSameRun() async throws {
        let vault = MockVaultRepository()
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault),
                                              merger: nil, folders: [])
        var site = entry("site"), google = entry("google")
        site.origin.sourceItemID = "S"
        site.origin.signInSourceID = "G"
        site.origin.relatedSourceIDs = ["G", "not imported"]
        google.origin.sourceItemID = "G"
        // The mock stores nothing it creates; created items keep their draft's ID.
        vault.populate(items: [VaultItem(site.draft), VaultItem(google.draft)], folders: [], organizations: [], collections: [], syncedAt: Date())
        vault.stubbedUpdateResult = VaultItem(site.draft)
        try await applier.apply([(entry: site, action: .create), (entry: google, action: .create)],
                                options: .init(), generation: vault.sessionGeneration) { _ in }
        let ids = applier.result.itemIDs
        let target = try XCTUnwrap(ids["G"])
        let metadata = try XCTUnwrap(vault.lastUpdatedDraft).itemMetadata(configuration: .init())
        XCTAssertEqual(vault.updateCallCount, 1)
        XCTAssertEqual(metadata.signInItemID, target)
        XCTAssertEqual(metadata.relatedIDs, [target])
        XCTAssertEqual(applier.result.linked, 1)
        XCTAssertEqual(applier.result.linksNotMade, 1)
    }

    func testApplierUsesFirstTagAsFolderWhenAsked() async throws {
        let vault = MockVaultRepository()
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault),
                                              merger: nil, folders: [])
        try await applier.apply([(entry: entry("a", tags: ["Travel/2026", "x"]), action: .create)],
                                options: .init(tagsAsFolder: true), generation: vault.sessionGeneration) { _ in }
        let names = try await vault.folders().map(\.name)
        XCTAssertEqual(names, ["Travel/2026"])
        guard case .secureNote(let note)? = vault.lastCreatedDraft?.content else { return XCTFail("Expected note") }
        XCTAssertFalse(note.customFields.contains { $0.name == "Tags" })
    }

    func testApplierUpdatesTheItemReceivedBeforeKeepingItsPlace() async throws {
        let vault = MockVaultRepository()
        let existing = VaultItem(id: "prior", name: "Old", isFavorite: true, isDeleted: false, creationDate: t0, revisionDate: t0,
            content: .secureNote(SecureNoteContent(notes: "old", customFields: [])), folderId: "folder-1")
        vault.populate(items: [existing], folders: [], organizations: [], collections: [], syncedAt: Date())
        vault.stubbedUpdateResult = existing
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault),
                                              merger: nil, folders: [])
        var received = entry("New name", key: "k")
        received.prior = CredentialTransferLink(itemID: "prior", receivedAt: t0, state: .unchanged, reviewedRevision: t0)
        try await applier.apply([(entry: received, action: .update(itemID: "prior"))],
                                options: .init(folderID: "elsewhere"), generation: vault.sessionGeneration) { _ in }
        XCTAssertEqual(applier.result.updated.count, 1)
        XCTAssertEqual(vault.createCallCount, 0)
        XCTAssertEqual(vault.lastUpdatedDraft?.id, "prior")
        XCTAssertEqual(vault.lastUpdatedDraft?.name, "New name")
        XCTAssertEqual(vault.lastUpdatedDraft?.folderId, "folder-1", "An update never moves the item")
        XCTAssertEqual(applier.result.marks.first?.sourceKey, "k")
    }

    func testApplierDoesNotOverwriteAnItemEditedDuringTheReview() async throws {
        let vault = MockVaultRepository()
        // Reviewed at t0, edited in VaultPass to t1 before the user pressed Import.
        vault.populate(items: [note("prior", revision: t1)], folders: [], organizations: [], collections: [], syncedAt: Date())
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault),
                                              merger: nil, folders: [])
        var received = entry("Theirs", key: "k")
        received.prior = CredentialTransferLink(itemID: "prior", receivedAt: t0, state: .unchanged, reviewedRevision: t0)
        try await applier.apply([(entry: received, action: .update(itemID: "prior"))],
                                options: .init(), generation: vault.sessionGeneration) { _ in }
        XCTAssertEqual(vault.updateCallCount, 0)
        XCTAssertEqual(applier.result.changedDuringReview, [received.id])
        XCTAssertTrue(applier.result.updated.isEmpty)
        XCTAssertTrue(applier.result.marks.isEmpty, "Nothing written, nothing recorded")
        XCTAssertTrue(applier.result.summary.contains("review them again"))
    }

    func testApplierRecordsTheItemAsItEndsUpAfterAddingPasskeysToAnUpdate() async throws {
        let vault = MockVaultRepository()
        vault.populate(items: [note("prior", revision: t0)], folders: [], organizations: [], collections: [], syncedAt: Date())
        vault.stubbedUpdateResult = note("prior", revision: t1)
        let t2 = Date(timeIntervalSinceReferenceDate: 3_000)
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault),
                                              merger: FixedMerger(result: note("prior", revision: t2)), folders: [])
        var draft = DraftVaultItem.blank(type: .secureNote)
        draft.name = "With passkey"
        var received = CredentialImportEntry(draft: draft, isDuplicate: false,
                                             origin: CredentialImportOrigin(sourceKey: "k", passkeyCount: 1))
        received.prior = CredentialTransferLink(itemID: "prior", receivedAt: t0, state: .unchanged, reviewedRevision: t0)
        try await applier.apply([(entry: received, action: .update(itemID: "prior"))],
                                options: .init(), generation: vault.sessionGeneration) { _ in }
        XCTAssertEqual(applier.result.updated, [received.id])
        XCTAssertEqual(applier.result.passkeysNotAdded, 0)
        XCTAssertEqual(applier.result.marks.map(\.revision), [t2],
                       "The history keeps the revision after the merge, so the next transfer sees no false conflict")
    }

    func testAddingPasskeysWithoutAMergerFailsThatItemOnly() async throws {
        let vault = MockVaultRepository()
        let applier = CredentialImportApplier(vault: vault, create: CreateVaultItemUseCaseImpl(repository: vault),
                                              merger: nil, folders: [])
        try await applier.apply([(entry: entry("a"), action: .addPasskeys(itemID: "x")), (entry: entry("b"), action: .create)],
                                options: .init(), generation: vault.sessionGeneration) { _ in }
        XCTAssertEqual(applier.result.failed.count, 1)
        XCTAssertEqual(applier.result.created.count, 1)
    }

    func testLockStopsTheRunAndKeepsWhatWasWritten() async {
        let vault = MockVaultRepository()
        let create = LockingCreate(vault: vault)
        let applier = CredentialImportApplier(vault: vault, create: create, merger: nil, folders: [])
        let generation = vault.sessionGeneration
        do {
            try await applier.apply(["a", "b", "c"].map { (entry: entry($0), action: .create) },
                                    options: .init(), generation: generation) { _ in }
            XCTFail("Expected the lock to stop the import")
        } catch {
            XCTAssertTrue(error is VaultError)
        }
        XCTAssertEqual(applier.result.created.count, 1)
        XCTAssertTrue(applier.result.failed.isEmpty, "A lock is not counted as the item's failure")
        XCTAssertEqual(create.calls, 2)
    }
}

/// Creates the first item, then locks the vault during the second, as a real lock would.
@MainActor
private final class LockingCreate: CreateVaultItemUseCase {
    let vault: MockVaultRepository
    var calls = 0
    init(vault: MockVaultRepository) { self.vault = vault }
    func execute(draft: DraftVaultItem) async throws -> VaultItem {
        calls += 1
        if calls == 2 {
            await vault.clearVault()
            throw VaultError.vaultLocked
        }
        return VaultItem(draft)
    }
}

/// Stands in for the repository's passkey merge and returns the item it was given.
private actor FixedMerger: CredentialImportPasskeyMerging {
    let result: VaultItem
    init(result: VaultItem) { self.result = result }
    func mergeImportedPasskeys(from draft: DraftVaultItem, into itemID: String) async throws -> VaultItem { result }
}
