import AuthenticationServices
import SwiftUI
import ImageIO
import LocalAuthentication
import os.log

#if canImport(AppKit)
private typealias PickerHost = NSHostingController
#else
private typealias PickerHost = UIHostingController
#endif

/// AuthenticationServices requires an AppKit (iOS: UIKit) controller entry point; all picker UI
/// is SwiftUI. Composition happens here, outside the presentation model.
///
/// Every request ends exactly once: `complete` and `cancel` flip `completed` before
/// calling the extension context, and later attempts return without effect.
final class CredentialProviderViewController: ASCredentialProviderViewController {
    private enum Mode { case password, oneTimeCode, passkeyAssertion, passkeyRegistration }

    private let vault = OfflineCredentialVault(sharesHistory: true)
    private lazy var model = CredentialPickerModel(vault: vault)
    // SwiftUI may mount while AuthenticationServices is still presenting the sheet.
    #if os(iOS)
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        model.presentationReady = true
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        model.presentationReady = false
    }
    #else
    override func viewDidAppear() {
        super.viewDidAppear()
        model.presentationReady = true
    }
    override func viewDidDisappear() {
        super.viewDidDisappear()
        model.presentationReady = false
    }
    #endif

    private var mode = Mode.password
    private var insertingCodeAsText = false
    private var passwordDraft: DraftVaultItem?
    private var allowsPasswordFallback = false
    private var requestToken = UUID()
    private var completing = false
    private var cancelled = false
    private var silentTask: Task<Void, Never>?
    private var completed = false {
        // Recorded as the request completes, before `model.clear()` closes the history: only a
        // search that found the login actually filled or chosen (`fill`).
        didSet { if completed, !oldValue, let term = searchToRemember { model.rememberSearch(term) } }
    }
    /// The search the user chose a login from; nil for a QuickType or other request without one.
    private var searchToRemember: String?
    private var passkeyParameters: ASPasskeyCredentialRequestParameters?
    private var passkeyRequest: ASPasskeyCredentialRequest?
    private let logger = Logger(subsystem: "com.vaultpass", category: "CredentialProvider")
    private var host: PickerHost<CredentialPickerView>?

    override func loadView() {
        // The principal-class entry point has no storyboard or nib.
        #if os(macOS)
        view = NSView(frame: NSRect(x: 0, y: 0, width: Spacing.pickerWidth, height: Spacing.pickerMinHeight))
        #else
        view = UIView()
        #endif
        // Parse the bundled Public Suffix List off the main thread before the first match.
        PublicSuffixList.shared.prewarm()
    }

    /// The service string the matching code compares. An app (iOS and macOS 26.2) is named by
    /// its App ID, which would otherwise be read as a domain and match nothing.
    nonisolated static func service(_ identifier: ASCredentialServiceIdentifier) -> String {
        #if compiler(>=6.2.3)
        if #available(iOS 26.2, macOS 26.2, *), identifier.type == .app {
            return AutoFillApp.service(appID: identifier.identifier)
        }
        #endif
        return identifier.identifier
    }

    /// The app asking, shown when nothing is saved for it so its ID can be added to a login.
    nonisolated static func app(_ identifier: ASCredentialServiceIdentifier) -> RequestedApp? {
        #if compiler(>=6.2.3)
        if #available(iOS 26.2, macOS 26.2, *), identifier.type == .app {
            return RequestedApp(id: AutoFillApp.bundleID(of: identifier.identifier), name: identifier.displayName)
        }
        #endif
        return nil
    }

    /// One controller may serve several requests; nothing from an earlier one carries over.
    private func begin(_ mode: Mode, services: [String], record: String? = nil,
                       parameters: ASPasskeyCredentialRequestParameters? = nil, request: ASPasskeyCredentialRequest? = nil,
                       allowsPasswordFallback: Bool = false) {
        silentTask?.cancel()
        silentTask = nil
        requestToken = UUID()
        completing = false
        passwordDraft = nil
        searchToRemember = nil
        self.mode = mode
        insertingCodeAsText = false
        completed = false
        cancelled = false
        self.allowsPasswordFallback = allowsPasswordFallback
        passkeyParameters = parameters
        passkeyRequest = request
        model.clear()
        model.services = services
        model.requestedApp = nil
        // System limit: a QuickType request carries only the chosen identity, not the page
        // (ASCredentialRequest has no page URL), so the page's scheme cannot be checked. A
        // login indexed for an http:// origin is therefore never completed directly: the
        // record binding is dropped and the picker asks the user to choose. https origins
        // keep one-tap completion, bound to the saved origin.
        let insecureOrigin = services.contains { $0.lowercased().hasPrefix("http://") }
        model.requestedRecord = insecureOrigin ? nil : record
        // The app publishes the AutoFill order and the (possibly renamed) Login Priority field
        // to the shared App Group; read them per request so a change applies at once.
        model.order = SharedPreferences.loginOrder()
        model.priorityFieldNames = SharedPreferences.fieldIntegrations().readNames(.priority)
        // Work/personal priority: the system gives no window or profile, so site rules and the
        // default context decide (`VaultContextResolver`). No contexts: nothing changes.
        model.vaultContext = VaultContextStore().resolver()
            .context(forHost: services.lazy.compactMap(VaultContextResolver.canonicalHost).first)
        // Before the picker is sized (`preferredContentSize` uses the scaled tokens).
        InterfaceAppearance.loadShared()
        model.lastUsed = LoginUsage.lastUsed()
    }

    // MARK: Passwords

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        begin(.password, services: serviceIdentifiers.map(Self.service))
        model.requestedApp = serviceIdentifiers.lazy.compactMap(Self.app).first
        showPicker()
    }

    override func prepareInterfaceToProvideCredential(for credentialIdentity: ASPasswordCredentialIdentity) {
        begin(.password, services: [Self.service(credentialIdentity.serviceIdentifier)], record: credentialIdentity.recordIdentifier)
        showPicker()
    }

    /// QuickType without UI never prompts. It fills only through "Fill without verification"
    /// (`SilentAutoFill`, while VaultPass is unlocked); otherwise it asks for the interactive path,
    /// where the chosen record completes right after unlock (`completeAfterUnlock`).
    override func provideCredentialWithoutUserInteraction(for credentialIdentity: ASPasswordCredentialIdentity) {
        provideWithoutInteraction(.password, service: Self.service(credentialIdentity.serviceIdentifier),
                                  record: credentialIdentity.recordIdentifier)
    }

    /// One QuickType record, filled with the app's grant or not at all. The record must still match
    /// the request's service (`CredentialSelectionPolicy`, checked by the model), exactly as in the
    /// picker; anything missing ends in `.userInteractionRequired`, so the system shows the picker.
    private func provideWithoutInteraction(_ mode: Mode, service: String, record: String?,
                                           request: ASPasskeyCredentialRequest? = nil) {
        begin(mode, services: [service], record: record, request: request)
        configureModel()
        let token = requestToken
        guard let record = model.requestedRecord, !model.silentKinds.isEmpty else { return cancel(.userInteractionRequired) }
        silentTask = Task { @MainActor [self] in
            defer { if token == requestToken { silentTask = nil } }
            guard token == requestToken, !completed else { return }
            // Safari has no picker or Cancel button during silent AutoFill. Hand slow
            // assertions back to AuthenticationServices, even if vault work is suspended.
            let deadline: Task<Void, Never>? = mode == .passkeyAssertion ? Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self, self.requestToken == token, !self.completed else { return }
                self.logger.notice("Silent passkey request timed out, requesting interaction")
                self.silentTask?.cancel()
                self.cancel(.userInteractionRequired)
            } : nil
            defer { deadline?.cancel() }
            guard await model.unlockWithoutVerification(), token == requestToken, !completed,
                  let item = model.items.first(where: { $0.id == record }) else {
                if token == requestToken { cancel(.userInteractionRequired) }
                return
            }
            switch mode {
            case .oneTimeCode: await finishCode(record: record)
            case .passkeyAssertion: await finishPasskey(record: record)
            case .password: await finishPassword(item, confirmed: false)
            case .passkeyRegistration: break
            }
            guard token == requestToken, !cancelled else { return }
            if completed { LoginUsage.record(itemID: item.id) } else { cancel(.userInteractionRequired) }
        }
    }

    #if os(iOS) && compiler(>=6.2.3)
    @available(iOS 26.2, *)
    override func performWithoutUserInteractionIfPossible(savePasswordRequest: ASSavePasswordRequest) {
        begin(.password, services: [])
        cancel(.userInteractionRequired)
    }

    @available(iOS 26.2, *)
    override func prepareInterface(for request: ASSavePasswordRequest) {
        begin(.password, services: [])
        guard let draft = try? AutoFillPasswordDraft.make(request: request) else {
            cancel(.failed)
            return
        }
        passwordDraft = draft
        model.services = [draft.name]
        showPicker()
    }

    @available(iOS 26.2, *)
    private func saveNewLogin() {
        guard !completed, !completing, model.unlocked, let draft = passwordDraft else { return }
        let token = requestToken
        completing = true
        model.busy = true
        Task { @MainActor in
            guard token == requestToken, !completed else { return }
            do {
                try await vault.savePassword(draft)
                guard token == requestToken, !completed else { return }
                passwordDraft = nil
                completed = true
                model.clear()
                extensionContext.completeSavePasswordRequest(completionHandler: nil)
            } catch {
                guard token == requestToken, !completed else { return }
                completing = false
                model.busy = false
                model.error = "Could not save this login. Unlock again if needed, then try again."
                if error is OfflineCredentialError { model.clear() }
            }
        }
    }
    #endif

    // MARK: One-time codes (macOS 15+)

    override func prepareOneTimeCodeCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        begin(.oneTimeCode, services: serviceIdentifiers.map(Self.service))
        model.requestedApp = serviceIdentifiers.lazy.compactMap(Self.app).first
        showPicker()
    }

    #if os(iOS)
    // Generic AutoFill requests carry no site or selected record. Always show the picker.
    override func prepareInterfaceForUserChoosingTextToInsert() {
        begin(.oneTimeCode, services: [])
        insertingCodeAsText = true
        showPicker()
    }
    #endif

    private func finishCode(record: String?, confirmed: Bool = false) async {
        guard !completing, !completed else { return }
        let token = requestToken
        completing = true
        defer { if token == requestToken { completing = false } }
        let code = await model.oneTimeCode(record: record, services: model.services, confirmed: confirmed)
        guard token == requestToken, !completed else { return }
        guard let code else {
            if model.unlocked { model.error = "No usable one-time code for this login. Check its authenticator key in VaultPass." }
            return
        }
        guard !completed else { return }
        completed = true
        #if os(iOS)
        if insertingCodeAsText {
            _ = await extensionContext.completeRequest(withTextToInsert: code)
            guard token == requestToken else { return }
            model.clear()
            return
        }
        #endif
        _ = await extensionContext.completeOneTimeCodeRequest(using: ASOneTimeCodeCredential(code: code))
        guard token == requestToken else { return }
        model.clear()
    }

    // MARK: Passkeys and the request-based entry points

    override func prepareInterface(forPasskeyRegistration registrationRequest: any ASCredentialRequest) {
        guard let request = registrationRequest as? ASPasskeyCredentialRequest,
              let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity else {
            begin(.passkeyRegistration, services: [])
            return cancel(.failed)
        }
        begin(.passkeyRegistration, services: ["https://" + identity.relyingPartyIdentifier], request: request)
        // ES256 (COSE -7) is the only algorithm this authenticator implements. An empty list means the
        // site sent no pubKeyCredParams, whose WebAuthn default includes ES256 (WebAuthn L3 §5.4).
        guard PasskeyAlgorithms.supportsES256(request.supportedAlgorithms.map(\.rawValue)) else { return cancel(.failed) }
        showPicker()
    }

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier],
                                        requestParameters: ASPasskeyCredentialRequestParameters) {
        begin(.passkeyAssertion,
              services: serviceIdentifiers.isEmpty ? ["https://" + requestParameters.relyingPartyIdentifier] : serviceIdentifiers.map(Self.service),
              parameters: requestParameters, allowsPasswordFallback: true)
        showPicker()
    }

    override func provideCredentialWithoutUserInteraction(for credentialRequest: any ASCredentialRequest) {
        // Same rule for passwords, codes and passkeys: filled without UI only with the app's grant
        // ("Fill without verification"); a passkey signed so reports UV = 0.
        switch credentialRequest.credentialIdentity {
        case let identity as ASOneTimeCodeCredentialIdentity:
            provideWithoutInteraction(.oneTimeCode, service: Self.service(identity.serviceIdentifier),
                                      record: identity.recordIdentifier)
        case let identity as ASPasswordCredentialIdentity:
            provideCredentialWithoutUserInteraction(for: identity)
        case let identity as ASPasskeyCredentialIdentity:
            guard let request = credentialRequest as? ASPasskeyCredentialRequest else { fallthrough }
            provideWithoutInteraction(.passkeyAssertion, service: "https://" + identity.relyingPartyIdentifier,
                                      record: identity.recordIdentifier, request: request)
        default:
            begin(.password, services: [])
            cancel(credentialRequest.credentialIdentity is ASPasskeyCredentialIdentity
                   ? .userInteractionRequired : .credentialIdentityNotFound)
        }
    }

    /// The user already chose one record in QuickType; unlocking is the only step left.
    private func completeAfterUnlock() {
        guard let record = model.requestedRecord, model.unlocked, !completed,
              let item = model.ranked.first(where: { $0.id == record })?.item else { return }
        fill(item)
    }

    private func fill(_ item: VaultItem, confirmed: Bool = false) {
        let token = requestToken
        Task { @MainActor in
            guard token == requestToken, !completed else { return }
            searchToRemember = model.search
            switch mode {
            case .oneTimeCode:
                await finishCode(record: item.id, confirmed: confirmed)
            case .passkeyRegistration:
                await finishPasskey(record: item.id)
            case .passkeyAssertion where model.matchesPasskey(item):
                await finishPasskey(record: item.id)
            case .password, .passkeyAssertion:
                await finishPassword(item, confirmed: confirmed)
            }
            // Only the item ID and the time are shared, for "recently used" ordering.
            guard token == requestToken, !cancelled else { return }
            if completed { LoginUsage.record(itemID: item.id) }
        }
    }

    /// Fills `item`'s password; on macOS the app then copies its code (`AutofillCodeRequest`).
    private func finishPassword(_ item: VaultItem, confirmed: Bool) async {
        let token = requestToken
        guard let credential = await model.credential(record: item.id, services: model.services, confirmed: confirmed),
              token == requestToken, !completed else { return }
        // Read before finishing: completing the request locks this process's vault, and
        // the app's session ID must be the one in force when the values were handed over.
        #if os(macOS)
        let account = vault.unlockedAccountID
        let appSession = AutofillSessionID.current()
        #endif
        finish(credential)
        // The app copies the code if its setting and the item's permissions allow; this
        // process ends right after filling and could not clear the clipboard later. The
        // account and time bind the request to this vault session: the app ignores it for
        // another account or after a lock (`AutofillCodeRequest.accepts`).
        // iOS offers the code itself on the next page (`ProvidesOneTimeCodes`), and the app
        // is suspended while this extension runs, so nothing is copied there.
        #if os(macOS)
        if completed, let account, let appSession, case .login(let login) = item.content, login.totp != nil {
            AutofillCodeRequest.record(itemID: item.id, accountID: account, sessionID: appSession)
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 CFNotificationName(AutofillCodeRequest.notification as CFString), nil, nil, true)
        }
        #endif
    }

    override func prepareInterfaceToProvideCredential(for credentialRequest: any ASCredentialRequest) {
        if let identity = credentialRequest.credentialIdentity as? ASOneTimeCodeCredentialIdentity {
            begin(.oneTimeCode, services: [Self.service(identity.serviceIdentifier)], record: identity.recordIdentifier)
            return showPicker()
        }
        if let identity = credentialRequest.credentialIdentity as? ASPasswordCredentialIdentity {
            return prepareInterfaceToProvideCredential(for: identity)
        }
        guard let request = credentialRequest as? ASPasskeyCredentialRequest,
              let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity else {
            begin(.passkeyAssertion, services: [])
            return cancel(.credentialIdentityNotFound)
        }
        begin(.passkeyAssertion, services: ["https://" + identity.relyingPartyIdentifier], record: identity.recordIdentifier, request: request)
        showPicker()
    }

    private func cancel(_ code: ASExtensionError.Code) {
        guard !completed else { return }
        // Nothing was filled: the search that led here is not kept (a failed fill sets it).
        searchToRemember = nil
        cancelled = true
        completed = true
        passwordDraft = nil
        model.clear()
        extensionContext.cancelRequest(withError: NSError(domain: ASExtensionErrorDomain, code: code.rawValue))
    }

    /// AuthenticationServices supplies the validated RP and client hash. Never infer
    /// an RP from a login URL when signing (WebAuthn Level 3 §§6.3.2, 6.3.3).
    ///
    /// User verification (the UV flag, WebAuthn §6.1 flags bit 2) is reported only when the
    /// user unlocked the vault with the master password or Touch ID inside this request's
    /// picker; requests without UI never reach this point (see the no-UI entry points).
    private func finishPasskey(record: String?) async {
        guard !completing, !completed else { return }
        let token = requestToken
        completing = true
        defer { if token == requestToken { completing = false } }
        let identity = passkeyRequest?.credentialIdentity as? ASPasskeyCredentialIdentity
        guard let rp = passkeyParameters?.relyingPartyIdentifier ?? identity?.relyingPartyIdentifier,
              let hash = passkeyParameters?.clientDataHash ?? passkeyRequest?.clientDataHash else { return cancel(.failed) }
        let registering = mode == .passkeyRegistration
        var registration: (handle: Data, name: String, excluded: [Data])?
        if registering {
            guard let identity else { return cancel(.failed) }
            registration = (identity.userHandle, identity.userName, passkeyRequest?.excludedCredentials?.map(\.credentialID) ?? [])
        }
        let allowed = passkeyParameters?.allowedCredentials ?? identity.map { [$0.credentialID] } ?? []
        let preference = passkeyParameters?.userVerificationPreference ?? passkeyRequest?.userVerificationPreference
        // UV only when this request's unlock asked the user; never for the app's grant.
        let verified = model.unlocked && model.verifiedUnlock
        guard preference != .required || verified else { return cancel(.userInteractionRequired) }
        do {
            let result = try await vault.passkey(record: record, rpId: rp, hash: hash, allowed: allowed,
                                                 registration: registration, userVerified: verified)
            guard token == requestToken, !completed else { return }
            completed = true
            switch result {
            case .registration(let made):
                _ = await extensionContext.completeRegistrationRequest(using: ASPasskeyRegistrationCredential(relyingParty: rp,
                    clientDataHash: hash, credentialID: made.credentialId, attestationObject: made.attestationObject))
            case .assertion(let assertion, let id):
                _ = await extensionContext.completeAssertionRequest(using: ASPasskeyAssertionCredential(userHandle: assertion.userHandle,
                    relyingParty: rp, signature: assertion.signature, clientDataHash: hash,
                    authenticatorData: assertion.authenticatorData, credentialID: id))
            }
            guard token == requestToken else { return }
            model.clear()
        } catch {
            guard token == requestToken, !completed else { return }
            logger.error("Passkey request failed: \(String(describing: type(of: error)), privacy: .public)")
            if error as? PasskeyError == .excludedCredential {
                // WebAuthn §6.3.2 step 3: an excluded credential already lives here.
                cancel(.matchedExcludedCredential)
            } else if error as? OfflineCredentialError == .incompleteVault {
                model.error = "Some logins could not be loaded, so VaultPass cannot check for an existing passkey. Open VaultPass and sync, then try again."
            } else if error as? PasskeyError == .credentialNotAllowed {
                model.error = "This site does not accept that passkey. Choose another one."
            } else {
                model.error = "Unable to use this passkey. Unlock again and retry, or choose Cancel."
            }
        }
    }

    private func showPicker() {
        configureModel(interactive: true)
        presentPicker()
    }

    /// What the model needs for this request, with or without a picker on screen.
    private func configureModel(interactive: Bool = false) {
        model.oneTimeCodes = mode == .oneTimeCode
        let identity = passkeyRequest?.credentialIdentity as? ASPasskeyCredentialIdentity
        let passkeys = mode == .passkeyAssertion
        model.passkeyRP = passkeys ? (passkeyParameters?.relyingPartyIdentifier ?? identity?.relyingPartyIdentifier) : nil
        model.allowedPasskeys = passkeys ? (passkeyParameters?.allowedCredentials ?? identity.map { [$0.credentialID] } ?? []) : []
        // The list callback supports passwords even when Safari supplies no service hints.
        // In that case the relying party is the service used to rank password suggestions.
        model.passwordsAllowed = passkeys && allowsPasswordFallback
        // Decrypt only this request's candidates; a registration needs every login for its
        // exclusion list.
        model.registersPasskey = mode == .passkeyRegistration
        model.listScope = mode == .passkeyRegistration ? .all
            : CredentialListScope(services: model.services, passkeyRelyingParty: model.passkeyRP,
                                  oneTimeCodes: model.oneTimeCodes,
                                  // The picker's search looks through every login (CredentialPickerQuery.searchesAllLogins).
                                  listsOthers: interactive
                                      && (model.passkeyRP == nil || model.passwordsAllowed))
        // "Fill without verification": everything this request can fill must be allowed. Saving a
        // new login or creating a passkey changes the vault and always asks.
        model.silentKinds = switch mode {
        case .password: passwordDraft == nil ? [.passwords] : []
        case .oneTimeCode: [.oneTimeCodes]
        // A site that requires user verification gets the prompt: without it UV would be 0.
        case .passkeyAssertion where (passkeyParameters?.userVerificationPreference
                                      ?? passkeyRequest?.userVerificationPreference) == .required: []
        case .passkeyAssertion: model.passwordsAllowed ? [.passkeys, .passwords] : [.passkeys]
        case .passkeyRegistration: []
        }
    }

    private func presentPicker() {
        loadViewIfNeeded()
        if let host {
            #if os(iOS)
            host.willMove(toParent: nil)
            #endif
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
        let registering = mode == .passkeyRegistration
        let token = requestToken
        var confirmation: PasswordConfirmation?
        #if os(iOS) && compiler(>=6.2.3)
        if #available(iOS 26.2, *), let draft = passwordDraft, case .login(let login) = draft.content {
            confirmation = PasswordConfirmation(site: login.uris.first?.uri ?? draft.name, user: login.username ?? "") { [weak self] in
                guard let self, self.requestToken == token else { return }
                self.saveNewLogin()
            }
        }
        #endif
        let controller = PickerHost(rootView: CredentialPickerView(model: model, confirmation: confirmation, isCurrent: { [weak self] in
            self?.requestToken == token
        }, create: registering ? { [weak self] in
            Task { @MainActor in
                guard let self, self.requestToken == token else { return }
                await self.finishPasskey(record: nil)
            }
        } : nil, fill: { [weak self] item, confirmed in
            guard let self, self.requestToken == token else { return }
            self.fill(item, confirmed: confirmed)
        }, unlocked: { [weak self] in
            guard let self, self.requestToken == token else { return }
            self.completeAfterUnlock()
        }, cancel: { [weak self] in
            guard let self, self.requestToken == token else { return }
            self.cancel(.userCanceled)
        }))
        addChild(controller)
        controller.view.frame = view.bounds
        #if os(macOS)
        controller.view.autoresizingMask = [.width, .height]
        view.addSubview(controller.view)
        preferredContentSize = NSSize(width: Spacing.pickerWidth, height: Spacing.pickerMinHeight)
        #else
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(controller.view)
        controller.didMove(toParent: self)
        #endif
        host = controller
    }

    private func finish(_ credential: ASPasswordCredential) {
        guard !completed else { return }
        completed = true
        let token = requestToken
        extensionContext.completeRequest(withSelectedCredential: credential) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.requestToken == token else { return }
                self.model.clear()
            }
        }
    }
}

