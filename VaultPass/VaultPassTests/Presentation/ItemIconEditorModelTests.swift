import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import VaultPass

// MARK: - Availability

@MainActor
final class ItemIconAvailabilityTests: XCTestCase {
    private func item(isDeleted: Bool = false, organizationId: String? = nil,
                      access: ItemAccess = .unrestricted) -> VaultItem {
        VaultItem(id: "cipher", name: "Login", isFavorite: false, isDeleted: isDeleted,
                  creationDate: Date(), revisionDate: Date(),
                  content: .login(LoginContent(username: nil, password: nil, uris: [], totp: nil,
                                               notes: nil, customFields: [])),
                  organizationId: organizationId, access: access)
    }

    func testEditableItemOffersTheEditor() {
        XCTAssertEqual(ItemIconAvailability.forItem(item(), collections: [], readOnly: false,
                                                    configuration: FieldIntegrationSettings()), .editable)
    }

    func testIconFeatureSwitchedOffHidesTheEditor() {
        var configuration = FieldIntegrationSettings()
        configuration.icon.isEnabled = false
        XCTAssertEqual(ItemIconAvailability.forItem(item(), collections: [], readOnly: false,
                                                    configuration: configuration), .hidden)
        XCTAssertEqual(ItemIconAvailability.forDraft(readOnly: false, configuration: configuration), .hidden)
    }

    func testReadOnlyVaultTrashAndReadOnlyCollectionGiveAReason() {
        let configuration = FieldIntegrationSettings()
        guard case .disabled(let offline) = ItemIconAvailability.forItem(item(), collections: [], readOnly: true,
                                                                         configuration: configuration) else {
            return XCTFail("Offline vault must disable icon changes")
        }
        XCTAssertFalse(offline.isEmpty)
        guard case .disabled(let trashed) = ItemIconAvailability.forItem(item(isDeleted: true), collections: [],
                                                                         readOnly: false, configuration: configuration) else {
            return XCTFail("Trashed items must not change their icon")
        }
        XCTAssertTrue(trashed.localizedCaseInsensitiveContains("trash"))
        let locked = item(organizationId: "org", access: ItemAccess(edit: false))
        XCTAssertEqual(ItemIconAvailability.forItem(locked, collections: [], readOnly: false, configuration: configuration),
                       .disabled(ItemPermissions.readOnlyReason))
        if case .disabled = ItemIconAvailability.forDraft(readOnly: true, configuration: configuration) {} else {
            XCTFail("Offline editor must disable icon changes")
        }
    }
}

// MARK: - Image processing

