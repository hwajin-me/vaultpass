#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import ImageIO
import os.log

// MARK: - FaviconLoader

/// Loads website icons for list rows from the icon service of the signed-in server.
///
/// - Privacy: an icon request reveals a saved site's host name to the icon service. So the
///   service is the user's own server (`<server>/icons/<host>/icon.png`, or the environment's
///   icons URL override), and Bitwarden's `icons.bitwarden.net` / `.eu` only for Bitwarden cloud
///   accounts. Until `setServer` is called (after sign-in or unlock), no request is made at all.
///   A server reachable only over plain HTTP gets no icon requests.
/// - Only public DNS names are looked up: never IP addresses, single labels, `.local` or other
///   private names (`PublicAddressPolicy.isPublicDomainName`).
/// - No cookies or stored credentials are sent (`defaultSession`).
/// - Limits: bodies are streamed and cut off at `maximumBytes`, with or without Content-Length;
///   at most `FaviconFetchGate` parallel requests, with a bounded waiting list that drops the
///   oldest waiter first (scrolling through 5,000 rows favours the rows now on screen); the
///   list of hosts without an icon is bounded too.
/// - Quality: the downloaded original is kept (encrypted) on disk, and memory holds it decoded
///   at up to `thumbnailPixels`, more than any size drawn, so icons are never enlarged from a
///   reduced copy.
/// - A failed request (offline, timeout, server error) is not "no icon": it is asked again
///   soon (`canRetry`), and a saved icon stays until a newer one has arrived.
/// - Failures are silent; callers fall back to an SF Symbol (FR-009).
actor FaviconLoader {

    static let bitwardenCloudIcons = URL(string: "https://icons.bitwarden.net")!
    static let bitwardenEUIcons = URL(string: "https://icons.bitwarden.eu")!
    /// Icon service images are small; anything bigger is not an icon.
    static let maximumBytes = 512 * 1024
    static let maximumMissingEntries = 2_000

    /// Avoid a second copy of each image in the HTTP cache.
    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration)
    }()

    // MARK: - Dependencies

    private let session: URLSession
    /// Encrypted icons from earlier launches (see `FaviconDiskCache`); nil keeps memory only.
    private let disk: FaviconDiskCache?
    private var iconsBase: URL?
    private let gate = FaviconFetchGate(limit: 6, queueLimit: 48)
    private let logger = Logger(subsystem: "com.vaultpass", category: "FaviconLoader")

    // MARK: - In-memory cache

    /// Thread-safe (NSCache), so `cachedFavicon` can answer synchronously while a row is drawn.
    /// A disk copy, when there is one, is encrypted and opaque (`FaviconDiskCache`).
    nonisolated(unsafe) private let cache = NSCache<NSString, PlatformImage>()
    /// Rows for the same domain share one request.
    private var inFlight: [String: Task<Outcome, Never>] = [:]
    private var generation = 0
    /// Domains without an icon, so scrolling does not ask again every time a row appears.
    private var missing: [String: Date] = [:]
    private var missingSlots: [String] = []
    private var nextMissingSlot = 0
    private static let missingLifetime: TimeInterval = 600
    /// Hosts whose last request failed, so a busy or unreachable service is asked less and less
    /// often instead of on every row that appears.
    private var failures: [String: (count: Int, until: Date)] = [:]
    private let failureDelay: TimeInterval
    private static let maximumFailureDelay: TimeInterval = 600
    /// Hosts whose saved icon was already refreshed (or tried) since the caches were cleared.
    private var refreshed: Set<String> = []

    private enum Outcome: Sendable {
        case image(PlatformImage)
        /// The service has no icon (or the answer was unusable): remember for a while.
        case missing
        /// The request failed without an answer about the icon: ask again soon.
        case failed
        /// Not attempted (row scrolled away, cancelled, server changed): ask again next time.
        case skipped
    }

    // MARK: - Init

    /// - Parameters:
    ///   - iconsBase: Icon service to use from the start; normally nil until `setServer`.
    ///   - session:   Tests pass a stubbed session.
    init(iconsBase: URL? = nil, session: URLSession = FaviconLoader.defaultSession, disk: FaviconDiskCache? = nil,
         failureDelay: TimeInterval = 5) {
        self.failureDelay = failureDelay
        self.iconsBase = iconsBase
        self.session = session
        self.disk = disk
        // Room for a large vault's icons, so a prefetched list scrolls from memory. What is
        // evicted beyond this comes back from the encrypted disk copy, not the network.
        cache.countLimit = 4096
        cache.totalCostLimit = 128 * 1024 * 1024
    }

    // MARK: - Server

    /// The icon service for an account's server, or nil when icons must not be requested.
    nonisolated static func iconsBase(for environment: ServerEnvironment) -> URL? {
        let base: URL
        if let override = environment.overrides?.icons {
            base = override
        } else {
            switch environment.base.host?.lowercased() {
            case "bitwarden.com", "vault.bitwarden.com", "api.bitwarden.com": base = bitwardenCloudIcons
            case "bitwarden.eu", "vault.bitwarden.eu", "api.bitwarden.eu": base = bitwardenEUIcons
            default: base = environment.iconsURL
            }
        }
        return base.scheme?.lowercased() == "https" ? base : nil
    }

    /// Call when the signed-in account is known (sign-in, unlock) and with nil on sign-out.
    /// A different server clears every cache, so no icon crosses accounts.
    func setServer(_ environment: ServerEnvironment?) {
        let base = environment.flatMap(Self.iconsBase(for:))
        guard base != iconsBase else { return }
        let previous = iconsBase
        iconsBase = base
        clearCache()
        // The first server of this launch keeps the saved icons (they are bound to their server
        // anyway); another server or sign-out deletes them.
        if previous != nil || base == nil { disk?.clear() }
    }

    // MARK: - Public API

    /// The icon already in memory for `domain`, at once and without a request: a row drawn
    /// again (scrolling, a new search) shows its icon in its first frame instead of flashing
    /// its letter tile while `favicon(for:)` hops to this actor.
    nonisolated func cachedFavicon(for domain: String) -> PlatformImage? {
        cache.object(forKey: PublicAddressPolicy.normalized(domain) as NSString)
    }

    /// Loads the icons of `domains` in the background (after unlock or sync), a few at a time
    /// through the same gate as rows, so the list finds them in memory. Domains already cached
    /// or known to have none are skipped; cancelling stops the rest.
    func prefetch(_ domains: [String]) async {
        var seen = Set<String>()
        let pending = domains.map(PublicAddressPolicy.normalized).filter { host in
            guard seen.insert(host).inserted, cache.object(forKey: host as NSString) == nil else { return false }
            if let since = missing[host], Date().timeIntervalSince(since) < Self.missingLifetime { return false }
            return true
        }
        await withTaskGroup(of: Void.self) { group in
            var running = 0
            for host in pending {
                if Task.isCancelled { break }
                if running == Self.prefetchWidth { await group.next(); running -= 1 }
                group.addTask { _ = await self.favicon(for: host) }
                running += 1
            }
        }
    }
    private static let prefetchWidth = 4

    /// Returns the favicon for `domain`, or `nil` on any failure (FR-009).
    ///
    /// - Parameter domain: Bare domain (e.g. `"github.com"`), no scheme or path.
    func favicon(for domain: String, deferMiss: Bool = false) async -> PlatformImage? {
        let host = PublicAddressPolicy.normalized(domain)
        guard iconsBase != nil, PublicAddressPolicy.isPublicDomainName(host) else { return nil }
        let key = host as NSString
        if let cached = cache.object(forKey: key) { return cached }
        if let since = missing[host], Date().timeIntervalSince(since) < Self.missingLifetime { return nil }
        let requestGeneration = generation
        if let task = inFlight[host] {
            let outcome = await task.value
            return requestGeneration == generation ? Self.image(of: outcome) : nil
        }
        // An icon saved by an earlier launch: no download, and no wait for a fast flick.
        if let disk, let base = iconsBase,
           let saved = await Self.diskThumbnail(disk, host: host, server: base.absoluteString) {
            guard requestGeneration == generation else { return nil }
            let image = PlatformImage(retinaImage: saved.image)
            cache.setObject(image, forKey: key, cost: saved.image.bytesPerRow * saved.image.height)
            // Replaced only once the new copy has arrived; a failure keeps the saved icon.
            if saved.isStale, refreshed.insert(host).inserted {
                Task { _ = await self.fetch(host, generation: requestGeneration) }
            }
            return image
        }
        if let failure = failures[host], Date() < failure.until { return nil }
        // A recycled row should not start a download during a fast flick. Memory hits
        // and shared downloads above are immediate. Recheck the cache after suspension.
        if deferMiss {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
            guard requestGeneration == generation, !Task.isCancelled else { return nil }
            return await favicon(for: host)
        }
        let task = Task { await self.fetch(host, generation: requestGeneration) }
        inFlight[host] = task
        let outcome = await task.value
        guard requestGeneration == generation else { return nil }
        inFlight[host] = nil
        switch outcome {
        case .image: failures[host] = nil
        case .missing: failures[host] = nil; rememberMissing(host)
        case .failed: rememberFailure(host)
        case .skipped: break
        }
        return Self.image(of: outcome)
    }

    /// Whether asking again for `domain` can help: false once the service answered that there is
    /// no icon, and for hosts that are never asked for.
    func canRetry(_ domain: String) -> Bool {
        let host = PublicAddressPolicy.normalized(domain)
        guard PublicAddressPolicy.isPublicDomainName(host) else { return false }
        guard let since = missing[host] else { return true }
        return Date().timeIntervalSince(since) >= Self.missingLifetime
    }

    // Safari popover only: there is no Safari extension on iOS.
    #if os(macOS)
    /// The icon already in the memory cache for `domain`, as PNG, or nil. Never starts a
    /// request and never reads `URLCache`: the Safari extension's popover is shown only the
    /// icons the app has drawn itself, so asking from Safari reveals no host to the icon
    /// service. Reduced to `popoverPixels`, because the bridge's replies are limited in size.
    func cachedFaviconPNG(for domain: String) -> Data? {
        let host = PublicAddressPolicy.normalized(domain)
        guard let image = cache.object(forKey: host as NSString) else { return nil }
        return Self.png(image, maximumPixels: Self.popoverPixels)
    }
    /// The popover draws icons at up to 32 points on a 2x display.
    static let popoverPixels = 64

    /// Encodes an already decoded icon as PNG (ImageIO), no larger than `maximumPixels` per
    /// side; nil when it has no bitmap.
    nonisolated static func png(_ image: NSImage, maximumPixels: Int) -> Data? {
        guard let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        // ImageIO scales down to this size and never enlarges.
        CGImageDestinationAddImage(destination, bitmap,
                                   [kCGImageDestinationImageMaxPixelSize: maximumPixels] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
    #endif

    /// Deletes the encrypted disk copy too (sign-out).
    func clearSavedIcons() {
        clearCache()
        disk?.clear()
    }

    /// Clears the in-memory cache (lock, low memory). The encrypted disk copy stays, so the
    /// next unlock shows icons without downloading them again.
    func clearCache() {
        generation += 1
        inFlight.values.forEach { $0.cancel() }
        inFlight.removeAll()
        cache.removeAllObjects()
        missing.removeAll()
        refreshed.removeAll()
        failures.removeAll()
        missingSlots.removeAll()
        nextMissingSlot = 0
        Task { [gate] in await gate.cancelAll() }
    }

    // MARK: - Private

    private func fetch(_ host: String, generation requestGeneration: Int) async -> Outcome {
        guard await gate.acquire() else { return .skipped }
        let outcome = await load(host, generation: requestGeneration)
        await gate.release()
        return outcome
    }

    private func load(_ host: String, generation requestGeneration: Int) async -> Outcome {
        guard requestGeneration == generation, !Task.isCancelled, let base = iconsBase else { return .skipped }
        // Taken before the download: a sign-out meanwhile makes the disk copy refuse the write.
        let diskEpoch = disk?.currentEpoch
        let url = base.appendingPathComponent(host).appendingPathComponent("icon.png")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 10
        request.httpShouldHandleCookies = false
        do {
            // Download and decode both run off the actor, so several icons finishing together
            // never queue their ImageIO work behind each other or behind cache lookups.
            let (data, thumbnail) = try await Self.downloadThumbnail(request, session: session)
            guard let data, let thumbnail else { return .missing }
            guard requestGeneration == generation, !Task.isCancelled else { return .skipped }
            // Only wraps the already decoded bitmap (no decoding here); views draw it on main.
            let image = PlatformImage(retinaImage: thumbnail)
            cache.setObject(image, forKey: host as NSString, cost: thumbnail.bytesPerRow * thumbnail.height)
            if let disk {
                let server = base.absoluteString
                Task.detached(priority: .utility) {
                    // Checked on the actor, written off it: file and Keychain work never holds up
                    // the lookups every row makes.
                    guard await self.isCurrent(requestGeneration) else { return }
                    disk.write(data, host: host, server: server, epoch: diskEpoch)
                }
            }
            return .image(image)
        } catch {
            if Task.isCancelled { return .skipped }
            logger.debug("Favicon fetch failed: \(String(describing: type(of: error)), privacy: .public)")
            return .failed
        }
    }

    /// Streams the body off the actor and stops at `maximumBytes`; nil when the server answered
    /// that there is no usable icon. Throws when it gave no such answer (busy, rate limited,
    /// sign-in page of a proxy), so that is not remembered as a missing icon.
    @concurrent private static func download(_ request: URLRequest, session: URLSession) async throws -> Data? {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { bytes.task.cancel(); throw URLError(.badServerResponse) }
        guard http.statusCode == 200, http.expectedContentLength <= Int64(maximumBytes) else {
            bytes.task.cancel()
            if [200, 204, 400, 404, 410].contains(http.statusCode) { return nil }
            throw URLError(.badServerResponse)
        }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        for try await byte in bytes {
            // Content-Length may be absent or wrong: the cap applies to what arrives.
            guard data.count < maximumBytes else {
                bytes.task.cancel()
                return nil
            }
            data.append(byte)
        }
        return data
    }

    /// Fetches and decodes on the cooperative pool, returning the original bytes and a bitmap
    /// ready to draw. Nil when the answer is not an image within the limits.
    @concurrent private static func downloadThumbnail(_ request: URLRequest, session: URLSession) async throws -> (Data?, CGImage?) {
        guard let data = try await download(request, session: session) else { return (nil, nil) }
        try Task.checkCancellation()
        return (data, thumbnail(data))
    }

    /// Decoded pixels per side, at most. Above every size drawn (a 48-point header icon at 2x
    /// with enlarged interface text), so an icon is only ever scaled down on screen. Smaller
    /// images keep their own size.
    static let thumbnailPixels = 256

    /// Decodes only the display size (ImageIO subsamples large images while decoding) and
    /// forces the decode now (`ShouldCacheImmediately`), so drawing on main never decodes.
    nonisolated static func thumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return CGImageSourceCreateThumbnailAtIndex(source, largestImageIndex(source), [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    /// An ICO file lists one image per size, often the 16-pixel one first; use the largest.
    /// Reads headers only. Other formats use their first image (animations: the first frame).
    nonisolated static func largestImageIndex(_ source: CGImageSource) -> Int {
        guard CGImageSourceGetType(source) as String? == "com.microsoft.ico" else { return 0 }
        func side(_ index: Int) -> Int {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            return (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        }
        return (0..<min(CGImageSourceGetCount(source), 64)).max { side($0) < side($1) } ?? 0
    }

    /// Not after sign-out or a server change meanwhile: that would leave a site on disk.
    private func isCurrent(_ saved: Int) -> Bool { saved == generation }

    @concurrent private static func diskThumbnail(_ disk: FaviconDiskCache, host: String, server: String) async -> (image: CGImage, isStale: Bool)? {
        guard let saved = disk.read(host: host, server: server), let image = thumbnail(saved.data) else { return nil }
        return (image, saved.isStale)
    }

    private static func image(of outcome: Outcome) -> PlatformImage? {
        if case .image(let image) = outcome { return image }
        return nil
    }

    private func rememberFailure(_ host: String) {
        if failures.count >= Self.maximumMissingEntries { failures.removeAll() }
        let count = (failures[host]?.count ?? 0) + 1
        let delay = min(failureDelay * pow(2, Double(min(count, 10) - 1)), Self.maximumFailureDelay)
        failures[host] = (count, Date().addingTimeInterval(delay))
    }

    /// A stream of missing sites must not scan all 2,000 entries per failed download.
    private func rememberMissing(_ host: String) {
        guard missing.updateValue(Date(), forKey: host) == nil else { return }
        if missingSlots.count < Self.maximumMissingEntries {
            missingSlots.append(host)
        } else {
            missing.removeValue(forKey: missingSlots[nextMissingSlot])
            missingSlots[nextMissingSlot] = host
            nextMissingSlot = (nextMissingSlot + 1) % missingSlots.count
        }
    }
}

// MARK: - FaviconFetchGate

/// Admits at most `limit` icon requests at once. Further requests wait in a bounded list;
/// when it is full the oldest waiter is turned away (`false`), and a freed slot goes to the
/// newest waiter, which is most likely a row the user can see now.
actor FaviconFetchGate {
    private let limit: Int
    private let queueLimit: Int
    private(set) var running = 0
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    init(limit: Int, queueLimit: Int) {
        self.limit = max(1, limit)
        self.queueLimit = max(0, queueLimit)
    }

    /// `true`: a slot is held and must be returned with `release()`. `false`: give up.
    func acquire() async -> Bool {
        if running < limit {
            running += 1
            return true
        }
        guard queueLimit > 0 else { return false }
        if waiters.count >= queueLimit {
            waiters.removeFirst().resume(returning: false)
        }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if let next = waiters.popLast() {
            next.resume(returning: true)   // The slot passes on; `running` is unchanged.
        } else {
            running = max(0, running - 1)
        }
    }

    /// Turns every waiter away (server change, sign-out). Running requests keep their slots.
    func cancelAll() {
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume(returning: false) }
    }
}