@MainActor @Observable
final class CredentialPickerModel {
    var presentationReady = false
    fileprivate var startedUnlock = false
    private let vault: any CredentialVault
    private var artwork: PickerArtwork?

    fileprivate func icon(for item: VaultItem) async -> Image? {
        guard unlocked, let offline = vault as? OfflineCredentialVault,
              let account = offline.unlockedAccountID, case .login(let login) = item.content else { return nil }
        let attempt = generation
        if artwork == nil { artwork = PickerArtwork(account: account) }
        let reader = artwork
        let (metadata, attachments) = await offline.pickerIcon(record: item.id)
        guard attempt == generation, !Task.isCancelled, unlocked else { return nil }
        let custom = ItemIconAttachment.icon(metadata: metadata, attachments: attachments)
        if case .symbol(let symbol) = custom { return Image(systemName: symbol) }
        let host = ItemAutomaticIcon.websiteHost(in: login.uris.map(\.uri))
        guard let image = await reader?.image(item: item.id, icon: custom, host: host),
              attempt == generation, !Task.isCancelled, unlocked else { return nil }
        return Image(decorative: image, scale: 1)
    }

    private(set) var items: [VaultItem] = []
    private var expiresAt: Date?
    private var timeout: Task<Void, Never>?
    private var generation = 0
    private let lockBarrier = CredentialLockBarrier()
    var oneTimeCodes = false
    /// A site is creating a passkey: choosing a login adds it there instead of filling.
    var registersPasskey = false
    var services: [String] = []
    var requestedRecord: String?
    var passkeyRP: String?
    var allowedPasskeys: [Data] = []
    var passwordsAllowed = false
    var order: LoginOrder = .bestMatch
    var priorityFieldNames: [String] = [LoginMatchRanking.defaultPriorityFieldName]
    var lastUsed: [String: Date] = [:]
    var vaultContext: VaultContext?
    var listScope = CredentialListScope.all
    /// The app asking for a login, when the system names one (see `service(_:)`).
    var requestedApp: RequestedApp?
    /// Saved for this site or app; otherwise the user must confirm before it is filled.
    func isSaved(_ item: VaultItem) -> Bool { query.isSaved(item) }
    func matchesPasskey(_ item: VaultItem) -> Bool { query.matchesPasskey(item) }
    var search = "" {
        didSet {
            guard search != oldValue, unlocked else { return }
            let pass = startRanking(items)
            Task { await publish(pass) }
        }
    }
    var password = ""
    var error: String?
    var busy = false
    var unlocked: Bool { expiresAt.map { $0 > Date() } ?? false }
    /// What this request may fill for "Fill without verification" (`SilentAutoFill`): all must be
    /// allowed. Empty always asks.
    var silentKinds: Set<SilentAutoFill.Kind> = []
    /// The last unlock asked the user (master password, Touch ID or Face ID). False after an
    /// unlock with the app's grant: passkeys then report no user verification.
    private(set) var verifiedUnlock = false