@MainActor
final class ItemIconImageProcessingTests: XCTestCase {
    private func image(width: Int, height: Int, red: CGFloat, blue: CGFloat = 0) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: red, green: 0, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func encode(_ images: [CGImage], as type: UTType, properties: [CFString: Any]? = nil) throws -> Data {
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, type.identifier as CFString,
                                                                         images.count, nil))
        for image in images { CGImageDestinationAddImage(destination, image, properties as CFDictionary?) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func decoded(_ data: Data) throws -> (image: CGImage, type: String, properties: [CFString: Any]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        return (image, CGImageSourceGetType(source).map { $0 as String } ?? "", properties)
    }

    /// Average colour of the centre pixel's surroundings, drawn into a 1 × 1 context.
    private func centreRed(_ image: CGImage) throws -> UInt8 {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let side = CGFloat(image.width)
        context.draw(image, in: CGRect(x: -side / 2 + 0.5, y: -side / 2 + 0.5, width: side, height: side))
        return pixel[0]
    }

    func testLargeImageBecomesA256PixelSquarePNG() throws {
        let input = try encode([image(width: 600, height: 300, red: 1)], as: .png)
        let result = try decoded(AttachmentIconService.process(input))
        XCTAssertEqual(result.type, UTType.png.identifier)
        XCTAssertEqual(result.image.width, AttachmentIconService.Limits.outputSide)
        XCTAssertEqual(result.image.height, AttachmentIconService.Limits.outputSide)
    }

    func testSmallImageIsNotUpscaled() throws {
        let input = try encode([image(width: 40, height: 20, red: 1)], as: .png)
        let result = try decoded(AttachmentIconService.process(input))
        XCTAssertEqual(result.image.width, 40)
        XCTAssertEqual(result.image.height, 40)
    }

    func testPhotoMetadataAndLocationAreRemoved() throws {
        let properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.33, kCGImagePropertyGPSLongitude: 122.03,
                                            kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitudeRef: "W"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "secret place"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Camera"]
        ]
        let input = try encode([image(width: 300, height: 300, red: 1)], as: .jpeg, properties: properties)
        XCTAssertNotNil(try decoded(input).properties[kCGImagePropertyGPSDictionary], "fixture must carry GPS data")
        let output = try AttachmentIconService.process(input)
        let result = try decoded(output)
        XCTAssertNil(result.properties[kCGImagePropertyGPSDictionary])
        XCTAssertNil(result.properties[kCGImagePropertyIPTCDictionary])
        // ImageIO always writes ColorSpace and pixel dimensions; nothing personal may remain.
        let exif = result.properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let structural = Set([kCGImagePropertyExifColorSpace, kCGImagePropertyExifPixelXDimension,
                              kCGImagePropertyExifPixelYDimension].map { $0 as String })
        XCTAssertEqual(Set(exif.keys.map { $0 as String }).subtracting(structural), [])
        let tiff = result.properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        for key in [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFDateTime,
                    kCGImagePropertyTIFFArtist, kCGImagePropertyTIFFSoftware] {
            XCTAssertNil(tiff[key])
        }
        XCTAssertNil(output.range(of: Data("secret place".utf8)))
        XCTAssertNil(output.range(of: Data("Camera".utf8)))
    }

    func testAnimatedGIFUsesTheFirstFrame() throws {
        let input = try encode([image(width: 64, height: 64, red: 1), image(width: 64, height: 64, red: 0, blue: 1)],
                               as: .gif)
        let result = try decoded(AttachmentIconService.process(input))
        XCTAssertGreaterThan(try centreRed(result.image), 200)
    }

    func testIconFileUsesItsLargestImage() throws {
        let writable = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        try XCTSkipUnless(writable.contains(UTType.ico.identifier), "ImageIO cannot write ICO on this system")
        let input = try encode([image(width: 16, height: 16, red: 1), image(width: 48, height: 48, red: 1)], as: .ico)
        let result = try decoded(AttachmentIconService.process(input))
        XCTAssertEqual(result.image.width, 48)
    }

    func testUnsupportedFormatsAreRefused() throws {
        let tiff = try encode([image(width: 32, height: 32, red: 1)], as: .tiff)
        XCTAssertThrowsError(try AttachmentIconService.process(tiff)) {
            XCTAssertEqual($0 as? AttachmentIconService.IconError, .unsupportedFormat)
        }
        let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32"><rect width="32" height="32" fill="red"/></svg>"#.utf8)
        if AttachmentIconService.supportedSourceTypes.contains(.svg) {
            XCTAssertNoThrow(try AttachmentIconService.process(svg))
        } else {
            XCTAssertThrowsError(try AttachmentIconService.process(svg))
        }
    }

    func testImportableTypesFollowTheDecoder() {
        let identifiers = Set(AttachmentIconService.supportedSourceTypes.map(\.identifier))
        for type in [UTType.png, .jpeg, .gif] { XCTAssertTrue(identifiers.contains(type.identifier)) }
        XCTAssertFalse(identifiers.contains(UTType.tiff.identifier))
    }

    func testPrimedIconIsShownWithoutDownloading() async throws {
        let service = AttachmentIconService()
        let item = VaultItem(id: "cipher", name: "Login", isFavorite: false, isDeleted: false,
                             creationDate: Date(), revisionDate: Date(),
                             content: .login(LoginContent(username: nil, password: nil, uris: [], totp: nil,
                                                          notes: nil, customFields: [])))
        let icon = try AttachmentIconService.process(encode([image(width: 64, height: 64, red: 1)], as: .png))
        service.prime(item: item, id: "new", data: icon)
        // No download use case is configured: only the primed cache can answer.
        let shown = await service.image(item: item, id: "new")
        XCTAssertNotNil(shown)
    }
}

