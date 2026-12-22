import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import VaultPass

@MainActor
final class AttachmentIconServiceTests: XCTestCase {
    func testDisplayThumbnailBoundsDecodedPixels() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2048, pixelsHigh: 1024,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let thumbnail = await AttachmentIconService.displayThumbnail(data)
        let result = try XCTUnwrap(thumbnail)
        let side = AttachmentIconService.Limits.displayPixels
        XCTAssertEqual(result.width, side)
        XCTAssertEqual(result.height, side / 2)
        XCTAssertLessThanOrEqual(result.bytesPerRow * result.height, side * side * 4)
    }

    func testOversizedSourceAndHugeDimensionsAreRefusedBeforeDecoding() async throws {
        XCTAssertThrowsError(try AttachmentIconService.process(Data(count: 21 * 1024 * 1024))) {
            XCTAssertEqual($0 as? AttachmentIconService.IconError, .sourceTooLarge)
        }
        // A tiny PNG header claiming 20,000 × 20,000 pixels must not be decoded.
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 20_000, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let wide = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertThrowsError(try AttachmentIconService.process(wide)) {
            XCTAssertEqual($0 as? AttachmentIconService.IconError, .dimensionsTooLarge)
        }
        let thumbnail = await AttachmentIconService.displayThumbnail(wide)
        XCTAssertNil(thumbnail)
    }

    func testImportFileChecksSizeBeforeReading() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vaultpass-icon-\(UUID().uuidString).png")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 25 * 1024 * 1024) // sparse; nothing is allocated
        try handle.close()
        do {
            _ = try await AttachmentIconService.importFile(url)
            XCTFail("Oversized image accepted")
        } catch {
            XCTAssertEqual(error as? AttachmentIconService.IconError, .sourceTooLarge)
        }
    }

    func testGeneratedImageIsDownscaledAndEncodedAsPNG() throws {
        let image = NSImage(size: NSSize(width: 600, height: 300))
        image.lockFocus()
        NSColor.blue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 600, height: 300)).fill()
        image.unlockFocus()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let input = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let result = try AttachmentIconService.process(input)
        XCTAssertLessThanOrEqual(result.count, AttachmentIconService.Limits.iconBytes)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(result as CFData, nil))
        let output = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        // A square of 256 px: the 2:1 picture is centred on a transparent background.
        XCTAssertEqual(output.width, 256)
        XCTAssertEqual(output.height, 256)
        XCTAssertThrowsError(try AttachmentIconService.process(Data("invalid".utf8)))
    }

    func testReplacementUploadsBeforeDeletingAndRemovalDeletes() async throws {
        let useCases = IconUseCases()
        let service = AttachmentIconService()
        service.upload = useCases
        service.delete = useCases
        let value = try await service.replace(itemID: "cipher", oldID: "old", data: Data())
        XCTAssertEqual(value, "attachment:new")
        XCTAssertEqual(useCases.events, ["upload", "delete:old"])
        try await service.remove(itemID: "cipher", id: "new")
        XCTAssertEqual(useCases.events.last, "delete:new")
        XCTAssertTrue(useCases.attachment.isItemIcon)
    }

    func testDiscardDeletesNewUpload() async throws {
        let (transaction, cases) = transactionFixture()
        _ = try await transaction.replace(itemID: "cipher", data: Data())
        await transaction.discard(itemID: "cipher")
        XCTAssertEqual(cases.events, ["upload", "delete:new"])
    }

    func testSaveFailureDoesNotDeleteAnUploadTheServerMayUse() async throws {
        let (vm, cases, repo) = try await editFixture()
        repo.stubbedUpdateError = VaultError.itemNotFound("cipher")
        vm.save()
        try await waitForSave(vm)
        XCTAssertEqual(cases.events, ["upload"])
        XCTAssertNotNil(vm.saveError)
        XCTAssertFalse(vm.isDismissed)
    }

    func testSaveSuccessDeletesOld() async throws {
        let (vm, cases, _) = try await editFixture()
        vm.save()
        try await waitForSave(vm)
        XCTAssertEqual(cases.events, ["upload", "delete:old"])
        XCTAssertTrue(vm.isDismissed)
    }

    func testOldDeleteFailureReportsWithoutRollingBackSavedIcon() async throws {
        let (vm, cases, _) = try await editFixture()
        cases.failDelete = true
        var saved: VaultItem?
        vm.onSaveSuccess = { saved = $0 }
        vm.save()
        try await waitForSave(vm)
        XCTAssertEqual(saved?.itemMetadata.icon, .attachment("new"))
        XCTAssertNotNil(vm.savedNotice)
        XCTAssertNil(vm.saveError)
        XCTAssertEqual(cases.events, ["upload", "delete:old"])
        vm.acknowledgeSavedNotice()
        XCTAssertTrue(vm.isDismissed)
    }

    private func waitForSave(_ vm: ItemEditViewModel) async throws {
        for _ in 0..<100 {
            if !vm.isSaving { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Save did not complete")
    }

    private func editFixture() async throws -> (ItemEditViewModel, IconUseCases, MockVaultRepository) {
        let (transaction, cases) = transactionFixture()
        let item = VaultItem(id: "cipher", name: "Login", isFavorite: false, isDeleted: false,
                             creationDate: Date(), revisionDate: Date(),
                             content: .login(LoginContent(username: nil, password: nil, uris: [], totp: nil,
                                notes: nil, customFields: [CustomField(name: ItemMetadata.iconName,
                                                                     value: "attachment:old", type: .text, linkedId: nil)])))
        let repo = MockVaultRepository()
        repo.stubbedUpdateResult = item
        let vm = ItemEditViewModel(item: item, useCase: EditVaultItemUseCaseImpl(repository: repo),
                                   iconTransaction: transaction)
        let value = try await transaction.replace(itemID: item.id, data: Data())
        if case .login(var content) = vm.draft.content {
            ItemMetadata.set(ItemMetadata.iconName, value: value, in: &content.customFields)
            vm.draft.content = .login(content)
        }
        repo.stubbedUpdateResult = VaultItem(vm.draft)
        return (vm, cases, repo)
    }

    private var cleanupQueue: PendingIconCleanup!

    private func transactionFixture() -> (IconAttachmentTransaction, IconUseCases) {
        let cases = IconUseCases()
        let service = AttachmentIconService()
        service.upload = cases
        service.delete = cases
        cleanupQueue = PendingIconCleanup(defaults: AppDefaults.ephemeral()) { _, _ in }
        cleanupQueue.activate(account: "acct")
        return (IconAttachmentTransaction(service: service, cleanupQueue: cleanupQueue), cases)
    }

    func testLockRemembersUnusedUploadsInsteadOfDeletingWithoutAToken() async throws {
        let (transaction, cases) = transactionFixture()
        _ = try await transaction.replace(itemID: "item-1", data: Data())
        NotificationCenter.default.post(name: .vaultDidLock, object: nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(cases.events, ["upload"], "No delete is attempted after the token is cleared")
        XCTAssertEqual(cleanupQueue.entries(for: "acct").map(\.attachmentID), ["new"])
    }

    /// A save that fails can still have reached the server, so its icon must not be deleted.
    func testFailedSaveKeepsTheUploadUntilTheSyncedItemIsChecked() async throws {
        let (transaction, cases) = transactionFixture()
        _ = try await transaction.replace(itemID: "item-1", data: Data())
        transaction.rollback(itemID: "item-1")
        XCTAssertEqual(cases.events, ["upload"])
        XCTAssertEqual(cleanupQueue.entries(for: "acct").map(\.attachmentID), ["new"])
        await transaction.discard(itemID: "item-1")
        XCTAssertEqual(cases.events, ["upload"], "Closing the editor does not delete it either")
    }

    func testFailedCleanupIsRememberedForTheNextSync() async throws {
        let (transaction, cases) = transactionFixture()
        _ = try await transaction.replace(itemID: "item-1", data: Data())
        cases.failDelete = true
        await transaction.commit(itemID: "item-1", oldID: nil, selectedID: nil)
        XCTAssertEqual(cleanupQueue.entries(for: "acct").map(\.attachmentID), ["new"])
        XCTAssertNotNil(transaction.notice)
    }

    func testFailedUploadPreservesOldAttachment() async {
        let useCases = IconUseCases()
        useCases.failUpload = true
        let service = AttachmentIconService()
        service.upload = useCases
        service.delete = useCases
        do {
            _ = try await service.replace(itemID: "cipher", oldID: "old", data: Data())
            XCTFail("Expected upload failure")
        } catch { XCTAssertEqual(useCases.events, ["upload"]) }
    }
}

@MainActor
private final class IconUseCases: UploadAttachmentUseCase, DeleteAttachmentUseCase {
    var events: [String] = []
    var failUpload = false
    var failDelete = false
    let attachment = Attachment(id: "new", fileName: "vaultpass-icon.png", encryptedKey: "", size: 1,
                                sizeName: "1", url: nil, isUploadIncomplete: false)
    func execute(cipherId: String, fileName: String, data: Data) async throws -> Attachment {
        events.append("upload")
        if failUpload { throw NSError(domain: "test", code: 1) }
        return attachment
    }
    func execute(cipherId: String, attachmentId: String) async throws { events.append("delete:" + attachmentId)
        if failDelete { throw NSError(domain: "test", code: 2) }
    }
}

// MARK: - Deferred icon cleanup

@MainActor
final class PendingIconCleanupTests: XCTestCase {
    private var removed: [(String, String)] = []
    private var failure: Error?

    private func makeSUT() -> PendingIconCleanup {
        PendingIconCleanup(defaults: AppDefaults.ephemeral()) { [weak self] itemID, attachmentID in
            if let error = self?.failure { throw error }
            self?.removed.append((itemID, attachmentID))
        }
    }

    private func item(_ id: String, attachments: [String], icon: String? = nil) -> VaultItem {
        let fields = icon.map { [CustomField(name: ItemMetadata.iconName, value: $0, type: .text, linkedId: nil)] } ?? []
        return VaultItem(id: id, name: "Item", isFavorite: false, isDeleted: false, creationDate: Date(),
                         revisionDate: Date(), content: .secureNote(SecureNoteContent(notes: nil, customFields: fields)),
                         attachments: attachments.map {
                             Attachment(id: $0, fileName: "vaultpass-icon.png", encryptedKey: "2.a|b|c", size: 1,
                                        sizeName: "1 B", url: nil, isUploadIncomplete: false)
                         })
    }

    func testNothingIsStoredWithoutAnAccount() {
        let sut = makeSUT()
        sut.record(itemID: "item-1", attachmentIDs: ["att-1"])
        sut.activate(account: "acct")
        XCTAssertTrue(sut.entries(for: "acct").isEmpty)
    }

    func testStoresOnlyIDsAndSignOutForgetsThem() {
        let sut = makeSUT()
        sut.activate(account: "acct")
        sut.record(itemID: "item-1", attachmentIDs: ["att-1", "bad id/with spaces"])
        XCTAssertEqual(sut.entries(for: "acct").map(\.attachmentID), ["att-1"])
        XCTAssertTrue(sut.entries(for: "other").isEmpty)
        sut.clearForSignOut()
        XCTAssertTrue(sut.entries(for: "acct").isEmpty)
        XCTAssertNil(sut.account)
    }

    func testRunDeletesUnusedButNeverTheCurrentIcon() async {
        let sut = makeSUT()
        sut.activate(account: "acct")
        sut.record(itemID: "item-1", attachmentIDs: ["unused", "now-icon"])
        let synced = item("item-1", attachments: ["unused", "now-icon"], icon: "attachment:now-icon")
        let count = await sut.run(account: "acct") { $0 == "item-1" ? synced : nil }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(removed.map(\.1), ["unused"])
        XCTAssertTrue(sut.entries(for: "acct").isEmpty, "The icon in use is forgotten, not deleted")
    }

    func testMissingItemOrAttachmentIsForgottenWithoutDeleting() async {
        let sut = makeSUT()
        sut.activate(account: "acct")
        sut.record(itemID: "gone", attachmentIDs: ["a"])
        sut.record(itemID: "item-1", attachmentIDs: ["already-deleted"])
        let synced = item("item-1", attachments: [])
        await sut.run(account: "acct") { $0 == "item-1" ? synced : nil }
        XCTAssertTrue(removed.isEmpty)
        XCTAssertTrue(sut.entries(for: "acct").isEmpty)
    }

    func testNetworkFailureKeepsEntryUntilTheAttemptLimit() async {
        let sut = makeSUT()
        sut.activate(account: "acct")
        sut.record(itemID: "item-1", attachmentIDs: ["unused"])
        let synced = item("item-1", attachments: ["unused"])
        failure = URLError(.notConnectedToInternet)
        await sut.run(account: "acct") { _ in synced }
        XCTAssertEqual(sut.entries(for: "acct").first?.attempts, 1)
        for _ in 1..<PendingIconCleanup.maximumAttempts { await sut.run(account: "acct") { _ in synced } }
        XCTAssertTrue(sut.entries(for: "acct").isEmpty)
    }

    func testReadOnlyItemIsForgotten() async {
        let sut = makeSUT()
        sut.activate(account: "acct")
        sut.record(itemID: "item-1", attachmentIDs: ["unused"])
        failure = VaultError.readOnlyItem
        await sut.run(account: "acct") { _ in self.item("item-1", attachments: ["unused"]) }
        XCTAssertTrue(sut.entries(for: "acct").isEmpty)
    }

    func testAnotherAccountsEntriesAreNotRun() async {
        let sut = makeSUT()
        sut.activate(account: "first")
        sut.record(itemID: "item-1", attachmentIDs: ["unused"])
        await sut.run(account: "second") { _ in self.item("item-1", attachments: ["unused"]) }
        XCTAssertTrue(removed.isEmpty)
        XCTAssertTrue(sut.entries(for: "first").isEmpty)
    }
}
