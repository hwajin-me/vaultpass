import Foundation
import CryptoKit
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
    /// Icons change rarely; a stale one is replaced once it is older than this.
    static let lifetime: TimeInterval = 30 * 24 * 3600
    /// A sealed thumbnail is a few KB; anything bigger is not one of ours.
    static let maximumBytes = 256 * 1024

    private let keychain: any KeychainService & Sendable
    private let directory: URL
    private let lock = NSLock()
    private var cachedKey: SymmetricKey?
    /// Known to have no key yet: reads skip the Keychain until a write creates one.
    private var knownMissing = false
    /// Advanced by `clear()`: a write begun before it must not bring the key or a file back.
    private var epoch = 0

    /// Pass to `write`, taken when the icon was requested.
    var currentEpoch: Int { lock.withLock { epoch } }
    private let logger = Logger(subsystem: "com.vaultpass", category: "FaviconDiskCache")

    init(keychain: any KeychainService & Sendable, directory: URL) {
        self.keychain = keychain
        self.directory = directory
    }

    /// The app's own Caches folder: the system may purge it, and it is never backed up.
    static func defaultDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("VaultPass/Icons", isDirectory: true)
    }

    /// The PNG stored for `host` on `server`, or nil when there is none, it expired or it
    /// does not open with this key.
    func read(host: String, server: String, now: Date = Date()) -> Data? {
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
        if let modified, now.timeIntervalSince(modified) > Self.lifetime {
            remove(url)
            return nil
        }
        do {
            let sealed = try Data(contentsOf: url)
            guard sealed.count <= Self.maximumBytes else { remove(url); return nil }
            return try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key,
                                    authenticating: Self.associatedData(host: host, server: server))
        } catch {
            // A file from an earlier key (sign-out raced a write) or a damaged one: drop it.
            logger.debug("Icon cache entry unreadable: \(String(describing: type(of: error)), privacy: .public)")
            remove(url)
            return nil
        }
    }

    func write(_ png: Data, host: String, server: String, epoch requested: Int? = nil) {
        guard png.count <= Self.maximumBytes else { return }
        // Under the lock throughout, as `clear()` is: no write lands between its two halves.
        lock.lock(); defer { lock.unlock() }
        guard requested == nil || requested == epoch, let key = lockedKey(creating: true) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let sealed = try AES.GCM.seal(png, using: key, authenticating: Self.associatedData(host: host, server: server))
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
        do {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        } catch {
            logger.error("Icon cache removal failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        do { try keychain.delete(key: Self.keychainKey) } catch {
            logger.error("Icon cache key removal failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    // MARK: - Private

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
