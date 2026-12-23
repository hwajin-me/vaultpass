#if !APP_STORE
import Foundation

// MARK: - Version

/// A release version, compared by Semantic Versioning 2.0.0 precedence (§11): numerically by
/// `major.minor.patch` ("1.10.0" > "1.9.0"), and a pre-release below its final release
/// ("1.2.0-beta.2" < "1.2.0").
///
/// Two parsers: `init?(_:)` is lenient for bundle versions (optional "v", "1.2" = "1.2.0") and
/// accepts final releases only; `init?(releaseTag:)` is the strict format of VaultPass's GitHub tags.
nonisolated struct SemanticVersion: Comparable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    /// Pre-release identifiers (SemVer §9); empty for a final release.
    let prerelease: [String]

    init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        self.major = major; self.minor = minor; self.patch = patch; self.prerelease = prerelease
    }

    init?(_ text: String) {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.first == "v" || value.first == "V" { value.removeFirst() }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.count <= 9 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count else { return nil }
        major = numbers[0]
        minor = numbers.count > 1 ? numbers[1] : 0
        patch = numbers.count > 2 ? numbers[2] : 0
        prerelease = []
    }

    /// A release tag as VaultPass publishes it: an optional lowercase "v", exactly
    /// `MAJOR.MINOR.PATCH` without leading zeros, and optionally "-" and dot-separated
    /// pre-release identifiers of `[0-9A-Za-z-]` (SemVer §2, §9). Build metadata, spaces and
    /// anything else are refused: a tag in another shape is not one of ours.
    init?(releaseTag text: String) {
        guard !text.isEmpty, text.utf8.count <= Self.maximumTagLength else { return nil }
        var value = Substring(text)
        if value.first == "v" { value.removeFirst() }
        let core: Substring
        var identifiers: [String] = []
        if let dash = value.firstIndex(of: "-") {
            core = value[..<dash]
            let suffix = value[value.index(after: dash)...]
            let parts = suffix.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.allSatisfy(Self.isPrereleaseIdentifier) else { return nil }
            identifiers = parts.map(String.init)
        } else {
            core = value
        }
        let numbers = core.split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count == 3, numbers.allSatisfy(Self.isNumericIdentifier) else { return nil }
        let values = numbers.compactMap { Int($0) }
        guard values.count == 3 else { return nil }
        self.init(major: values[0], minor: values[1], patch: values[2], prerelease: identifiers)
    }

    static let maximumTagLength = 64

    var isPrerelease: Bool { !prerelease.isEmpty }

    /// `major.minor.patch` without pre-release identifiers.
    var core: SemanticVersion { SemanticVersion(major: major, minor: minor, patch: patch) }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if (lhs.major, lhs.minor, lhs.patch) != (rhs.major, rhs.minor, rhs.patch) {
            return (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
        }
        return precedes(lhs.prerelease, rhs.prerelease)
    }

    /// SemVer §11.3–11.4: a final release ranks above its pre-releases; identifiers compare
    /// numerically when both are numeric, numeric below alphanumeric, otherwise in ASCII order;
    /// a shorter list that is a prefix of a longer one ranks lower.
    private static func precedes(_ lhs: [String], _ rhs: [String]) -> Bool {
        if lhs.isEmpty { return false }
        if rhs.isEmpty { return true }
        for (left, right) in zip(lhs, rhs) where left != right {
            switch (numericValue(left), numericValue(right)) {
            case let (l?, r?): return l < r
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return Array(left.utf8).lexicographicallyPrecedes(Array(right.utf8))
            }
        }
        return lhs.count < rhs.count
    }

    private static func numericValue(_ identifier: String) -> Int? {
        identifier.utf8.allSatisfy { (48...57).contains($0) } ? Int(identifier) : nil
    }

    /// Digits only, no leading zero (except "0" itself), at most 9 digits so it fits any Int.
    private static func isNumericIdentifier(_ part: Substring) -> Bool {
        !part.isEmpty && part.utf8.count <= 9 && part.utf8.allSatisfy { (48...57).contains($0) }
            && (part == "0" || part.first != "0")
    }

    /// `[0-9A-Za-z-]+`; a purely numeric identifier follows the numeric rule (SemVer §9).
    private static func isPrereleaseIdentifier(_ part: Substring) -> Bool {
        guard !part.isEmpty, part.utf8.allSatisfy({ byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45
        }) else { return false }
        return part.utf8.allSatisfy { (48...57).contains($0) } ? isNumericIdentifier(part) : true
    }

    var description: String {
        let core = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? core : core + "-" + prerelease.joined(separator: ".")
    }
}

