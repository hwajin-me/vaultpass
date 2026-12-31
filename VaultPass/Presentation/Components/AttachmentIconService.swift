import SwiftUI
import Combine
import os.log
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

/// Plaintext icons live only in this bounded memory cache.
@MainActor
final class AttachmentIconService {
    static let shared = AttachmentIconService()
    var savePickerIcon: ((CGImage, String, String) -> Void)?
    var upload: (any UploadAttachmentUseCase)?
    var download: (any DownloadAttachmentUseCase)?
    var delete: (any DeleteAttachmentUseCase)?
    private let cache = NSCache<NSString, PlatformImage>()

    private var lockObserver: AnyCancellable?
    private var generation = 0
    init() {
        cache.totalCostLimit = 96 * 1024 * 1024
        lockObserver = NotificationCenter.default.publisher(for: .vaultDidLock).sink { [weak self] _ in
            Task { @MainActor in
                self?.generation += 1
                self?.cache.removeAllObjects()
                self?.failedKeys.removeAll()
            }
        }
    }

    nonisolated enum IconError: LocalizedError, Equatable {
        case invalidImage, tooLarge, unavailable, sourceTooLarge, dimensionsTooLarge, unsupportedFormat
        var errorDescription: String? {
            switch self {
            case .invalidImage: "The image could not be read. Choose another image."
            case .tooLarge: "The processed icon is too large. Choose a simpler image."
            case .unavailable: "Icon attachments are unavailable. Save the item first."
            case .sourceTooLarge: "Choose an image smaller than 20 MB."
            case .dimensionsTooLarge: "Choose an image smaller than 8,000 × 8,000 pixels."
            case .unsupportedFormat:
                AttachmentIconService.supportedSourceTypes.contains(.svg)
                    ? "Choose a PNG, JPEG, HEIC, WebP, GIF, ICO or SVG image."
                    : "Choose a PNG, JPEG, HEIC, WebP, GIF or ICO image."
            }
        }
    }

    /// Bounds checked before any pixel is decoded, so a small file that claims huge
    /// dimensions (a decompression bomb) is refused without allocating its bitmap.
    nonisolated enum Limits {
        static let sourceBytes = 20 * 1024 * 1024
        static let pixelSide = 8_000
        /// A 256 × 256 RGBA PNG of photographic noise is just over 256 KB, so the stored icon
        /// may reach 512 KB. Downloads above this are not decoded (`image(item:id:)`).
        static let iconBytes = 512 * 1024
        /// Side of the stored square icon: sharp at the largest size VaultPass draws (48 pt at 2x
        /// is 96 px) with room for future larger tiles, and small once compressed.
        static let outputSide = 256
        /// ICO files list one image per size; more than this is not a real icon.
        static let iconFrames = 64
        /// Decoded side of the in-memory images, at most: the stored icon's own size, so it is
        /// never enlarged from a reduced copy.
        static let displayPixels = outputSide
    }

    /// Source formats accepted for upload, limited to those ImageIO on this Mac decodes.
    ///
    /// SVG is accepted only when ImageIO itself lists it: ImageIO renders a static image and
    /// never fetches external references or runs scripts, unlike a web view. Other system SVG
    /// renderers (WebKit) are deliberately not used. Animated formats keep their first frame.
    nonisolated static let supportedSourceTypes: [UTType] = {
        let decodable = Set((CGImageSourceCopyTypeIdentifiers() as? [String]) ?? [])
        return [UTType.png, .jpeg, .heic, .heif, .webP, .gif, .ico, .svg].filter { decodable.contains($0.identifier) }
    }()

    /// Reads width and height from the image header only.
    nonisolated static func checkDimensions(_ source: CGImageSource, index: Int = 0) throws {
        guard index < CGImageSourceGetCount(source),
              let size = dimensions(source, index: index) else { throw IconError.invalidImage }
        guard size.width <= Limits.pixelSide, size.height <= Limits.pixelSide else { throw IconError.dimensionsTooLarge }
    }