    init(vault: any CredentialVault) { self.vault = vault }

    /// Matching logins in display order, computed off the main actor once per input change.
    /// The previous list stays visible until the newest result arrives.
    private(set) var ranked: [LoginMatchRanking.Ranked] = []
    @ObservationIgnored private var rankingTask: Task<[LoginMatchRanking.Ranked], Never>?
    @ObservationIgnored private var rankingID: UInt64 = 0
    private typealias RankingPass = (id: UInt64, task: Task<[LoginMatchRanking.Ranked], Never>)

    private var query: CredentialPickerQuery {
        CredentialPickerQuery(services: services, requestedRecord: requestedRecord, passkeyRP: passkeyRP,
                              allowedPasskeys: allowedPasskeys, passwordsAllowed: passwordsAllowed,
                              oneTimeCodes: oneTimeCodes, order: order, priorityFieldNames: priorityFieldNames,
                              lastUsed: lastUsed, search: search, searchIndex: searchIndex,
                              vaultContext: vaultContext, accountID: vault.unlockedAccountID)
    }

    /// The app's recent searches (shared encrypted history), newest first; empty when the user
    /// has not turned on history sync or the vault is locked.
    private(set) var recentSearches: [String] = []

    private func bindHistory() {
        guard let history = vault.history else { return }
        history.onSnapshot = { [weak self] (snapshot: HistorySnapshot) in
            guard let self, self.recentSearches != snapshot.search else { return }
            self.recentSearches = snapshot.search
        }
        // The history may have opened before this binding; a later identical read sends nothing.
        recentSearches = history.snapshot.search
    }

