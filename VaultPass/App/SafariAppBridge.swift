import AppKit
import SafariServices
import Combine
import Foundation
import Darwin
import Security
import os

/// The app alone reads the already-decrypted vault. The extension receives no key.
@MainActor final class SafariAppBridge {
    private static var retained: SafariAppBridge?
    private let session = SafariFillSession()
    /// "Sign in with" flows; ended with the fill grants on lock, account switch and epoch change.
    private let signIn = SafariSignInFlows()
    private var lastEpoch: UInt64?
    private var watcher: Task<Void, Never>?
    private var prewarming: Task<Void, Never>?
    private var terminating: (any NSObjectProtocol)?
    private weak var root: RootViewModel?
    private let vault: VaultRepositoryImpl
    /// Save Login and Generate Password. Nil: the bridge answers those with "rejected".
    private let saves: SafariSaveCoordinator?
    /// `activeAccountID`: the account whose vault the app has open (AutoFill requests name theirs).
    /// `favicons`: the app's website icon loader, read from its memory cache only (`icons`).
    static func start(root: RootViewModel, vault: VaultRepositoryImpl, saves: SafariSaveCoordinator? = nil,
                      favicons: FaviconLoader? = nil, activeAccountID: @escaping @MainActor () -> String?) {
        // A fixture run would open its socket in the App Group the installed VaultPass's Safari
        // extension uses, and answer it with sample items (see `FixtureIsolation`).
        guard !AppContainer.isRunningTests, !FixtureIsolation.isActive else { return }
        let bridge = SafariAppBridge(root: root, vault: vault, saves: saves)
        bridge.activeAccountID = activeAccountID
        bridge.favicons = favicons
        retained = bridge
        // Quitting ends every vault session: the extension must not keep showing rows.
        bridge.terminating = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                signalVaultChange()
                // The session ends with the app: no AutoFill request may be stamped with it.
                AutofillSessionID.publish(unlocked: false)
            }
        // The system AutoFill extension asks for a filled login's code (`AutofillCodeRequest`).
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(bridge).toOpaque(),
                                        { _, _, _, _, _ in Task { @MainActor in await SafariAppBridge.retained?.copyRequestedCode() } },
                                        AutofillCodeRequest.notification as CFString, nil, .deliverImmediately)
        bridge.watch(root)
        bridge.listen()
    }

    // MARK: - Open & Fill

    enum OpenAndFillResult { case fillingInSafari, openedWithoutFill, nothingToOpen }

    /// Asks VaultPass's Safari extension to open the item's website in a tab of its own and fill
    /// it there (`SafariOpenAndFill`). When the extension cannot be reached (turned off, or
    /// Safari not running), the website opens in the default browser and nothing is filled.
    static func openAndFill(_ item: VaultItem) async -> OpenAndFillResult {
        guard let url = PendingOpenFill.website(of: item) else { return .nothingToOpen }
        let failure: (any Error)? = await withCheckedContinuation { done in
            SFSafariApplication.dispatchMessage(withName: PendingOpenFill.messageName,
                                                toExtensionWithIdentifier: PendingOpenFill.extensionIdentifier,
                                                userInfo: ["itemID": item.id, "url": url.absoluteString]) { @Sendable error in
                // SafariServices replies on its XPC queue. Without @Sendable the closure would
                // be main-actor isolated and trap there (the crash of build 13).
                done.resume(returning: error)
            }
        }
        guard let failure else {
            // The extension opens the tab; Safari comes to the front so the user sees it fill.
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first?.activate()
            return .fillingInSafari
        }
        log.info("Open & Fill without the Safari extension: \(String(describing: type(of: failure)), privacy: .public)")
        NSWorkspace.shared.open(url)
        return .openedWithoutFill
    }

    // MARK: - Verification code after filling

    /// Copies the current code of a just-filled login through `SecretClipboard` (concealed,
    /// this Mac only, cleared by the clipboard setting and on lock) when the setting, the
    /// item's reprompt and its collection's password visibility allow (`AutofillCodeCopy`).
    private func copyCodeAfterFill(itemID: String, session: AutofillSession) async -> Bool {
        do {
            return try await codeCopier.copyCode(itemID: itemID, session: session)
        } catch {
            Self.log.error("Verification code not copied: \(String(describing: type(of: error)), privacy: .public)")
            return false
        }
    }

    private var codeCopier: AutofillCodeCopier {
        let vault = self.vault
        return AutofillCodeCopier(
            current: { [weak self] in
                // The generation first (an await), then the root's state with no await after
                // it: a lock or switch on the main actor cannot slip in before the caller acts.
                let generation = await vault.sessionGeneration
                guard let root = self?.root, root.isVaultUnlocked, !root.safariBlocked else { return nil }
                return AutofillSession(epoch: root.safariEpoch, generation: generation)
            },
            item: { id in
                let snapshot = try await vault.itemsSnapshot()
                guard let item = snapshot.items.first(where: { $0.id == id }) else { return nil }
                let collections = item.organizationId == nil ? [] : try await vault.collections()
                return (item, item.organizationId == nil || item.canViewPassword(in: CollectionIndex(collections)))
            },
            code: { seed in try await GenerateTOTPCodeUseCaseImpl(crypto: VaultPassCryptoServiceImpl()).execute(seed: seed, at: Date()).digits },
            copy: { SecretClipboard.shared.copy($0) },
            enabled: { AutofillCodeCopy.isEnabled(in: AppDefaults.store) })
    }

    /// The system AutoFill extension filled a login: take its single-use request.
    private func copyRequestedCode() async {
        // The session is captured with no await before the request is judged, so the request
        // is held against exactly this session; the generation read below cannot adopt a later
        // one, because any lock, unlock or switch also changes the epoch checked after it.
        guard let root, root.isVaultUnlocked, !root.safariBlocked else { return }
        let epoch = root.safariEpoch
        guard let request = AutofillCodeRequest.take() else { return }
        guard publishedEpoch == epoch,
              AutofillCodeRequest.accepts(request, activeAccountID: activeAccountID(), currentSessionID: AutofillSessionID.current()) else {
            Self.log.info("AutoFill code request ignored: another account or another vault session")
            return
        }
        let generation = await vault.sessionGeneration
        guard root.safariEpoch == epoch, root.isVaultUnlocked, !root.safariBlocked else { return }
        _ = await copyCodeAfterFill(itemID: request.itemID, session: AutofillSession(epoch: epoch, generation: generation))
    }

    /// An "ok" fill reply that carries values (not a "Sign in with" button to press).
    nonisolated static func filledValues(_ reply: Data) -> Bool {
        guard let object = replyObject(reply), object["status"] as? String == "ok",
              let fields = object["fields"] as? [String: Any] else { return false }
        return !fields.isEmpty
    }

    /// `reply` with `extra` keys; the unchanged reply if it cannot be re-encoded, so the fill
    /// itself still goes out (the note is only lost).
    nonisolated static func adding(_ extra: [String: Any], to reply: Data) -> Data {
        guard var object = replyObject(reply) else { return reply }
        object.merge(extra) { _, new in new }
        do {
            return try JSONSerialization.data(withJSONObject: object)
        } catch {
            log.error("Fill reply note not added: \(String(describing: type(of: error)), privacy: .public)")
            return reply
        }
    }

    nonisolated private static func replyObject(_ reply: Data) -> [String: Any]? {
        do {
            return try JSONSerialization.jsonObject(with: reply) as? [String: Any]
        } catch {
            log.error("Fill reply unreadable: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }

    /// Lock, sign-out and account switch all change the root's screen: forget grants, the
    /// index and sign-in flows at once, not at the next Safari request. (The published value
    /// is read as an async sequence; VaultPassApp.swift stays untouched.)
    private func watch(_ root: RootViewModel) {
        let screens = root.$screen.values
        watcher = Task { [weak self] in
            for await _ in screens {
                guard let self else { return }
                // A new screen is a new vault session (lock, unlock, sign-out, switch): a new
                // session ID for AutoFill code requests (none while locked), and one still
                // waiting is dropped. `publishedEpoch` says which epoch the ID belongs to.
                AutofillCodeRequest.clear()
                if let root = self.root {
                    AutofillSessionID.publish(unlocked: root.isVaultUnlocked && !root.safariBlocked)
                    self.publishedEpoch = root.safariEpoch
                }
                // A running extension drops the rows it keeps for an instant listing and any
                // Open & Fill not yet sent.
                Self.signalVaultChange()
                self.prewarming?.cancel()
                await self.session.forget()
                await self.signIn.forget()
                self.prewarmIndex()
            }
        }
    }

    /// After unlock, builds the site index off the main actor, so the first popover answers as
    /// fast as the later ones. The vault may still be loading, so it looks again for a while.
    private func prewarmIndex() {
        let vault = self.vault, session = self.session
        prewarming = Task { [weak self] in
            for _ in 0..<30 {
                guard !Task.isCancelled, let root = self?.root, root.isVaultUnlocked, !root.safariBlocked else { return }
                let ticket = await session.forgotten
                do {
                    let snapshot = try await vault.itemsSnapshot()
                    if !snapshot.items.isEmpty { return await session.prewarm(snapshot.items, revision: snapshot.revision, ticket: ticket) }
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    Self.log.debug("Safari index not prepared: \(String(describing: type(of: error)), privacy: .public)")
                    return
                }
            }
        }
    }
    private var activeAccountID: @MainActor () -> String? = { nil }
    /// Nil: rows get custom icons only.
    private var favicons: FaviconLoader?
    /// The Safari epoch the published `AutofillSessionID` belongs to. Until the screen watcher
    /// has published a new ID after a lock or switch, the epochs differ and requests wait out.
    private var publishedEpoch: UInt64?

    private init(root: RootViewModel, vault: VaultRepositoryImpl, saves: SafariSaveCoordinator?) {
        self.root = root; self.vault = vault; self.saves = saves
    }
    nonisolated private static let log = Logger(subsystem: "com.vaultpass", category: "Safari")

    /// Lock, unlock, account switch or quit. The notification carries nothing; see
    /// `SafariVaultSignal`.
    nonisolated static func signalVaultChange() {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(SafariVaultSignal.name as CFString), nil, nil, true)
    }

    /// Records why Safari cannot reach VaultPass, for the extension's popover; nil clears it.
    /// Only a short code is stored, never a path.
    private static func report(_ failure: String?) {
        if let failure { log.error("Safari connection unavailable: \(failure, privacy: .public)") }
        SharedPreferences.store?.set(failure, forKey: SafariSocket.failureKey)
    }

    /// A kernel queue that becomes readable when an entry of the socket's folder is added,
    /// removed or renamed. Nil when the folder cannot be watched.
    private static func watchFolder(of path: String) -> (queue: Int32, folder: Int32)? {
        let folder = open((path as NSString).deletingLastPathComponent, O_EVTONLY)
        guard folder >= 0 else { return nil }
        let queue = kqueue()
        var change = kevent(ident: UInt(folder), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR),
                            fflags: UInt32(NOTE_WRITE | NOTE_DELETE | NOTE_RENAME), data: 0, udata: nil)
        guard queue >= 0, kevent(queue, &change, 1, nil, 0, nil) == 0 else {
            if queue >= 0 { close(queue) }
            close(folder)
            return nil
        }
        return (queue, folder)
    }

    private func listen() {
        let path: String
        do { path = try SafariSocket.path() } catch { return Self.report("container") }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return Self.report("socket errno=\(errno)") }
        // Only one app instance should own this endpoint. Never unlink a live listener.
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        // Non-blocking, because this runs on the main thread while launching. A listener that
        // is too busy to answer at once is still alive.
        if probe >= 0 { _ = fcntl(probe, F_SETFL, O_NONBLOCK) }
        let connected = probe >= 0 ? try? SafariSocket.withAddress { connect(probe, $0, $1) } : nil
        let probeError = errno
        let active = connected == 0 || (connected != nil && [EINPROGRESS, EAGAIN].contains(probeError))
        if probe >= 0 { close(probe) }
        guard !active else {
            close(fd)
            Self.log.info("Another VaultPass instance owns the Safari connection")
            return
        }
        unlink(path)
        let bound: Int32
        do { bound = try SafariSocket.withAddress { bind(fd, $0, $1) } } catch {
            close(fd); return Self.report("address")
        }
        guard bound == 0 else { let code = errno; close(fd); return Self.report("bind errno=\(code)") }
        // Owner only before anything can connect, and no listener without it. The container
        // folder and the peer's code signature (`SafariSocket.verify`) protect it as well.
        guard chmod(path, 0o600) == 0 else { let code = errno; close(fd); return Self.report("chmod errno=\(code)") }
        guard Darwin.listen(fd, 4) == 0 else { let code = errno; close(fd); return Self.report("listen errno=\(code)") }
        var node = stat()
        guard lstat(path, &node) == 0 else { let code = errno; close(fd); return Self.report("lstat errno=\(code)") }
        let inode = node.st_ino
        Self.report(nil)
        let watch = Self.watchFolder(of: path)
        Thread.detachNewThread { [weak self] in
            while true {
                var current = stat()
                if lstat(path, &current) != 0 || current.st_ino != inode {
                    close(fd)
                    if let watch { close(watch.queue); close(watch.folder) }
                    Task { @MainActor [weak self] in self?.listen() }
                    return
                }
                // Sleeps until a connection arrives or the folder changes (the socket was
                // replaced); without the folder watch it has to look now and then.
                var ready = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                             pollfd(fd: watch?.queue ?? -1, events: Int16(POLLIN), revents: 0)]
                let polled = poll(&ready, 2, watch == nil ? 5_000 : 60_000)
                if polled == 0 { continue }
                if let watch, polled > 0, ready[1].revents != 0 {
                    var event = kevent(); var now = timespec()
                    _ = kevent(watch.queue, nil, 0, &event, 1, &now)   // Consumes the notification.
                }
                if polled < 0 {
                    let code = errno
                    Logger(subsystem: "com.vaultpass", category: "Safari").error("poll errno=\(code)")
                    if code != EINTR { Thread.sleep(forTimeInterval: 0.1) }
                    continue
                }
                guard ready[0].revents != 0 else { continue }
                let peer = accept(fd, nil, nil)
                if peer < 0 {
                    let code = errno
                    Logger(subsystem: "com.vaultpass", category: "Safari").error("accept errno=\(code)")
                    if code == EINTR || code == ECONNABORTED { continue }
                    Thread.sleep(forTimeInterval: code == EMFILE ? 1 : 0.1)
                    continue
                }
                // One thread per connection: a slow or idle connection never blocks another.
                guard SafariConnectionCount.shared.enter() else { close(peer); continue }
                Thread.detachNewThread { [weak self] in
                    defer { close(peer); SafariConnectionCount.shared.leave() }
                    self?.serve(peer)
                }
            }
        }
    }

    /// One kept connection: full signature check and nonce once, then requests until the
    /// extension goes quiet. Before each request the peer's audit token and code validity are
    /// checked again, and again before the reply is written.
    nonisolated private func serve(_ peer: Int32) {
        SafariSocket.configure(peer)
        guard let verified = SafariSocket.verify(peer, identifier: "us.myong.vaultpass.safari") else { return }
        var nonce = Data(count: 32)
        let randomStatus = nonce.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard randomStatus == errSecSuccess, (try? SafariSocket.write(nonce, to: peer, deadline: Date().addingTimeInterval(2))) != nil else { return }
        var first = true
        var patience = SafariPatience.start
        while true {
            // Idle connections close after a while; the extension reconnects on demand.
            let idle = Date().addingTimeInterval(first ? 2 : SafariConnectionCount.idleTimeout)
            guard let packet = try? SafariSocket.read(peer, maximum: first ? 8224 : 8192, deadline: idle),
                  SafariSocket.stillTrusted(peer, verified) else { return }
            let body: Data
            if first {
                guard packet.prefix(32) == nonce else { return }
                body = Data(packet.dropFirst(32)); first = false
            } else {
                body = packet
            }
            let pending = SafariPendingResponse()
            Task { @MainActor [weak self] in
                // A request already answered "appBusy" must never run later.
                guard let self, pending.claim() else { return }
                pending.finish(await self.respond(body))
            }
            let response: Data
            switch pending.wait(start: patience, finish: SafariPatience.finish) {
            case .reply(let data):
                response = data
                patience = SafariPatience.start
            case .notStarted:
                // The main thread is busy: say so, instead of a silence that looks like a lock.
                // The next request on this connection waits longer.
                Self.log.info("Safari request answered as busy")
                response = SafariSaveReply.status("appBusy")
                patience = SafariPatience.startAfterBusy
            case .noAnswer:
                Self.log.error("Safari request did not finish in time")
                return
            }
            guard SafariSocket.stillTrusted(peer, verified),
                  (try? SafariSocket.write(response, to: peer, deadline: Date().addingTimeInterval(2))) != nil else { return }
        }
    }

    private func respond(_ request: Data) async -> Data {
        let locked = SafariSaveReply.status("locked")
        // Safari resolves the extension relative to its containing application.
        // This fixed command needs no unlock, website access or vault data.
        if SafariSettingsCommand.matches(request) {
            return await withCheckedContinuation { continuation in
                SFSafariApplication.showPreferencesForExtension(withIdentifier: "us.myong.vaultpass.safari") { @Sendable error in
                    if let error { Self.log.error("Safari settings failed, code \((error as NSError).code, privacy: .public)") }
                    continuation.resume(returning: SafariSaveReply.status(error == nil ? "ok" : "failed"))
                }
            }
        }
        if SafariUnlockCommand.matches(request) {
            if root?.isVaultUnlocked == true { return SafariSaveReply.status("ok") }
            return SafariSaveReply.status(root?.requestSafariUnlock() == true ? "pending" : "unavailable")
        }
        // Locked: answer "locked" before decoding, so a sent login is never even parsed or kept.
        guard let root, root.isVaultUnlocked, !root.safariBlocked else {
            await session.forget(); await signIn.forget()
            return locked
        }
        let epoch = root.safariEpoch
        if lastEpoch != epoch {
            // Unlock, lock or account switch since the last request: earlier grants and saves are stale.
            if lastEpoch != nil { saves?.discardAll() }
            lastEpoch = epoch; await session.invalidate(); await signIn.forget()
        }
        let generation = await vault.sessionGeneration
        if SafariSignInRequest.isSignIn(request) {
            return await handleSignIn(request, root: root, epoch: epoch, generation: generation)
        }
        let parsed: SafariFillRequest
        do { parsed = try SafariFillRequest.decode(request) } catch { return SafariSaveReply.status("rejected") }
        if ["save", "generate"].contains(parsed.action) {
            return await save(parsed, root: root, epoch: epoch, generation: generation)
        }
        if parsed.action == "count" {
            return await count(request, root: root, epoch: epoch, generation: generation)
        }
        if SafariFillRequest.rowFields[parsed.action] != nil {
            return await rowAction(parsed, root: root, epoch: epoch, generation: generation)
        }
        if parsed.action == "icons" {
            return await icons(parsed, root: root, epoch: epoch, generation: generation)
        }
        // Vault contexts (work, personal): a listing is ordered or narrowed by the window's context,
        // and a fill is checked against it again. Read from the App Group per request, so a change
        // in Settings applies at once.
        let contexts = SafariContextState(configuration: VaultContextStore().configuration(), accountID: activeAccountID())
        do {
            let vault = self.vault
            let response = try await session.handlePending(request, peerTrusted: true, generation: generation,
                revisioned: {
                    let snapshot = try await vault.itemsSnapshot()
                    return (items: snapshot.items, revision: Optional(snapshot.revision))
                }, currentGeneration: { await vault.sessionGeneration },
                oneTimeCode: { seed in
                    try await GenerateTOTPCodeUseCaseImpl(crypto: VaultPassCryptoServiceImpl()).execute(seed: seed, at: Date()).digits
                }, contexts: contexts)
            let currentGeneration = await vault.sessionGeneration
            guard root.isVaultUnlocked, !root.safariBlocked, root.safariEpoch == epoch, currentGeneration == generation else { await session.invalidate(); return locked }
            // The login's values are on their way to the page: its code follows on the clipboard.
            if parsed.action == "fill", parsed.kind == "login", let itemID = parsed.itemID, Self.filledValues(response),
               await copyCodeAfterFill(itemID: itemID, session: AutofillSession(epoch: epoch, generation: generation)) {
                return Self.adding(["codeCopied": true], to: response)
            }
            return response
        } catch SafariFillError.noLongerListed {
            // Said apart from a refusal: the popover then names the item and asks for a refresh.
            return SafariSaveReply.status("noMatch")
        } catch { return SafariSaveReply.status("rejected") }
    }

    /// "Sign in with": the flow actor releases one provider value per step, on the provider's
    /// exact origin only. A reply is withheld if VaultPass locked or switched while it was made.
    private func handleSignIn(_ request: Data, root: RootViewModel, epoch: UInt64, generation: UInt64) async -> Data {
        let locked = SafariSaveReply.status("locked")
        do {
            let vault = self.vault
            let snapshot = try await vault.itemsSnapshot()
            let items = snapshot.items
            let collections = try await vault.collections()
            let index = await session.index(for: items, revision: snapshot.revision)
            let response = try await signIn.handle(request, generation: generation, items: items, index: index, collections: collections,
                oneTimeCode: { seed in
                    try await GenerateTOTPCodeUseCaseImpl(crypto: VaultPassCryptoServiceImpl()).execute(seed: seed, at: Date()).digits
                })
            let currentGeneration = await vault.sessionGeneration
            guard root.isVaultUnlocked, !root.safariBlocked, root.safariEpoch == epoch, currentGeneration == generation else {
                await signIn.forget(); await session.invalidate()
                return locked
            }
            return response
        } catch {
            Logger(subsystem: "com.vaultpass", category: "Safari").error("Sign-in request refused: \(String(describing: type(of: error)), privacy: .public)")
            return SafariSaveReply.status("rejected")
        }
    }

    /// Toolbar badge: a number from the session's cached listing, no grant and no value.
    private func count(_ request: Data, root: RootViewModel, epoch: UInt64, generation: UInt64) async -> Data {
        do {
            let snapshot = try await vault.itemsSnapshot()
            let reply = try await session.matchCount(request, peerTrusted: true, generation: generation,
                                                     items: snapshot.items, revision: snapshot.revision)
            let currentGeneration = await vault.sessionGeneration
            guard root.isVaultUnlocked, !root.safariBlocked, root.safariEpoch == epoch, currentGeneration == generation else {
                return SafariSaveReply.status("locked")
            }
            return reply
        } catch {
            Self.log.error("Safari badge count refused: \(String(describing: type(of: error)), privacy: .public)")
            return SafariSaveReply.status("rejected")
        }
    }

    /// The popover's row actions: copy a listed login's user name, password or current code
    /// through `SecretClipboard` (concealed, auto-cleared, cleared on lock), or reveal its
    /// password to the popover. The row's listing grant names the item (`SafariFillSession.rowItem`);
    /// reprompt and the collection's password visibility decide (`SafariRowAccess`). A copied
    /// value never leaves the app; a revealed one goes to the popover only, never to the page.
    /// Values are never logged.
    private func rowAction(_ request: SafariFillRequest, root: RootViewModel, epoch: UInt64, generation: UInt64) async -> Data {
        guard let field = request.field.flatMap(SafariRowAccess.Field.init(rawValue:)),
              let action = SafariRowAccess.Action(rawValue: request.action) else { return SafariSaveReply.status("rejected") }
        do {
            try await session.admit()
            let snapshot = try await vault.itemsSnapshot()
            let contexts = SafariContextState(configuration: VaultContextStore().configuration(), accountID: activeAccountID())
            let item = try await session.rowItem(request, generation: generation, items: snapshot.items, revision: snapshot.revision,
                                                 contexts: contexts)
            var canViewPassword = true
            if item.organizationId != nil {
                let collections = try await vault.collections()
                canViewPassword = item.canViewPassword(in: CollectionIndex(collections))
            }
            let value: String
            switch try SafariRowAccess.source(item, field: field, action: action, canViewPassword: canViewPassword) {
            case .value(let text):
                value = text
            case .seed(let seed):
                value = try await GenerateTOTPCodeUseCaseImpl(crypto: VaultPassCryptoServiceImpl()).execute(seed: seed, at: Date()).digits
            }
            // The generation last (an await), then the main actor's state with no await before
            // the copy or the reply: a lock, unlock or account switch while the item was read
            // cannot put the previous session's value on the clipboard or into the popover.
            let currentGeneration = await vault.sessionGeneration
            guard root.isVaultUnlocked, !root.safariBlocked, root.safariEpoch == epoch, currentGeneration == generation else {
                await session.invalidate()
                return SafariSaveReply.status("locked")
            }
            if action == .copy {
                SecretClipboard.shared.copy(value)
                return SafariSaveReply.status("ok")
            }
            return try JSONSerialization.data(withJSONObject: ["version": 1, "status": "ok", "value": value] as [String: Any])
        } catch let refusal as SafariRowAccess.Refusal {
            return SafariSaveReply.status(refusal.rawValue)
        } catch SafariFillError.noLongerListed {
            return SafariSaveReply.status("noMatch")
        } catch {
            Self.log.error("Safari row action refused: \(String(describing: type(of: error)), privacy: .public)")
            return SafariSaveReply.status("rejected")
        }
    }

    /// The popover's row icons, for rows whose listing grants still check out
    /// (`SafariFillSession.iconItems`, which also applies the window's context and a budget
    /// of its own). Only what the app already holds in memory: the favicon loader's cache and
    /// the custom icon cache (`AttachmentIconService`). Nothing here starts a request, a
    /// download or a decryption, so an icon the app has not drawn yet is left out and the
    /// popover shows its fallback. Every image is re-encoded as PNG and checked again
    /// (`SafariIconAnswer`). No item name, host or URL is logged.
    private func icons(_ request: SafariFillRequest, root: RootViewModel, epoch: UInt64, generation: UInt64) async -> Data {
        do {
            let snapshot = try await vault.itemsSnapshot()
            let contexts = SafariContextState(configuration: VaultContextStore().configuration(), accountID: activeAccountID())
            let items = try await session.iconItems(request, generation: generation, items: snapshot.items, revision: snapshot.revision,
                                                    contexts: contexts)
            let configuration = FieldIntegrations.current
            var found: [(id: String, icons: SafariIconAnswer.Icons)] = []
            for item in items {
                let metadata = ItemMetadata(fields: item.metadataFields, configuration: configuration)
                // The icon the app's list draws for the item (`ItemListRow.customIcon`).
                let custom = ItemIconAttachment.icon(metadata: metadata.icon, attachments: item.attachments)
                    .flatMap { AttachmentIconService.shared.cachedImage(item: item, icon: $0) }
                    .flatMap { FaviconLoader.png($0, maximumPixels: FaviconLoader.popoverPixels) }
                var favicon: Data?
                if case .login = item.content, let host = item.primaryHost, let favicons {
                    favicon = await favicons.cachedFaviconPNG(for: host)
                }
                found.append((item.id, SafariIconAnswer.Icons(custom: custom, favicon: favicon)))
            }
            let currentGeneration = await vault.sessionGeneration
            guard root.isVaultUnlocked, !root.safariBlocked, root.safariEpoch == epoch, currentGeneration == generation else {
                await session.invalidate()
                return SafariSaveReply.status("locked")
            }
            return try SafariIconAnswer.reply(found)
        } catch {
            Self.log.error("Safari row icons refused: \(String(describing: type(of: error)), privacy: .public)")
            return SafariSaveReply.status("rejected")
        }
    }

    /// Routes Save Login / Generate Password to the coordinator, which only ever opens a
    /// sheet the user confirms. The shared rate limit applies; lock races discard everything.
    private func save(_ request: SafariFillRequest, root: RootViewModel, epoch: UInt64, generation: UInt64) async -> Data {
        guard let saves else { return SafariSaveReply.status("rejected") }
        do {
            try await session.admit()
            let reply = try await saves.receive(request, generation: generation)
            let currentGeneration = await vault.sessionGeneration
            guard root.isVaultUnlocked, !root.safariBlocked, root.safariEpoch == epoch, currentGeneration == generation else {
                saves.discardAll(); await session.invalidate()
                return SafariSaveReply.status("locked")
            }
            return try JSONSerialization.data(withJSONObject: reply)
        } catch {
            let status = SafariSaveReply.status(for: error)
            if status == "rejected" {
                Logger(subsystem: "com.vaultpass", category: "Safari").error("Safari \(request.action, privacy: .public) refused: \(String(describing: type(of: error)), privacy: .public)")
            }
            return SafariSaveReply.status(status)
        }
    }
}