    private nonisolated static func dimensions(_ source: CGImageSource, index: Int) -> (width: Int, height: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    /// The image to use: the first frame of an animation, the largest allowed size of an ICO.
    /// Every candidate is checked from its header before anything is decoded.
    private nonisolated static func sourceIndex(_ source: CGImageSource, type: String) throws -> Int {
        guard type == UTType.ico.identifier else {
            try checkDimensions(source, index: 0)
            return 0
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0, count <= Limits.iconFrames else { throw IconError.invalidImage }
        var best: (index: Int, side: Int)?
        var tooLarge = false
        for index in 0..<count {
            guard let size = dimensions(source, index: index) else { continue }
            guard size.width <= Limits.pixelSide, size.height <= Limits.pixelSide else { tooLarge = true; continue }
            let side = max(size.width, size.height)
            if side > best?.side ?? 0 { best = (index, side) }
        }
        guard let best else { throw tooLarge ? IconError.dimensionsTooLarge : IconError.invalidImage }
        return best.index
    }

    /// Decodes at most `Limits.displayPixels` per side; used for every icon VaultPass draws.
    nonisolated static func makeThumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary),
              (try? checkDimensions(source)) != nil else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: Limits.displayPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    /// Decodes at most `Limits.displayPixels`, including legacy uploads.
    @concurrent static func displayThumbnail(_ data: Data) async -> CGImage? {
        makeThumbnail(data)
    }

    /// Turns a chosen image into the stored icon: a square PNG of at most 256 px, the picture
    /// centred on a transparent background.
    ///
    /// Privacy: the picture is redrawn into a new bitmap and encoded without properties, so
    /// EXIF, GPS location, TIFF, XMP and colour-profile comments of the source never reach the
    /// server. Safety: the byte size, format and pixel dimensions are checked from the header
    /// before decoding, and only a thumbnail of at most 256 px is ever decoded. Synchronous;
    /// call it through `processOffMain` or `importFile`.
    nonisolated static func process(_ data: Data) throws -> Data {
        guard data.count <= Limits.sourceBytes else { throw IconError.sourceTooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source).map({ $0 as String })
        else { throw IconError.invalidImage }
        guard supportedSourceTypes.contains(where: { $0.identifier == type }) else { throw IconError.unsupportedFormat }
        let index = try sourceIndex(source, type: type)
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: Limits.outputSide,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw IconError.invalidImage }
        let longest = max(thumbnail.width, thumbnail.height)
        let side = min(Limits.outputSide, longest)
        guard side > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw IconError.invalidImage }
        context.interpolationQuality = .high
        let scale = CGFloat(side) / CGFloat(longest)
        let width = CGFloat(thumbnail.width) * scale
        let height = CGFloat(thumbnail.height) * scale
        context.draw(thumbnail, in: CGRect(x: (CGFloat(side) - width) / 2, y: (CGFloat(side) - height) / 2,
                                           width: width, height: height))
        guard let square = context.makeImage() else { throw IconError.invalidImage }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw IconError.invalidImage
        }
        CGImageDestinationAddImage(destination, square, nil)
        guard CGImageDestinationFinalize(destination) else { throw IconError.invalidImage }
        guard output.length <= Limits.iconBytes else { throw IconError.tooLarge }
        return output as Data
    }

    /// `process` off the main actor, for pasted and dropped images.
    @concurrent static func processOffMain(_ data: Data) async throws -> Data {
        try process(data)
    }

    /// Reads a chosen file after checking its size, so a huge file is never loaded.
    nonisolated static func readSource(_ url: URL) throws -> Data {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= Limits.sourceBytes else { throw IconError.sourceTooLarge }
        do { return try Data(contentsOf: url) } catch { throw IconError.invalidImage }
    }

    /// Checks the file size before reading, then decodes and resizes off the main actor.
    @concurrent static func importFile(_ url: URL) async throws -> Data {
        try AttachmentIconService.process(readSource(url))
    }

    /// While the demo is on screen: its sample items must not reach the user's server or load
    /// icons from the network through the services of the real account.
    var isSuspended = false {
        didSet { if isSuspended != oldValue { generation += 1 } }
    }

    func replace(itemID: String, oldID: String?, data: Data) async throws -> String {
        guard !isSuspended, !itemID.isEmpty, let upload, let delete else { throw IconError.unavailable }
        let attachment = try await upload.execute(cipherId: itemID, fileName: "vaultpass-icon.png", data: data)
        if let oldID { try await delete.execute(cipherId: itemID, attachmentId: oldID) }
        return "attachment:" + attachment.id
    }

    func remove(itemID: String, id: String) async throws {
        guard !isSuspended, let delete else { throw IconError.unavailable }
        try await delete.execute(cipherId: itemID, attachmentId: id)
        cache.removeAllObjects()
    }

    /// Injected by the App layer (Presentation never creates the Data-layer loader). Nil leaves
    /// URL icons on their fallback.
    var urlLoader: (any MetadataIconLoading)?

    /// The icon already in memory, without loading: a row drawn again shows it in its first
    /// frame (`ItemMetadataIcon`). Emptied on lock with the rest of this cache.
    func cachedImage(item: VaultItem, id: String) -> PlatformImage? {
        cache.object(forKey: Self.cacheKey(item: item, id: id) as NSString)
    }
    func cachedImage(url: URL) -> PlatformImage? {
        cache.object(forKey: url.absoluteString as NSString)
    }

    func image(url: URL) async -> PlatformImage? {
        try? await loadImage(url: url)
    }

    /// Like `image(url:)`, but says why an icon the user chose cannot be shown.
    /// Throws `CancellationError` when the request was superseded (navigation, lock).
    func loadImage(url: URL) async throws -> PlatformImage {
        let key = url.absoluteString as NSString
        if let image = cache.object(forKey: key) { return image }
        guard !isSuspended, let urlLoader else { throw MetadataIconError.unavailable }
        let currentGeneration = generation
        let data = try await urlLoader.fetch(url)
        guard !Task.isCancelled, currentGeneration == generation else { throw CancellationError() }
        guard let thumbnail = await Self.displayThumbnail(data) else { throw MetadataIconError.notAnImage }
        guard currentGeneration == generation, !Task.isCancelled else { throw CancellationError() }
        let image = PlatformImage(retinaImage: thumbnail)
        // Decoded size, like the attachment icons: the cache limit is about memory, not downloads.
        cache.setObject(image, forKey: key, cost: thumbnail.bytesPerRow * thumbnail.height)
        return image
    }

    /// One entry per item revision: a new revision (edit, sync) loads the icon again.
    static func cacheKey(item: VaultItem, id: String) -> String {
        "\(item.id):\(id):\(item.revisionDate.timeIntervalSince1970)"
    }

    /// Shows an icon the user just uploaded at once, in every list, without downloading and
    /// decrypting it again. `data` is the processed icon (`process`), already in memory.
    func prime(item: VaultItem, id: String, data: Data) {
        guard data.count <= Limits.iconBytes, let thumbnail = Self.makeThumbnail(data) else { return }
        let image = PlatformImage(retinaImage: thumbnail)
        savePickerIcon?(thumbnail, item.id, id)
        cache.setObject(image, forKey: Self.cacheKey(item: item, id: id) as NSString,
                        cost: thumbnail.bytesPerRow * thumbnail.height)
    }

    /// The custom icon already in memory for this item, or nil: never downloads, decrypts or
    /// fetches. For the Safari popover, which shows only icons the app has drawn itself.
    /// A symbol icon has no image, so it is nil too.
    func cachedImage(item: VaultItem, icon: ItemMetadata.Icon) -> PlatformImage? {
        switch icon {
        case .attachment(let id): cache.object(forKey: Self.cacheKey(item: item, id: id) as NSString)
        case .url(let url): cache.object(forKey: url.absoluteString as NSString)
        case .symbol: nil
        }
    }

    /// Icons that could not be shown, so a list row does not download them again on every
    /// appearance. Cleared on lock; a new item revision has a new key.
    private var failedKeys: Set<String> = []

    /// False when asking again cannot help: no such attachment, too large, or not an image.
    func canRetry(item: VaultItem, id: String) -> Bool {
        download != nil && item.attachments.contains { $0.id == id } && !failedKeys.contains(Self.cacheKey(item: item, id: id))
    }

    /// Decrypts the attachment only when a view asks for it, and decodes display pixels only.
    /// VaultPass's own uploads (`vaultpass-icon.png`) are at most `Limits.iconBytes`; attachments named
    /// `icon.*` (`ItemIconAttachment`) at most `ItemIconAttachment.maximumBytes`, checked from
    /// the encrypted size before downloading. SVG goes through `svgThumbnail`.
    func image(item: VaultItem, id: String) async -> PlatformImage? {
        let key = Self.cacheKey(item: item, id: id)
        if let image = cache.object(forKey: key as NSString) { return image }
        guard !isSuspended, !failedKeys.contains(key),
              let attachment = item.attachments.first(where: { $0.id == id }), let download else { return nil }
        let limit = ItemIconAttachment.isNamedIcon(attachment.fileName) ? ItemIconAttachment.maximumBytes : Limits.iconBytes
        guard attachment.size <= limit + ItemIconAttachment.encryptionOverhead else {
            failedKeys.insert(key)
            Logger(subsystem: "com.vaultpass", category: "MetadataIcon").info("Attachment icon skipped: too large")
            return nil
        }
        let currentGeneration = generation
        do {
            let data = try await download.execute(cipherId: item.id, attachment: attachment)
            guard currentGeneration == generation, !Task.isCancelled else { return nil }
            let thumbnail: CGImage?
            if data.count > limit {
                thumbnail = nil
            } else if ItemIconAttachment.isSVG(attachment) {
                thumbnail = await Self.svgThumbnail(data)
            } else {
                thumbnail = await Self.displayThumbnail(data)
            }
            guard currentGeneration == generation, !Task.isCancelled else { return nil }
            guard let thumbnail else {
                failedKeys.insert(key)
                Logger(subsystem: "com.vaultpass", category: "MetadataIcon").info("Attachment icon could not be decoded")
                return nil
            }
            let image = PlatformImage(retinaImage: thumbnail)
            savePickerIcon?(thumbnail, item.id, id)
            cache.setObject(image, forKey: key as NSString, cost: thumbnail.bytesPerRow * thumbnail.height)
            return image
        } catch is CancellationError {
            return nil
        } catch {
            Logger(subsystem: "com.vaultpass", category: "MetadataIcon").debug("Attachment icon unavailable")
            return nil
        }
    }

    // MARK: SVG

    /// Accepts only self-contained, static SVG: no scripts, event handlers, foreign HTML,
    /// DTDs or entities (XXE, "billion laughs"), and no references outside the document
    /// (`href`, `xlink:href`, `src`, CSS `url()` and `@import` must point to `#fragments`).
    /// Text checks are deliberately strict; a refused file simply shows the fallback icon.
    nonisolated static func isSafeSVG(_ data: Data) -> Bool {
        guard data.count <= ItemIconAttachment.maximumBytes,
              let text = String(data: data, encoding: .utf8)?.lowercased(),
              text.contains("<svg") else { return false }
        let forbidden = ["<script", "<foreignobject", "<!doctype", "<!entity", "javascript:", "@import",
                         "<iframe", "<embed", "<object", "<use"]
        if forbidden.contains(where: { text.contains($0) }) { return false }
        // Event handler attributes such as onload= or onclick=.
        if text.range(of: #"\son[a-z]+\s*="#, options: .regularExpression) != nil { return false }
        // Any reference must be a same-document fragment.
        let reference = #"(href|src)\s*=\s*["']\s*([^"'\s]*)|url\(\s*["']?\s*([^"')\s]*)"#
        guard let regex = try? NSRegularExpression(pattern: reference) else { return false }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            for group in [2, 3] {
                let groupRange = match.range(at: group)
                guard groupRange.location != NSNotFound, let target = Range(groupRange, in: text) else { continue }
                if !text[target].hasPrefix("#") { return false }
            }
        }
        return true
    }

    /// Renders a safe SVG (`isSafeSVG`) with the system renderer (`PlatformImage`, which draws
    /// static SVG and runs no scripts) into a `Limits.displayPixels` square bitmap.
    @concurrent static func svgThumbnail(_ data: Data) async -> CGImage? {
        #if canImport(AppKit)
        guard isSafeSVG(data), let image = PlatformImage(data: data),
              image.size.width > 0, image.size.height > 0 else { return nil }
        let side = Limits.displayPixels
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let scale = CGFloat(side) / max(image.size.width, image.size.height)
        let width = image.size.width * scale
        let height = image.size.height * scale
        // Asking for a bitmap of the display size rasterizes the vector image at that size.
        var proposed = NSRect(x: 0, y: 0, width: width, height: height)
        guard let bitmap = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else { return nil }
        context.interpolationQuality = .high
        context.draw(bitmap, in: CGRect(x: (CGFloat(side) - width) / 2, y: (CGFloat(side) - height) / 2,
                                        width: width, height: height))
        return context.makeImage()
        #else
        // UIKit cannot rasterize a vector image file; the caller shows the site icon or symbol.
        return nil
        #endif
    }
}