    /// Adds the search that found the chosen login, as the app's search field does on submit.
    /// Not for a term that looks like a pasted secret (`RecentSearchPolicy`).
    func rememberSearch(_ text: String? = nil) {
        // Canonical form, as the app stores it, so one search is one synced entry.
        let term = (text ?? search).trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard RecentSearchPolicy.isRememberable(term), let history = vault.history else { return }
        recentSearches = Array(([term] + recentSearches.filter { $0.caseInsensitiveCompare(term) != .orderedSame })
            .prefix(HistoryLimits.searches))
        history.record(term, in: .search)
    }

    func removeSearch(_ term: String) {
        recentSearches.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
        vault.history?.remove(term, from: .search)
    }

    /// The unlocked logins folded once for search, as in the app; dropped with the list.
    @ObservationIgnored private var searchIndex = VaultSearchIndex()
    @ObservationIgnored private var indexTask: Task<Void, Never>?

    private func buildSearchIndex(_ rows: [VaultItem]) {
        indexTask?.cancel()
        let attempt = generation
        indexTask = Task { [weak self] in
            let built = await Task.detached(priority: .utility) {
                var index = VaultSearchIndex()
                index.rebuild(items: rows, folders: [], collections: [], organizations: [],
                              configuration: FieldIntegrationSettings(), integrationsRevision: 0,
                              discardIfCancelled: true)
                return index
            }.value
            guard let self, attempt == self.generation, !Task.isCancelled else { return }
            self.searchIndex = built
        }
    }