// MARK: - Release

/// A published release with a downloadable app archive.
nonisolated struct AvailableUpdate: Equatable, Sendable {
    let version: SemanticVersion
    /// Release notes as published, shown as plain text only.
    let notes: String
    let archiveURL: URL
    let archiveSize: Int
    let releasePage: URL?
    /// Lowercase hex SHA-256 of the archive, when the release publishes one (GitHub's asset
    /// `digest`). Checked before the archive is unpacked.
    var archiveDigest: String? = nil
}

nonisolated enum UpdateCheckResult: Equatable, Sendable {
    case upToDate
    /// The repository has no published (non-draft, non-prerelease) release yet.
    case noReleasePublished
    case available(AvailableUpdate)
}

nonisolated enum UpdateError: LocalizedError, Equatable {
    case network
    case invalidResponse
    case noArchive
    case untrustedLocation
    case tooLarge
    case unpackFailed
    case signatureInvalid
    case notNewer
    case saveFailed
    /// The chosen location is the running app itself.
    case wouldReplaceRunningApp
    /// Unsigned or ad-hoc build: there is no developer team to compare a download with.
    case unsignedBuild
    /// An existing item at the chosen location could not be replaced; it is unchanged.
    case replaceFailed
    /// GitHub limits requests; no check is sent before this time (nil: unknown, about a minute).
    case rateLimited(until: Date?)
    /// The archive does not match the SHA-256 digest published with the release.
    case digestMismatch
    /// Signed by the developer but without Apple's notarization ticket.
    case notNotarized
    /// The app's own version is not the version of the release it came from.
    case versionMismatch
    /// The sandbox (or the folder's permissions) does not let VaultPass replace its own bundle.
    case installLocationNotWritable
    /// Homebrew installed this copy; `brew` must update it so its record stays right.
    case managedByHomebrew
    /// macOS runs this copy from a read-only App Translocation mount.
    case translocated
    case relaunchFailed

    var errorDescription: String? {
        switch self {
        case .network: "Could not reach GitHub. Check your connection and try again."
        case .invalidResponse: "GitHub returned an unexpected answer. Try again later."
        case .noArchive: "The latest release has no VaultPass download yet."
        case .untrustedLocation: "The download was redirected to an untrusted location and was stopped."
        case .tooLarge: "The download is larger than expected and was stopped."
        case .unpackFailed: "The downloaded archive could not be unpacked."
        case .signatureInvalid: "The downloaded app is not signed by the VaultPass developer. It was discarded."
        case .notNewer: "The downloaded app is not newer than this version. It was discarded."
        case .saveFailed: "The new version could not be saved to the chosen folder."
        case .wouldReplaceRunningApp: "VaultPass cannot replace itself while it is running. Save the new version somewhere else, such as Downloads."
        case .replaceFailed: "The existing copy at that location could not be replaced and was left unchanged. Choose a new name or another folder."
        case .unsignedBuild: "This copy of VaultPass is not signed by a developer team, so downloads cannot be verified. Download the new version from the release page instead."
        case .rateLimited(let until):
            if let until {
                "GitHub is limiting update checks. VaultPass will check again after \(until.formatted(date: .omitted, time: .shortened))."
            } else {
                "GitHub is limiting update checks. VaultPass will check again later."
            }
        case .digestMismatch: "The download does not match the checksum published with the release. It was discarded."
        case .notNotarized: "The downloaded app is not notarized by Apple. It was discarded."
        case .versionMismatch: "The downloaded app’s version does not match the release. It was discarded."
        case .installLocationNotWritable: "VaultPass can’t write to the folder it is installed in. Save the new version and move it into place yourself."
        case .managedByHomebrew: "VaultPass was installed with Homebrew. Update it with Homebrew so Homebrew keeps track of the installed version."
        case .translocated: "macOS is running this copy of VaultPass from a temporary, read-only location. Move VaultPass into the Applications folder, open it from there, and update again."
        case .relaunchFailed: "The new version is installed. Quit VaultPass and open it again to finish."
        }
    }
}