/// Tracks uploads belonging to one edit sheet; saved attachments are never rolled back.
///
/// Every icon uploaded during the sheet stays `pending` until `commit` keeps the selected one
/// and deletes the rest, or `discard`/`rollback` deletes them all. A failed upload never
/// becomes pending: the Data layer already removed its half-registered attachment. Each
/// upload and delete refreshes the item's revision in `VaultRepositoryImpl`, so the save
/// that follows an upload is not refused as a conflict.
@MainActor
final class IconAttachmentTransaction: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var notice: String?
    private let service: AttachmentIconService
    private let cleanupQueue: PendingIconCleanup
    private var pending: Set<String> = []
    private var pendingItemID: String?
    private var ended = false
    private let logger = Logger(subsystem: "com.vaultpass", category: "IconTransaction")
    private var lockObserver: AnyCancellable?

    init(service: AttachmentIconService = .shared, cleanupQueue: PendingIconCleanup = .shared) {
        self.service = service
        self.cleanupQueue = cleanupQueue
        // Locking closes the editor without a save, so its uploads are unused. The session
        // token is already gone at this point, so deleting now would fail: remember the IDs
        // instead and delete them after the next unlock and sync (`PendingIconCleanup.run`).
        lockObserver = NotificationCenter.default.publisher(for: .vaultDidLock).sink { [weak self] _ in
            Task { @MainActor in self?.deferPendingAfterLock() }
        }
    }

    private func deferPendingAfterLock() {
        guard !ended, let itemID = pendingItemID, !pending.isEmpty else { return }
        ended = true
        cleanupQueue.record(itemID: itemID, attachmentIDs: pending)
        pending.removeAll()
    }

    @concurrent static func importFile(_ url: URL) async throws -> Data {
        try await AttachmentIconService.importFile(url)
    }

    func replace(itemID: String, data: Data) async throws -> String {
        guard !busy, !ended else { throw AttachmentIconService.IconError.unavailable }
        busy = true
        defer { busy = false }
        let value = try await service.replace(itemID: itemID, oldID: nil, data: data)
        guard case .attachment(let id) = ItemMetadata.parseIcon(value) else {
            throw AttachmentIconService.IconError.unavailable
        }
        pending.insert(id)
        pendingItemID = itemID
        if ended {
            await cleanup(itemID: itemID, ids: [id])
            throw CancellationError()
        }
        return value
    }

    /// After a failed save. The server may still have accepted the item (a lost response, or a
    /// collection update that failed after the item was written), so it may already show the new
    /// icon. Nothing is deleted now: the queue checks the synced item first and removes only
    /// uploads that it does not use.
    func rollback(itemID: String) {
        guard !pending.isEmpty else { return }
        cleanupQueue.record(itemID: itemID, attachmentIDs: pending)
        pending.removeAll()
    }

    func discard(itemID: String) async {
        guard !ended else { return }
        ended = true
        await cleanup(itemID: itemID, ids: pending)
    }

    func commit(itemID: String, oldID: String?, selectedID: String?) async {
        ended = true
        if let selectedID { pending.remove(selectedID) }
        var obsolete = pending
        if let oldID, oldID != selectedID { obsolete.insert(oldID) }
        await cleanup(itemID: itemID, ids: obsolete)
    }

    private func cleanup(itemID: String, ids: Set<String>) async {
        for id in ids {
            do {
                try await service.remove(itemID: itemID, id: id)
                pending.remove(id)
            } catch {
                logger.error("Icon attachment cleanup failed; retried after the next sync")
                cleanupQueue.record(itemID: itemID, attachmentIDs: [id])
                pending.remove(id)
                notice = "The item is safe. An unused icon attachment will be removed after the next sync."
            }
        }
    }
}