// MARK: - Editor model

@MainActor
private final class FakeIconCommitter: ItemIconCommitting {
    var value: String
    var pendingImage: Data?
    var item: VaultItem? { nil }
    var failure: Error?
    var restorable = true
    var changes: [String] = []
    var stages: [ItemIconStage] = []

    init(value: String = "") { self.value = value }

    func canRestore(_ snapshot: ItemIconSnapshot) -> Bool { restorable }

    func commit(_ change: ItemIconChange, stage: (ItemIconStage) -> Void) async throws -> String? {
        if let failure { throw failure }
        switch change {
        case .image:
            stage(.uploading)
            stages.append(.uploading)
            value = "attachment:new"
            changes.append("image")
        case .value(let newValue):
            value = newValue
            changes.append("value:" + newValue)
        case .restore(let snapshot):
            value = snapshot.value
            pendingImage = snapshot.pendingImage
            changes.append("restore:" + snapshot.value)
        }
        return nil
    }
}

@MainActor
final class ItemIconEditorModelTests: XCTestCase {
    private var verifiedURLs: [URL] = []
    private var urlFailure: Error?

    private func makeModel(_ committer: FakeIconCommitter,
                           availability: ItemIconAvailability = .editable) -> ItemIconEditorModel {
        ItemIconEditorModel(committer: committer, availability: availability, fallbackSymbol: "key.fill",
                            process: { $0 + Data([1]) },
                            readFile: { _ in Data([9]) },
                            verifyURL: { [weak self] url in
                                if let failure = self?.urlFailure { throw failure }
                                self?.verifiedURLs.append(url)
                            })
    }

    func testUploadProcessesThenCommitsAndOffersUndo() async {
        let committer = FakeIconCommitter(value: "sf:star.fill")
        let model = makeModel(committer)
        await model.importData(Data([0]))
        XCTAssertEqual(committer.changes, ["image"])
        XCTAssertEqual(committer.value, "attachment:new")
        XCTAssertNil(model.error)
        XCTAssertFalse(model.isBusy)
        XCTAssertTrue(model.canUndo)
        await model.undo()
        XCTAssertEqual(committer.value, "sf:star.fill")
        XCTAssertFalse(model.canUndo)
    }

    func testUndoIsNotOfferedWhenThePreviousIconWasDeleted() async {
        let committer = FakeIconCommitter(value: "attachment:old")
        committer.restorable = false
        let model = makeModel(committer)
        await model.remove()
        XCTAssertEqual(committer.value, "")
        XCTAssertFalse(model.canUndo)
    }

    func testFailuresMapToTypedErrorsAndKeepTheOldIcon() async {
        let cases: [(Error, ItemIconEditError)] = [
            (AttachmentError.premiumRequired, .premiumRequired),
            (VaultAccessError.readOnly, .offline),
            (URLError(.notConnectedToInternet), .offline),
            (VaultError.readOnlyItem, .readOnly),
            (AttachmentIconService.IconError.dimensionsTooLarge, .image(.dimensionsTooLarge)),
            (NSError(domain: "server", code: 400), .serverRefused)
        ]
        for (failure, expected) in cases {
            let committer = FakeIconCommitter(value: "sf:star.fill")
            committer.failure = failure
            let model = makeModel(committer)
            await model.importData(Data([0]))
            XCTAssertEqual(model.error, expected)
            XCTAssertEqual(committer.value, "sf:star.fill")
            XCTAssertFalse(model.isBusy)
            XCTAssertFalse(model.canUndo)
        }
    }

