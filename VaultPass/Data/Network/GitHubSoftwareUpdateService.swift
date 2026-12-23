#if !APP_STORE
import CryptoKit
import Darwin
import Foundation
import Security
import os.log

// MARK: - GitHubSoftwareUpdateService

/// Reads the latest GitHub release of VaultPass, downloads its zipped app, verifies it and installs it.
///
/// - Security goal: never install or offer an app that is not VaultPass, signed by the same
///   developer team as the running copy, notarized by Apple and newer than the running copy.
///   A compromised release page, redirect or download yields an error, not an installed app.
/// - Network: an ephemeral session (no cookies, cache or credentials), a generic
///   `User-Agent: VaultPass/<version>`, and no account or device data in any request. Every request
///   and redirect must stay on HTTPS GitHub hosts or the custom feed host. Archive downloads
///   remain restricted to `SoftwareUpdatePolicy.isTrustedDownloadURL`.
///   Checks are conditional (`If-None-Match` with the stored ETag; a 304 does not count against
///   GitHub's rate limit), and a 403/429 rate limit stores a deadline before which no request
///   is sent to GitHub; the custom feed remains reachable (GitHub REST docs, "Rate limits for the REST API", "Conditional requests").
/// - Verification, in order: the archive's SHA-256 against the digest GitHub publishes for the
///   asset (when present); ZIP claims before unpacking (`ZipCentralDirectory`); then
///   `SecStaticCodeCheckValidity` with strict, all-architecture, nested-code validation against
///   the Developer ID requirement for `us.myong.vaultpass` and the running app's team (Apple TN3127
///   "Inside Code Signing: Requirements"); then the `notarized` requirement, which needs the
///   stapled notarization ticket (the release script staples it); then the identity and version
///   rules of `UpdateVerificationPolicy` on the validated signing information.
///   The team is read from the running app's own validated signature, never hard-coded; an
///   unsigned or ad-hoc build has none and refuses to prepare updates.
/// - Installing: the verified copy is copied onto the running bundle's volume, verified again,
///   and exchanged with the running bundle in one atomic rename (`renamex_np(RENAME_SWAP)`);
///   the installed bundle is verified once more and swapped back on failure. The previous copy
///   goes to the Trash. The App Sandbox normally forbids writing the Applications folder, so
///   this works only after the user grants that folder in an open panel; otherwise it fails
///   with `installLocationNotWritable` and the user saves the copy and moves it (`save`).
/// - Intentionally NOT done: `SecAssessmentCreate` (the `spctl` API) is not used. It answers
///   with the local Gatekeeper policy, which the user may have relaxed; the `notarized`
///   requirement checks the ticket itself. The new copy keeps the quarantine flag the sandbox
///   gives it, so Gatekeeper still checks it on its first launch.
/// - Homebrew: whether the cask installed this copy is read from its Caskroom receipt when the
///   sandbox allows; a Homebrew copy is never replaced in place, so Homebrew's record stays right.
nonisolated final class GitHubSoftwareUpdateService: SoftwareUpdateService {

    /// Developer ID Application, issued by Apple, for `team` and this bundle identifier.
    /// `team` must already be a validated ten-character team identifier.
    static func designatedRequirement(team: String) -> String {
        """
        anchor apple generic and identifier "us.myong.vaultpass" \
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
        and certificate leaf[subject.OU] = "\(team)"
        """
    }

    /// Apple team identifiers are ten uppercase letters or digits. Anything else is refused,
    /// which also keeps quotes out of the requirement string.
    static func isValidTeamIdentifier(_ value: String?) -> Bool {
        guard let value, value.count == 10 else { return false }
        return value.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
    }

    /// The team of the running app, from its own signature after checking that signature.
    /// `nil` for unsigned and ad-hoc builds.
    static func runningTeamIdentifier() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              isValidTeamIdentifier(team) else { return nil }
        return team
    }

    private let session: URLSession
    private let teamIdentifier: String?
    let installationSource: InstallationSource
    private let cache: UpdateResponseCache
    private let now: @Sendable () -> Date
    private let runningApp: URL
    /// Keeps the relaunch helper's pipe open until this process exits (see `relaunch`).
    private let relaunchPipe = RelaunchPipeHolder()
    private let logger = Logger(subsystem: "com.vaultpass", category: "SoftwareUpdate")

    /// - Parameters:
    ///   - teamIdentifier: injected for tests; defaults to the running app's team.
    ///   - installationSource: injected for tests; defaults to looking for a Homebrew receipt.
    ///   - cache: stored ETag, response and rate-limit deadline; tests pass ephemeral defaults.
    init(session: URLSession = URLSession(configuration: .ephemeral),
         teamIdentifier: String? = GitHubSoftwareUpdateService.runningTeamIdentifier(),
         installationSource: InstallationSource? = nil,
         cache: UpdateResponseCache = UpdateResponseCache(defaults: AppDefaults.store),
         runningApp: URL = Bundle.main.bundleURL,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session
        self.teamIdentifier = Self.isValidTeamIdentifier(teamIdentifier) ? teamIdentifier : nil
        self.installationSource = installationSource
            ?? SoftwareUpdatePolicy.installationSource(bundlePath: runningApp.resolvingSymlinksInPath().path, probe: Self.probe)
        self.cache = cache
        self.runningApp = runningApp
        self.now = now
    }

    var canVerifyUpdates: Bool { teamIdentifier != nil }

    /// `lstat` tells a missing path (`ENOENT`, `ENOTDIR`) from one the App Sandbox refuses to
    /// show (`EPERM`, `EACCES`); `FileManager.fileExists` reports both as "no".
    static func probe(_ path: String) -> PathProbe {
        var info = stat()
        if lstat(path, &info) == 0 { return .exists }
        switch errno {
        case ENOENT, ENOTDIR: return .missing
        default: return .denied
        }
    }

    /// Exchanges two items in one atomic step (`renamex_np` with `RENAME_SWAP`, same volume):
    /// either both move or neither does. Needs write access to exactly the two paths, which is
    /// what a save-panel grant gives a sandboxed app.
    static func swapItems(_ first: URL, _ second: URL) throws {
        let result = first.withUnsafeFileSystemRepresentation { a in
            second.withUnsafeFileSystemRepresentation { b -> Int32 in
                guard let a, let b else { return -1 }
                return renamex_np(a, b, UInt32(RENAME_SWAP))
            }
        }
        guard result == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)])
        }
    }

    // MARK: Check

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int
            let browser_download_url: URL
            /// "sha256:<hex>" on assets uploaded since GitHub started computing digests.
            let digest: String?
        }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let body: String?
        let html_url: URL?
        let assets: [Asset]
    }

    func check(current: SemanticVersion, includePrereleases: Bool) async throws -> UpdateCheckResult {
        let stable = try await checkStable(current: current)
        guard includePrereleases else { return stable }
        // The stable channel is authoritative even when beta checks are enabled.
        let betaFloor: SemanticVersion
        if case .available(let update) = stable {
            betaFloor = update.version
        } else {
            betaFloor = current
        }
        if let beta = try? await fetchRelease(url: SoftwareUpdatePolicy.releasesListURL,
                                              current: betaFloor, includePrereleases: true),
           case .available = beta {
            return beta
        }
        return stable
    }

    private func checkStable(current: SemanticVersion) async throws -> UpdateCheckResult {
        do {
            return try await fetchRelease(url: SoftwareUpdatePolicy.stableManifestURL,
                                          current: current, includePrereleases: false)
        } catch let error as UpdateError {
            if case .rateLimited = error { throw error }
            logger.error("Custom update feed failed; falling back to GitHub release manifest")
        } catch {
            logger.error("Custom update feed request failed; falling back to GitHub release manifest")
        }
        return try await fetchRelease(url: SoftwareUpdatePolicy.releaseManifestURL,
                                      current: current, includePrereleases: false)
    }

    private func fetchRelease(url: URL, current: SemanticVersion,
                              includePrereleases: Bool) async throws -> UpdateCheckResult {
        let isCustomFeed = url == SoftwareUpdatePolicy.stableManifestURL
        let started = now()
        if !isCustomFeed, let until = cache.retryAfter, until > started,
           until.timeIntervalSince(started) <= SoftwareUpdatePolicy.maximumRetryDelay {
            throw UpdateError.rateLimited(until: until)
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(SoftwareUpdatePolicy.userAgent(current), forHTTPHeaderField: "User-Agent")
        // The conditional request is ours; the URL cache must not answer or rewrite a 304.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        let stored = cache.response(for: url)
        if let stored { request.setValue(stored.etag, forHTTPHeaderField: "If-None-Match") }
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request, delegate: RedirectGuard()) }
        catch { throw Self.translate(error) }
        guard let http = response as? HTTPURLResponse else { throw UpdateError.invalidResponse }
        let body: Data
        switch SoftwareUpdatePolicy.classify(status: http.statusCode, headers: Self.headers(of: http), now: now()) {
        case .fresh(let etag):
            body = data
            cache.store(etag.map { StoredReleaseResponse(url: url.absoluteString, etag: $0, body: data) })
        case .notModified:
            guard let stored else {
                // A 304 to a request without our ETag: nothing to reuse.
                throw UpdateError.invalidResponse
            }
            body = stored.body
        case .notFound:
            // Only older releases lack the manifest; other failures must retain backoff semantics.
            if url == SoftwareUpdatePolicy.releaseManifestURL {
                logger.error("GitHub release manifest missing; falling back to GitHub API")
                return try await fetchRelease(url: SoftwareUpdatePolicy.latestReleaseURL,
                                              current: current, includePrereleases: false)
            }
            if isCustomFeed { throw UpdateError.invalidResponse }
            cache.store(nil)
            cache.retryAfter = nil
            return .noReleasePublished
        case .rateLimited(let until):
            if !isCustomFeed { cache.retryAfter = until }
            logger.error("Update check rate-limited by GitHub")
            throw UpdateError.rateLimited(until: until)
        case .unexpected:
            throw UpdateError.invalidResponse
        }
        if !isCustomFeed { cache.retryAfter = nil }
        let releases: [Release]
        do {
            releases = includePrereleases
                ? try JSONDecoder().decode([Release].self, from: body)
                : [try JSONDecoder().decode(Release.self, from: body)]
        } catch {
            // The stored copy may be what failed; drop it so the next check fetches anew.
            cache.store(nil)
            throw UpdateError.invalidResponse
        }
        let result = try Self.result(from: releases, current: current, includePrereleases: includePrereleases)
        if isCustomFeed, result == .noReleasePublished { throw UpdateError.invalidResponse }
        return result
    }

    /// The newest eligible release: published, with a tag in our strict format, and a final
    /// release unless pre-releases were opted into. A tag with pre-release identifiers is a
    /// pre-release even if GitHub's flag says otherwise.
    private static func result(from releases: [Release], current: SemanticVersion,
                               includePrereleases: Bool) throws -> UpdateCheckResult {
        let eligible = releases.compactMap { release -> (Release, SemanticVersion)? in
            guard !release.draft, let version = SemanticVersion(releaseTag: release.tag_name) else { return nil }
            let isPrerelease = release.prerelease || version.isPrerelease
            guard includePrereleases || !isPrerelease else { return nil }
            return (release, version)
        }
        guard let newest = eligible.max(by: { $0.1 < $1.1 }) else { return .noReleasePublished }
        let (release, version) = newest
        guard version > current else { return .upToDate }
        let assets = release.assets.map { (name: $0.name, url: $0.browser_download_url, size: $0.size) }
        guard let archive = SoftwareUpdatePolicy.archive(in: assets, version: version),
              SoftwareUpdatePolicy.isTrustedDownloadURL(archive.url) else { throw UpdateError.noArchive }
        guard archive.size <= SoftwareUpdatePolicy.maximumArchiveBytes else { throw UpdateError.tooLarge }
        let digest = release.assets.first { $0.browser_download_url == archive.url }?.digest
        return .available(AvailableUpdate(version: version, notes: release.body ?? "",
                                          archiveURL: archive.url, archiveSize: archive.size,
                                          releasePage: release.html_url,
                                          archiveDigest: SoftwareUpdatePolicy.sha256Digest(from: digest)))
    }

    private static func headers(of response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, let value = value as? String { headers[key] = value }
        }
        return headers
    }

    // MARK: Download, unpack, verify

    func prepare(_ update: AvailableUpdate, current: SemanticVersion,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try await prepareOffMain(update, current: current, progress: progress)
    }

    /// Hashing, unpacking and signature checks must not run on the main actor.
    @concurrent
    private func prepareOffMain(_ update: AvailableUpdate, current: SemanticVersion,
                                progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        guard let teamIdentifier else { throw UpdateError.unsignedBuild }
        guard SoftwareUpdatePolicy.isTrustedDownloadURL(update.archiveURL) else { throw UpdateError.untrustedLocation }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(SoftwareUpdatePolicy.temporaryFolderPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let archive = folder.appendingPathComponent("VaultPass.zip")
            try await download(update.archiveURL, to: archive, current: current, progress: progress)
            if let expected = update.archiveDigest {
                // Before unpacking: a swapped archive never reaches `ditto`.
                guard try Self.sha256(of: archive) == expected else { throw UpdateError.digestMismatch }
            } else {
                logger.info("Release publishes no archive digest; relying on the signature checks")
            }
            let unpacked = folder.appendingPathComponent("Unpacked", isDirectory: true)
            try await unpack(archive, into: unpacked)
            removeLogged(archive, what: "downloaded archive")
            let app = try singleApp(in: unpacked)
            try Self.verify(app, newerThan: current, team: teamIdentifier, release: update.version)
            return app
        } catch {
            removeLogged(folder, what: "temporary download")
            throw error
        }
    }

    /// Copies the verified app next to nothing the user owns first: the copy is staged and
    /// verified inside the private download folder, then moved into place. An existing item
    /// at the destination is exchanged with the staged copy atomically, so the previous copy
    /// lands in the private folder (the sandbox allows no backup next to the destination), and
    /// it is swapped back if the placed copy fails verification. A failed save never loses the
    /// user's old copy.
    func save(_ verifiedApp: URL, to destination: URL, current: SemanticVersion) throws {
        guard let teamIdentifier else { throw UpdateError.unsignedBuild }
        // The sandboxed app never replaces itself, even when the user picks its own bundle.
        let running = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        guard destination.standardizedFileURL.resolvingSymlinksInPath() != running else {
            throw UpdateError.wouldReplaceRunningApp
        }
        guard let folder = Self.privateFolder(of: verifiedApp) else { throw UpdateError.saveFailed }
        let fileManager = FileManager.default
        let staging = folder.appendingPathComponent("Staging", isDirectory: true)
        let staged = staging.appendingPathComponent(destination.lastPathComponent)
        do {
            if fileManager.fileExists(atPath: staging.path) { try fileManager.removeItem(at: staging) }
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
            try fileManager.copyItem(at: verifiedApp, to: staged)
        } catch {
            logger.error("Staging the update failed: \(error.localizedDescription, privacy: .private)")
            throw UpdateError.saveFailed
        }
        try Self.verify(staged, newerThan: current, team: teamIdentifier)

        if (try? destination.checkResourceIsReachable()) == true {
            do {
                try Self.swapItems(staged, destination)
            } catch {
                // An atomic swap that fails has moved nothing.
                logger.error("Replacing the existing copy failed: \(error.localizedDescription, privacy: .private)")
                throw UpdateError.replaceFailed
            }
            do {
                try Self.verify(destination, newerThan: current, team: teamIdentifier)
            } catch {
                // `staged` now holds the previous copy: put it back.
                do { try Self.swapItems(staged, destination) } catch {
                    logger.fault("Restoring the previous copy failed: \(error.localizedDescription, privacy: .private)")
                }
                throw error
            }
            // The previous copy is inside the private folder removed below.
        } else {
            do { try fileManager.moveItem(at: staged, to: destination) } catch {
                logger.error("Saving the update failed: \(error.localizedDescription, privacy: .private)")
                throw UpdateError.saveFailed
            }
            do { try Self.verify(destination, newerThan: current, team: teamIdentifier) } catch {
                removeLogged(destination, what: "rejected copy")
                throw error
            }
        }
        removeLogged(folder, what: "temporary download")
    }

    /// Replaces the running bundle with a verified download.
    ///
    /// Security goal: the bundle at the running app's path is, at every moment, either the old
    /// copy or a copy that passed full verification in place. The new copy is staged on the
    /// same volume (`itemReplacementDirectory`), verified there, exchanged atomically with the
    /// running bundle, and verified again where it now lives; a failure swaps the old copy back.
    /// Permission errors (sandbox, read-only volume) become `installLocationNotWritable`, so the
    /// caller can ask for access or fall back to saving, instead of failing silently.
    func install(_ verifiedApp: URL, current: SemanticVersion) throws -> URL {
        guard let teamIdentifier else { throw UpdateError.unsignedBuild }
        let target = runningApp.standardizedFileURL.resolvingSymlinksInPath()
        switch SoftwareUpdatePolicy.installTarget(bundlePath: target.path, installationSource: installationSource) {
        case .homebrew: throw UpdateError.managedByHomebrew
        case .translocated: throw UpdateError.translocated
        case .notAnApp: throw UpdateError.installLocationNotWritable
        case .replace: break
        }
        guard let folder = Self.privateFolder(of: verifiedApp) else { throw UpdateError.saveFailed }
        let fileManager = FileManager.default
        let staging: URL
        do {
            staging = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                          appropriateFor: target, create: true)
        } catch {
            logger.error("No staging folder beside the installed app: \(error.localizedDescription, privacy: .private)")
            throw Self.isPermissionError(error) ? UpdateError.installLocationNotWritable : UpdateError.saveFailed
        }
        // Kept only if the previous copy could not be put back: it is then the sole copy of it.
        var keepsStaging = false
        defer {
            if keepsStaging {
                logger.fault("The previous copy of VaultPass was left in a temporary folder")
            } else {
                removeLogged(staging, what: "install staging folder")
            }
        }
        let staged = staging.appendingPathComponent(target.lastPathComponent)
        do { try fileManager.copyItem(at: verifiedApp, to: staged) } catch {
            logger.error("Staging the update failed: \(error.localizedDescription, privacy: .private)")
            throw Self.isPermissionError(error) ? UpdateError.installLocationNotWritable : UpdateError.saveFailed
        }
        try Self.verify(staged, newerThan: current, team: teamIdentifier)

        do { try Self.swapItems(staged, target) } catch {
            // A failed atomic swap moved nothing: the running copy is untouched.
            logger.error("Replacing the running app failed: \(error.localizedDescription, privacy: .private)")
            throw Self.isPermissionError(error) ? UpdateError.installLocationNotWritable : UpdateError.replaceFailed
        }
        do {
            try Self.verify(target, newerThan: current, team: teamIdentifier)
        } catch {
            // `staged` now holds the previous copy: put it back.
            do { try Self.swapItems(staged, target) } catch {
                keepsStaging = true
                logger.fault("Restoring the previous copy failed: \(error.localizedDescription, privacy: .private)")
            }
            throw error
        }
        // The previous copy (now at `staged`) goes to the Trash, where the user can restore it.
        // If that fails it is deleted with the staging folder.
        do { try fileManager.trashItem(at: staged, resultingItemURL: nil) } catch {
            logger.error("Moving the previous copy to the Trash failed: \(error.localizedDescription, privacy: .private)")
        }
        removeLogged(folder, what: "temporary download")
        logger.info("Update installed")
        return target
    }

    /// Opens `app` after this process exits, from a short-lived `/bin/sh`.
    ///
    /// The helper's standard input is a pipe whose write end only this process holds: `read`
    /// returns at end of file, which the kernel delivers when this process exits, however it
    /// exits. No polling and no signals (a sandboxed child may not be allowed to signal its
    /// parent). The script is a constant; the path is passed as an argument (`$1`), never
    /// interpolated into it. If quitting is cancelled, the helper keeps waiting and opens the
    /// installed app at the next quit.
    func relaunch(_ app: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Self.relaunchScript, "vaultpass-relaunch", app.path]
        let pipe = Pipe()
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            logger.error("Starting the relaunch helper failed: \(error.localizedDescription, privacy: .private)")
            throw UpdateError.relaunchFailed
        }
        relaunchPipe.keep(pipe)
    }

    /// Waits for end of file on stdin (this process exited), then opens a new instance.
    static let relaunchScript = "read -r _; exec /usr/bin/open -n \"$1\""

    /// Sandbox denials and read-only locations, from Cocoa or POSIX errors.
    static func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           [NSFileWriteNoPermissionError, NSFileReadNoPermissionError, NSFileWriteVolumeReadOnlyError].contains(nsError.code) {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain, [Int(EPERM), Int(EACCES), Int(EROFS)].contains(nsError.code) { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error { return isPermissionError(underlying) }
        return false
    }

    /// SHA-256 of a file, read in 1 MiB chunks.
    static func sha256(of file: URL) throws -> String {
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer {
                // Read-only handle: closing cannot lose data, but a failure is still logged.
                do { try handle.close() } catch {
                    Logger(subsystem: "com.vaultpass", category: "SoftwareUpdate")
                        .error("Closing the archive failed: \(error.localizedDescription, privacy: .private)")
                }
            }
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            throw UpdateError.unpackFailed
        }
    }

    func discard(_ preparedApp: URL) {
        guard let folder = Self.privateFolder(of: preparedApp) else {
            logger.error("Refused to discard a path outside the update folder")
            return
        }
        removeLogged(folder, what: "temporary download")
    }

    func removeLeftovers() {
        let temporary = FileManager.default.temporaryDirectory
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)
        } catch {
            logger.error("Listing temporary files failed: \(error.localizedDescription, privacy: .private)")
            return
        }
        for entry in entries where entry.lastPathComponent.hasPrefix(SoftwareUpdatePolicy.temporaryFolderPrefix) {
            removeLogged(entry, what: "leftover download")
        }
    }

    /// `prepare` returns `<temporary>/VaultPassUpdate-<UUID>/Unpacked/<name>.app`. Returns the
    /// `VaultPassUpdate-` folder only when the path really has that shape, so a wrong argument
    /// can never delete anything else.
    static func privateFolder(of preparedApp: URL, temporary: URL = FileManager.default.temporaryDirectory) -> URL? {
        let unpacked = preparedApp.standardizedFileURL.deletingLastPathComponent()
        let folder = unpacked.deletingLastPathComponent()
        guard preparedApp.pathExtension == "app", unpacked.lastPathComponent == "Unpacked",
              folder.lastPathComponent.hasPrefix(SoftwareUpdatePolicy.temporaryFolderPrefix),
              folder.deletingLastPathComponent().resolvingSymlinksInPath().path
                == temporary.standardizedFileURL.resolvingSymlinksInPath().path else { return nil }
        return folder
    }

    /// Cleanup failures leave only our own temporary or rejected files behind; they are
    /// logged rather than shown because the user's action has already succeeded or failed.
    private func removeLogged(_ url: URL, what: String) {
        do { try FileManager.default.removeItem(at: url) } catch {
            logger.error("Could not remove the \(what, privacy: .public): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// A redirect stopped by `RedirectGuard` surfaces as a cancelled request.
    private static func translate(_ error: Error) -> Error {
        if error is CancellationError || error is UpdateError { return error }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return Task.isCancelled ? CancellationError() : UpdateError.untrustedLocation
        }
        return UpdateError.network
    }

    /// A file-based download task (no per-byte work in Swift). `ArchiveTransfer` checks every
    /// redirect, stops the task as soon as the announced or written size passes the bound,
    /// and moves the finished file into the private folder.
    private func download(_ url: URL, to file: URL, current: SemanticVersion,
                          progress: @escaping @Sendable (Double) -> Void) async throws {
        var request = URLRequest(url: url)
        request.setValue(SoftwareUpdatePolicy.userAgent(current), forHTTPHeaderField: "User-Agent")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 60
        let transfer = ArchiveTransfer(destination: file, limit: Int64(SoftwareUpdatePolicy.maximumArchiveBytes),
                                       progress: progress)
        // A session of its own, so the transfer is its delegate for download callbacks; same
        // configuration (ephemeral, and the test stubs) as the injected session.
        let downloads = URLSession(configuration: session.configuration, delegate: transfer, delegateQueue: nil)
        // Releases the delegate, which the session retains until invalidated.
        defer { downloads.finishTasksAndInvalidate() }
        let task = downloads.downloadTask(with: request)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    transfer.start(continuation)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            throw Self.translate(error)
        }
    }

    /// Unpacks with `ditto` after checking what the archive claims (`ZipCentralDirectory`),
    /// and watches the output while it runs: `ditto` is stopped as soon as the folder passes
    /// the size bound or the time limit, or the task is cancelled, so a lying archive cannot
    /// fill the disk. Afterwards every symlink must stay inside the folder.
    private func unpack(_ archive: URL, into folder: URL) async throws {
        _ = try ZipCentralDirectory.inspect(archive)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, folder.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw UpdateError.unpackFailed }
        let started = Date()
        do {
            while process.isRunning {
                try await Task.sleep(for: .milliseconds(50))
                if Self.unpackedBytes(in: folder) > SoftwareUpdatePolicy.maximumUnpackedBytes { throw UpdateError.tooLarge }
                if Date().timeIntervalSince(started) > SoftwareUpdatePolicy.maximumUnpackSeconds { throw UpdateError.unpackFailed }
            }
        } catch {
            process.terminate()
            process.waitUntilExit()
            throw error
        }
        guard process.terminationStatus == 0 else { throw UpdateError.unpackFailed }

        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey, .fileSizeKey]) else {
            throw UpdateError.unpackFailed
        }
        var total: Int64 = 0
        while let item = walker.nextObject() as? URL {
            let values: URLResourceValues
            do { values = try item.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey]) } catch {
                throw UpdateError.unpackFailed
            }
            total += Int64(values.fileSize ?? 0)
            if total > SoftwareUpdatePolicy.maximumUnpackedBytes { throw UpdateError.tooLarge }
            if values.isSymbolicLink == true {
                let target = item.resolvingSymlinksInPath().standardizedFileURL.path
                guard target == root || target.hasPrefix(root + "/") else { throw UpdateError.unpackFailed }
            }
        }
    }

    /// Bytes written so far. Files that `ditto` is still creating or renaming may vanish
    /// mid-walk; they are counted on the next pass, so their errors are skipped here.
    private static func unpackedBytes(in folder: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey],
                                                          options: [], errorHandler: { _, _ in true }) else { return 0 }
        var total: Int64 = 0
        while let item = walker.nextObject() as? URL {
            total += Int64((try? item.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    private func singleApp(in folder: URL) throws -> URL {
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .filter { $0.lastPathComponent != "__MACOSX" } ?? []
        guard entries.count == 1, let app = entries.first, app.pathExtension == "app" else { throw UpdateError.unpackFailed }
        return app
    }

    /// Valid Developer ID signature of `team` and this bundle, Apple's notarization ticket, and
    /// a newer version (matching `release` when given).
    static func verify(_ app: URL, newerThan current: SemanticVersion, team: String,
                       release: SemanticVersion? = nil) throws {
        guard isValidTeamIdentifier(team) else { throw UpdateError.unsignedBuild }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(designatedRequirement(team: team) as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw UpdateError.signatureInvalid }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate
                               | kSecCSCheckNestedCode | kSecCSRestrictSymlinks)
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw UpdateError.signatureInvalid
        }
        // Code requirement language keyword `notarized`: satisfied by a valid notarization
        // ticket for this code (stapled by Scripts/release.sh).
        var notarized: SecRequirement?
        guard SecRequirementCreateWithString("notarized" as CFString, [], &notarized) == errSecSuccess, let notarized,
              SecStaticCodeCheckValidity(code, flags, notarized) == errSecSuccess else {
            throw UpdateError.notNotarized
        }
        _ = try UpdateVerificationPolicy.check(signedFacts(code, app: app), expectedTeam: team,
                                               expectedBundleID: SoftwareUpdatePolicy.bundleIdentifier,
                                               release: release, current: current)
    }

    /// Team and identifier from the signature just validated, and the Info.plist it seals.
    private static func signedFacts(_ code: SecStaticCode, app: URL) -> SignedBundleFacts {
        var info: CFDictionary?
        let signing: [String: Any]
        if SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
           let values = info as? [String: Any] {
            signing = values
        } else {
            signing = [:]
        }
        let plist: [String: Any]
        do {
            let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
            plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] ?? [:]
        } catch {
            // Missing facts fail the identity check below with `signatureInvalid`.
            Logger(subsystem: "com.vaultpass", category: "SoftwareUpdate")
                .error("Reading the update's Info.plist failed: \(error.localizedDescription, privacy: .private)")
            plist = [:]
        }
        return SignedBundleFacts(teamIdentifier: signing[kSecCodeInfoTeamIdentifier as String] as? String,
                                 signingIdentifier: signing[kSecCodeInfoIdentifier as String] as? String,
                                 bundleIdentifier: plist["CFBundleIdentifier"] as? String,
                                 shortVersion: plist["CFBundleShortVersionString"] as? String)
    }
}