// MARK: - PendingIconCleanup

/// Icon uploads that turned out unused but could not be deleted at the time (the vault
/// locked, which clears the session token, or the delete request failed).
///
/// - Stores only item and attachment IDs (no names, keys or content) in `AppDefaults.store`,
///   tagged with the account they belong to; `clearForSignOut()` forgets everything.
/// - `run(account:lookup:)` is called after an unlock once the vault has synced. Right before
///   each delete it re-reads the synced item and skips (and forgets) any attachment that the
///   item now uses as its icon, that is already gone, or that sits in an item the user may no
///   longer edit. Network failures keep the entry for the next sync, up to `maximumAttempts`.
@MainActor
final class PendingIconCleanup {
    static let shared = PendingIconCleanup()
    static let defaultsKey = "vaultpass.pendingIconCleanup.v1"
    static let maximumAttempts = 5

    nonisolated struct Entry: Codable, Hashable, Sendable {
        let itemID: String
        let attachmentID: String
        var attempts = 0
    }

    private nonisolated struct Stored: Codable {
        var account: String
        var entries: [Entry]
    }

    private let defaults: UserDefaults
    private let remove: @MainActor (_ itemID: String, _ attachmentID: String) async throws -> Void
    /// The signed-in account, set by `run`; recording needs it to tag entries.
    private(set) var account: String?
    private var running = false
    private let logger = Logger(subsystem: "com.vaultpass", category: "IconTransaction")

