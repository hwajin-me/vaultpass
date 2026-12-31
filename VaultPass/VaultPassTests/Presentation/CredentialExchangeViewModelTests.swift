import Combine
import XCTest
@testable import VaultPass

@MainActor
final class CredentialExchangeViewModelTests: XCTestCase {

    func testHistoryReadFinishingAfterLockIsDiscarded() async {
        let history = HistoryFixture([.init(date: Date(), direction: .sent, counterpart: "fixture",
                                            outcome: .handedOff, marks: [])])
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(), importer: PreviewFixture(entries: []),
            exporter: ExportFailureFixture(), create: BulkCreateFixture(), history: history,
            destination: { [destination = self.scope] in destination })
        await history.onRead { model.locked() }
        await model.loadHistory()
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertEqual(model.accessBlock, .locked)
    }

    func testTrashCompletionCannotReappearAfterLock() async throws {
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(), importer: PreviewFixture(entries: []),
                                               exporter: ExportFailureFixture(), create: BulkCreateFixture())
        let finished = expectation(description: "Simulated file action")
        model.trashCompletedFile(.init(url: URL(fileURLWithPath: "/fixture")) { _ in
            model.locked()
            finished.fulfill()
        })
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertNil(model.completion)
    }

    func testPausedLinkRetriesOnlyTheLink() async throws {
        let vault = MockVaultRepository()
        vault.storesCreations = true
        vault.storesUpdates = true
        vault.stubbedUpdateError = URLError(.networkConnectionLost)
        var first = CredentialImportEntry(draft: draft("First"), isDuplicate: false)
        var second = CredentialImportEntry(draft: draft("Second"), isDuplicate: false)
        first.origin.relatedSourceIDs = ["second"]
        second.origin.sourceItemID = "second"
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: [first, second]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        model.receive(token: UUID())
        await settle(model)
        model.perform()
        await settle(model)
        XCTAssertEqual(vault.createCallCount, 2)
        XCTAssertEqual(model.selection, [first.id])
        vault.stubbedUpdateError = nil
        model.returnToReview()
        model.perform()
        await settle(model)
        XCTAssertEqual(vault.createCallCount, 2)
        XCTAssertEqual(vault.populatedItems.first { $0.id == first.id }?.itemMetadata.relatedIDs, [second.id])
    }

    func testFileTimeoutResumesSavedBodyWithoutSecondCreate() async throws {
        try await interruptedFile(edit: false, error: URLError(.timedOut))
    }

    func testRolledBackUploadResumesWithoutSecondCreate() async throws {
        try await interruptedFile(edit: false, error: AttachmentTransferError.uploadFailedRolledBack)
    }

    func testResumeRefusesRemoteBodyChange() async throws {
        try await interruptedFile(edit: true, error: URLError(.timedOut))
    }

    private func interruptedFile(edit: Bool, error: Error) async throws {
        @MainActor final class Upload: UploadAttachmentUseCase {
            var attempts = 0
            var failure: Error = URLError(.timedOut)
            func execute(cipherId: String, fileName: String, data: Data) async throws -> Attachment {
                attempts += 1
                if attempts == 1 { throw failure }
                return Attachment(id: "blob", fileName: fileName, encryptedKey: "", size: 65,
                                  sizeName: "", url: nil, isUploadIncomplete: false)
            }
        }
        let vault = MockVaultRepository(), upload = Upload()
        upload.failure = error
        vault.storesCreations = true
        var entry = CredentialImportEntry(draft: draft("Files"), isDuplicate: false)
        entry.origin.attachments = [.init(id: "blob", fileName: "a.txt", size: 1) { Data([8]) }]
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: [entry]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault), uploader: upload)
        model.receive(token: UUID())
        await settle(model)
        model.perform()
        await settle(model)
        XCTAssertEqual(vault.createCallCount, 1)
        XCTAssertEqual(model.selection, [entry.id])
        XCTAssertEqual(model.preview?.entries.first?.continuation?.itemID, entry.id)
        if edit {
            var changed = entry.draft
            changed.name = "Changed on another device"
            vault.populate(items: [VaultItem(changed)], folders: [], organizations: [], collections: [], syncedAt: Date())
        }
        model.returnToReview()
        model.perform()
        await settle(model)
        XCTAssertEqual(vault.createCallCount, 1)
        if edit {
            XCTAssertEqual(upload.attempts, 1)
            XCTAssertTrue(model.selection.isEmpty)
            XCTAssertNil(model.preview?.entries.first?.continuation)
            XCTAssertEqual(vault.populatedItems.first?.name, "Changed on another device")
            return
        }
        XCTAssertEqual(upload.attempts, 2)
        XCTAssertFalse(model.isPresented)
    }

    func testMissingExportFileRetainsOriginal() async {
        let (model, vault, _) = await replaceReview { $0.origin.missingAttachments = 1 }
        model.resolveDuplicates(.replace)
        model.perform()
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(vault.createCallCount, 1)
        XCTAssertEqual(vault.permanentDeleteCallCount, 0)
        XCTAssertTrue(vault.populatedItems.contains { $0.id == "mine" && !$0.isDeleted })
    }

    func testDeleteRefusalRestoresIncomingReferences() async {
        let linked = VaultItem(id: "linked", name: "Linked", isFavorite: false, isDeleted: false, creationDate: .distantPast,
            revisionDate: .distantPast, content: .secureNote(SecureNoteContent(notes: nil, customFields: [
                CustomField(name: FieldIntegrations.current.related.fieldName, value: "mine", type: .text, linkedId: nil)])))
        let (model, vault, _) = await replaceReview([linked])
        vault.stubbedDeleteError = VaultError.itemNotFound("mine")
        model.resolveDuplicates(.replace)
        model.perform()
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(vault.deleteCallCount, 1)
        XCTAssertEqual(vault.updateCallCount, 2)
        XCTAssertEqual(vault.populatedItems.first { $0.id == "linked" }?.itemMetadata.relatedIDs, ["mine"])
    }

    func testAuditMissingSignIn() async throws {
        let (model, vault, _) = await replaceReview { $0.origin.signInSourceID = "absent" }
        model.resolveDuplicates(.replace)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(vault.createCallCount, 1)
        XCTAssertEqual(vault.permanentDeleteCallCount, 0)
    }

    func testAuditBatch() async throws {
        let vault = MockVaultRepository()
        vault.storesCreations = true
        vault.storesUpdates = true
        let original = login("mine", password: "old")
        func row(_ id: String, _ body: String) -> VaultItem {
            var content = ItemContent.secureNote(SecureNoteContent(notes: body, customFields: []))
            content.updateContext = original.content.updateContext
            return VaultItem(id: id, name: "Work", isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: .distantPast, content: content)
        }
        vault.populate(items: [row("A", "mine")], folders: [], organizations: [], collections: [], syncedAt: Date())
        let batch = CredentialImportBatch(drafts: [DraftVaultItem(row("B", "other")), DraftVaultItem(row("C", "other"))], pending: [])
        let p = try await CredentialImportReview.preview(batch, vault: vault, generation: vault.sessionGeneration)
        XCTAssertEqual(p.entries.map(\.isInBatchDuplicate), [false, true])
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: p.entries),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        model.receive(token: UUID())
        await settle(model)
        model.resolveDuplicates(.replace)
        model.perform()
        if model.confirmingOverwrite {
            model.confirmOverwrite()
        }
        await settle(model)
        XCTAssertTrue(vault.populatedItems.contains { $0.id == "A" })
        XCTAssertEqual(vault.permanentDeleteCallCount, 0)
    }

    func testAuditResumeLink() async throws { try await auditLink(interrupt: true) }
    func testAuditControl() async throws { try await auditLink(interrupt: false) }
    private func auditLink(interrupt: Bool) async throws {
        @MainActor final class Writer: CreateVaultItemUseCase {
            let vault = MockVaultRepository()
            var stop: () -> Void = {}
            func execute(draft: DraftVaultItem) async throws -> VaultItem {
                let item = try await vault.create(draft)
                if vault.createCallCount == 1 { stop() }
                return item
            }
        }
        let writer = Writer()
        let vault = writer.vault
        vault.storesUpdates = true
        vault.storesCreations = true
        var a = CredentialImportEntry(draft: draft("A"), isDuplicate: false)
        var b = CredentialImportEntry(draft: draft("B"), isDuplicate: false)
        a.origin.sourceItemID = "a"
        a.origin.relatedSourceIDs = ["b"]
        b.origin.sourceItemID = "b"
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: [a, b]),
            exporter: ExportFailureFixture(), create: writer)
        if interrupt { writer.stop = { [weak model] in model?.stopImport() } }
        model.receive(token: UUID())
        await settle(model)
        model.perform()
        await settle(model)
        if interrupt {
            XCTAssertEqual(vault.createCallCount, 1)
            model.returnToReview()
            model.perform()
            await settle(model)
        }
        XCTAssertEqual(vault.createCallCount, 2)
        let target = try XCTUnwrap(vault.populatedItems.first { $0.name == "B" })
        XCTAssertEqual(vault.populatedItems.first { $0.name == "A" }?.itemMetadata.relatedIDs, [target.id])
    }

    func testAuditURLLess() async throws {
        func item(_ id: String, _ password: String) -> VaultItem {
            let content = ItemContent.login(LoginContent(username: "user", password: password, uris: [], totp: nil, notes: nil, customFields: []))
            return VaultItem(id: id, name: "Site", isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: .distantPast, content: content)
        }
        let vault = MockVaultRepository()
        let batch = CredentialImportBatch(drafts: [DraftVaultItem(item("a", "first"))], pending: [])
        let p = try await CredentialImportReview.preview(batch, vault: vault, generation: vault.sessionGeneration)
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: p.entries),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        model.receive(token: UUID())
        await settle(model)
        vault.populate(items: [item("b", "second")], folders: [], organizations: [], collections: [], syncedAt: Date())
        let revised = try await CredentialImportReview.preview(batch, vault: vault, generation: vault.sessionGeneration)
        XCTAssertEqual(revised.entries.first?.isDuplicate, true)
        model.perform()
        await settle(model)
        XCTAssertEqual(vault.createCallCount, 0)
    }
    func testEmptyExportReviewNamesEverySkippedKind() {
        XCTAssertEqual(CredentialExchangeViewModel.exportSummary(items: []),
            "Exports: 0 logins, 0 cards, 0 secure notes, 0 identities, 0 SSH keys and 0 passkeys. Skips: 0 attachments. Anything that cannot be converted is listed after the export.")
    }

    private func draft(_ name: String) -> DraftVaultItem {
        var draft = DraftVaultItem.blank(type: .secureNote)
        draft.name = name
        return draft
    }

    private func settle(_ model: CredentialExchangeViewModel, timeout: TimeInterval = 2) async {
        let done = expectation(description: "Exchange operation completed")
        let observation = model.$busy.dropFirst().filter { !$0 }.prefix(1).sink { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: timeout)
        withExtendedLifetime(observation) {}
    }

    func testHubNoticeNamesWhatActuallyBlocksTransfers() async {
        let vault = MockVaultRepository()
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: []),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault),
            destination: { CredentialExchangeDestination(server: "vault.example", account: "user@example.com", scope: "scope") })
        // Not known yet: say nothing rather than guess.
        XCTAssertNil(model.accessNotice)
        // Unlocked but offline: the notice must not ask to unlock.
        vault.offlineReadOnly = true
        await model.refreshAccess()
        XCTAssertEqual(model.accessNotice, "This vault is offline and read-only. Connect and sync to import or send credentials.")
        vault.offlineReadOnly = false
        await model.refreshAccess()
        XCTAssertNil(model.accessNotice)
        model.locked()
        XCTAssertEqual(model.accessNotice, "Unlock your vault to import or send credentials.")

        let signedOut = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: []),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        vault.offlineReadOnly = true
        await signedOut.refreshAccess()
        XCTAssertEqual(signedOut.accessNotice, "Sign in to an account to import or send credentials.")
    }

    func testReviewExcludesDuplicatesAndCreatesOnlySelectedDestination() async {
        let vault = MockVaultRepository()
        let first = draft("First")
        let duplicate = draft("Duplicate")
        let model = CredentialExchangeViewModel(vault: vault,
            importer: PreviewFixture(entries: [.init(draft: first, isDuplicate: false),
                                               .init(draft: duplicate, isDuplicate: true)]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        model.receive(token: UUID())
        await settle(model)
        XCTAssertEqual(model.selection, [first.id])
        model.folderID = "selected-folder"
        model.perform()
        await settle(model)
        XCTAssertEqual(vault.createCallCount, 1)
        XCTAssertEqual(vault.lastCreatedDraft?.name, "First")
        XCTAssertEqual(vault.lastCreatedDraft?.folderId, "selected-folder")
        // Without problems the import closes by itself; what was not selected stays out.
        XCTAssertFalse(model.isPresented)
        model.sheetClosed()
        XCTAssertNil(model.preview)
        XCTAssertEqual(model.completion?.summary, "Imported 1 new.")
    }

    func testPeerClaimDuringRefreshStopsBeforeWritingAndReleasesClaim() async {
        let peer = ImportPeerFixture()
        let create = NetworkCreateFixture([])
        let received = draft("First")
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(),
            importer: PreviewFixture(entries: [.init(draft: received, isDuplicate: false)]),
            exporter: ExportFailureFixture(), create: create)
        model.importCoordination = peer
        model.refreshForImport = { peer.peerImporting = true }
        model.receive(token: UUID())
        await settle(model)
        model.perform()
        await settle(model)
        XCTAssertNil(peer.token)
        XCTAssertTrue(create.attempts.isEmpty)
        XCTAssertEqual(model.selection, [received.id])
        XCTAssertEqual(model.errorMessage, CredentialExchangeError.peerImport.localizedDescription)
        peer.peerImporting = false
        model.refreshForImport = nil
        model.perform()
        await settle(model)
        XCTAssertEqual(create.attempts, [received.id])
        XCTAssertNil(peer.token)
    }

    func testPeerArrivingMidRunLeavesUnstartedItemsSelected() async {
        let peer = ImportPeerFixture()
        let create = NetworkCreateFixture([])
        create.didSave = { peer.peerImporting = true }
        let received = [draft("First"), draft("Second")]
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(),
            importer: PreviewFixture(entries: received.map { .init(draft: $0, isDuplicate: false) }),
            exporter: ExportFailureFixture(), create: create)
        model.importCoordination = peer
        model.receive(token: UUID())
        await settle(model)
        model.perform()
        await settle(model)
        XCTAssertEqual(create.attempts, [received[0].id])
        XCTAssertEqual(model.selection, [received[1].id])
        XCTAssertTrue(model.message?.contains("another device") == true || model.message?.contains("Another device") == true)
        XCTAssertNil(peer.token)
    }

    func testAnotherDeviceCreatedTheItemAfterReview() async {
        let vault = MockVaultRepository()
        let received = draft("Shared")
        let model = CredentialExchangeViewModel(vault: vault,
            importer: PreviewFixture(entries: [.init(draft: received, isDuplicate: false)]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        model.receive(token: UUID())
        await settle(model)
        vault.populate(items: [VaultItem(draft("Shared"))], folders: [], organizations: [], collections: [], syncedAt: Date())
        model.perform()
        await settle(model)
        XCTAssertEqual(vault.createCallCount, 0)
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertNotNil(model.errorMessage)
    }

    func testRetryOnlyWhenConnectionWasNeverEstablished() async {
        let received = draft("First")
        let create = NetworkCreateFixture([.cannotConnectToHost, .notConnectedToInternet])
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(),
            importer: PreviewFixture(entries: [.init(draft: received, isDuplicate: false)]),
            exporter: ExportFailureFixture(), create: create)
        model.receive(token: UUID())
        await settle(model)
        model.perform()
        await settle(model, timeout: 6)
        XCTAssertEqual(create.attempts, [received.id, received.id, received.id])
        XCTAssertFalse(model.isPresented)
    }

    func testOfflineRetryExhaustionLeavesRemainingItemsForResume() async {
        let received = [draft("First"), draft("Second")]
        let create = NetworkCreateFixture(Array(repeating: .notConnectedToInternet, count: 3))
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(),
            importer: PreviewFixture(entries: received.map { .init(draft: $0, isDuplicate: false) }),
            exporter: ExportFailureFixture(), create: create)
        model.receive(token: UUID())
        await settle(model)
        model.perform()
        await settle(model, timeout: 6)
        XCTAssertEqual(create.attempts, Array(repeating: received[0].id, count: 3))
        XCTAssertEqual(model.selection, Set(received.map(\.id)))
        model.returnToReview()
        model.perform()
        await settle(model)
        XCTAssertEqual(Array(create.attempts.suffix(2)), received.map(\.id))
    }

    func testLostResponsePausesAndResumesOnlyUntouchedItems() async {
        let received = [draft("Maybe saved"), draft("Next")]
        let create = NetworkCreateFixture([.networkConnectionLost])
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(),
            importer: PreviewFixture(entries: received.map { .init(draft: $0, isDuplicate: false) }),
            exporter: ExportFailureFixture(), create: create)
        model.receive(token: UUID())
        await settle(model)
        model.perform()
        await settle(model)
        XCTAssertEqual(create.attempts, [received[0].id])
        XCTAssertEqual(model.selection, [received[1].id])
        model.returnToReview()
        model.perform()
        await settle(model)
        XCTAssertEqual(create.attempts, received.map(\.id))
        XCTAssertTrue(model.isPresented, "The uncertain write still needs review")
        XCTAssertEqual(model.preview?.entries.map(\.id), [received[0].id])
    }

    func testPartialFailureRetainsOnlyUncreatedItemsForRetry() async {
        let first = draft("First")
        let second = draft("Second")
        let create = PartialCreateFixture()
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(),
            importer: PreviewFixture(entries: [first, second].map { .init(draft: $0, isDuplicate: false) }),
            exporter: ExportFailureFixture(), create: create)
        model.receive(token: UUID())
        await settle(model)
        model.perform()
        await settle(model)
        XCTAssertEqual(create.createdIDs, [first.id])
        XCTAssertEqual(model.selection, [second.id])
        // One failed item never stops the rest; it is reported and stays selected.
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.message, "Imported 1 new. 1 failed; failed items remain selected for retry.")
        model.perform()
        await settle(model)
        XCTAssertEqual(create.createdIDs, [first.id, second.id])
        XCTAssertFalse(model.isPresented)
    }

    func testExportRuntimeFailureIsSurfacedAndLockClearsSelection() async {
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(), importer: PreviewFixture(entries: []),
            exporter: ExportFailureFixture(), create: PartialCreateFixture())
        await model.refreshAccess()
        model.open(.exporting)
        model.selection = ["selected"]
        model.perform()
        await settle(model)
        XCTAssertEqual(model.errorMessage, CredentialExchangeError.unavailable.localizedDescription)
        model.locked()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.exportItems.isEmpty)
        XCTAssertFalse(model.isPresented)
    }

    func testDeferredReplacementProgress() {
        let entries = ["A", "B"].map { CredentialImportEntry(draft: draft($0), isDuplicate: false) }
        let run = CredentialImportProgress(entries.map { ($0, "Replace") })
        for entry in entries { run.handle(.started(entryID: entry.id)) }
        XCTAssertEqual(run.title, "Importing 2 of 2")
        XCTAssertEqual(run.completed, 0)
        run.handle(.linking)
        XCTAssertFalse(run.canStop)
        run.finish()
        run.handle(.finished(entryID: entries[0].id, .done))
        XCTAssertEqual(run.completed, 0)
    }

    func testImport5000ItemsPublishesOneBulkPreviewRemoval() async {
        let entries = (0..<5000).map { CredentialImportEntry(draft: draft("Item \($0)"), isDuplicate: false) }
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(),
            importer: PreviewFixture(entries: entries), exporter: ExportFailureFixture(),
            create: BulkCreateFixture())
        model.receive(token: UUID())
        await settle(model, timeout: 20)
        var previewUpdates = 0
        let observation = model.$preview.dropFirst().sink { _ in previewUpdates += 1 }
        model.perform()
        await settle(model, timeout: 20)
        withExtendedLifetime(observation) {}
        XCTAssertFalse(model.isPresented)
        XCTAssertLessThanOrEqual(previewUpdates, 2, "One pass for the successful IDs and one for closing, not one per item")
    }

    func testOfflineReviewCannotCreate() async {
        let vault = MockVaultRepository()
        vault.offlineReadOnly = true
        let model = CredentialExchangeViewModel(vault: vault,
            importer: PreviewFixture(entries: [.init(draft: draft("First"), isDuplicate: false)]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        model.receive(token: UUID())
        await settle(model)
        XCTAssertTrue(model.readOnly)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.preview)
        XCTAssertEqual(vault.createCallCount, 0)
    }

    // MARK: - Repeat transfers, destination, history

    private let scope = CredentialExchangeDestination(server: "vault.example.com", account: "a@example.com",
                                                      scope: "https://vault.example.com\nuser")

    private func note(_ id: String, _ text: String, revision: Date) -> VaultItem {
        VaultItem(id: id, name: id, isFavorite: false, isDeleted: false, creationDate: .distantPast, revisionDate: revision,
                  content: .secureNote(SecureNoteContent(notes: text, customFields: [])))
    }

    private func received(_ name: String, _ text: String, key: String) -> CredentialImportEntry {
        let draft = DraftVaultItem(VaultItem(id: UUID().uuidString, name: name, isFavorite: false, isDeleted: false,
            creationDate: Date(), revisionDate: Date(), content: .secureNote(SecureNoteContent(notes: text, customFields: []))))
        return CredentialImportEntry(draft: draft, isDuplicate: true, origin: CredentialImportOrigin(sourceKey: key))
    }

    func testRepeatTransferUpdatesUntouchedItemsAndSkipsConflictsAndUnchanged() async throws {
        let t0 = Date(timeIntervalSinceReferenceDate: 100)
        let vault = MockVaultRepository()
        vault.populate(items: [note("same", "a", revision: t0), note("untouched", "old", revision: t0),
                               note("edited", "mine", revision: Date(timeIntervalSinceReferenceDate: 200))],
                       folders: [], organizations: [], collections: [], syncedAt: Date())
        let history = HistoryFixture([CredentialTransferRecord(date: t0, direction: .received, counterpart: "Passwords",
            outcome: .completed,
            marks: [.init(itemID: "same", revision: t0, sourceKey: "k1"), .init(itemID: "untouched", revision: t0, sourceKey: "k2"),
                    .init(itemID: "edited", revision: t0, sourceKey: "k3")])])
        let entries = [received("same", "a", key: "k1"), received("untouched", "new", key: "k2"), received("edited", "theirs", key: "k3")]
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: entries),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault),
            history: history, destination: { [destination = self.scope] in destination })
        model.receive(token: UUID())
        await settle(model)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.draft.name, $0.id) })
        XCTAssertEqual(model.selection, [byName["untouched"]!], "Only the item changed at the source and untouched in VaultPass")
        XCTAssertEqual(model.actions[byName["untouched"]!], .update(itemID: "untouched"))
        XCTAssertEqual(model.actions[byName["edited"]!], .update(itemID: "edited"))
        let rows = Dictionary(uniqueKeysWithValues: model.reviewRows.map { ($0.draft.name, model.status(for: $0)) })
        XCTAssertEqual(rows["same"], "Unchanged since last transfer")
        XCTAssertEqual(rows["edited"], "Conflict: edited in VaultPass since received")
        // The confirmed destination is required before anything is written.
        XCTAssertFalse(model.canProceed)
        model.destinationConfirmed = true
        vault.stubbedUpdateResult = note("untouched", "new", revision: Date(timeIntervalSinceReferenceDate: 300))
        model.perform()
        await settle(model)
        XCTAssertEqual(vault.updateCallCount, 1)
        XCTAssertEqual(vault.createCallCount, 0)
        let stored = await history.stored
        let lastScope = await history.lastScope
        XCTAssertEqual(stored.last?.direction, .received)
        XCTAssertEqual(stored.last?.marks.map(\.sourceKey), ["k2"])
        XCTAssertEqual(lastScope, scope.scope)
    }

    // MARK: Overwriting duplicates

    private final class Preserved: CipherPreservedState { let hasUnreadableFields = false }

    private func login(_ id: String, password: String, notes: String? = nil, reprompt: Int = 0) -> VaultItem {
        var content = ItemContent.login(LoginContent(username: "me", password: password,
            uris: [LoginURI(uri: "https://a.example", matchType: nil)], totp: nil, notes: notes, customFields: []))
        content.updateContext = CipherUpdateContext(state: Preserved())
        let date = Date(timeIntervalSinceReferenceDate: 100)
        return VaultItem(id: id, name: "Site", isFavorite: false, isDeleted: false, creationDate: date, revisionDate: date,
                         content: content, reprompt: reprompt)
    }

    private func overwriteReview(_ existing: VaultItem, entries: Int = 1, verify: (@MainActor (Data) async throws -> Void)? = nil)
        async -> (CredentialExchangeViewModel, MockVaultRepository) {
        let vault = MockVaultRepository()
        vault.storesUpdates = true
        vault.populate(items: [existing], folders: [], organizations: [], collections: [], syncedAt: Date())
        let received = (0..<entries).map { index in
            var entry = CredentialImportEntry(draft: DraftVaultItem(login("theirs\(index)", password: "new\(index)", notes: "n")), isDuplicate: true)
            entry.overwriteTargets = [.init(itemID: existing.id, name: "Site")]
            return entry
        }
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: received),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault), verifyPassword: verify)
        model.receive(token: UUID())
        await settle(model)
        return (model, vault)
    }

    private func password(_ vault: MockVaultRepository) -> String? {
        guard case .login(let login)? = vault.populatedItems.first?.content else { return nil }
        return login.password
    }

    func testDuplicateIsOverwrittenOnlyAfterConfirmingExactlyThatChoice() async throws {
        let (model, vault) = await overwriteReview(login("mine", password: "old"))
        let entry = try XCTUnwrap(model.preview?.entries.first)
        XCTAssertTrue(model.selection.isEmpty, "Duplicates start unselected")
        XCTAssertEqual(model.status(for: entry), "Duplicate · 2 differences")
        model.resolveDuplicates(.overwrite)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        XCTAssertEqual(vault.updateCallCount, 0)
        model.confirmingOverwrite = false
        // Cancelled, then another choice: what was confirmed before must not cover it.
        model.setChosen([.builtIn("notes")], for: entry)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(vault.updateCallCount, 1)
        XCTAssertEqual(password(vault), "old", "A field left off keeps its value")
        XCTAssertFalse(model.isPresented)
    }

    func testChangingFromOverwriteToReplaceNeedsANewConfirmation() async throws {
        let (model, vault) = await overwriteReview(login("mine", password: "old"))
        let entry = try XCTUnwrap(model.preview?.entries.first)
        model.chooseAction(.overwrite(itemID: "mine"), for: entry)
        XCTAssertEqual(model.selection, [entry.id])
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.chooseAction(.replace(itemID: "mine"), for: entry)
        model.confirmingOverwrite = false
        model.confirmOverwrite()
        XCTAssertTrue(model.confirmingOverwrite)
        XCTAssertEqual(model.replaceCount, 1)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(vault.createCallCount, 0)
        XCTAssertEqual(vault.deleteCallCount, 0)
    }

    func testTwoEntriesForOneItemDoNotOverwriteEachOther() async throws {
        let (model, vault) = await overwriteReview(login("mine", password: "old"), entries: 2)
        model.resolveDuplicates(.overwrite)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(vault.updateCallCount, 1)
        XCTAssertEqual(password(vault), "new0")
        XCTAssertEqual(model.preview?.entries.count, 1)
        XCTAssertTrue(model.selection.isEmpty)
        let rest = try XCTUnwrap(model.preview?.entries.first)
        XCTAssertEqual(model.previewFields(for: rest).map(\.current), ["new0"], "Compared with the item as it is now")
    }

    // MARK: Replacing, progress and the way home

    private func replaceReview(_ others: [VaultItem] = [], existing: VaultItem? = nil, change: (inout CredentialImportEntry) -> Void = { _ in })
        async -> (CredentialExchangeViewModel, MockVaultRepository, CredentialImportEntry) {
        let mine = existing ?? login("mine", password: "old")
        let vault = MockVaultRepository()
        vault.storesUpdates = true
        vault.storesCreations = true
        vault.populate(items: [mine] + others, folders: [], organizations: [], collections: [], syncedAt: Date())
        var entry = CredentialImportEntry(draft: DraftVaultItem(login("theirs", password: "new")), isDuplicate: true)
        entry.overwriteTargets = [.init(itemID: mine.id, name: "Site")]
        change(&entry)
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: [entry]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        model.receive(token: UUID())
        await settle(model)
        return (model, vault, model.preview?.entries.first ?? entry)
    }

    func testReplaceDeletesTheExistingItemForGoodOnlyAfterConfirmation() async throws {
        let (model, vault, entry) = await replaceReview()
        XCTAssertTrue(model.options(for: entry).contains(.replace(itemID: "mine")))
        model.resolveDuplicates(.replace)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        XCTAssertEqual(model.replaceCount, 1)
        XCTAssertEqual(model.overwriteCount, 0)
        XCTAssertEqual(vault.createCallCount, 0)
        XCTAssertEqual(vault.deleteCallCount, 0)
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(vault.populatedItems.map(\.id), ["theirs"], "Neither in the vault nor in the Trash")
        XCTAssertEqual(vault.permanentDeleteCallCount, 1)
        XCTAssertFalse(model.isPresented)
    }

    func testAFailedReplacementKeepsTheExistingItem() async throws {
        let (model, vault, _) = await replaceReview()
        vault.stubbedCreateError = CredentialExchangeError.unavailable
        model.resolveDuplicates(.replace)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(vault.populatedItems.map(\.id), ["mine"])
        XCTAssertEqual(vault.deleteCallCount, 0)
        XCTAssertTrue(model.isPresented, "A problem keeps the result on screen")
        XCTAssertEqual(model.progress?.rows.first?.state, .failed)
        model.returnToReview()
        XCTAssertNil(model.progress)
        XCTAssertEqual(model.preview?.entries.count, 1)
    }

    func testAReplacedItemThatCannotBeDeletedForGoodIsReported() async throws {
        let (model, vault, _) = await replaceReview()
        vault.stubbedPermanentDeleteError = CredentialExchangeError.unavailable
        model.resolveDuplicates(.replace)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(vault.populatedItems.first { $0.id == "mine" }?.isDeleted, true)
        XCTAssertTrue(model.isPresented)
        XCTAssertTrue(try XCTUnwrap(model.message).contains("in the Trash"))
        XCTAssertEqual(model.progress?.rows.first?.state, .doneWithProblems)
    }

    func testAFileThatDoesNotArriveKeepsTheReplacedItem() async throws {
        let (model, vault, _) = await replaceReview {
            $0.origin.attachments = [CredentialImportAttachment(id: "f", fileName: "f.txt", size: 1) { Data([1]) }]
        }
        model.resolveDuplicates(.replace)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(Set(vault.populatedItems.map(\.id)), ["mine", "theirs"])
        XCTAssertEqual(vault.deleteCallCount, 0)
        XCTAssertTrue(try XCTUnwrap(model.message).contains("still in your vault"))
        XCTAssertEqual(model.progress?.problems.count, 1, "The result lists the file, as its summary says")
    }

    func testLinksMoveToTheReplacement() async throws {
        let linked = VaultItem(id: "linked", name: "Linked", isFavorite: false, isDeleted: false, creationDate: .distantPast,
            revisionDate: .distantPast, content: .secureNote(SecureNoteContent(notes: nil, customFields: [
                CustomField(name: FieldIntegrations.current.related.fieldName, value: "mine", type: .text, linkedId: nil)])))
        let (model, vault, _) = await replaceReview([linked])
        model.resolveDuplicates(.replace)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(vault.populatedItems.first { $0.id == "linked" }?.itemMetadata.relatedIDs, ["theirs"])
        XCTAssertFalse(vault.populatedItems.contains { $0.id == "mine" })
    }

    func testReplacingKeepsPasskeysTheOldItemHoldsAndWarnsAboutOthers() async throws {
        func withPasskey(_ id: String, _ credential: UInt8, site: String = "a.example") -> VaultItem {
            let base = login(id, password: "x")
            guard case .login(let content) = base.content else { return base }
            var changed = LoginContent(username: content.username, password: content.password, uris: content.uris, totp: nil, notes: nil,
                                       customFields: [], passkeys: [PasskeySummary(rpId: site, userName: "me", creationDate: nil,
                                                                                    credentialId: Data([credential]))])
            changed.updateContext = content.updateContext
            return VaultItem(id: id, name: "Site", isFavorite: false, isDeleted: false, creationDate: base.creationDate,
                             revisionDate: base.revisionDate, content: .login(changed))
        }
        let existing = withPasskey("mine", 1)
        let (model, vault, _) = await replaceReview(existing: existing) {
            $0.replacementDrafts = ["mine": DraftVaultItem(withPasskey("theirs", 1))]
        }
        model.resolveDuplicates(.replace)
        model.perform()
        XCTAssertNil(model.replacementLoss)
        model.confirmOverwrite()
        await settle(model)
        guard case .login(let stored)? = vault.populatedItems.first?.content else { return XCTFail("No login") }
        XCTAssertEqual(stored.passkeys.map(\.credentialId), [Data([1])])
        let (differentSite, _, _) = await replaceReview(existing: existing) {
            $0.replacementDrafts = ["mine": DraftVaultItem(withPasskey("theirs", 1, site: "b.example"))]
        }
        differentSite.resolveDuplicates(.replace)
        differentSite.perform()
        XCTAssertEqual(differentSite.replacementLoss, "1 passkey")

        // A server response with the right credential ID but wrong site cannot justify deletion.
        let (partial, partialVault, _) = await replaceReview(existing: existing) {
            $0.replacementDrafts = ["mine": DraftVaultItem(withPasskey("theirs", 1))]
        }
        partialVault.stubbedCreateResult = withPasskey("theirs", 1, site: "b.example")
        partial.resolveDuplicates(.replace)
        partial.perform()
        partial.confirmOverwrite()
        await settle(partial)
        XCTAssertEqual(partialVault.createCallCount, 1)
        XCTAssertEqual(partialVault.deleteCallCount, 0)
        XCTAssertEqual(partialVault.permanentDeleteCallCount, 0)
        let (other, _, _) = await replaceReview(existing: existing)
        other.resolveDuplicates(.replace)
        other.perform()
        XCTAssertEqual(other.replacementLoss, "1 passkey")
    }

    func testTwoEntriesReplacingOneItemBothArriveAndTheItemGoesOnce() async throws {
        let vault = MockVaultRepository()
        vault.storesUpdates = true
        vault.storesCreations = true
        vault.populate(items: [login("mine", password: "old")], folders: [], organizations: [], collections: [], syncedAt: Date())
        let entries = ["a", "b"].map { id in
            var entry = CredentialImportEntry(draft: DraftVaultItem(login(id, password: id)), isDuplicate: true,
                                              origin: CredentialImportOrigin(sourceItemID: "s-" + id))
            // The first one has links, so its item is removed only at the end.
            if id == "a" { entry.origin.relatedSourceIDs = ["s-b"] }
            entry.overwriteTargets = [.init(itemID: "mine", name: "Site")]
            return entry
        }
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: entries),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        model.receive(token: UUID())
        await settle(model)
        model.resolveDuplicates(.replace)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(Set(vault.populatedItems.map(\.id)), ["a", "b"])
        XCTAssertEqual(vault.permanentDeleteCallCount, 1)
        XCTAssertEqual(vault.populatedItems.first { $0.id == "a" }?.itemMetadata.relatedIDs, ["b"])
        XCTAssertFalse(model.isPresented, "Nothing is left to look at")
    }

    func testIncompleteSharedReplacementNeverDeletesOriginalOnResume() async throws {
        let vault = MockVaultRepository()
        vault.storesCreations = true
        vault.populate(items: [login("mine", password: "old")], folders: [], organizations: [], collections: [], syncedAt: Date())
        var entries = ["a", "b"].map { id in
            var entry = CredentialImportEntry(draft: DraftVaultItem(login(id, password: id)), isDuplicate: true)
            entry.overwriteTargets = [.init(itemID: "mine", name: "Site")]
            return entry
        }
        entries[0].origin.attachments = [.init(id: "f", fileName: "file", size: 1) { Data([1]) }]
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: entries),
            exporter: ExportFailureFixture(), create: PartialCreateFixture())
        model.receive(token: UUID())
        await settle(model)
        model.resolveDuplicates(.replace)
        model.perform()
        model.confirmOverwrite()
        await settle(model)
        let remaining = try XCTUnwrap(model.preview?.entries.first)
        XCTAssertEqual(remaining.id, "b")
        XCTAssertFalse(model.options(for: remaining).contains(.replace(itemID: "mine")))
        XCTAssertEqual(vault.deleteCallCount, 0)
    }

    func testSharedItemsAreNeverOfferedForReplacement() async throws {
        let base = login("mine", password: "old")
        let shared = VaultItem(id: "mine", name: "Site", isFavorite: false, isDeleted: false, creationDate: base.creationDate,
                               revisionDate: base.revisionDate, content: base.content, organizationId: "org")
        let (model, _, entry) = await replaceReview(existing: shared)
        XCTAssertFalse(model.options(for: entry).contains(.replace(itemID: "mine")))
        XCTAssertFalse(model.canReplaceDuplicates)
    }

    func testStoppingKeepsWhatWasWrittenAndTheRestInTheReview() async throws {
        let vault = MockVaultRepository()
        let create = StopFixture()
        let model = CredentialExchangeViewModel(vault: vault,
            importer: PreviewFixture(entries: ["a", "b", "c"].map { .init(draft: draft($0), isDuplicate: false) }),
            exporter: ExportFailureFixture(), create: create)
        create.onCreate = { model.stopImport() }
        model.receive(token: UUID())
        await settle(model)
        model.perform()
        await settle(model)
        XCTAssertEqual(create.count, 1)
        XCTAssertEqual(model.preview?.entries.count, 2)
        XCTAssertEqual(model.progress?.rows.map(\.state), [.done, .skipped, .skipped])
        XCTAssertEqual(model.progress?.completed, 1)
        XCTAssertTrue(model.isPresented)
    }

    func testAFinishedImportGoesHomeAndStillOffersToTrashThePlainFile() async throws {
        let vault = MockVaultRepository()
        let file = FileFixture(entries: [.init(draft: draft("From 1Password"), isDuplicate: false)])
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: []),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault), onePassword: file)
        var wentHome = 0
        let observation = model.importFinished.sink { wentHome += 1 }
        let url = URL(fileURLWithPath: "/nonexistent/synthetic.1pux")
        model.importOnePasswordFile(url)
        await settle(model)
        model.perform()
        await settle(model)
        withExtendedLifetime(observation) {}
        XCTAssertEqual(wentHome, 1)
        XCTAssertFalse(model.isPresented)
        XCTAssertNil(model.completion, "Not before the sheet is gone")
        model.sheetClosed()
        let offered = try XCTUnwrap(model.completion?.file)
        XCTAssertEqual(offered.url, url)
        model.trashCompletedFile(offered)
        for _ in 0..<100 where file.trashed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(file.trashed, [url])
    }

    func testATransferThatArrivesWhileTheSheetClosesIsKept() async throws {
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(),
            importer: PreviewFixture(entries: [.init(draft: draft("First"), isDuplicate: false)]),
            exporter: ExportFailureFixture(), create: BulkCreateFixture())
        model.receive(token: UUID())
        await settle(model)
        model.perform()
        await settle(model)
        XCTAssertFalse(model.isPresented)
        model.receive(token: UUID())
        model.sheetClosed()
        await settle(model)
        XCTAssertEqual(model.preview?.entries.count, 1)
        XCTAssertTrue(model.isPresented)
    }

    func testPreviewShowsTheItemAsItWillBeSaved() async throws {
        let (model, _, entry) = await replaceReview()
        model.actions[entry.id] = .create
        guard case .login(let created)? = model.previewedItem(for: entry)?.item.content else { return XCTFail("No login") }
        XCTAssertEqual(created.password, "new")
        model.actions[entry.id] = .overwrite(itemID: "mine")
        model.setChosen([], for: entry)
        let kept = try XCTUnwrap(model.previewedItem(for: entry)?.item)
        XCTAssertEqual(kept.id, "mine")
        guard case .login(let unchanged) = kept.content else { return XCTFail("No login") }
        XCTAssertEqual(unchanged.password, "old", "Follows the choices made for each field")
    }

    func testOnlyNewItemsNeedADestinationCollection() async throws {
        let (model, _) = await overwriteReview(login("mine", password: "old"))
        model.organizationID = "org"
        model.resolveDuplicates(.overwrite)
        XCTAssertTrue(model.canProceed)
        model.resolveDuplicates(.addNew)
        XCTAssertFalse(model.canProceed)
    }

    func testProtectedItemsNeedTheMasterPassword() async throws {
        let (model, vault) = await overwriteReview(login("mine", password: "old", reprompt: 1), verify: { _ in })
        let entry = try XCTUnwrap(model.preview?.entries.first)
        model.resolveDuplicates(.overwrite)
        XCTAssertTrue(model.hidesCurrentSecrets(for: entry))
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.confirmOverwrite()
        XCTAssertTrue(model.needsMasterPassword)
        XCTAssertEqual(vault.updateCallCount, 0)
        model.verifyMasterPasswordAndSend(Data("pw".utf8))
        for _ in 0..<200 where vault.updateCallCount == 0 || model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(password(vault), "new0")
        XCTAssertFalse(model.protectedItemsVerified, "One verification covers one import")
    }

    /// Codex round 2: an item received before can be in a collection that hides passwords.
    func testSecretsHiddenByACollectionAreNeverShown() async throws {
        let base = login("mine", password: "old")
        let shared = VaultItem(id: base.id, name: base.name, isFavorite: false, isDeleted: false, creationDate: base.creationDate,
            revisionDate: base.revisionDate, content: base.content, organizationId: "org", access: ItemAccess(edit: true, viewPassword: false))
        let (model, _) = await overwriteReview(shared, verify: { _ in })
        let entry = try XCTUnwrap(model.preview?.entries.first)
        model.resolveDuplicates(.overwrite)
        XCTAssertTrue(model.isConcealed(for: entry))
        model.requestCurrentSecrets()
        model.verifyMasterPasswordAndSend(Data("pw".utf8))
        await settle(model)
        XCTAssertTrue(model.hidesCurrentSecrets(for: entry), "The master password does not lift the collection's rule")
    }

    @MainActor private final class Counter { var count = 0 }

    /// Codex round 2: a read that ends after a lock put decrypted items back.
    func testALockWhileTargetsLoadKeepsNothing() async throws {
        let vault = MockVaultRepository()
        vault.populate(items: [login("mine", password: "old")], folders: [], organizations: [], collections: [], syncedAt: Date())
        var received = CredentialImportEntry(draft: DraftVaultItem(login("theirs", password: "new")), isDuplicate: true)
        received.overwriteTargets = [.init(itemID: "mine", name: "Site")]
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: [received]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        let reads = Counter()
        vault.duringCollections = { await MainActor.run { reads.count += 1; if reads.count == 2 { model.locked() } } }
        model.receive(token: UUID())
        for _ in 0..<100 where reads.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(reads.count, 2)
        XCTAssertNil(model.preview)
        XCTAssertEqual(model.options(for: received), [.create], "No target is held after the lock")
    }

    func testAccountChangeAfterReviewStopsTheImport() async {
        let vault = MockVaultRepository()
        let current = DestinationBox(scope)
        let model = CredentialExchangeViewModel(vault: vault,
            importer: PreviewFixture(entries: [.init(draft: draft("First"), isDuplicate: false)]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault),
            destination: { current.value })
        model.receive(token: UUID())
        await settle(model)
        model.destinationConfirmed = true
        current.value = CredentialExchangeDestination(server: "other.example", account: "b@example.com", scope: "other")
        model.perform()
        await settle(model)
        XCTAssertEqual(vault.createCallCount, 0)
        XCTAssertEqual(model.errorMessage, CredentialExchangeError.destinationChanged.localizedDescription)
    }

    func testLockDuringImportKeepsAndRecordsWhatWasWritten() async {
        let vault = MockVaultRepository()
        let history = HistoryFixture()
        let entries = ["a", "b", "c"].map { CredentialImportEntry(draft: draft($0), isDuplicate: false,
                                                                  origin: CredentialImportOrigin(sourceKey: "k-" + $0)) }
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: entries),
            exporter: ExportFailureFixture(), create: LockOnSecondCreate(vault: vault), history: history,
            destination: { [destination = self.scope] in destination })
        model.receive(token: UUID())
        await settle(model)
        model.destinationConfirmed = true
        model.perform()
        await settle(model)
        XCTAssertEqual(model.errorMessage, "Unlock your vault and try again.")
        let stored = await history.stored
        XCTAssertEqual(stored.last?.outcome, .partial)
        XCTAssertEqual(stored.last?.marks.count, 1)
        XCTAssertEqual(model.preview?.entries.count, 2, "Written items leave the review; the rest stay for later")
    }

    /// Moving passkeys after the logins: the received copy is a duplicate, yet its passkey is new.
    func testAPasskeyForAnExistingLoginIsOfferedForThatLoginByDefault() async {
        var entry = CredentialImportEntry(draft: draft("Site"), isDuplicate: true, origin: CredentialImportOrigin(passkeyCount: 1))
        entry.mergeTarget = CredentialImportTarget(itemID: "login", name: "Site login")
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(), importer: PreviewFixture(entries: [entry]),
            exporter: ExportFailureFixture(), create: BulkCreateFixture(), merger: MergeFixture())
        model.receive(token: UUID())
        await settle(model)
        XCTAssertEqual(model.actions[entry.id], .addPasskeys(itemID: "login"))
        XCTAssertEqual(model.selection, [entry.id])
        model.perform()
        XCTAssertTrue(model.confirmingPasskeyMerge, "Nothing is added before the user agrees")
    }

    func testAddingPasskeysToAnExistingLoginNeedsConfirmation() async {
        let vault = MockVaultRepository()
        var entry = CredentialImportEntry(draft: draft("Site"), isDuplicate: true,
                                          origin: CredentialImportOrigin(passkeyCount: 1))
        entry.mergeTarget = CredentialImportTarget(itemID: "login", name: "Site login")
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: [entry]),
            exporter: ExportFailureFixture(), create: BulkCreateFixture(), merger: MergeFixture())
        model.receive(token: UUID())
        await settle(model)
        XCTAssertEqual(model.options(for: entry), [.create, .addPasskeys(itemID: "login")])
        model.actions[entry.id] = .addPasskeys(itemID: "login")
        model.selection = [entry.id]
        model.perform()
        XCTAssertTrue(model.confirmingPasskeyMerge)
        XCTAssertFalse(model.busy, "Nothing runs before the user confirms")
    }

    func testOnePasswordFileRouteOffersToTrashTheFile() async {
        let vault = MockVaultRepository()
        let file = FileFixture(entries: [.init(draft: draft("From 1Password"), isDuplicate: false)])
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: []),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault), onePassword: file)
        let url = URL(fileURLWithPath: "/nonexistent/synthetic.1pux")
        model.importOnePasswordFile(url)
        await settle(model)
        XCTAssertEqual(model.preview?.entries.count, 1)
        XCTAssertEqual(model.importedFile, url)
        model.moveImportedFileToTrash()
        await settle(model)
        XCTAssertEqual(file.trashed, [url])
        XCTAssertTrue(model.fileTrashed)
    }

    func testExportMarksSentItemsAndChangedFilterPreselectsThem() async throws {
        let t0 = Date(timeIntervalSinceReferenceDate: 100)
        let vault = MockVaultRepository()
        vault.populate(items: [note("unchanged", "a", revision: t0), note("changed", "b", revision: Date(timeIntervalSinceReferenceDate: 500)),
                               note("new", "c", revision: t0)],
                       folders: [], organizations: [], collections: [], syncedAt: Date())
        let history = HistoryFixture([CredentialTransferRecord(date: t0, direction: .sent, counterpart: "x", outcome: .handedOff,
            marks: [.init(itemID: "unchanged", revision: t0), .init(itemID: "changed", revision: t0)])])
        let exporter = ExportSuccessFixture()
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: []), exporter: exporter,
            create: BulkCreateFixture(), history: history, destination: { [destination = self.scope] in destination })
        await model.refreshAccess()
        model.open(.exporting)
        for _ in 0..<200 where model.exportStatus.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        model.exportFilter = .changed
        XCTAssertEqual(model.selection, ["changed"])
        XCTAssertEqual(model.visibleExportItems.map(\.id), ["changed"])
        model.perform()
        await settle(model)
        XCTAssertEqual(exporter.sent, ["changed"])
        let stored = await history.stored
        XCTAssertEqual(stored.last?.direction, .sent)
        XCTAssertEqual(stored.last?.marks.map(\.itemID), ["changed"])
    }

    private func loadExport(_ model: CredentialExchangeViewModel) async throws {
        model.open(.exporting)
        for _ in 0..<200 where model.exportItems.isEmpty || model.busy { try await Task.sleep(for: .milliseconds(10)) }
    }

    func testRepromptItemsAskForTheMasterPasswordOncePerExportAndHiddenItemsAreNotOffered() async throws {
        let t0 = Date(timeIntervalSinceReferenceDate: 100)
        let vault = MockVaultRepository()
        let guarded = VaultItem(id: "guarded", name: "guarded", isFavorite: false, isDeleted: false, creationDate: t0,
                                revisionDate: t0, content: .secureNote(SecureNoteContent(notes: "g", customFields: [])),
                                reprompt: 1)
        let hidden = VaultItem(id: "hidden", name: "hidden", isFavorite: false, isDeleted: false, creationDate: t0,
                               revisionDate: t0, content: .secureNote(SecureNoteContent(notes: "h", customFields: [])),
                               organizationId: "org", access: ItemAccess(viewPassword: false))
        vault.populate(items: [note("plain", "a", revision: t0), guarded, hidden],
                       folders: [], organizations: [], collections: [], syncedAt: Date())
        let exporter = ExportSuccessFixture()
        let verifier = VerifierFixture()
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: []), exporter: exporter,
            create: BulkCreateFixture(), verifyPassword: { try await verifier.verify($0) })
        await model.refreshAccess()
        try await loadExport(model)
        XCTAssertEqual(model.exportItems.map(\.id).sorted(), ["guarded", "plain"],
                       "Items whose passwords an organization hides are never offered")
        model.selectVisible()
        XCTAssertEqual(model.selection, ["plain"], "Re-prompt items are not selected for the user")
        model.selection.insert("guarded")
        XCTAssertEqual(model.selectedRepromptCount, 1)
        model.perform()
        XCTAssertTrue(model.needsMasterPassword)
        XCTAssertTrue(exporter.repromptVerified.isEmpty, "Nothing is sent before the password is checked")
        model.verifyMasterPasswordAndSend(Data("synthetic-password".utf8))
        for _ in 0..<200 where exporter.repromptVerified.isEmpty || model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(verifier.calls, 1)
        XCTAssertEqual(exporter.repromptVerified, [true])
        XCTAssertEqual(exporter.sent, ["plain", "guarded"])
        XCTAssertFalse(model.needsMasterPassword)
        // The verification covered that export only.
        try await loadExport(model)
        model.selection = ["guarded"]
        model.perform()
        XCTAssertTrue(model.needsMasterPassword)
        XCTAssertEqual(exporter.repromptVerified, [true])
    }

    func testRepromptExportWithoutAVerifierIsRefused() async throws {
        let vault = MockVaultRepository()
        vault.populate(items: [VaultItem(id: "guarded", name: "guarded", isFavorite: false, isDeleted: false,
                                         creationDate: .distantPast, revisionDate: .distantPast,
                                         content: .secureNote(SecureNoteContent(notes: "g", customFields: [])), reprompt: 1)],
                       folders: [], organizations: [], collections: [], syncedAt: Date())
        let exporter = ExportSuccessFixture()
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: []), exporter: exporter,
                                                create: BulkCreateFixture())
        await model.refreshAccess()
        try await loadExport(model)
        model.selection = ["guarded"]
        model.perform()
        XCTAssertFalse(model.needsMasterPassword)
        XCTAssertEqual(model.errorMessage, CredentialExchangeError.reauthenticationRequired.localizedDescription)
        XCTAssertTrue(exporter.repromptVerified.isEmpty)
    }

    func testExportReviewNamesNationalNumbers() {
        let card = VaultItem(id: "id", name: "ID", isFavorite: false, isDeleted: false, creationDate: .distantPast,
            revisionDate: .distantPast, content: .identity(IdentityContent(title: nil, firstName: nil, middleName: nil,
                lastName: nil, address1: nil, address2: nil, address3: nil, city: nil, state: nil, postalCode: nil,
                country: nil, company: nil, email: nil, phone: nil, ssn: nil, username: nil, passportNumber: nil,
                licenseNumber: nil, notes: nil,
                customFields: ItemTemplate.krResidentRegistrationCard.serialize(["residentNumber": "900101-1234567"]))))
        XCTAssertTrue(CredentialExchangeViewModel.containsNationalNumber(card))
        XCTAssertFalse(CredentialExchangeViewModel.containsNationalNumber(note("n", "x", revision: .distantPast)))
    }

    func testBulkOverwriteAndReplaceSkipDuplicatesWithoutEligibleTargets() async throws {
        let vault = MockVaultRepository()
        vault.populate(items: [login("mine", password: "old")], folders: [], organizations: [], collections: [], syncedAt: Date())
        var matched = CredentialImportEntry(draft: DraftVaultItem(login("incoming", password: "new")), isDuplicate: true)
        matched.overwriteTargets = [.init(itemID: "mine", name: "Site")]
        let unmatched = CredentialImportEntry(draft: draft("Again"), isDuplicate: true, isInBatchDuplicate: true)
        let fresh = CredentialImportEntry(draft: draft("New"), isDuplicate: false)
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: [matched, unmatched, fresh]),
            exporter: ExportFailureFixture(), create: BulkCreateFixture())
        model.receive(token: UUID())
        await settle(model)
        for action in [CredentialExchangeViewModel.DuplicateHandling.overwrite, .replace] {
            model.resolveDuplicates(.addNew)
            XCTAssertEqual(model.selection.count, 3)
            model.resolveDuplicates(action)
            XCTAssertEqual(model.selection, [matched.id, fresh.id])
        }
    }

    func testInBatchDuplicateStatusAndMenuFlags() async throws {
        var dup = CredentialImportEntry(draft: draft("Again"), isDuplicate: true, isInBatchDuplicate: true)
        dup.overwriteTargets = []
        let model = CredentialExchangeViewModel(vault: MockVaultRepository(), importer: PreviewFixture(entries: [dup]),
            exporter: ExportFailureFixture(), create: BulkCreateFixture())
        model.receive(token: UUID())
        await settle(model)
        let entry = try XCTUnwrap(model.preview?.entries.first)
        XCTAssertEqual(model.status(for: entry), "Duplicate in this import")
        XCTAssertFalse(model.canOverwriteDuplicates)
        XCTAssertFalse(model.canReplaceDuplicates)
    }

    func testReplacePreviewFieldsUseReplacementDraftPasskeys() async throws {
        let base = login("mine", password: "old")
        let pkSummary = PasskeySummary(rpId: "a.example", userName: "me", creationDate: nil, credentialId: Data([1, 2]))
        let replacementContent = ItemContent.login(LoginContent(username: "me", password: "new",
            uris: [LoginURI(uri: "https://a.example", matchType: nil)], totp: nil, notes: nil, customFields: [], passkeys: [pkSummary]))
        let (model, _, entry) = await replaceReview(existing: base) {
            $0.replacementDrafts["mine"] = DraftVaultItem(VaultItem(id: "theirs", name: "Site", isFavorite: false,
                isDeleted: false, creationDate: base.creationDate, revisionDate: base.revisionDate, content: replacementContent))
        }
        model.actions[entry.id] = .replace(itemID: "mine")
        let fields = model.previewFields(for: entry)
        XCTAssertEqual(fields.first { $0.key == .passkeys }?.received, "1")
    }

    func testAddPasskeysStatusReportsOtherDifferencesAndConflictUpdateConfirms() async throws {
        let existing = login("mine", password: "old")
        let vault = MockVaultRepository()
        vault.storesUpdates = true
        vault.populate(items: [existing], folders: [], organizations: [], collections: [], syncedAt: Date())
        var entry = CredentialImportEntry(draft: DraftVaultItem(login("theirs", password: "new")), isDuplicate: true,
                                          origin: CredentialImportOrigin(passkeyCount: 1))
        entry.mergeTarget = CredentialImportTarget(itemID: "mine", name: "Site")
        entry.overwriteTargets = [.init(itemID: "mine", name: "Site", reviewedRevision: existing.revisionDate)]
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: [entry]),
            exporter: ExportFailureFixture(), create: BulkCreateFixture(), merger: MergeFixture())
        model.receive(token: UUID())
        await settle(model)
        let reviewed = try XCTUnwrap(model.preview?.entries.first)
        XCTAssertEqual(model.actions[reviewed.id], .addPasskeys(itemID: "mine"))
        XCTAssertTrue(model.status(for: reviewed).contains("1 other difference"), model.status(for: reviewed))

        // VaultPass-edited conflict update must ask for overwrite confirmation.
        let t0 = Date(timeIntervalSinceReferenceDate: 100)
        let t1 = Date(timeIntervalSinceReferenceDate: 200)
        let editedVault = MockVaultRepository()
        editedVault.storesUpdates = true
        editedVault.populate(items: [note("edited", "mine", revision: t1)], folders: [], organizations: [], collections: [], syncedAt: Date())
        let history = HistoryFixture([CredentialTransferRecord(date: t0, direction: .received, counterpart: "Passwords",
            outcome: .completed, marks: [.init(itemID: "edited", revision: t0, sourceKey: "k-conflict")])])
        let conflictModel = CredentialExchangeViewModel(vault: editedVault,
            importer: PreviewFixture(entries: [received("edited", "theirs", key: "k-conflict")]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: editedVault),
            history: history, destination: { [destination = self.scope] in destination })
        conflictModel.receive(token: UUID())
        await settle(conflictModel)
        let conflictEntry = try XCTUnwrap(conflictModel.preview?.entries.first)
        conflictModel.destinationConfirmed = true
        conflictModel.selection = [conflictEntry.id]
        conflictModel.perform()
        XCTAssertTrue(conflictModel.confirmingOverwrite)
        XCTAssertEqual(conflictModel.overwriteCount, 1)
        XCTAssertEqual(editedVault.updateCallCount, 0)
    }

    func testTwoEntriesReplacingItemWithSplitPasskeysKeepBothPasskeys() async throws {
        func loginWithPasskeys(_ id: String, _ creds: [UInt8]) -> VaultItem {
            let base = login(id, password: "p-\(id)")
            guard case .login(let content) = base.content else { return base }
            let summaries = creds.map { PasskeySummary(rpId: "a.example", userName: "me", creationDate: nil, credentialId: Data([$0])) }
            var changed = LoginContent(username: content.username, password: content.password, uris: content.uris,
                                       totp: nil, notes: nil, customFields: [], passkeys: summaries)
            changed.updateContext = content.updateContext
            return VaultItem(id: id, name: "Site", isFavorite: false, isDeleted: false,
                             creationDate: base.creationDate, revisionDate: base.revisionDate, content: .login(changed))
        }
        let existing = loginWithPasskeys("mine", [1, 2])
        let vault = MockVaultRepository()
        vault.storesUpdates = true
        vault.storesCreations = true
        vault.populate(items: [existing], folders: [], organizations: [], collections: [], syncedAt: Date())

        // During review, P1 was stripped from e1.draft and P2 from e2.draft, but replacementDrafts kept each one.
        var e1 = CredentialImportEntry(draft: DraftVaultItem(loginWithPasskeys("new1", [])), isDuplicate: true)
        e1.overwriteTargets = [.init(itemID: "mine", name: "Site")]
        e1.replacementDrafts["mine"] = DraftVaultItem(loginWithPasskeys("new1", [1]))
        var e2 = CredentialImportEntry(draft: DraftVaultItem(loginWithPasskeys("new2", [])), isDuplicate: true)
        e2.overwriteTargets = [.init(itemID: "mine", name: "Site")]
        e2.replacementDrafts["mine"] = DraftVaultItem(loginWithPasskeys("new2", [2]))

        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: [e1, e2]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        model.receive(token: UUID())
        await settle(model)
        model.resolveDuplicates(.replace)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.confirmOverwrite()
        await settle(model)

        let storedIDs = vault.populatedItems.flatMap { item -> [Data] in
            guard case .login(let l) = item.content else { return [] }
            return l.passkeys.compactMap(\.credentialId)
        }
        XCTAssertEqual(Set(storedIDs), [Data([1]), Data([2])])
        XCTAssertEqual(vault.permanentDeleteCallCount, 1)
        XCTAssertEqual(Set(vault.populatedItems.map(\.id)), ["new1", "new2"])
    }

    func testSameCredentialIDAcrossDifferentRelyingPartiesBothSurviveReplace() async throws {
        func loginWithPasskey(_ id: String, rpId: String, cred: UInt8) -> VaultItem {
            let base = login(id, password: "p-\(id)")
            guard case .login(let content) = base.content else { return base }
            let pk = PasskeySummary(rpId: rpId, userName: "me", creationDate: nil, credentialId: Data([cred]))
            var changed = LoginContent(username: content.username, password: content.password, uris: content.uris,
                                       totp: nil, notes: nil, customFields: [], passkeys: [pk])
            changed.updateContext = content.updateContext
            return VaultItem(id: id, name: "Site", isFavorite: false, isDeleted: false,
                             creationDate: base.creationDate, revisionDate: base.revisionDate, content: .login(changed))
        }
        let existing = loginWithPasskey("mine", rpId: "a.example", cred: 7)
        let vault = MockVaultRepository()
        vault.storesUpdates = true
        vault.storesCreations = true
        vault.populate(items: [existing], folders: [], organizations: [], collections: [], syncedAt: Date())

        var e1 = CredentialImportEntry(draft: DraftVaultItem(loginWithPasskey("new1", rpId: "a.example", cred: 7)), isDuplicate: true)
        e1.overwriteTargets = [.init(itemID: "mine", name: "Site")]
        e1.replacementDrafts["mine"] = DraftVaultItem(loginWithPasskey("new1", rpId: "a.example", cred: 7))
        var e2 = CredentialImportEntry(draft: DraftVaultItem(login("new2", password: "p2")), isDuplicate: true)
        e2.overwriteTargets = [.init(itemID: "mine", name: "Site")]
        e2.replacementDrafts["mine"] = DraftVaultItem(loginWithPasskey("new2", rpId: "b.example", cred: 7))

        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: [e1, e2]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault))
        model.receive(token: UUID())
        await settle(model)
        model.resolveDuplicates(.replace)
        model.perform()
        XCTAssertTrue(model.confirmingOverwrite)
        model.confirmOverwrite()
        await settle(model)

        let storedPairs = Set(vault.populatedItems.flatMap { item -> [PasskeyIdentity] in
            guard case .login(let l) = item.content else { return [] }
            return l.passkeys.compactMap { pk in
                pk.credentialId.map { PasskeyIdentity(rpId: pk.rpId ?? "", credentialId: $0) }
            }
        })
        XCTAssertEqual(storedPairs, [PasskeyIdentity(rpId: "a.example", credentialId: Data([7])),
                                     PasskeyIdentity(rpId: "b.example", credentialId: Data([7]))])
        XCTAssertEqual(vault.permanentDeleteCallCount, 1)
    }

    func testUpdatePreviewWithNoChosenFieldsDoesNotFavoriteItem() async throws {
        let t0 = Date(timeIntervalSinceReferenceDate: 100)
        let vault = MockVaultRepository()
        let existing = note("mine", "old", revision: t0)
        vault.populate(items: [existing], folders: [], organizations: [], collections: [], syncedAt: Date())
        let history = HistoryFixture([CredentialTransferRecord(date: t0, direction: .received, counterpart: "Passwords",
            outcome: .completed, marks: [.init(itemID: "mine", revision: t0, sourceKey: "k-fav")])])
        let favDraft = DraftVaultItem(VaultItem(id: "incoming", name: "mine", isFavorite: true, isDeleted: false,
            creationDate: t0, revisionDate: t0, content: .secureNote(SecureNoteContent(notes: "new", customFields: []))))
        let favEntry = CredentialImportEntry(draft: favDraft, isDuplicate: true, origin: CredentialImportOrigin(sourceKey: "k-fav"))
        let model = CredentialExchangeViewModel(vault: vault, importer: PreviewFixture(entries: [favEntry]),
            exporter: ExportFailureFixture(), create: CreateVaultItemUseCaseImpl(repository: vault),
            history: history, destination: { [destination = self.scope] in destination })
        model.receive(token: UUID())
        await settle(model)
        let reviewed = try XCTUnwrap(model.preview?.entries.first)
        model.setChosen([], for: reviewed)
        XCTAssertFalse(try XCTUnwrap(model.previewedItem(for: reviewed)).item.isFavorite)
    }
}