/// Feed requests allow HTTPS GitHub hosts and the public feed host. Returning `nil` stops the
/// redirect, which surfaces as a non-200 response and is reported as untrusted.
nonisolated private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard SoftwareUpdatePolicy.isTrustedDownloadURL(request.url)
                || (request.url?.scheme == "https" && request.url?.host == SoftwareUpdatePolicy.stableManifestURL.host
                    && request.url?.user == nil && request.url?.password == nil) else {
            task.cancel()
            return completionHandler(nil)
        }
        completionHandler(request)
    }
}

// MARK: - Download delegate

/// Session delegate of one archive download: redirect checks, the size bound, progress, and
/// moving the finished file before URLSession deletes it. Callbacks arrive on the session's
/// serial delegate queue; `start` comes from the caller, hence the lock.
nonisolated private final class ArchiveTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let destination: URL
    private let limit: Int64
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: UpdateError?
    private var moved = false
    private var reported = -1.0

    init(destination: URL, limit: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.limit = limit
        self.progress = progress
    }

    func start(_ continuation: CheckedContinuation<Void, Error>) {
        lock.withLock { self.continuation = continuation }
    }

    /// The first reason wins; the task is cancelled and completes with it.
    private func fail(_ error: UpdateError, _ task: URLSessionTask) {
        lock.withLock { if failure == nil { failure = error } }
        task.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard SoftwareUpdatePolicy.isTrustedDownloadURL(request.url) else {
            fail(.untrustedLocation, task)
            return completionHandler(nil)
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten <= limit, totalBytesExpectedToWrite <= limit else {
            fail(.tooLarge, downloadTask)
            return
        }
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        // About a hundred updates per download, not one per packet.
        let report: Bool = lock.withLock {
            guard fraction - reported >= 0.01 || (fraction == 1 && reported < 1) else { return false }
            reported = fraction
            return true
        }
        if report { progress(fraction) }
    }

    /// URLSession deletes `location` when this returns, so the file is checked and moved here.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200 else {
            lock.withLock { if failure == nil { failure = .invalidResponse } }
            return
        }
        // The final URL after redirects must still be a trusted host.
        guard SoftwareUpdatePolicy.isTrustedDownloadURL(http.url) else {
            lock.withLock { if failure == nil { failure = .untrustedLocation } }
            return
        }
        do {
            let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard Int64(size) <= limit else {
                lock.withLock { if failure == nil { failure = .tooLarge } }
                return
            }
            try FileManager.default.moveItem(at: location, to: destination)
            lock.withLock { moved = true }
        } catch {
            Logger(subsystem: "com.vaultpass", category: "SoftwareUpdate")
                .error("Keeping the downloaded archive failed: \(error.localizedDescription, privacy: .private)")
            lock.withLock { if failure == nil { failure = .unpackFailed } }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: (CheckedContinuation<Void, Error>?, UpdateError?, Bool) = lock.withLock {
            defer { continuation = nil }
            return (continuation, failure, moved)
        }
        guard let continuation = outcome.0 else { return }
        if let failure = outcome.1 {
            continuation.resume(throwing: failure)
        } else if let error {
            continuation.resume(throwing: error)
        } else if outcome.2 {
            continuation.resume()
        } else {
            continuation.resume(throwing: UpdateError.invalidResponse)
        }
    }
}