    init(defaults: UserDefaults = AppDefaults.store,
         remove: (@MainActor (_ itemID: String, _ attachmentID: String) async throws -> Void)? = nil) {
        self.defaults = defaults
        self.remove = remove ?? { itemID, attachmentID in
            try await AttachmentIconService.shared.remove(itemID: itemID, id: attachmentID)
        }
    }

    /// Sets the signed-in account as soon as it is known (unlock), so an editor that locks
    /// before the first sync can still record its uploads. `run` sets it as well.
    func activate(account: String) {
        self.account = account
    }

    /// Entries waiting for the given account.
    func entries(for account: String) -> [Entry] {
        guard let stored = load(), stored.account == account else { return [] }
        return stored.entries
    }

    /// Remembers attachments to delete later. Without a known account nothing can be scoped
    /// safely, so nothing is stored (and the failure is logged).
    func record(itemID: String, attachmentIDs: Set<String>) {
        guard let account else {
            logger.error("Unused icon attachments not remembered: no account is active")
            return
        }
        let valid = attachmentIDs.filter(Self.isValidID)
        guard Self.isValidID(itemID), !valid.isEmpty else { return }
        var stored = load().flatMap { $0.account == account ? $0 : nil } ?? Stored(account: account, entries: [])
        for id in valid.sorted() where !stored.entries.contains(where: { $0.itemID == itemID && $0.attachmentID == id }) {
            stored.entries.append(Entry(itemID: itemID, attachmentID: id))
        }
        save(stored)
    }

