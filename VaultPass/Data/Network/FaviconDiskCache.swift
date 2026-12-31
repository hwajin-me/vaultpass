import Foundation
import CryptoKit
import ImageIO
import os

/// An encrypted copy of list icons on disk, so a vault's icons show as soon as it is unlocked
/// instead of downloading again after every launch.
///
/// Security goal: the files must not list the user's sites to anything that can read the app's
/// files (another process, a backup, a copied disk). An icon in memory already reveals its
/// site; a plain file named after the host would reveal it to the whole disk.
/// - Each file is sealed with AES-256-GCM (CryptoKit, NIST SP 800-38D) under a random 256-bit
///   key kept in the Keychain (`WhenUnlockedThisDeviceOnly`: not synced, not in backups).
/// - Each file is named HMAC-SHA256(key, server + host) (RFC 2104), so a name reveals no host
///   without the key, and an icon never crosses servers.
/// - Sign-out deletes the folder and the key.
///
/// Not done, deliberately: binding the key to the vault key. The icons are public images from
/// the icon service; what needs hiding is which sites the user has, and that needs the Keychain.
nonisolated final class FaviconDiskCache: @unchecked Sendable {
    static let keychainKey = "favicon-disk-cache-key"
    /// Icons change rarely. An older one is still shown while a new copy downloads, and stays
    /// if that download fails: an icon never disappears only because of its age.
    static let lifetime: TimeInterval = 30 * 24 * 3600
    /// The original image as downloaded (never a reduced copy), so icons keep their full
    /// quality. Large enough for a custom web icon (`MetadataIconError.maximumBytes`).
    static let maximumBytes = MetadataIconError.maximumBytes
    /// Nonce (12 bytes) and tag (16 bytes) of the AES-GCM combined form.
    private static let sealOverhead = 28

    private let keychain: any KeychainService & Sendable
    private let directory: URL
    /// The folder of earlier releases, which held reduced 64-pixel copies.
    private let legacyDirectory: URL?
    private let lock = NSLock()
    private var cachedKey: SymmetricKey?
    /// Known to have no key yet: reads skip the Keychain until a write creates one.
    private var knownMissing = false
    /// Advanced by `clear()`: a write begun before it must not bring the key or a file back.
    private var epoch = 0

    /// Pass to `write`, taken when the icon was requested.
    var currentEpoch: Int { lock.withLock { epoch } }
    private let logger = Logger(subsystem: "com.vaultpass", category: "FaviconDiskCache")

    init(keychain: any KeychainService & Sendable, directory: URL, legacyDirectory: URL? = nil) {
        self.keychain = keychain
        self.directory = directory
        self.legacyDirectory = legacyDirectory
    }

    /// Application Support, not Caches: the system empties Caches when space is short, and the
    /// icons then disappeared. The folder is excluded from backups when it is created.
    static func sharedDirectory() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.us.myong.vaultpass")?
            .appendingPathComponent("Library/Application Support/VaultPass/Icons", isDirectory: true)
    }

    /// Only the main app migrates the existing encrypted files. The provider is a reader.
    static func defaultDirectory() -> URL? {
        let local = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("VaultPass/Icons", isDirectory: true)
        guard let shared = sharedDirectory() else { return local }
        let fm = FileManager.default
        if let local, fm.fileExists(atPath: local.path), !fm.fileExists(atPath: shared.path) {
            do {
                try fm.createDirectory(at: shared.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: local, to: shared)
            } catch {
                Logger(subsystem: "com.vaultpass", category: "FaviconDiskCache").error("Icon migration unavailable")
                return local
            }
        }
        return shared
    }

    static let bitwardenCloudIcons = URL(string: "https://icons.bitwarden.net")!
    static let bitwardenEUIcons = URL(string: "https://icons.bitwarden.eu")!
    static func iconsBase(for environment: ServerEnvironment) -> URL? {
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

    func readWebsite(host: String, server: String) -> Entry? {
        var normalized = host.lowercased()
        while normalized.hasSuffix(".") { normalized.removeLast() }
        return read(host: normalized, server: server)
    }

    func saveAttachmentThumbnail(_ image: CGImage, item: String, id: String) {
        let generation = currentEpoch
        guard let accountData = try? keychain.read(key: KeychainKey.activeUserId),
              let account = String(data: accountData, encoding: .utf8), !account.isEmpty else { return }
        Task.detached(priority: .utility) {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { return }
            self.write(data as Data, host: id, server: Self.attachmentNamespace(account: account, item: item), epoch: generation)
        }
    }

    static func attachmentNamespace(account: String, item: String) -> String {
        "attachment:\(account.utf8.count):\(account):\(item)"
    }

    static func defaultLegacyDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("VaultPass/Icons", isDirectory: true)
    }

    /// Room for thousands of icons. Beyond it the oldest are deleted, so icons of removed items
    /// do not pile up forever.
    static let maximumTotalBytes = 256 * 1024 * 1024

    /// Once per launch: deletes the reduced copies of earlier releases (the originals are
    /// downloaded again) and the oldest icons beyond `limit`.
    func performMaintenance(limit: Int = FaviconDiskCache.maximumTotalBytes) {
        lock.lock(); defer { lock.unlock() }
        removeFolder(legacyDirectory)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
                .map { url in (url: url, values: try url.resourceValues(forKeys: keys)) }
                .sorted { ($0.values.contentModificationDate ?? .distantPast) > ($1.values.contentModificationDate ?? .distantPast) }
            var total = 0
            for file in files {
                total += file.values.fileSize ?? 0
                if total > limit { remove(file.url) }
            }
        } catch {
            logger.error("Icon cache maintenance failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    nonisolated struct Entry: Equatable, Sendable {
        let data: Data
        /// Older than `lifetime`: show it, and download a new copy.
        let isStale: Bool
    }

    /// The image stored for `host` on `server`, or nil when there is none or it does not open
    /// with this key.
    func read(host: String, server: String, now: Date = Date()) -> Entry? {
        guard let key = key(creating: false) else { return nil }
        let url = fileURL(host: host, server: server, key: key)
        let modified: Date?
        do {
            modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        } catch {
            logger.error("Icon cache entry unreadable: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
        let isStale = modified.map { now.timeIntervalSince($0) > Self.lifetime } ?? false
        do {
            let sealed = try Data(contentsOf: url)
            guard sealed.count <= Self.maximumBytes + Self.sealOverhead else { remove(url); return nil }
            let data = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key,
                                        authenticating: Self.associatedData(host: host, server: server))
            return Entry(data: data, isStale: isStale)
        } catch {
            // A file from an earlier key (sign-out raced a write) or a damaged one: drop it.
            logger.debug("Icon cache entry unreadable: \(String(describing: type(of: error)), privacy: .public)")
            remove(url)
            return nil
        }
    }

    func write(_ image: Data, host: String, server: String, epoch requested: Int? = nil) {
        guard image.count <= Self.maximumBytes else { return }
        // Under the lock throughout, as `clear()` is: no write lands between its two halves.
        lock.lock(); defer { lock.unlock() }
        guard requested == nil || requested == epoch, let key = lockedKey(creating: true) else { return }
        do {
            if !FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var folder = directory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
            }
            let sealed = try AES.GCM.seal(image, using: key, authenticating: Self.associatedData(host: host, server: server))
            guard let combined = sealed.combined else { return }
            #if os(iOS)
            let options: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]
            #else
            let options: Data.WritingOptions = [.atomic]
            #endif
            try combined.write(to: fileURL(host: host, server: server, key: key), options: options)
        } catch {
            logger.error("Icon cache write failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// Deletes every icon and the key (sign-out, another server).
    func clear() {
        // Under the lock throughout: a read meanwhile must not cache the key being deleted.
        lock.lock(); defer { lock.unlock() }
        epoch += 1
        cachedKey = nil
        knownMissing = false
        removeFolder(directory)
        removeFolder(legacyDirectory)
        do { try keychain.delete(key: Self.keychainKey) } catch {
            logger.error("Icon cache key removal failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    // MARK: - Private

    private func removeFolder(_ folder: URL?) {
        guard let folder, FileManager.default.fileExists(atPath: folder.path) else { return }
        do { try FileManager.default.removeItem(at: folder) } catch {
            logger.error("Icon cache removal failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    private func key(creating: Bool) -> SymmetricKey? {
        lock.withLock { lockedKey(creating: creating) }
    }

    /// Call with `lock` held.
    private func lockedKey(creating: Bool) -> SymmetricKey? {
        do {
            if let cachedKey { return cachedKey }
            if knownMissing, !creating { return nil }
            do {
                let data = try keychain.read(key: Self.keychainKey)
                if data.count == 32 {
                    cachedKey = SymmetricKey(data: data)
                    return cachedKey
                }
            } catch KeychainError.itemNotFound {
                // First use: created below when writing.
                knownMissing = true
            } catch {
                // Keychain unavailable (locked device, signing change): no cache this time,
                // and no new key that would orphan the files of the existing one.
                logger.error("Icon cache key unreadable: \(String(describing: type(of: error)), privacy: .public)")
                return nil
            }
            guard creating else { return nil }
            let key = SymmetricKey(size: .bits256)
            do {
                try keychain.write(data: key.withUnsafeBytes { Data($0) }, key: Self.keychainKey)
            } catch {
                logger.error("Icon cache key could not be saved: \(String(describing: type(of: error)), privacy: .public)")
                return nil
            }
            cachedKey = key
            knownMissing = false
            return key
        }
    }

    private func fileURL(host: String, server: String, key: SymmetricKey) -> URL {
        let tag = HMAC<SHA256>.authenticationCode(for: Self.associatedData(host: host, server: server), using: key)
        let name = tag.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    /// Binds a file to its server and host, so a renamed file opens for no other site.
    private static func associatedData(host: String, server: String) -> Data {
        Data(("vaultpass.icon.v1\u{0}" + server + "\u{0}" + host).utf8)
    }

    private func remove(_ url: URL) {
        do { try FileManager.default.removeItem(at: url) } catch {
            logger.debug("Icon cache entry not removed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }
}