    func testCancellationShowsNoError() async {
        let committer = FakeIconCommitter()
        committer.failure = CancellationError()
        let model = makeModel(committer)
        await model.importData(Data([0]))
        XCTAssertNil(model.error)
    }

    func testURLMustBeHTTPSAndLoadable() async {
        let committer = FakeIconCommitter()
        let model = makeModel(committer)
        model.urlText = "http://example.com/icon.png"
        await model.useURL()
        XCTAssertEqual(model.error, .invalidURL)
        XCTAssertTrue(committer.changes.isEmpty)

        urlFailure = MetadataIconError.insecureAddress
        model.urlText = "https://10.0.0.1/icon.png"
        await model.useURL()
        XCTAssertEqual(model.error, .urlUnreachable(MetadataIconError.insecureAddress.localizedDescription))
        XCTAssertTrue(committer.changes.isEmpty)

        urlFailure = nil
        model.urlText = " https://example.com/icon.png "
        await model.useURL()
        XCTAssertNil(model.error)
        XCTAssertEqual(committer.value, "https://example.com/icon.png")
        XCTAssertEqual(verifiedURLs.map(\.absoluteString), ["https://example.com/icon.png"])
    }

    func testSymbolsAreValidatedAndSearchable() async {
        let committer = FakeIconCommitter()
        let model = makeModel(committer)
        await model.chooseSymbol("not.a.real.symbol.zz")
        XCTAssertEqual(model.error, .invalidSymbol)
        await model.chooseSymbol("star.fill")
        XCTAssertEqual(committer.value, "sf:star.fill")
        model.symbolQuery = "lock"
        XCTAssertTrue(model.symbolGroups.flatMap(\.names).contains("lock.fill"))
        XCTAssertFalse(model.symbolGroups.flatMap(\.names).contains("airplane"))
        model.symbolQuery = ""
        XCTAssertEqual(model.symbolGroups.flatMap(\.names), ItemIconSymbols.available)
    }

    func testUnavailableEditorRefusesChanges() async {
        let committer = FakeIconCommitter(value: "sf:star.fill")
        let model = makeModel(committer, availability: .disabled("Read-only collection"))
        await model.remove()
        await model.importData(Data([0]))
        XCTAssertEqual(model.error, .unavailable("Read-only collection"))
        XCTAssertTrue(committer.changes.isEmpty)
    }

    func testSummaryDescribesTheCurrentIcon() {
        XCTAssertTrue(makeModel(FakeIconCommitter()).summary.localizedCaseInsensitiveContains("default"))
        XCTAssertTrue(makeModel(FakeIconCommitter(value: "sf:star.fill")).summary.contains("star.fill"))
        XCTAssertTrue(makeModel(FakeIconCommitter(value: "attachment:abc")).summary
            .localizedCaseInsensitiveContains("uploaded"))
    }

    /// The edit form shows a short title with the detail beneath it, so neither wraps mid-phrase.
    func testSummaryTitleAndDetailSplitTheSummary() {
        let automatic = makeModel(FakeIconCommitter())
        XCTAssertEqual(automatic.summaryTitle, "Automatic")
        XCTAssertEqual(automatic.summaryDetail, "Website icon or item type")
        let symbol = makeModel(FakeIconCommitter(value: "sf:star.fill"))
        XCTAssertEqual(symbol.summaryTitle, "Symbol")
        XCTAssertEqual(symbol.summaryDetail, "star.fill")
        let uploaded = makeModel(FakeIconCommitter(value: "attachment:abc"))
        XCTAssertEqual(uploaded.summaryTitle, "Uploaded image")
        XCTAssertNil(uploaded.summaryDetail)
    }
}

// MARK: - Commands from menus