    private func startRanking(_ items: [VaultItem]) -> RankingPass {
        rankingTask?.cancel()
        rankingID &+= 1
        let query = self.query
        let task = Task.detached(priority: .userInitiated) { query.ranked(items) }
        rankingTask = task
        return (rankingID, task)
    }

    /// Shows the result unless a newer pass started or the session was cleared meanwhile.
    private func publish(_ pass: RankingPass) async {
        let result = await pass.task.value
        guard pass.id == rankingID else { return }
        ranked = result
        rankingTask = nil
    }

    /// - Parameter automatic: the prompt shown without a tap. Its failure (Face ID not set up
    ///   for VaultPass, or dismissed) leaves the password field, not an error.
    func unlock(biometric: Bool, automatic: Bool = false) async {
        await unlock(method: biometric ? .biometric : .password, automatic: automatic)
    }

    /// Opens the vault with the app's grant, if the user allowed this request's kind and
    /// VaultPass is unlocked. Says nothing when it cannot: the usual prompt follows.
    /// - Returns: whether the vault is open now.
    @discardableResult
    func unlockWithoutVerification() async -> Bool {
        guard !silentKinds.isEmpty else { return false }
        await unlock(method: .withoutVerification, automatic: true)
        return unlocked
    }

    enum UnlockMethod { case password, biometric, withoutVerification }

    private func unlock(method: UnlockMethod, automatic: Bool) async {
        guard !busy else { return }
        busy = true; error = nil
        let attempt = generation
        await lockBarrier.wait()
        // A superseded attempt leaves `busy` to the current one (`clear()` already reset it).
        guard attempt == generation, !Task.isCancelled else {
            if attempt == generation { busy = false }
            return
        }
        var bytes = Data(password.utf8)
        password = ""
        defer {
            bytes.wipe()
            if attempt == generation { busy = false }
        }
        do {
            let result: [VaultItem]
            switch method {
            case .biometric: result = try await vault.unlockWithBiometrics(scope: listScope)
            case .password: result = try await vault.unlock(password: bytes, scope: listScope)
            case .withoutVerification:
                result = try await vault.unlockWithoutVerification(kinds: silentKinds, scope: listScope)
            }
            // clear() already scheduled teardown for a superseded request. A late
            // unlock must never lock the session that replaced it.
            guard attempt == generation else { return }
            guard !Task.isCancelled else { await vault.lock(); return }
            // Ranked before the list appears: no empty flash, and a record already chosen in
            // QuickType can be completed as soon as this call returns.
            await publish(startRanking(result))
            // QuickType supplies only the origin. A path rule, removed code or stale
            // identity can leave no match. Only the interactive picker may switch to
            // manual selection. Clear the binding before completeAfterUnlock runs.
            if attempt == generation, !Task.isCancelled, listScope.listsOthers,
               passkeyRP == nil, requestedRecord != nil, ranked.isEmpty {
                requestedRecord = nil
                await publish(startRanking(result))
            }
            guard attempt == generation else { return }
            guard !Task.isCancelled else {
                ranked = []
                await vault.lock()
                return
            }
            items = result
            verifiedUnlock = method != .withoutVerification
            buildSearchIndex(result)
            bindHistory()
            expiresAt = Date().addingTimeInterval(CredentialSessionPolicy.timeout)
            timeout?.cancel()
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(CredentialSessionPolicy.timeout)) }
                catch {
                    Logger(subsystem: "com.vaultpass", category: "CredentialProvider").debug("Session timeout cancelled")
                    return
                }
                self?.clear()
            }
        } catch {
            // No grant (not allowed, or VaultPass locked) is the expected path to the prompt.
            let logger = Logger(subsystem: "com.vaultpass", category: "CredentialProvider")
            guard attempt == generation, !Task.isCancelled else { return }
            if method == .withoutVerification, error is CredentialVaultVerificationRequired {
                logger.debug("AutoFill verification required for this request")
                return
            }
            guard let message = AutoFillUnlockFailure.message(for: error, biometric: method == .biometric) else {
                logger.debug("AutoFill verification cancelled")
                return
            }
            let ns = error as NSError
            let stage = method == .biometric ? "biometric" : method == .password ? "password" : "grant"
            let category = error is LAError ? "local-auth" : ns.domain == NSOSStatusErrorDomain ? "os-status" : String(describing: type(of: error))
            logger.error("AutoFill failed: \(stage, privacy: .public) \(category, privacy: .public) code \(ns.code, privacy: .public)")
            if !automatic { self.error = message }
        }
    }
    /// Discards decrypted entities on completion, cancellation and timeout. Swift
    /// strings cannot promise physical zeroization; no plaintext is persisted.
    func clear() {
        generation += 1
        startedUnlock = false
        artwork = nil
        busy = false
        timeout?.cancel(); timeout = nil
        rankingTask?.cancel(); rankingTask = nil; rankingID &+= 1
        indexTask?.cancel(); indexTask = nil; searchIndex = VaultSearchIndex()
        recentSearches = []
        ranked = []; items = []; expiresAt = nil; password = ""; search = ""
        verifiedUnlock = false
        silentKinds = []
        lockBarrier.schedule { [vault] in await vault.lock() }
    }
    func oneTimeCode(record: String?, services: [String], confirmed: Bool = false) async -> String? {
        guard unlocked, let record, let item = items.first(where: { $0.id == record }),
              item.reprompt == 0, !item.isDeleted, case .login(let metadata) = item.content,
              (confirmed && requestedRecord == nil)
                || (!services.isEmpty && CredentialSelectionPolicy.matches(record: record, requestedRecord: requestedRecord, uris: metadata.uris, services: services)) else { return nil }
        let attempt = generation
        do {
            let login = try await vault.credential(record: record)
            guard let seed = login.totp else { return nil }
            let generate = GenerateTOTPCodeUseCaseImpl(crypto: VaultPassCryptoServiceImpl())
            var code = try await generate.execute(seed: seed, at: Date())
            if let wait = OneTimeCodeFillPolicy.wait(before: code) {
                // The next code, not one that changes while the page submits it.
                try await Task.sleep(for: .seconds(Double(wait) + 0.2))
                guard attempt == generation, unlocked else { return nil }
                code = try await generate.execute(seed: seed, at: Date())
            }
            guard attempt == generation, unlocked else { return nil }
            return code.digits
        } catch {
            Logger(subsystem: "com.vaultpass", category: "CredentialProvider").error("One-time code unavailable: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }
    /// - Parameter confirmed: the user chose a login a search found and confirmed filling it
    ///   although it is not saved for this site or app. Never for a QuickType record.
    func credential(record: String?, services: [String], confirmed: Bool = false) async -> ASPasswordCredential? {
        // Reprompt items are never listed; checked here too, as the code path does.
        guard unlocked, let record, let item = items.first(where: { $0.id == record }), item.reprompt == 0,
              case .login(let metadata) = item.content,
              (confirmed && requestedRecord == nil)
                || CredentialSelectionPolicy.matches(record: record, requestedRecord: requestedRecord,
                                                     uris: metadata.uris, services: services) else { return nil }
        let attempt = generation
        do {
            let login = try await vault.credential(record: record)
            guard attempt == generation, unlocked else { return nil }
            // A passkey-only login has no password; an empty one would overwrite the site's field.
            guard let password = login.password, !password.isEmpty else {
                self.error = "This login has no password."
                return nil
            }
            return ASPasswordCredential(user: login.username ?? "", password: password)
        } catch {
            Logger(subsystem: "com.vaultpass", category: "CredentialProvider").error("Credential unavailable: \(String(describing: type(of: error)), privacy: .public)")
            clear()
            self.error = "Session ended. Unlock again to fill."
            return nil
        }
    }
}

fileprivate extension CredentialPickerView {
    /// An app ID is not a secret: copied like any text, without the secret clipboard's expiry.
    static func copyAppID(_ id: String) {
        #if os(iOS)
        UIPasteboard.general.string = id
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(id, forType: .string)
        #endif
    }
}

struct RequestedApp: Equatable, Sendable {
    let id: String
    let name: String?
}

private struct PasswordConfirmation {
    let site: String
    let user: String
    let save: () -> Void
}

/// Reads only artwork the app already cached, serially and at thumbnail resolution.
private actor PickerArtwork {
    let account: String
    private let keychain = KeychainServiceImpl()
    private lazy var disk = FaviconDiskCache.sharedDirectory().map { FaviconDiskCache(keychain: keychain, directory: $0) }
    private lazy var server: String? = {
        guard let data = try? keychain.read(key: KeychainKey.user(account, "serverEnvironment")),
              let environment = try? JSONDecoder().decode(ServerEnvironment.self, from: data) else { return nil }
        return FaviconDiskCache.iconsBase(for: environment)?.absoluteString
    }()

    init(account: String) { self.account = account }

    func image(item: String, icon: ItemMetadata.Icon?, host: String?) -> CGImage? {
        guard !Task.isCancelled, let disk else { return nil }
        let custom: FaviconDiskCache.Entry?
        switch icon {
        case .attachment(let id):
            custom = disk.read(host: id, server: FaviconDiskCache.attachmentNamespace(account: account, item: item))
        case .url(let url): custom = disk.read(host: url.absoluteString, server: "custom-icon")
        default: custom = nil
        }
        if let custom, let image = thumbnail(custom.data) { return image }
        guard let host, let server, let entry = disk.readWebsite(host: host, server: server) else { return nil }
        return thumbnail(entry.data)
    }

    private func thumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 128,
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as CFDictionary)
    }
}

