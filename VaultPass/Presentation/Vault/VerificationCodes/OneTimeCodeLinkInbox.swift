import Combine
import Foundation
import Observation

/// Holds a one-time code setup link another app opened with VaultPass until the vault is unlocked
/// and the browser can show it.
///
/// macOS sends `otpauth:` links to the app chosen under System Settings > General > AutoFill &
/// Passwords > Set Up Codes In, which lists the apps that declare the scheme (Info.plist).
///
/// Security: the link contains the shared secret, and any web page can open one. So it is kept in
/// memory only, for `lifetime`, is never logged, and nothing is saved from it: it only fills the
/// sheet in which the user picks a login and confirms.
@MainActor
@Observable
final class OneTimeCodeLinkInbox {
    static let shared = OneTimeCodeLinkInbox()

    /// Time to unlock the vault after opening a link.
    static let lifetime: TimeInterval = 300
    nonisolated static let maximumLength = 8_192

    /// Changes with every accepted link; observe it, then call `take()`.
    private(set) var revision = 0
    @ObservationIgnored private var link: String?
    @ObservationIgnored private var receivedAt = Date.distantPast
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var lockObserver: AnyCancellable?

    /// Cleared when a vault locks, like every other secret: a link that waited behind a sheet must
    /// not show up in the next account. One that arrives on the lock screen is kept for the unlock.
    init(now: @escaping () -> Date = Date.init) {
        self.now = now
        lockObserver = NotificationCenter.default.publisher(for: .vaultDidLock).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.clear() }
        }
    }

    var hasLink: Bool { link != nil }

    private func clear() {
        link = nil
        expiry?.cancel()
    }

    nonisolated static func accepts(_ url: URL) -> Bool {
        ["otpauth", "otpauth-migration"].contains(url.scheme?.lowercased() ?? "")
            && url.absoluteString.utf8.count <= maximumLength
    }

    /// False when the URL is not a setup link.
    @discardableResult
    func receive(_ url: URL) -> Bool {
        guard Self.accepts(url) else { return false }
        link = url.absoluteString
        receivedAt = now()
        revision &+= 1
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.lifetime)) } catch { return }
            self?.link = nil
        }
        return true
    }

    /// The waiting link, once; nil when there is none or it has expired.
    func take() -> String? {
        defer { link = nil; expiry?.cancel() }
        guard now().timeIntervalSince(receivedAt) < Self.lifetime else { return nil }
        return link
    }
}