private actor HistoryFixture: CredentialTransferHistoryStore {
    var stored: [CredentialTransferRecord]
    var lastScope: String?
    init(_ stored: [CredentialTransferRecord] = []) { self.stored = stored }
    private var duringRead: (@MainActor @Sendable () -> Void)?
    func onRead(_ block: @escaping @MainActor @Sendable () -> Void) { duringRead = block }
    func records(scope: String) async throws -> [CredentialTransferRecord] {
        await duringRead?()
        return stored
    }
    func append(_ record: CredentialTransferRecord, scope: String) async throws { stored.append(record); lastScope = scope }
    func clear(scope: String) async throws { stored = [] }
}

@MainActor
private final class LockOnSecondCreate: CreateVaultItemUseCase {
    let vault: MockVaultRepository
    var calls = 0
    init(vault: MockVaultRepository) { self.vault = vault }
    func execute(draft: DraftVaultItem) async throws -> VaultItem {
        calls += 1
        if calls == 2 { await vault.clearVault(); throw VaultError.vaultLocked }
        return VaultItem(draft)
    }
}

private actor MergeFixture: CredentialImportPasskeyMerging {
    func mergeImportedPasskeys(from draft: DraftVaultItem, into itemID: String) async throws -> VaultItem {
        throw CredentialExchangeError.unavailable
    }
}