// MARK: - Installation

/// How this copy of VaultPass was installed, as far as the sandbox lets the app know.
nonisolated enum InstallationSource: Equatable, Sendable {
    /// Installed by the Homebrew cask: update with `brew`, so Homebrew's record stays right.
    case homebrew
    /// No Homebrew receipt exists: a direct download.
    case direct
    /// The sandbox hid a place a receipt could be, so both ways are offered.
    case unknown
}

/// Result of looking for one file-system path.
nonisolated enum PathProbe: Equatable, Sendable {
    case exists
    /// Provably absent (`ENOENT`/`ENOTDIR`).
    case missing
    /// Not readable from the App Sandbox (`EPERM`/`EACCES`), so existence is unknown.
    case denied
}

// MARK: - Verification

/// What a downloaded bundle's validated signature and Info.plist say about it. Read only after
/// the signature itself has been checked, so the values are the signer's.
nonisolated struct SignedBundleFacts: Equatable, Sendable {
    let teamIdentifier: String?
    /// The code-signing identifier.
    let signingIdentifier: String?
    /// `CFBundleIdentifier` from Info.plist.
    let bundleIdentifier: String?
    /// `CFBundleShortVersionString` from Info.plist.
    let shortVersion: String?
}

/// The identity and version decisions of update verification, separate from the Security
/// framework calls so each rule is tested on its own.
nonisolated enum UpdateVerificationPolicy {
    /// Accepts only the same team and bundle identifier as the running app, a version newer
    /// than `current`, and (when known) the version of the release it was downloaded for, so
    /// an older signed build re-published under a new tag is refused. Returns the version.
    static func check(_ facts: SignedBundleFacts, expectedTeam: String, expectedBundleID: String,
                      release: SemanticVersion?, current: SemanticVersion) throws -> SemanticVersion {
        guard facts.teamIdentifier == expectedTeam,
              facts.signingIdentifier == expectedBundleID,
              facts.bundleIdentifier == expectedBundleID else { throw UpdateError.signatureInvalid }
        guard let text = facts.shortVersion, let version = SemanticVersion(text) else { throw UpdateError.signatureInvalid }
        // Bundle versions carry no pre-release part; a pre-release tag must match its core.
        if let release, version != release.core { throw UpdateError.versionMismatch }
        // A pre-release of the running version's successor ranks by its tag, not its plist.
        let effective = release ?? version
        guard effective > current else { throw UpdateError.notNewer }
        return version
    }
}

// MARK: - Service

