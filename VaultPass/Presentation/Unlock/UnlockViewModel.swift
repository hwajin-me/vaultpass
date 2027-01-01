import Combine
import Foundation
import LocalAuthentication
import os.log

// MARK: - UnlockFlowState

enum UnlockFlowState: Equatable {
    case unlock
    case loading
    case syncing(message: String)
    case vault
    /// Returned to login (triggered by "Sign in with a different account").
    case login
}

// MARK: - UnlockViewModel

/// ViewModel for the vault unlock screen (User Story 2).
///
/// The user has a stored session; this screen re-derives the vault key from the
/// master password locally (no network call) then re-syncs the vault.
///
/// Two unlock paths can be live at once: an armed Touch ID prompt that waits for a finger,
/// and the password field. Only one may load keys and start the session sync:
/// - A waiting Touch ID prompt never blocks the password field (`unlockInProgress` is set
///   only once keys are being loaded, not while the sensor waits).
/// - Password entry supersedes Touch ID: it invalidates the prompt's `LAContext`, waits for
///   that attempt to end, and adopts keys it already loaded instead of deriving them again.
/// - `invalidate()` (lock, sign-out) supersedes both. A late Touch ID or password result then
///   locks the keys it loaded and never starts a sync.
@MainActor
final class UnlockViewModel: ObservableObject {

    // MARK: - Published state

    @Published var password:        String = ""
    @Published var errorMessage:    String?
    @Published private(set) var flowState: UnlockFlowState = .unlock
    @Published var showEnrollmentPrompt: Bool = false
    @Published private(set) var enrollmentReason: EnrollmentReason = .firstTime

    /// Keys are being loaded or the session is being opened. A Touch ID prompt that is only
    /// waiting for a finger does not count, so the password field keeps working meanwhile.
    private var unlockInProgress = false
    /// The pending Touch ID attempt. Its value is `true` only when it loaded vault keys after
    /// password entry superseded it, so that password entry adopts those keys.
    private var biometricTask: Task<Bool, Never>?
    /// Bumped whenever a Touch ID attempt is superseded; a result from an older attempt is
    /// never allowed to change the screen or start a sync.
    private var biometricAttempt = 0
    private var waitingForEmbeddedTouch = false
    private var safariRequested = false
    // Kept separate from the context paired with the app's LAAuthenticationView.
    private var safariContext: LAContext?

    /// Safari cannot display the app window's embedded sensor. End only a waiting
    /// embedded evaluation and let its completion serialize the system prompt.
    func requestSafariUnlock() -> Bool {
        guard !invalidated, !unlockInProgress, flowState == .unlock,
              !lastBiometricInvalidated, biometricUnlockAvailable else { return false }
        if waitingForEmbeddedTouch {
            safariRequested = true
            biometricContext.invalidate()
        } else if biometricTask == nil {
            let prompt = LAContext()
            safariContext = prompt
            startBiometricAttempt(embedded: false, safari: true) { [auth, embeddedBiometric] _ in
                if let embeddedBiometric {
                    return try await embeddedBiometric.unlockWithBiometrics(context: prompt)
                }
                return try await auth.unlockWithBiometrics()
            }
        }
        return true
    }
    private var invalidated = false
    private var refreshTask: Task<SyncResult, Error>?
    private var unlockTask: Task<Void, Never>?
    /// Sync started from the enrollment prompt (confirm or dismiss).
    private var sessionTask: Task<Void, Never>?

    /// Stops every unlock path. Called by `RootViewModel` when the vault locks or the user
    /// signs out; the model is discarded afterwards.
    func invalidate() {
        invalidated = true
        biometricAttempt += 1
        biometricTask?.cancel()
        unlockTask?.cancel()
        refreshTask?.cancel()
        sessionTask?.cancel()
        // Ends a Touch ID evaluation that is still waiting for a finger.
        biometricContext.invalidate()
        safariContext?.invalidate()
        password = ""
    }

    /// Waits until no unlock path can still load keys or publish a sync result.
    ///
    /// None of the awaited tasks waits on the caller: the Touch ID evaluation ends because
    /// `invalidate()` invalidated its context, and the sync task was cancelled.
    func finishInvalidation() async {
        _ = await biometricTask?.value
        await unlockTask?.value
        await sessionTask?.value
        _ = await refreshTask?.result
    }