@MainActor
private final class DestinationBox {
    var value: CredentialExchangeDestination?
    init(_ value: CredentialExchangeDestination?) { self.value = value }
}

@MainActor
private final class FileFixture: ImportOnePasswordFileUseCase {
    let entries: [CredentialImportEntry]
    var trashed: [URL] = []
    init(entries: [CredentialImportEntry]) { self.entries = entries }
    func execute(fileURL: URL) async throws -> CredentialImportPreview {
        .init(entries: entries, pending: [], source: .onePasswordFile)
    }
    func moveToTrash(fileURL: URL) async throws { trashed.append(fileURL) }
}

@MainActor
private final class ExportSuccessFixture: ExportCredentialsUseCase {
    var sent: Set<String> = []
    var repromptVerified: [Bool] = []
    func execute(itemIDs: Set<String>, repromptVerified: Bool) async throws -> CredentialExportSummary {
        sent = itemIDs
        self.repromptVerified.append(repromptVerified)
        return .init(exportedItems: itemIDs.count, skippedAttachments: 0, skippedItems: 0, skippedPasskeys: 0,
                     exportedItemIDs: itemIDs)
    }
}

@MainActor
private final class VerifierFixture {
    var calls = 0
    func verify(_ password: Data) async throws { calls += 1 }
}