@MainActor
final class ItemIconCommandsTests: XCTestCase {
    func testRequestIsTakenOnceByTheMatchingItem() {
        let commands = ItemIconCommands()
        commands.request(.remove, itemID: "a")
        XCTAssertNil(commands.take(for: "b"))
        XCTAssertEqual(commands.take(for: "a"), .remove)
        XCTAssertNil(commands.take(for: "a"))
    }
}

// MARK: - Committers

@MainActor
private final class IconCommitterUseCases: UploadAttachmentUseCase, DeleteAttachmentUseCase {
    var events: [String] = []
    var failUpload = false
    func execute(cipherId: String, fileName: String, data: Data) async throws -> Attachment {
        events.append("upload")
        if failUpload { throw AttachmentError.premiumRequired }
        return Attachment(id: "new", fileName: fileName, encryptedKey: "", size: 1, sizeName: "1", url: nil,
                          isUploadIncomplete: false)
    }
    func execute(cipherId: String, attachmentId: String) async throws { events.append("delete:" + attachmentId) }
}

@MainActor
final class ItemIconCommitterTests: XCTestCase {
    private var cleanupQueue: PendingIconCleanup!

    private func transaction() -> (IconAttachmentTransaction, IconCommitterUseCases) {
        let cases = IconCommitterUseCases()
        let service = AttachmentIconService()
        service.upload = cases
        service.delete = cases
        cleanupQueue = PendingIconCleanup(defaults: AppDefaults.ephemeral()) { _, _ in }
        cleanupQueue.activate(account: "acct")
        return (IconAttachmentTransaction(service: service, cleanupQueue: cleanupQueue), cases)
    }

    private func item(icon: String?, revision: Date = Date(timeIntervalSince1970: 1)) -> VaultItem {
        let fields = icon.map { [CustomField(name: ItemMetadata.iconName, value: $0, type: .text, linkedId: nil)] } ?? []
        return VaultItem(id: "cipher", name: "Login", isFavorite: false, isDeleted: false,
                         creationDate: Date(timeIntervalSince1970: 0), revisionDate: revision,
                         content: .login(LoginContent(username: nil, password: nil, uris: [], totp: nil,
                                                      notes: nil, customFields: fields)))
    }

    // Draft (edit sheet)

    func testDraftUploadWhileCreatingWaitsForSave() async throws {
        var fields = [DraftCustomField]()
        var pending: Data?
        let (transaction, cases) = transaction()
        let committer = DraftIconCommitter(
            fields: { fields }, setFields: { fields = $0 },
            pendingImage: { pending }, setPendingImage: { pending = $0 },
            itemID: "", isCreating: true, transaction: transaction, item: nil)
        _ = try await committer.commit(.image(Data([1]))) { _ in }
        XCTAssertEqual(pending, Data([1]))
        XCTAssertTrue(cases.events.isEmpty)
        _ = try await committer.commit(.value("sf:star.fill")) { _ in }
        XCTAssertNil(pending)
        XCTAssertEqual(committer.value, "sf:star.fill")
    }

    func testDraftUploadWhileEditingUploadsThroughTheTransaction() async throws {
        var fields = [DraftCustomField]()
        var pending: Data?
        let (transaction, cases) = transaction()
        let committer = DraftIconCommitter(
            fields: { fields }, setFields: { fields = $0 },
            pendingImage: { pending }, setPendingImage: { pending = $0 },
            itemID: "cipher", isCreating: false, transaction: transaction, item: nil)
        var stages: [ItemIconStage] = []
        _ = try await committer.commit(.image(Data([1]))) { stages.append($0) }
        XCTAssertEqual(cases.events, ["upload"])
        XCTAssertEqual(committer.value, "attachment:new")
        XCTAssertEqual(stages, [.uploading])
        XCTAssertTrue(committer.canRestore(ItemIconSnapshot(value: "attachment:old", pendingImage: nil)))
    }

    // Immediate (detail header)