private struct PickerRowIcon: View {
    let model: CredentialPickerModel
    let item: VaultItem
    let fallback: String
    @State private var artwork: Image?

    var body: some View {
        Group {
            if let artwork {
                artwork.resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: Spacing.headerGap))
            } else {
                Image(systemName: fallback)
            }
        }
        .task(id: item.id) {
            artwork = nil
            let loaded = await model.icon(for: item)
            if !Task.isCancelled { artwork = loaded }
        }
    }
}

fileprivate struct CredentialPickerView: View {
    @Bindable var model: CredentialPickerModel
    let confirmation: PasswordConfirmation?
    let isCurrent: () -> Bool
    @FocusState private var passwordFocused: Bool
    @FocusState private var searchFocused: Bool
    @State private var showsPassword = false
    private var biometricsAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }
    let create: (() -> Void)?
    let fill: (VaultItem, Bool) -> Void
    /// A login a search found that is not saved here, waiting for the user to confirm.
    @State private var unmatched: VaultItem?
    /// Called after a successful unlock so a record chosen in QuickType completes at once.
    let unlocked: () -> Void
    let cancel: () -> Void
    private var biometryName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return switch context.biometryType {
        case .faceID: "Face ID"
        case .opticID: "Optic ID"
        default: "Touch ID"
        }
    }
    private func unlock(biometric: Bool) {
        Task {
            guard isCurrent(), !model.busy else { return }
            await model.unlock(biometric: biometric)
            guard isCurrent(), !Task.isCancelled else { return }
            if model.unlocked { unlocked() }
            // Dismissed or failed: the master password is offered next to it.
            else if biometric { showsPassword = true }
        }
    }
    var body: some View {
        NavigationStack {
            VStack {
                if model.unlocked, let confirmation {
                    Form {
                        if let error = model.error { PickerNotice(message: error) }
                        Section("New Login") {
                            LabeledContent("Website", value: confirmation.site)
                            if !confirmation.user.isEmpty {
                                LabeledContent("Username", value: confirmation.user).privacySensitive()
                            }
                        }
                        Section {
                            Button("Save New Login", action: confirmation.save)
                                .disabled(model.busy)
                        } footer: {
                            Text("Creates a separate login. Open VaultPass to sync it with your server.")
                        }
                    }
                } else if model.unlocked {
                    // The list is the only scroll view, so the large title and the search field
                    // collapse with it; content above a List left a band under the title.
                    // Logins that could not be decrypted are named in VaultPass's Settings > Sync,
                    // not here: the picker shows what it can fill.
                    List {
                        if create != nil || model.error != nil {
                            Section {
                                if let error = model.error { PickerNotice(message: error) }
                                if let create { Button("Create New Login", action: create) }
                            }
                        }
                        // Logins saved for this site first; the rest (found by search) under their own header.
                        let suggested = model.ranked.filter { !$0.reason.isUnmatched }
                        let others = model.ranked.filter { $0.reason.isUnmatched }
                        if !suggested.isEmpty {
                            Section("Suggested") { ForEach(suggested) { loginRow($0) } }
                        }
                        if !others.isEmpty {
                            Section("Other Logins") { ForEach(others) { loginRow($0) } }
                        }
                    }
                    .overlay {
                        if model.ranked.isEmpty {
                            if model.search.isEmpty, let app = model.requestedApp {
                                // Nothing saved for this app: name it, so its ID can be added to a login.
                                ContentUnavailableView {
                                    Label("No Logins for \(app.name ?? "This App")", systemImage: "app.badge")
                                } description: {
                                    Text("Search to choose any login. To have it offered here, add this app ID to the login in VaultPass: \(app.id)")
                                        .textSelection(.enabled)
                                } actions: {
                                    Button("Copy App ID", systemImage: "doc.on.doc") { Self.copyAppID(app.id) }
                                }
                            } else if model.search.isEmpty, let site = model.passkeyRP, !model.registersPasskey {
                                if model.passwordsAllowed {
                                    emptyLogins("No Logins for \(site)", icon: "key",
                                                message: "Search for a saved password or passkey.")
                                } else {
                                    emptyLogins("No Passkey for \(site)", icon: "person.badge.key",
                                                message: "Add a passkey from this website’s account settings.")
                                }
                            } else {
                                emptyLogins("No Matching Logins", icon: "key",
                                            message: "Try another search or add a login in VaultPass.")
                            }
                        }
                    }
                    #if os(iOS)
                    // At the top, where the eye already is: a bottom search bar left the sheet empty.
                    .searchable(text: $model.search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search logins")
                    #else
                    // Safari shows the picker as a sheet without a window toolbar, where
                    // `.searchable` puts its field: it never appeared. A field of its own instead.
                    .safeAreaInset(edge: .top, spacing: Spacing.none) {
                        VStack(alignment: .leading, spacing: Spacing.none) {
                            searchHeader
                            // The iOS sheet lists these as search suggestions; here a row of
                            // labels under the field, shown while it is empty.
                            if model.search.isEmpty && !model.recentSearches.isEmpty {
                                ScrollView(.horizontal) {
                                    HStack(spacing: Spacing.headerGap) {
                                        ForEach(model.recentSearches.prefix(HistoryLimits.shownSearches), id: \.self) { term in
                                            Button(term) { model.search = term }
                                                .buttonStyle(.bordered)
                                                .controlSize(.small)
                                                .help("Search for “\(term)”")
                                                .contextMenu {
                                                    Button("Remove", role: .destructive) { model.removeSearch(term) }
                                                }
                                        }
                                    }
                                    .padding(.horizontal, Spacing.pageMargin)
                                    .padding(.bottom, Spacing.headerGap)
                                }
                                .scrollIndicators(.hidden)
                                .accessibilityElement(children: .contain)
                                .accessibilityLabel("Recent Searches")
                            }
                        }
                    }
                    #endif
                    #if os(iOS)
                    .searchSuggestions {
                        if model.search.isEmpty && !model.recentSearches.isEmpty {
                            Section("Recent Searches") {
                                ForEach(model.recentSearches.prefix(HistoryLimits.shownSearches), id: \.self) { term in
                                    Label(term, systemImage: "clock.arrow.circlepath")
                                        .searchCompletion(term)
                                        .contextMenu {
                                            Button("Remove", role: .destructive) { model.removeSearch(term) }
                                        }
                                }
                            }
                        }
                    }
                    .onSubmit(of: .search) { model.rememberSearch() }
                    #endif
                    .confirmationDialog(unmatched.map { "Fill “\($0.name)”?" } ?? "",
                                        isPresented: Binding(get: { unmatched != nil }, set: { if !$0 { unmatched = nil } }),
                                        titleVisibility: .visible, presenting: unmatched) { item in
                        Button("Fill") { fill(item, true) }
                        Button("Cancel", role: .cancel) {}
                    } message: { _ in
                        if model.oneTimeCodes && model.services.isEmpty {
                            Text("The destination is unknown. Only insert this code if you trust the app or website requesting it.")
                        } else {
                            Text(model.requestedApp.map { "This login is not saved for \($0.name ?? $0.id). Fill it only if this app is where you use it. To skip this question, add the app ID \($0.id) to the login in VaultPass." }
                             ?? "This login is not saved for this website. Fill it only if you trust this site.")
                        }
                    }
                } else {
                    #if os(macOS)
                    ScrollView {
                        unlockPanel
                    }
                    .defaultScrollAnchor(.center, for: .alignment)
                    #else
                    unlockPanel
                    #endif
                }
            }
            .navigationTitle("VaultPass")
            #if os(iOS)
            // Inline: a large title took a fifth of a sheet that shows a handful of rows.
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if os(iOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                    .disabled(confirmation != nil && model.unlocked && model.busy) }
            }
            #else
            // No window toolbar in Safari's sheet: a toolbar Cancel never showed, and the sheet
            // could not be closed. A bar of its own, always there (Escape works too).
            .safeAreaInset(edge: .bottom, spacing: Spacing.none) {
                HStack {
                    Spacer()
                    Button("Cancel", action: cancel)
                        .keyboardShortcut(.cancelAction)
                        .disabled(confirmation != nil && model.unlocked && model.busy)
                }
                .padding(.horizontal, Spacing.pageMargin)
                .padding(.vertical, Spacing.itemRowGap)
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: Spacing.pickerMinWidth, minHeight: Spacing.pickerMinHeight)
        #endif
        // Settings > Appearance as published by the app; one picker per request.
        .sharedInterfaceAppearance(reloadingOn: 0)
        .onDisappear { if isCurrent() { model.clear() } }
    }

    @ViewBuilder private func emptyLogins(_ title: String, icon: String, message: String) -> some View {
        #if os(macOS)
        VStack(spacing: Spacing.itemRowGap) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title).font(Typography.listTitle.weight(.semibold))
            Text(message)
                .font(Typography.listSubtitle)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(Spacing.pageMargin)
        .accessibilityElement(children: .combine)
        #else
        ContentUnavailableView(title, systemImage: icon, description: Text(message))
        #endif
    }

    #if os(macOS)
    @ViewBuilder private var searchHeader: some View {
        HStack(spacing: Spacing.itemRowGap) {
            VaultPassExtensionIcon()
                .frame(width: Spacing.itemRowIconSize, height: Spacing.itemRowIconSize)
                .accessibilityHidden(true)
            Text("VaultPass").font(Typography.listTitle.weight(.semibold))
            Spacer()
            if let service = model.services.first, let host = URLComponents(string: service.contains("://") ? service : "https://" + service)?.host {
                Text(host).font(Typography.listSubtitle).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.horizontal, Spacing.pageMargin)
        .padding(.top, Spacing.itemRowGap)
        HStack(spacing: Spacing.headerGap) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search logins", text: $model.search)
                .textFieldStyle(.plain)
                .onSubmit { model.rememberSearch() }
                // Typing starts at once; Escape in the field closes the sheet,
                // which the field would otherwise take for itself.
                .focused($searchFocused)
                .task { searchFocused = true }
                .onExitCommand(perform: cancel)
                .accessibilityLabel("Search logins")
            if !model.search.isEmpty {
                Button {
                    model.search = ""
                    searchFocused = true
                } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(Spacing.itemRowGap)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius)
                .stroke(searchFocused ? Color.accentColor : Color.clear)
        }
        .padding(.horizontal, Spacing.pageMargin)
        .padding(.vertical, Spacing.itemRowGap)
    }
    #endif

    private func loginRow(_ entry: LoginMatchRanking.Ranked) -> some View {
        let item = entry.item
        return Button {
            // A login saved elsewhere is filled only after the user confirms it.
            if entry.reason.isUnmatched { unmatched = item } else { fill(item, false) }
        } label: {
            HStack(spacing: Spacing.itemRowGap) {
                PickerRowIcon(model: model, item: item, fallback: model.matchesPasskey(item) ? "person.badge.key.fill" : model.oneTimeCodes ? "timer" : "key.fill")
                    .font(Typography.listSubtitle)
                    .foregroundStyle(.tint)
                    .frame(width: Spacing.itemRowIconSize, height: Spacing.itemRowIconSize)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: Spacing.headerGap))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                    HStack(spacing: Spacing.headerGap) {
                        Text(item.name).font(Typography.listTitle).lineLimit(1)
                        if item.isFavorite {
                            Image(systemName: "star.fill").font(Typography.listSubtitle)
                                .foregroundStyle(.yellow).accessibilityHidden(true)
                        }
                    }
                    Text(detail(entry)).font(Typography.listSubtitle).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: Spacing.none)
                #if os(macOS)
                Image(systemName: entry.reason.isUnmatched ? "exclamationmark.triangle" : "chevron.right")
                    .foregroundStyle(.secondary).accessibilityHidden(true)
                #endif
            }
            .padding(.vertical, Spacing.compact)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(model.registersPasskey ? "Add passkey to" : "Fill") \(item.name)\(item.isFavorite ? ", favorite" : ""), \(detail(entry))")
    }

    private var verificationGap: CGFloat {
        #if os(macOS)
        Spacing.itemRowGap
        #else
        Spacing.authCardGap
        #endif
    }

    /// Locked: Touch ID or Face ID first, asked for as the sheet opens; the master password
    /// only on request, after that prompt was dismissed or failed, or without biometrics.
    private var unlockPanel: some View {
        VStack(spacing: verificationGap) {
            if model.busy {
                ProgressView("Opening your vault…")
                    .accessibilityLabel("Opening your vault")
            } else {
                #if os(macOS)
                HStack(spacing: Spacing.itemRowGap) {
                    VaultPassExtensionIcon().frame(width: Spacing.itemRowIconSize, height: Spacing.itemRowIconSize)
                    Text("Verify for AutoFill").font(Typography.sectionHeader)
                }
                #else
                Image(systemName: biometricsAvailable ? Self.biometrySymbol : "lock.fill")
                    .font(Typography.screenIcon)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                #endif
                VStack(spacing: Spacing.authHeaderGap) {
                    #if os(iOS)
                    Text("Verify for AutoFill").font(Typography.screenHeading)
                    #endif
                    Text(biometricsAvailable && !showsPassword
                         ? "Confirm with \(biometryName) to see your logins."
                         : "Enter your master password to see your logins.")
                        .font(Typography.screenBody)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if !model.silentKinds.isEmpty {
                    Text("AutoFill can ask for verification even when VaultPass is unlocked.")
                        .font(Typography.listSubtitle).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if showsPassword || !biometricsAvailable {
                    SecureField("Master password", text: $model.password)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Master password")
                        .focused($passwordFocused)
                        .disabled(model.busy)
                        .onSubmit { unlock(biometric: false) }
                        .onAppear { passwordFocused = true }
                    Button { unlock(biometric: false) } label: {
                        Text("Continue").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy || model.password.isEmpty)
                    if biometricsAvailable {
                        Button("Use \(biometryName)") { unlock(biometric: true) }
                            .buttonStyle(.borderless)
                            .disabled(model.busy)
                    }
                } else {
                    Button { unlock(biometric: true) } label: {
                        Label("Verify with \(biometryName)", systemImage: Self.biometrySymbol).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy)
                    Button("Use Master Password") { showsPassword = true }
                        .buttonStyle(.borderless)
                        .disabled(model.busy)
                }
            }
            if let error = model.error { PickerNotice(message: error) }
        }
        .frame(width: Spacing.authContentWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Spacing.pageMargin)
        // Asked for at once, as the system's own AutoFill does; dismissing it leaves the
        // password, never an error (`automatic`).
        .task(id: model.presentationReady) { [ready = model.presentationReady] in
            guard ready, !Task.isCancelled, model.presentationReady, !model.startedUnlock,
                  isCurrent(), !model.busy, !model.unlocked else { return }
            model.startedUnlock = true
            // "Fill without verification" first: while VaultPass is unlocked and the user allowed
            // this kind, nothing is asked at all.
            let granted = await model.unlockWithoutVerification()
            guard !Task.isCancelled, isCurrent() else { return }
            if granted { return unlocked() }
            guard biometricsAvailable, !model.busy, !showsPassword else { return }
            await model.unlock(biometric: true, automatic: true)
            guard !Task.isCancelled, isCurrent() else { return }
            if model.unlocked { unlocked() }
            else { showsPassword = true }
        }
    }

    private static var biometrySymbol: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return switch context.biometryType {
        case .faceID: "faceid"
        case .opticID: "opticid"
        default: "touchid"
        }
    }

    /// Username, credential kind, and the saved website when it is not this page's host
    /// (a parent or sibling subdomain), so the user sees why the login is offered.
    private func detail(_ entry: LoginMatchRanking.Ranked) -> String {
        guard case .login(let login) = entry.item.content else { return "" }
        let kind = model.matchesPasskey(entry.item) ? "Passkey" : model.oneTimeCodes ? "One-time code" : "Password"
        let saved = entry.reason.isUnmatched ? "Not saved here"
            : model.matchesPasskey(entry.item) ? nil : entry.reason.displayedSavedHost.map { "Saved for \($0)" }
        return [login.username, kind, saved].compactMap { $0 }.joined(separator: " · ")
    }
}