/// Finds, downloads, verifies and installs releases. A verified copy replaces the running
/// bundle when the sandbox allows writing its folder; otherwise it is handed to the user.
nonisolated protocol SoftwareUpdateService: Sendable {
    /// False for unsigned or ad-hoc builds: checking works, downloading does not.
    var canVerifyUpdates: Bool { get }
    var installationSource: InstallationSource { get }
    func check(current: SemanticVersion, includePrereleases: Bool) async throws -> UpdateCheckResult
    /// Downloads, unpacks and verifies the release; returns the verified app bundle in a
    /// private temporary folder. `progress` receives the downloaded fraction (0...1).
    func prepare(_ update: AvailableUpdate, current: SemanticVersion,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> URL
    /// Replaces the running app with a verified download, verifying the result; returns the
    /// installed bundle. Throws `installLocationNotWritable` when the folder cannot be written.
    func install(_ verifiedApp: URL, current: SemanticVersion) throws -> URL
    /// Opens `app` once this process has exited.
    func relaunch(_ app: URL) throws
    /// Copies a verified bundle to a user-chosen location and verifies the copy again.
    func save(_ verifiedApp: URL, to destination: URL, current: SemanticVersion) throws
    /// Deletes the private folder of a prepared app that will not be saved.
    func discard(_ preparedApp: URL)
    /// Deletes temporary download folders left by an earlier run (crash, forced quit).
    func removeLeftovers()
}

// MARK: - Policy

nonisolated enum SoftwareUpdatePolicy {
    static let repository = "hwajin-me/vaultpass"
    static let stableManifestURL = URL(string: "https://raw.githubusercontent.com/hwajin-me/homebrew-tap/main/updates/vaultpass.json")!
    static let releaseManifestURL = URL(string: "https://github.com/\(repository)/releases/latest/download/update.json")!
    static let latestReleaseURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    /// The signed, zipped app is far below this; anything larger is not ours.
    static let maximumArchiveBytes = 200 * 1024 * 1024
    static let maximumUnpackedBytes: Int64 = 600 * 1024 * 1024
    /// An app bundle has a few thousand files; far more means a crafted archive.
    static let maximumArchiveEntries = 20_000
    /// Whole-archive inflation ratio. Signed app bundles compress about 3:1; a bomb, thousands to one.
    static let maximumCompressionRatio: Int64 = 100
    /// Upper bound for unpacking; ditto is stopped after this.
    static let maximumUnpackSeconds: Double = 300
    /// Temporary download folders are named with this prefix, so leftovers can be found.
    static let temporaryFolderPrefix = "VaultPassUpdate-"
    static let checkInterval: TimeInterval = 24 * 60 * 60
    /// The code-signing and bundle identifier every VaultPass release carries.
    static let bundleIdentifier = "us.myong.vaultpass"
    /// Recent releases, pre-releases included, for users who opted in.
    static let releasesListURL = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=20")!

    /// Generic: the app and version only, no account, device or install identifier.
    static func userAgent(_ version: SemanticVersion) -> String { "VaultPass/\(version.core)" }

    // MARK: Rate limits and back-off

    /// First retry after a failed check; doubles with each further failure.
    static let failureBackoffBase: TimeInterval = 60 * 60
    /// The longest wait after failures, and the furthest a server-given deadline is honoured
    /// (a later one is treated as a clock or server error and capped).
    static let maximumRetryDelay: TimeInterval = 24 * 60 * 60
    /// GitHub: "If you do not have a retry-after or x-ratelimit-reset header, wait for at least one minute."
    static let defaultRateLimitDelay: TimeInterval = 60

    /// 1 h, 2 h, 4 h, … capped at 24 h.
    static func failureBackoff(failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        let exponent = min(failures - 1, 16)
        return min(maximumRetryDelay, failureBackoffBase * Double(1 << exponent))
    }

    /// Classifies one answer of the releases API (GitHub REST "Rate limits" and "Conditional
    /// requests"). `headers` keys are compared case-insensitively.
    static func classify(status: Int, headers: [String: String], now: Date) -> ReleaseResponse {
        let headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        switch status {
        case 200: return .fresh(etag: headers["etag"].flatMap { $0.isEmpty ? nil : $0 })
        case 304: return .notModified
        case 404: return .notFound
        case 429:
            return .rateLimited(until: retryDeadline(headers: headers, now: now))
        case 403 where headers["x-ratelimit-remaining"] == "0" || headers["retry-after"] != nil:
            // A 403 is a rate limit only with these headers; otherwise it is a plain refusal.
            return .rateLimited(until: retryDeadline(headers: headers, now: now))
        default: return .unexpected
        }
    }

    /// `Retry-After` (seconds) first, then `X-RateLimit-Reset` (epoch seconds), else a minute;
    /// kept between a minute and `maximumRetryDelay` from now.
    static func retryDeadline(headers: [String: String], now: Date) -> Date {
        let deadline: Date
        if let text = headers["retry-after"], let seconds = TimeInterval(text.trimmingCharacters(in: .whitespaces)), seconds >= 0 {
            deadline = now.addingTimeInterval(seconds)
        } else if let text = headers["x-ratelimit-reset"], let epoch = TimeInterval(text.trimmingCharacters(in: .whitespaces)) {
            deadline = Date(timeIntervalSince1970: epoch)
        } else {
            deadline = now.addingTimeInterval(defaultRateLimitDelay)
        }
        let earliest = now.addingTimeInterval(defaultRateLimitDelay)
        let latest = now.addingTimeInterval(maximumRetryDelay)
        return min(max(deadline, earliest), latest)
    }

    /// GitHub publishes asset digests as "sha256:<64 hex>". Anything else is ignored.
    static func sha256Digest(from text: String?) -> String? {
        guard let text, text.hasPrefix("sha256:") else { return nil }
        let hex = text.dropFirst("sha256:".count).lowercased()
        guard hex.utf8.count == 64, hex.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return String(hex)
    }

    // MARK: Install target

    /// Where the running bundle can be replaced in place, or why not.
    static func installTarget(bundlePath: String, installationSource: InstallationSource) -> InstallTarget {
        if installationSource == .homebrew || isHomebrewPath(bundlePath) { return .homebrew }
        if bundlePath.contains("/AppTranslocation/") { return .translocated }
        guard bundlePath.hasSuffix(".app"), bundlePath.hasPrefix("/") else { return .notAnApp }
        return .replace
    }

    /// A bundle inside (or resolving into) a Homebrew Caskroom.
    static func isHomebrewPath(_ path: String) -> Bool {
        path.hasPrefix("/opt/homebrew/Caskroom/") || path.hasPrefix("/usr/local/Caskroom/") || path.contains("/Caskroom/")
    }

    /// Downloads and redirects may only use HTTPS on GitHub hosts.
    static func isTrustedDownloadURL(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased() else { return false }
        return ["github.com", "api.github.com", "objects.githubusercontent.com",
                "release-assets.githubusercontent.com", "github-releases.githubusercontent.com"].contains(host)
    }

    static func isDue(lastCheck: Date?, now: Date) -> Bool {
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= checkInterval || lastCheck > now
    }

    /// The update command for the cask published in this repository (README "Homebrew").
    /// Tap-qualified, so an unrelated cask named "vaultpass" can never be upgraded instead.
    static let homebrewUpgradeCommand = "brew update && brew upgrade --cask hwajin-me/tap/vaultpass"

    /// Where Homebrew keeps the cask's receipt on Apple silicon and on Intel.
    static let caskroomPaths = ["/opt/homebrew/Caskroom/vaultpass", "/usr/local/Caskroom/vaultpass"]

    /// A receipt (or a bundle running from a Caskroom) means Homebrew; every location
    /// provably empty means a direct download; anything hidden by the sandbox means unknown.
    static func installationSource(bundlePath: String, probe: (String) -> PathProbe) -> InstallationSource {
        if isHomebrewPath(bundlePath) { return .homebrew }
        let results = caskroomPaths.map(probe)
        if results.contains(.exists) { return .homebrew }
        return results.allSatisfy { $0 == .missing } ? .direct : .unknown
    }

    /// Picks the app archive, published as `VaultPass-<version>.zip`.
    static func archive(in assets: [(name: String, url: URL, size: Int)], version: SemanticVersion) -> (url: URL, size: Int)? {
        assets.first { $0.name == "VaultPass-\(version).zip" }.map { ($0.url, $0.size) }
    }
}

/// One answer of the releases API, classified (see `SoftwareUpdatePolicy.classify`).
nonisolated enum ReleaseResponse: Equatable, Sendable {
    case fresh(etag: String?)
    /// 304: the stored response is still current (and did not count against the rate limit).
    case notModified
    case notFound
    case rateLimited(until: Date)
    case unexpected
}

nonisolated enum InstallTarget: Equatable, Sendable {
    case replace
    case homebrew
    case translocated
    case notAnApp
}

/// When the next automatic check may run: daily after a success, backing off exponentially
/// after failures, and never before a rate-limit deadline.
nonisolated struct UpdateCheckSchedule: Equatable, Sendable {
    var lastSuccess: Date?
    var lastFailure: Date?
    var consecutiveFailures = 0
    var retryAfter: Date?

    func isDue(now: Date) -> Bool {
        // A deadline further away than the policy allows comes from a clock set back; ignored.
        if let retryAfter, retryAfter > now,
           retryAfter.timeIntervalSince(now) <= SoftwareUpdatePolicy.maximumRetryDelay { return false }
        if consecutiveFailures > 0, let lastFailure, lastFailure <= now,
           now.timeIntervalSince(lastFailure) < SoftwareUpdatePolicy.failureBackoff(failures: consecutiveFailures) {
            return false
        }
        return SoftwareUpdatePolicy.isDue(lastCheck: lastSuccess, now: now)
    }

    mutating func recordSuccess(at date: Date) {
        lastSuccess = date
        lastFailure = nil
        consecutiveFailures = 0
        retryAfter = nil
    }

    mutating func recordFailure(at date: Date, retryAfter deadline: Date?) {
        lastFailure = date
        consecutiveFailures = min(consecutiveFailures + 1, 32)
        retryAfter = deadline
    }
}

#endif