/// Holds the relaunch helper's pipe for the rest of this process, so its write end closes only
/// when the process exits.
nonisolated final class RelaunchPipeHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var pipes: [Pipe] = []
    func keep(_ pipe: Pipe) { lock.withLock { pipes.append(pipe) } }
}

// MARK: - Conditional request cache

/// The last release response with its ETag.
nonisolated struct StoredReleaseResponse: Codable, Equatable, Sendable {
    let url: String
    let etag: String
    let body: Data
}

/// Stored ETag, response and rate-limit deadline of the update check. Holds only what GitHub
/// sent publicly (release metadata), nothing about the user. `UserDefaults` is thread-safe.
nonisolated final class UpdateResponseCache: @unchecked Sendable {
    static let responseKey = "vaultpass.update.lastResponse"
    static let retryAfterKey = "vaultpass.update.retryAfter"
    /// A release list with notes is a few hundred kilobytes at most; more is not stored.
    static let maximumBodyBytes = 1024 * 1024

    private let defaults: UserDefaults
    private let logger = Logger(subsystem: "com.vaultpass", category: "SoftwareUpdate")

    init(defaults: UserDefaults) { self.defaults = defaults }

    func response(for url: URL) -> StoredReleaseResponse? {
        guard let data = defaults.data(forKey: Self.responseKey) else { return nil }
        do {
            let stored = try JSONDecoder().decode(StoredReleaseResponse.self, from: data)
            return stored.url == url.absoluteString ? stored : nil
        } catch {
            logger.error("Stored update response unreadable; dropping it")
            defaults.removeObject(forKey: Self.responseKey)
            return nil
        }
    }

    /// nil (or a response without ETag) forgets the stored response.
    func store(_ response: StoredReleaseResponse?) {
        guard let response, response.body.count <= Self.maximumBodyBytes else {
            defaults.removeObject(forKey: Self.responseKey)
            return
        }
        do {
            defaults.set(try JSONEncoder().encode(response), forKey: Self.responseKey)
        } catch {
            logger.error("Storing the update response failed: \(error.localizedDescription, privacy: .private)")
            defaults.removeObject(forKey: Self.responseKey)
        }
    }

    var retryAfter: Date? {
        get { defaults.object(forKey: Self.retryAfterKey) as? Date }
        set {
            if let newValue { defaults.set(newValue, forKey: Self.retryAfterKey) }
            else { defaults.removeObject(forKey: Self.retryAfterKey) }
        }
    }
}