    var onSyncResult: ((SyncResult) -> Void)?

    // MARK: - Dependencies

    private let auth:             any AuthRepository
    private let sync:             any SyncUseCase
    private let account:          Account
    private let embeddedBiometric: (any EmbeddedBiometricUnlock)?
    private let logger = Logger(subsystem: "com.vaultpass", category: "UnlockViewModel")

    /// Tracks whether the last biometric attempt failed with invalidation,
    /// so the enrollment prompt can show the re-enroll copy.
    private var lastBiometricInvalidated = false
    /// One failed automatic unlock falls back to the normal prompts instead of looping.
    private var automaticUnlockFailed = false

    // MARK: - Biometric context (LAAuthenticationView re-arming)

    /// The current `LAContext` shared with the embedded `LAAuthenticationView`.
    /// Replaced with a fresh instance on each re-arm: an evaluated or invalidated context
    /// cannot evaluate again.
    @Published private(set) var biometricContext = LAContext()

    /// Incremented on every re-arm so SwiftUI recreates `EmbeddedTouchIDView` via `.id()`.
    @Published private(set) var biometricContextVersion = 0

    // MARK: - Init

    init(
        auth: any AuthRepository,
        sync: any SyncUseCase,
        account: Account,
        embeddedBiometric: (any EmbeddedBiometricUnlock)? = nil
    ) {
        self.auth              = auth
        self.sync              = sync
        self.account           = account
        self.embeddedBiometric = embeddedBiometric
    }

    // MARK: - Derived properties

    /// The stored email, shown read-only in the UI (FR-003).
    var email: String { account.email }

    /// The account this screen unlocks; scopes its sync timestamp after unlock.
    var lockedAccount: Account { account }

    /// Whether biometric unlock is available for this device and session.
    /// Read live: Touch ID can be turned off in Settings or invalidated by an attempt.
    var biometricUnlockAvailable: Bool { auth.biometricUnlockAvailable }

    /// Touch ID is set up but the master password is due (Settings > Security > "Require
    /// master password"); the unlock screen says why Touch ID is missing.
    var biometricPausedForPassword: Bool { auth.biometricPausedForPassword }

    // MARK: - Actions

    /// Unlocks with the typed master password. Works while a Touch ID prompt is waiting.
    func unlock() {
        guard !invalidated, !unlockInProgress, flowState == .unlock else { return }

        // Convert the password String to Data at this boundary so the KDF stack
        // receives `Data` that can be zeroed after use (Constitution §III).
        guard var passwordData = password.data(using: .utf8), !passwordData.isEmpty else {
            errorMessage = "Enter your master password."
            return
        }

        unlockInProgress = true
        logger.info("Unlock flow started")
        errorMessage = nil
        flowState    = .loading

        // Supersede the waiting Touch ID prompt: invalidating its context ends the
        // evaluation, and the bumped attempt stops its result from opening the session.
        biometricAttempt += 1
        waitingForEmbeddedTouch = false
        safariRequested = false
        let pendingBiometric = biometricTask
        biometricTask = nil
        biometricContext.invalidate()
        safariContext?.invalidate()
        safariContext = nil

        unlockTask = Task {
            defer { passwordData.wipe() }
            // Touch ID may already have loaded keys before it was superseded; adopt them
            // rather than leave them loaded behind a failed password attempt.
            let adoptedBiometricKeys = await pendingBiometric?.value ?? false
            guard !invalidated else {
                if adoptedBiometricKeys { await auth.lockVault() }
                return
            }
            if !adoptedBiometricKeys {
                do {
                    _ = try await auth.unlockWithPassword(passwordData)
                } catch {
                    guard !invalidated else { return }
                    unlockInProgress = false
                    logger.error("Unlock failed: \(error.localizedDescription, privacy: .public)")
                    errorMessage = Self.message(for: error)
                    flowState    = .unlock
                    // A wrong password must not leave Touch ID disarmed.
                    rearmBiometrics()
                    return
                }
            }
            // Clear the password field after a successful unlock so the plaintext
            // does not linger in the published property.
            password = ""
            guard !invalidated else { await auth.lockVault(); return }
            await checkEnrollmentOrSync()
        }
    }