/// What the popover may receive as a row icon: PNG, JPEG, GIF or WebP by their file
/// signatures, at most 64 KB each, base64 in the reply. Anything else (SVG, ICO, HEIC, HTML)
/// is dropped here, so the extension never decodes a format it did not ask for. The answer
/// stays within one socket packet (`SafariSocket.limit`); rows past `replyBudget` are left out
/// and the popover asks for them again when they are shown.
nonisolated enum SafariIconAnswer {
    struct Icons: Equatable {
        var custom: Data?
        var favicon: Data?
    }

    static let maximumBytes = 65_536
    /// Raw bytes per answer: base64 adds a third, and the packet limit is 256 KB.
    static let replyBudget = 160 * 1024

    /// `data` when it is one of the allowed formats and small enough, else nil.
    static func accepted(_ data: Data?) -> Data? {
        guard let data, data.count <= maximumBytes else { return nil }
        let bytes = [UInt8](data.prefix(12))
        func starts(_ signature: [UInt8], at offset: Int = 0) -> Bool {
            bytes.count >= offset + signature.count && Array(bytes[offset..<(offset + signature.count)]) == signature
        }
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        let isImage = starts(png) || starts([0xFF, 0xD8, 0xFF])
            || starts(Array("GIF87a".utf8)) || starts(Array("GIF89a".utf8))
            || (starts(Array("RIFF".utf8)) && starts(Array("WEBP".utf8), at: 8))
        return isImage ? data : nil
    }

    /// `{"version":1,"status":"ok","icons":{itemID:{"custom":base64,"favicon":base64}}}`, in
    /// the order given; rows with no accepted icon are left out.
    static func reply(_ found: [(id: String, icons: Icons)]) throws -> Data {
        var remaining = replyBudget
        var icons: [String: [String: String]] = [:]
        for (id, row) in found {
            var entry: [String: String] = [:]
            for (key, data) in [("custom", row.custom), ("favicon", row.favicon)] {
                guard let data = accepted(data), data.count <= remaining else { continue }
                remaining -= data.count
                entry[key] = data.base64EncodedString()
            }
            if !entry.isEmpty { icons[id] = entry }
        }
        return try JSONSerialization.data(withJSONObject: ["version": 1, "status": "ok", "icons": icons] as [String: Any])
    }
}