@MainActor
private struct PreviewFixture: ImportCredentialsUseCase {
    let entries: [CredentialImportEntry]
    func execute(token: UUID) async throws -> CredentialImportPreview { .init(entries: entries, pending: []) }
}

@MainActor
private struct ExportFailureFixture: ExportCredentialsUseCase {
    func execute(itemIDs: Set<String>, repromptVerified: Bool) async throws -> CredentialExportSummary {
        throw CredentialExchangeError.unavailable
    }
}

@MainActor
private final class ImportPeerFixture: ImportCoordination {
    var token: UUID?
    var peerImporting = false
    func beginImport(_ token: UUID) async throws { self.token = token }
    func endImport(_ token: UUID) { if self.token == token { self.token = nil } }
}

@MainActor
private final class NetworkCreateFixture: CreateVaultItemUseCase {
    var attempts: [String] = []
    var didSave: (() -> Void)?
    var errors: [URLError.Code]
    init(_ errors: [URLError.Code]) { self.errors = errors }
    func execute(draft: DraftVaultItem) async throws -> VaultItem {
        attempts.append(draft.id)
        if !errors.isEmpty { throw URLError(errors.removeFirst()) }
        didSave?()
        return VaultItem(draft)
    }
}

@MainActor
private final class PartialCreateFixture: CreateVaultItemUseCase {
    var attempts = 0
    var createdIDs: [String] = []
    func execute(draft: DraftVaultItem) async throws -> VaultItem {
        attempts += 1
        if attempts == 2 { throw CredentialExchangeError.unavailable }
        createdIDs.append(draft.id)
        return VaultItem(draft)
    }
}

@MainActor
private final class StopFixture: CreateVaultItemUseCase {
    var count = 0
    var onCreate: () -> Void = {}
    func execute(draft: DraftVaultItem) async throws -> VaultItem {
        count += 1
        onCreate()
        return VaultItem(draft)
    }
}

@MainActor
private struct BulkCreateFixture: CreateVaultItemUseCase {
    func execute(draft: DraftVaultItem) async throws -> VaultItem { VaultItem(draft) }
}