    /// Attempts biometric unlock through the system prompt (used when no embedded
    /// `LAAuthenticationView` provider is injected). On cancellation the sensor re-arms
    /// immediately (always-armed behaviour, design Decision 2).
    func unlockWithBiometrics() {
        startBiometricAttempt(embedded: false) { [auth] _ in try await auth.unlockWithBiometrics() }
    }

    /// "Never lock": opens the vault without asking. Returns false when the user must unlock.
    /// Called as soon as the unlock screen's model exists, so it also works without a window.
    @discardableResult
    func unlockAutomaticallyIfAllowed() -> Bool {
        guard !invalidated, !automaticUnlockFailed, !unlockInProgress, biometricTask == nil,
              auth.canUnlockAutomatically else { return false }
        startBiometricAttempt(embedded: false, automatic: true) { [auth] _ in try await auth.unlockAutomatically() }
        return true
    }

    /// Triggers biometric unlock via the embedded `LAAuthenticationView` path.
    /// Called from `.task(id: biometricContextVersion)` in `UnlockView` so the
    /// `LAAuthenticationView` is guaranteed to be in the window before
    /// `evaluatePolicy` is called — no system modal appears.
    func triggerEmbeddedBiometricIfAvailable() {
        guard !unlockAutomaticallyIfAllowed(),
              biometricUnlockAvailable, let provider = embeddedBiometric else { return }
        startBiometricAttempt(embedded: true) { context in try await provider.unlockWithBiometrics(context: context) }
    }

    /// Triggers biometric unlock if available; no-op otherwise.
    /// Kept for use when `embeddedBiometric` is nil (test/legacy path).
    func triggerBiometricUnlockIfAvailable() {
        guard !unlockAutomaticallyIfAllowed(), biometricUnlockAvailable else { return }
        unlockWithBiometrics()
    }

    /// "Unlock with Touch ID" button: re-arms with a fresh context when no prompt is waiting.
    /// A context that already evaluated (cancelled, locked out) cannot be evaluated again.
    func requestBiometricUnlock() {
        guard !invalidated, !unlockInProgress, biometricTask == nil, biometricUnlockAvailable else { return }
        if embeddedBiometric != nil {
            rearmBiometrics()
        } else {
            unlockWithBiometrics()
        }
    }

    /// Replaces `biometricContext` with a fresh `LAContext` and increments the version
    /// counter so `UnlockView` recreates `EmbeddedTouchIDView` via `.id()`; its `.task(id:)`
    /// then arms the new prompt.
    func rearmBiometrics() {
        guard !invalidated else { return }
        biometricContext        = LAContext()
        biometricContextVersion += 1
    }

    /// Arms Touch ID again after the app became active, the Mac woke or its screen was unlocked.
    ///
    /// The unlock screen often appears while nobody can use the sensor (locked on sleep, with the
    /// lid closed, or in the background). Touch ID was then unavailable or its evaluation dead, and
    /// nothing tried again, so a correctly set up Touch ID seemed to be off.
    func resumeBiometrics() {
        guard !invalidated, !unlockInProgress, flowState == .unlock, embeddedBiometric != nil else { return }
        guard safariContext == nil else { return }
        if biometricTask == nil {
            rearmBiometrics()
        } else {
            // Ends the waiting evaluation as a cancellation, which arms a fresh context. One that
            // has just succeeded still unlocks: the attempt is not superseded.
            biometricContext.invalidate()
        }
    }

    /// Called when the user accepts the enrollment prompt.
    func confirmEnrollBiometric() {
        guard !invalidated, sessionTask == nil else { return }
        sessionTask = Task {
            do {
                try await auth.enableBiometricUnlock()
                AppDefaults.store.set(true, forKey: "biometricEnrollmentPromptShown")
            } catch {
                // Not marked as shown: the user said yes, so the next password unlock asks again
                // instead of leaving Touch ID off without a word.
                logger.error("Enable biometric unlock failed: \(error.localizedDescription, privacy: .public)")
            }
            showEnrollmentPrompt = false
            await performSync()
        }
    }

    /// Called when the user dismisses the enrollment prompt without enabling.
    func dismissEnrollmentPrompt() {
        guard !invalidated, sessionTask == nil else { return }
        AppDefaults.store.set(true, forKey: "biometricEnrollmentPromptShown")
        showEnrollmentPrompt = false
        sessionTask = Task { await performSync() }
    }