/// Mirrors the app's InlineNotice (Presentation/Components), which this target cannot
/// compile: symbol plus text, announced to VoiceOver when it appears.
private struct PickerNotice: View {
    let message: String
    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(Typography.bannerText)
            .foregroundStyle(.red)
            .accessibilityLabel(message)
            .task(id: message) { AccessibilityNotification.Announcement(message).post() }
    }
}

#if DEBUG
private struct CanvasCredentialVault: CredentialVault {
    var hasPartialVault: Bool { false }
    var unlockedAccountID: String? { nil }
    func unlock(password: Data, scope: CredentialListScope) async throws -> [VaultItem] { [] }
    func unlockWithBiometrics(scope: CredentialListScope) async throws -> [VaultItem] { [] }
    func credential(record: String) async throws -> LoginContent { throw CancellationError() }
    func formItems() async throws -> [VaultItem] { [] }
    func validate() async throws {}
    func lock() async {}
}

#Preview("AutoFill · Locked") {
    CredentialPickerView(model: CredentialPickerModel(vault: CanvasCredentialVault()), confirmation: nil,
                         isCurrent: { false }, create: nil, fill: { _, _ in }, unlocked: {}, cancel: {})
}

#Preview("AutoFill · Offline") {
    PickerNotice(message: "Open VaultPass to sync this account.")
}
#endif