nonisolated enum SafariSettingsCommand {
    static func matches(_ request: Data) -> Bool {
        request == Data(#"{"action":"openExtensionSettings","version":1}"#.utf8) ||
            request == Data(#"{"version":1,"action":"openExtensionSettings"}"#.utf8)
    }
}

/// Only an exact, data-free command may start authentication on the verified socket.
/// JSONSerialization can emit either key order. Never decode a locked fill or save.
nonisolated enum SafariUnlockCommand {
    static func matches(_ request: Data) -> Bool {
        request == Data(#"{"action":"requestUnlock","version":1}"#.utf8) ||
            request == Data(#"{"version":1,"action":"requestUnlock"}"#.utf8)
    }
}

/// Status replies the popup understands. Holds no credential.
nonisolated enum SafariSaveReply {
    static func status(_ value: String) -> Data {
        Data("{\"version\":1,\"status\":\"\(value)\"}".utf8)
    }
    static func status(for error: any Error) -> String {
        switch error {
        case is VaultAccessError: "readOnly"
        case SafariSaveError.unsatisfiableRules: "unsatisfiable"
        case SafariSaveError.busy: "busy"
        default: "rejected"
        }
    }
}

/// Hands one request from the socket thread to the main actor and its reply back. The main
/// actor claims the request before touching it; the socket thread can give up only on a request
/// nobody claimed. So each request either runs, or is reported as not run, never both.
nonisolated final class SafariPendingResponse: @unchecked Sendable {
    nonisolated enum Outcome: Equatable {
        case reply(Data)
        /// Nobody claimed it in time, and nobody can any more.
        case notStarted
        /// It began but did not finish in time.
        case noAnswer
    }
    nonisolated private enum State { case waiting, started, abandoned, finished(Data) }
    private let condition = NSCondition()
    private var state = State.waiting

    func claim() -> Bool {
        condition.withLock {
            guard case .waiting = state else { return false }
            state = .started
            condition.signal()
            return true
        }
    }

    func finish(_ data: Data) {
        condition.withLock {
            state = .finished(data)
            condition.signal()
        }
    }

    func wait(start: TimeInterval, finish: TimeInterval) -> Outcome {
        condition.withLock {
            let startBy = Date().addingTimeInterval(start)
            while case .waiting = state, condition.wait(until: startBy) {}
            if case .waiting = state {
                state = .abandoned
                return .notStarted
            }
            let finishBy = Date().addingTimeInterval(finish)
            while case .started = state, condition.wait(until: finishBy) {}
            if case .finished(let data) = state { return .reply(data) }
            return .noAnswer
        }
    }
}

/// Bounds concurrent extension connections (Safari runs one extension process; a few are
/// enough for a restart overlapping an old process).
nonisolated final class SafariConnectionCount: @unchecked Sendable {
    static let shared = SafariConnectionCount()
    static let limit = 4
    static let idleTimeout: TimeInterval = 30
    private let lock = NSLock()
    private var count = 0

    func enter() -> Bool {
        lock.withLock {
            guard count < Self.limit else { return false }
            count += 1
            return true
        }
    }

    func leave() { lock.withLock { count -= 1 } }
}

/// The vault session a code belongs to: Safari's epoch (lock, unlock, account switch) and the
/// vault's session generation.
nonisolated struct AutofillSession: Equatable, Sendable {
    let epoch: UInt64
    let generation: UInt64
}

/// Copies a just-filled login's current verification code, every input injected (tests).
///
/// Security: the caller captures the session the fill belongs to before anything is read and
/// hands it in; the copier never adopts a session of its own. The item is read and the code
/// made across several awaits, so the session must still be exactly that one right before
/// copying (no await between that check and the copy): a lock and unlock, or an account
/// switch, in between would otherwise put an item of the previous session on the clipboard.
@MainActor
struct AutofillCodeCopier {
    /// The vault session now; nil when locked or blocked for Safari. Reads the generation (an
    /// await) before the main actor's state, so nothing can change between it and the copy.
    var current: @MainActor () async -> AutofillSession?
    /// The item and whether its passwords (and so its codes) may be shown; nil when gone.
    var item: @MainActor (String) async throws -> (item: VaultItem, canViewPassword: Bool)?
    var code: @MainActor (_ seed: String) async throws -> String
    var copy: @MainActor (String) -> Void
    var enabled: @MainActor () -> Bool

    func copyCode(itemID: String, session start: AutofillSession) async throws -> Bool {
        guard enabled() else { return false }
        guard let found = try await item(itemID),
              let seed = AutofillCodeCopy.seed(after: found.item, enabled: true, canViewPassword: found.canViewPassword) else { return false }
        let value = try await code(seed)
        guard await current() == start else { return false }
        copy(value)
        return true
    }
}