    /// Deletes what is still unused. Call after unlock, once sync has refreshed the vault.
    /// `lookup` returns the synced item, or nil when the item is not in this vault.
    @discardableResult
    func run(account: String, lookup: @MainActor (String) async -> VaultItem?) async -> Int {
        self.account = account
        guard !running else { return 0 }
        running = true
        defer { running = false }
        guard let stored = load() else { return 0 }
        guard stored.account == account else {
            // Left by another account whose session ended without sign-out cleanup.
            defaults.removeObject(forKey: Self.defaultsKey)
            return 0
        }
        var finished: Set<Entry> = []
        var failed: Set<Entry> = []
        var removed = 0
        for entry in stored.entries {
            guard let item = await lookup(entry.itemID) else { finished.insert(entry); continue }
            if case .attachment(entry.attachmentID)? = item.itemMetadata.icon {
                finished.insert(entry)   // In use as the icon by now: never delete it.
                continue
            }
            guard item.attachments.contains(where: { $0.id == entry.attachmentID }) else {
                finished.insert(entry)   // Already gone.
                continue
            }
            do {
                try await remove(entry.itemID, entry.attachmentID)
                finished.insert(entry)
                removed += 1
            } catch let error as VaultError {
                if case .readOnlyItem = error { finished.insert(entry) } else { failed.insert(entry) }
                logger.error("Deferred icon cleanup failed")
            } catch {
                failed.insert(entry)
                logger.error("Deferred icon cleanup failed")
            }
        }
        // Re-read: `record` may have added entries while this ran.
        guard var latest = load(), latest.account == account else { return removed }
        latest.entries = latest.entries.compactMap { entry in
            if finished.contains(entry) { return nil }
            guard failed.contains(entry) else { return entry }
            var retried = entry
            retried.attempts += 1
            return retried.attempts >= Self.maximumAttempts ? nil : retried
        }
        save(latest)
        if removed > 0 { logger.info("Deferred icon cleanup removed \(removed, privacy: .public) attachments") }
        return removed
    }

    /// Sign-out: forget every entry and the account.
    func clearForSignOut() {
        account = nil
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    private func load() -> Stored? {
        guard let data = defaults.object(forKey: Self.defaultsKey) as? Data else { return nil }
        do { return try JSONDecoder().decode(Stored.self, from: data) }
        catch {
            logger.error("Pending icon cleanup list unreadable; discarded")
            defaults.removeObject(forKey: Self.defaultsKey)
            return nil
        }
    }

    private func save(_ stored: Stored) {
        if stored.entries.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
            return
        }
        do { defaults.set(try JSONEncoder().encode(stored), forKey: Self.defaultsKey) }
        catch { logger.error("Pending icon cleanup list could not be saved") }
    }

    private static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}