    private func immediate(_ start: VaultItem, saved: VaultItem?, error: Error? = nil)
        -> (ImmediateIconCommitter, IconCommitterUseCases, MockVaultRepository, () -> [VaultItem]) {
        let (transaction, cases) = transaction()
        let repo = MockVaultRepository()
        repo.stubbedUpdateResult = saved
        repo.stubbedUpdateError = error
        var notified: [VaultItem] = []
        let committer = ImmediateIconCommitter(item: start, service: AttachmentIconService()) { item in
            let vm = ItemEditViewModel(item: item, useCase: EditVaultItemUseCaseImpl(repository: repo),
                                       iconTransaction: transaction)
            vm.onSaveSuccess = { notified.append($0) }
            return vm
        }
        return (committer, cases, repo, { notified })
    }

    func testImmediateUploadSavesTheItemAndDeletesTheOldIcon() async throws {
        let saved = item(icon: "attachment:new", revision: Date(timeIntervalSince1970: 2))
        let (committer, cases, repo, notified) = immediate(item(icon: "attachment:old"), saved: saved)
        var stages: [ItemIconStage] = []
        _ = try await committer.commit(.image(Data([1]))) { stages.append($0) }
        XCTAssertEqual(stages, [.uploading, .saving])
        XCTAssertEqual(repo.lastUpdatedDraft?.itemMetadata.icon, .attachment("new"))
        XCTAssertEqual(cases.events, ["upload", "delete:old"])
        XCTAssertEqual(committer.current.revisionDate, saved.revisionDate)
        XCTAssertEqual(notified().map(\.id), ["cipher"], "the list and detail must refresh at once")
        XCTAssertEqual(committer.value, "attachment:new")
    }

    func testImmediateSaveFailureDeletesNothingAndKeepsTheOldIcon() async {
        let start = item(icon: "attachment:old")
        let (committer, cases, _, notified) = immediate(start, saved: nil, error: VaultError.revisionConflict)
        do {
            _ = try await committer.commit(.image(Data([1]))) { _ in }
            XCTFail("A failed save must throw")
        } catch {
            XCTAssertNotNil(error as? ItemIconEditError)
        }
        XCTAssertEqual(cases.events, ["upload"])
        XCTAssertEqual(committer.value, "attachment:old")
        XCTAssertTrue(notified().isEmpty)
    }

    func testImmediateUploadFailureSavesNothing() async {
        let (committer, cases, repo, _) = immediate(item(icon: "sf:star.fill"), saved: nil)
        cases.failUpload = true
        do {
            _ = try await committer.commit(.image(Data([1]))) { _ in }
            XCTFail("A failed upload must throw")
        } catch {
            XCTAssertEqual(ItemIconEditError.from(error), .premiumRequired)
        }
        XCTAssertEqual(repo.updateCallCount, 0)
        XCTAssertEqual(committer.value, "sf:star.fill")
    }

    func testImmediateRemoveDeletesTheUploadedIcon() async throws {
        let (committer, cases, repo, _) = immediate(item(icon: "attachment:old"), saved: item(icon: nil))
        _ = try await committer.commit(.value("")) { _ in }
        XCTAssertNil(repo.lastUpdatedDraft?.itemMetadata.icon)
        XCTAssertEqual(cases.events, ["delete:old"])
        XCTAssertFalse(committer.canRestore(ItemIconSnapshot(value: "attachment:old", pendingImage: nil)))
        XCTAssertTrue(committer.canRestore(ItemIconSnapshot(value: "sf:star.fill", pendingImage: nil)))
    }

    func testImmediateCommitterFollowsSyncedRevisions() {
        let (committer, _, _, _) = immediate(item(icon: nil), saved: nil)
        committer.refresh(item(icon: "sf:bolt.fill", revision: Date(timeIntervalSince1970: 5)))
        XCTAssertEqual(committer.value, "sf:bolt.fill")
    }
}
