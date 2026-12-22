import Combine
import XCTest
@testable import VaultPass

@MainActor
final class CredentialExchangeViewModelTests: XCTestCase {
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
        XCTAssertEqual(model.preview?.entries.map(\.id), [duplicate.id])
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
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertEqual(model.completed, 2)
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
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertFalse(model.isPresented)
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
        XCTAssertEqual(model.completed, 5000)
        XCTAssertEqual(model.preview?.entries.count, 0)
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertEqual(previewUpdates, 1, "Remove successful IDs in one pass rather than rescanning for each item")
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
        XCTAssertEqual(model.preview?.entries.count, 0)
    }

    func testTwoEntriesForOneItemDoNotOverwriteEachOther() async throws {
        let (model, vault) = await overwriteReview(login("mine", password: "old"), entries: 2)
        model.resolveDuplicates(.overwrite)
        model.confirmOverwrite()
        await settle(model)
        XCTAssertEqual(vault.updateCallCount, 1)
        XCTAssertEqual(password(vault), "new0")
        XCTAssertEqual(model.preview?.entries.count, 1)
        XCTAssertTrue(model.selection.isEmpty)
        let rest = try XCTUnwrap(model.preview?.entries.first)
        XCTAssertEqual(model.previewFields(for: rest).map(\.current), ["new0"], "Compared with the item as it is now")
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
}

private actor HistoryFixture: CredentialTransferHistoryStore {
    var stored: [CredentialTransferRecord]
    var lastScope: String?
    init(_ stored: [CredentialTransferRecord] = []) { self.stored = stored }
    func records(scope: String) async throws -> [CredentialTransferRecord] { stored }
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
private struct BulkCreateFixture: CreateVaultItemUseCase {
    func execute(draft: DraftVaultItem) async throws -> VaultItem { VaultItem(draft) }
}