// MARK: - ZIP central directory

/// Reads only the central directory of a ZIP archive (PKWARE APPNOTE 6.3.x §4.3.12 and
/// §4.3.16) to learn what it claims to contain before anything is unpacked: entry count,
/// total inflated size, whole-archive compression ratio and entry names.
///
/// - Security goal: refuse zip bombs and path tricks before `ditto` writes a byte. Claims can
///   lie, so `unpack` also watches the real output while `ditto` runs.
/// - Intentionally refused: ZIP64 and multi-disk archives (a signed VaultPass archive is far
///   below 4 GB), absolute names, ".." components, backslashes and NUL in names.
nonisolated enum ZipCentralDirectory {
    struct Summary: Equatable {
        let entries: Int
        let compressedBytes: Int64
        let uncompressedBytes: Int64
    }

    static let endRecordSize = 22
    static let maximumCommentSize = 0xFFFF
    static let maximumDirectoryBytes = 64 * 1024 * 1024
    private static let endSignature: UInt32 = 0x0605_4B50
    private static let entrySignature: UInt32 = 0x0201_4B50
    private static let entryHeaderSize = 46

    static func inspect(_ archive: URL) throws -> Summary {
        do {
            let handle = try FileHandle(forReadingFrom: archive)
            defer { try? handle.close() } // read-only handle; nothing to flush
            let size = try handle.seekToEnd()
            let tailLength = min(UInt64(endRecordSize + maximumCommentSize), size)
            try handle.seek(toOffset: size - tailLength)
            guard let tail = try handle.read(upToCount: Int(tailLength)), let end = endRecord(in: tail),
                  end.size <= maximumDirectoryBytes, UInt64(end.offset) + UInt64(end.size) <= size else {
                throw UpdateError.unpackFailed
            }
            try handle.seek(toOffset: UInt64(end.offset))
            guard let directory = try handle.read(upToCount: end.size), directory.count == end.size else {
                throw UpdateError.unpackFailed
            }
            return try summarize(directory, expectedEntries: end.entries)
        } catch let error as UpdateError {
            throw error
        } catch {
            throw UpdateError.unpackFailed
        }
    }

    /// The end-of-central-directory record: the last signature whose comment ends exactly
    /// at the end of the file.
    static func endRecord(in tail: Data) -> (entries: Int, size: Int, offset: Int)? {
        let bytes = [UInt8](tail)
        guard bytes.count >= endRecordSize else { return nil }
        var index = bytes.count - endRecordSize
        while index >= 0 {
            if le32(bytes, index) == endSignature,
               index + endRecordSize + Int(le16(bytes, index + 20)) == bytes.count {
                let entries = le16(bytes, index + 10)
                let size = le32(bytes, index + 12)
                let offset = le32(bytes, index + 16)
                guard le16(bytes, index + 4) == 0, le16(bytes, index + 6) == 0,
                      le16(bytes, index + 8) == entries, entries != 0xFFFF,
                      size != 0xFFFF_FFFF, offset != 0xFFFF_FFFF else { return nil }
                return (Int(entries), Int(size), Int(offset))
            }
            index -= 1
        }
        return nil
    }

    static func summarize(_ directory: Data, expectedEntries: Int) throws -> Summary {
        let bytes = [UInt8](directory)
        var index = 0
        var count = 0
        var compressed: Int64 = 0
        var uncompressed: Int64 = 0
        while index < bytes.count {
            guard index + entryHeaderSize <= bytes.count, le32(bytes, index) == entrySignature else {
                throw UpdateError.unpackFailed
            }
            let compressedSize = le32(bytes, index + 20)
            let uncompressedSize = le32(bytes, index + 24)
            guard compressedSize != 0xFFFF_FFFF, uncompressedSize != 0xFFFF_FFFF else { throw UpdateError.unpackFailed }
            let nameStart = index + entryHeaderSize
            let nameEnd = nameStart + Int(le16(bytes, index + 28))
            let next = nameEnd + Int(le16(bytes, index + 30)) + Int(le16(bytes, index + 32))
            guard next <= bytes.count else { throw UpdateError.unpackFailed }
            guard isSafeName(String(decoding: bytes[nameStart..<nameEnd], as: UTF8.self)) else {
                throw UpdateError.unpackFailed
            }
            count += 1
            compressed += Int64(compressedSize)
            uncompressed += Int64(uncompressedSize)
            guard count <= SoftwareUpdatePolicy.maximumArchiveEntries,
                  uncompressed <= SoftwareUpdatePolicy.maximumUnpackedBytes else { throw UpdateError.tooLarge }
            index = next
        }
        guard count == expectedEntries, count > 0 else { throw UpdateError.unpackFailed }
        guard uncompressed <= max(compressed, 1) * SoftwareUpdatePolicy.maximumCompressionRatio else {
            throw UpdateError.tooLarge
        }
        return Summary(entries: count, compressedBytes: compressed, uncompressedBytes: uncompressed)
    }

    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("/") && !name.contains("\\") && !name.contains("\0")
            && !name.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    private static func le16(_ bytes: [UInt8], _ index: Int) -> UInt16 {
        UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8
    }

    private static func le32(_ bytes: [UInt8], _ index: Int) -> UInt32 {
        UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16 | UInt32(bytes[index + 3]) << 24
    }
}

#endif