    /// Returns to the login screen (FR-039). `RootViewModel` performs the sign-out, which
    /// invalidates this model, locks the keys and clears every session store.
    func signInWithDifferentAccount() {
        guard !invalidated else { return }
        logger.info("User switching to different account")
        flowState = .login
    }

    // MARK: - Private

    /// Runs one Touch ID attempt. The attempt ends when the finger is read, the prompt is
    /// cancelled, or its context is invalidated by password entry or lock.
    private func startBiometricAttempt(
        embedded: Bool,
        automatic: Bool = false,
        safari: Bool = false,
        _ evaluate: @escaping @MainActor (LAContext) async throws -> Account
    ) {
        guard !invalidated, !unlockInProgress, biometricTask == nil else { return }
        waitingForEmbeddedTouch = embedded
        safariRequested = false
        biometricAttempt += 1
        let attempt = biometricAttempt
        let context = biometricContext
        biometricTask = Task {
            defer { if safari && attempt == biometricAttempt { safariContext = nil } }
            do {
                _ = try await evaluate(context)
                lastBiometricInvalidated = false
                if invalidated {
                    // Locked while the keys were loading; never leave them in memory.
                    await auth.lockVault()
                    return false
                }
                // Superseded by password entry: hand the loaded keys over to it.
                guard attempt == biometricAttempt else { return true }
                waitingForEmbeddedTouch = false
                biometricTask = nil
                unlockInProgress = true
                errorMessage = nil
                flowState = .loading
                password = ""
                // Offering Touch ID makes no sense when nothing asks for an unlock.
                if automatic { await performSync() } else { await checkEnrollmentOrSync() }
                return false
            } catch {
                guard !invalidated, attempt == biometricAttempt else { return false }
                waitingForEmbeddedTouch = false
                biometricTask = nil
                if embedded && safariRequested {
                    safariRequested = false
                    let cancelled = (error as? LAError)?.code == .appCancel ||
                        ((error as NSError).domain == NSOSStatusErrorDomain && (error as NSError).code == Int(errSecUserCanceled))
                    if cancelled && requestSafariUnlock() { return false }
                }
                if automatic {
                    logger.error("Opening without a prompt failed: \(error.localizedDescription, privacy: .public)")
                    automaticUnlockFailed = true
                    // The normal unlock screen takes over, with Touch ID if it is set up.
                    if embeddedBiometric != nil { rearmBiometrics() } else { triggerBiometricUnlockIfAvailable() }
                    return false
                }
                // A cancelled Safari prompt must never spawn another modal.
                handleBiometricFailure(error, embedded: embedded || safari)
                return false
            }
        }
    }

    private func handleBiometricFailure(_ error: Error, embedded: Bool) {
        if let authError = error as? AuthError, authError == .biometricInvalidated {
            lastBiometricInvalidated = true
            errorMessage = authError.errorDescription
            flowState = .unlock
            // Intentionally NOT re-arming — invalidation requires password entry.
            return
        }
        if let authError = error as? AuthError, authError == .biometricItemNotFound {
            // Keychain item deleted externally — degrade silently, no error shown.
            // biometricUnlockAvailable now returns false (flag cleared in the repository).
            flowState = .unlock
            return
        }
        if let laError = error as? LAError {
            flowState = .unlock
            switch laError.code {
            case .biometryLockout:
                // Locked out — show the error, stop re-arming.
                errorMessage = laError.localizedDescription
            #if os(macOS)
            case .notInteractive:
                // Nobody can answer now; `resumeBiometrics` arms it when the app is back. Trying
                // again at once would only repeat this failure in a loop.
                break
            #endif
            default:
                // Cancellation or a transient failure — re-arm silently with a new context.
                rearmAfterCancel(embedded: embedded)
            }
            return
        }
        let nsError = error as NSError
        if nsError.domain == NSOSStatusErrorDomain, nsError.code == Int(errSecUserCanceled) {
            // User cancelled — re-arm immediately so the sensor is always ready.
            // No error shown; the password field stays available in parallel.
            flowState = .unlock
            rearmAfterCancel(embedded: embedded)
            return
        }
        if error is CancellationError || (error as? SyncError) == .sessionChanged {
            // The attempt was superseded inside the repository; nothing to report.
            flowState = .unlock
            return
        }
        // Other failure — show the error, stop re-arming.
        errorMessage = error.localizedDescription
        flowState = .unlock
    }

    private func rearmAfterCancel(embedded: Bool) {
        #if os(macOS)
        if embedded {
            rearmBiometrics()
        } else {
            triggerBiometricUnlockIfAvailable()
        }
        #else
        // Face ID is modal. A new version here immediately prompts again after Cancel.
        biometricContext = LAContext()
        #endif
    }

    /// User-facing text for a failed password unlock. A repository superseded by a lock
    /// reports `sessionChanged`; that is not a wrong password.
    private static func message(for error: Error) -> String {
        if let authError = error as? AuthError { return authError.errorDescription ?? "Unlock failed." }
        if (error as? SyncError) == .sessionChanged { return "Unlock was interrupted. Try again." }
        return error.localizedDescription
    }

    /// After a successful unlock, checks whether to show the enrollment prompt sheet
    /// before proceeding to sync.
    ///
    /// Uses `auth.deviceBiometricCapable` (not `biometricUnlockAvailable`) so the check
    /// is mockable in tests and independent of the UserDefaults enabled flag.
    private func checkEnrollmentOrSync() async {
        guard !invalidated else { return }
        let capable        = auth.deviceBiometricCapable
        let alreadyEnabled = AppDefaults.store.bool(forKey: "biometricUnlockEnabled")
        let promptShown    = AppDefaults.store.bool(forKey: "biometricEnrollmentPromptShown")

        if capable && !alreadyEnabled && !promptShown {
            enrollmentReason    = lastBiometricInvalidated ? .reEnrollAfterInvalidation : .firstTime
            showEnrollmentPrompt = true
            // performSync() will be called by confirmEnrollBiometric() or dismissEnrollmentPrompt().
            return
        }
        await performSync()
    }

    private func performSync() async {
        guard !invalidated else { return }
        var cachedResult: SyncResult?
        var restored = false
        do {
            if let result = try await sync.restoreSnapshot() {
                guard !invalidated else { return }
                cachedResult = result
                restored = true
                onSyncResult?(result)
                flowState = .vault
            }
        } catch {
            // Invalid or legacy snapshots are ignored; fetch a fresh snapshot.
            logger.error("Cached snapshot could not be restored")
        }
        guard !invalidated else { return }
        let showingCache = restored
        if !restored { flowState = .syncing(message: "Preparing…") }
        do {
            let task = Task { [sync] in try await sync.execute(progress: { [weak self] message in
                guard !showingCache else { return }
                Task { @MainActor [weak self] in
                    guard let self, !self.invalidated, case .syncing = self.flowState else { return }
                    self.flowState = .syncing(message: message)
                }
            }) }
            refreshTask = task
            let result = try await task.value
            refreshTask = nil
            guard !invalidated else { return }
            onSyncResult?(result)
            if flowState != .vault { flowState = .vault }
        } catch is CancellationError {
            return
        } catch SyncError.sessionChanged {
            guard !invalidated else { return }
            // The server profile does not match the stored account. Keys and any restored
            // cache must go: RootViewModel locks fully when this arrives from the vault.
            await auth.lockVault()
            guard !invalidated else { return }
            unlockInProgress = false
            errorMessage = "The account changed. Unlock again to retry."
            flowState = .unlock
        } catch SyncError.unauthorized {
            guard !invalidated else { return }
            // The session was revoked (invalid_grant). RootViewModel signs out, which locks
            // the keys and clears every store.
            flowState = .login
        } catch {
            guard !invalidated else { return }
            logger.error("Post-unlock sync failed: \(error.localizedDescription, privacy: .public)")
            if restored, var cachedResult {
                // Keep the restored cache readable; writes stay off until a sync succeeds.
                cachedResult.accessMode = .offlineReadOnly
                onSyncResult?(cachedResult)
                if flowState != .vault { flowState = .vault }
            } else {
                await auth.lockVault()
                guard !invalidated else { return }
                unlockInProgress = false
                errorMessage = error.localizedDescription
                flowState = .unlock
                rearmBiometrics()
            }
        }
    }
}
