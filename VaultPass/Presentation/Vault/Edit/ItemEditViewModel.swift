import Combine
import Foundation
import os.log
import SwiftUI

// MARK: - ItemEditViewModel

/// ViewModel for the item edit sheet. Owns the mutable `DraftVaultItem`, orchestrates
/// the async save call, and coordinates discard confirmation and vault-lock dismissal.
///
/// Lifecycle:
/// 1. Created with an existing `VaultItem` when the edit sheet opens.
/// 2. The view binds to `draft` — changes are reflected immediately in the form.
/// 3. `save()` is called when the user presses Save / ⌘S.
/// 4. On success: `isDismissed` is set to `true`; the caller dismisses the sheet.
/// 5. On dismiss (save or discard): the caller should call `clearDraft()` to satisfy
///    Constitution §III (plaintext minimisation for in-memory secret data).
/// 6. On vault lock: `isDismissed` is set immediately without confirmation.
@MainActor
final class ItemEditViewModel: ObservableObject {

    // MARK: - Published state

    /// The mutable draft being edited. Bound directly to form fields.
    @Published var draft: DraftVaultItem {
        didSet { if draft.name != oldValue.name { hasEditedName = true } }
    }
    @Published private(set) var hasEditedName = false
    @Published private(set) var hasAttemptedSave = false
    var removePasskeyUseCase: (any RemovePasskeyUseCase)?
    let iconTransaction: IconAttachmentTransaction
    @Published private(set) var savedNotice: String?
    @Published var pendingIconData: Data?
    var metadataItems: [VaultItem] = [] {
        didSet {
            knownMetadataIDs = Set(metadataItems.map(\.id))
            // One configuration read for the whole list: it sits behind a lock.
            let configuration = FieldIntegrations.current
            metadataByID = metadataItems.reduce(into: [:]) {
                $0[$1.id] = ItemMetadata(fields: $1.metadataFields, configuration: configuration)
            }
        }
    }
    private var knownMetadataIDs: Set<String> = []
    private var metadataByID: [String: ItemMetadata] = [:]

    var metadataValidationError: String? {
        let content = draft
        do {
            var knownIDs = knownMetadataIDs.union(original.itemMetadata.relatedIDs)
            var metadata = metadataByID
            // Keep an unchanged unavailable link editable; it can be removed in the UI.
            if let id = original.itemMetadata.signInItemID, id == content.itemMetadata.signInItemID {
                knownIDs.insert(id)
                if metadata[id] == nil { metadata[id] = ItemMetadata(fields: []) }
            }
            try content.itemMetadata.validate(itemID: draft.id, knownIDs: knownIDs)
            if content.itemMetadata.signInItemID != original.itemMetadata.signInItemID {
                _ = try content.itemMetadata.resolveSignInChain(itemID: draft.id, metadata: metadata)
            }
            return nil
        } catch { return error.localizedDescription }
    }

    /// `true` while the save request is in-flight. Used to disable Save / ⌘S and
    /// change the Save button label to "Saving…".
    @Published private(set) var isSaving: Bool = false

    /// Non-nil when the save request failed. Shown as an inline error banner.
    @Published private(set) var saveError: String? = nil

    /// True after the server rejected the save because the item changed elsewhere. The editor
    /// then offers Sync inside the notice; the draft stays so nothing typed is lost.
    @Published private(set) var hasRevisionConflict = false

    /// Informational banner for the draft (for example, what a duplicate leaves out).
    @Published private(set) var draftNotice: String?

    /// Either the server reported a conflict or a sync already brought a newer revision.
    var showsConflict: Bool { hasRevisionConflict || !revisionIsCurrent }

    /// Edit mode: puts an earlier password back into the draft. Nothing is saved until the user
    /// presses Save, so a restore can be reviewed or cancelled like any other edit.
    func restorePassword(_ password: String) {
        guard case .login(var login) = draft.content else { return }
        login.password = password
        draft.content = .login(login)
        draftNotice = "Restored an earlier password. Save to use it."
    }

    /// Edit mode: puts an earlier value from Change History back into the draft. Like
    /// `restorePassword`, nothing is saved until the user presses Save.
    /// - Returns: false when the field no longer exists in this item (it is left unchanged).
    @discardableResult
    func restoreField(key: String, label: String, value: String) -> Bool {
        guard DraftFieldRestore.apply(key: key, value: value, to: &draft) else { return false }
        draftNotice = "Restored an earlier \(label). Save to use it."
        return true
    }

    /// Create mode only: replaces the blank draft with a copy of another item. `original` stays
    /// blank, so closing asks before throwing the copy away.
    func loadDuplicate(_ duplicate: DraftVaultItem, notice: String) {
        guard createUseCase != nil else { return }
        draft = duplicate
        draftNotice = notice
    }

    /// Set to `true` to signal the enclosing sheet to dismiss.
    @Published private(set) var isDismissed: Bool = false

    // MARK: - Derived state

    /// `true` when the Name field is non-empty and no save is in-flight.
    var repromptVerified = false
    var revisionIsCurrent: Bool {
        !isEditing || metadataItems.first(where: { $0.id == draft.id }).map { $0.revisionDate <= original.revisionDate } != false
    }
    var onRequestSync: (() -> Void)?

    /// Why this new item cannot be saved where it is (an organization policy), or nil.
    var ownershipRefusal: String? {
        isEditing ? nil : PolicyEvaluator.creationRefusal(organizationId: draft.organizationId, policies: policies)
    }

    /// Organizations a new item may go to, and whether "My Vault" is still offered.
    var allowsPersonalOwnership: Bool { !policies.requiresOrganizationOwnership }

    /// Moves a new item between the personal vault and an organization. An organization item
    /// gets that organization's first writable collection and loses its (personal) folder.
    func setOwner(_ organizationId: String?) {
        guard !isEditing, organizationId != draft.organizationId else { return }
        draft.organizationId = organizationId
        if let organizationId {
            draft.folderId = nil
            draft.collectionIds = PolicyEvaluator.defaultCollections(in: organizationId, collections: collections)
        } else {
            draft.collectionIds = []
        }
    }

    private(set) var creatingCertificate = false

    var canSave: Bool {
        (!creatingCertificate || CertificateFile.intact(draft.metadataFields.map(\.customField))) &&
        ownershipRefusal == nil &&
        !draft.name.trimmingCharacters(in: .whitespaces).isEmpty && !isSaving && !iconTransaction.busy
            && (!isEditing || draft.reprompt == 0 || repromptVerified) && revisionIsCurrent
            && metadataValidationError == nil && uriValidationError == nil && totpValidationError == nil
    }

    var totpValidationError: String? {
        guard case .login(let login) = draft.content else { return nil }
        return SetupKeyValidation.error(login.totp)
    }

    var uriValidationError: String? {
        guard case .login(let login) = draft.content else { return nil }
        let previous: [DraftLoginURI]
        if case .login(let content) = original.content { previous = content.uris } else { previous = [] }
        return login.uris.contains { !previous.contains($0) && !$0.uri.isEmpty && !LoginURIPrefill.isUntouched($0.uri)
            && LoginLink.classify($0.uri) == .rejected }
            ? "Enter a valid website or app link. JavaScript, data, file and OTP links are not allowed." : nil
    }

    /// Non-nil when `draft.name` is blank, triggering inline validation.
    var nameValidationError: String? {
        (hasEditedName || hasAttemptedSave) && draft.name.trimmingCharacters(in: .whitespaces).isEmpty ? "Name is required" : nil
    }

    /// `true` when any field differs from the original item captured at open time.
    /// Used to decide whether the discard confirmation prompt is needed.
    var hasChanges: Bool {
        draft != original
    }

    /// `true` when editing an existing item (as opposed to creating a new one).
    /// Used to conditionally show the Delete button in the edit sheet.
    var isEditing: Bool { createUseCase == nil }

    // MARK: - Private state

    /// Snapshot of the item as it was when the sheet opened — used for `hasChanges`.
    /// `var` so `clearDraft()` can overwrite it with a blank sentinel (Constitution §III).
    private var original: DraftVaultItem

    private let editUseCase: (any EditVaultItemUseCase)?
    private let createUseCase: (any CreateVaultItemUseCase)?
    private let logger  = Logger(subsystem: "com.vaultpass", category: "ItemEditViewModel")

    /// Called on save success with the server-confirmed `VaultItem` so the caller
    /// (VaultBrowserViewModel or parent) can refresh the list pane.
    weak var progressOwner: VaultBrowserViewModel?
    var onSaveSuccess: ((VaultItem) -> Void)?

    /// Available folders for the folder picker in the edit sheet.
    let folders: [Folder]

    /// Available organizations — used to resolve collection org names.
    let organizations: [Organization]

    /// Collections available for the collection picker (all orgs).
    let collections: [OrgCollection]

    /// Organization policies in force when the editor opened (`OrganizationPolicyState`).
    let policies: EffectivePolicies

    /// Retain token for the vault-lock observer.
    private nonisolated(unsafe) var lockObserver: NSObjectProtocol?

    // MARK: - Init

    /// Edit mode: initialised with an existing item.
    init(item: VaultItem, useCase: any EditVaultItemUseCase, folders: [Folder] = [],
         organizations: [Organization] = [], collections: [OrgCollection] = [],
         iconTransaction: IconAttachmentTransaction? = nil,
         policies: EffectivePolicies = OrganizationPolicyState.shared.effective) {
        self.iconTransaction = iconTransaction ?? IconAttachmentTransaction()
        self.draft         = DraftVaultItem(item)
        self.original      = DraftVaultItem(item)
        self.editUseCase   = useCase
        self.createUseCase = nil
        self.folders       = folders
        self.organizations = organizations
        self.collections   = collections
        self.policies      = policies
        subscribeToVaultLock()
    }

    /// Create mode: initialised with a blank draft for the given type.
    init(type: ItemType, template: ItemTemplate? = nil, useCase: any CreateVaultItemUseCase, folders: [Folder] = [],
         folderId: String? = nil, organizationId: String? = nil, collectionIds: [String] = [],
         organizations: [Organization] = [], collections: [OrgCollection] = [],
         editUseCase: (any EditVaultItemUseCase)? = nil,
         policies: EffectivePolicies = OrganizationPolicyState.shared.effective) {
        self.iconTransaction = IconAttachmentTransaction()
        creatingCertificate = template == .certificate
        var blank = template.map { DraftVaultItem.blank(template: $0) } ?? DraftVaultItem.blank(type: type)
        blank.folderId       = folderId
        blank.organizationId = organizationId
        blank.collectionIds  = collectionIds
        // "Remove individual vault": open on an organization instead of a personal item that
        // could not be saved. Part of the starting point, so it is not an unsaved change.
        if organizationId == nil, policies.requiresOrganizationOwnership,
           let owner = PolicyEvaluator.defaultOwner(organizations: organizations, collections: collections,
                                                    policies: policies) {
            blank.organizationId = owner.organizationId
            blank.collectionIds = owner.collectionIds
            blank.folderId = nil
        }
        self.policies      = policies
        self.draft         = blank
        self.original      = blank
        self.editUseCase   = editUseCase
        self.createUseCase = useCase
        self.folders       = folders
        self.organizations = organizations
        self.collections   = collections
        subscribeToVaultLock()
    }

    // MARK: - Save

    /// Validates, calls the use case, handles success/failure.
    func save() {
        hasAttemptedSave = true
        if let refusal = ownershipRefusal {
            saveError = refusal
            return
        }
        if let error = metadataValidationError {
            saveError = error
            return
        }
        guard canSave else { return }
        // Document numbers are stored as printed (grouped digits, upper-case letters). Values
        // the format does not recognise are kept as typed; warnings never block saving.
        // A website row left at the "https://" it was added with is saved as no website.
        let savingDraft = LoginURIPrefill.cleaned(DraftTemplateNormalizer.normalized(draft, original: original))
        let oldIconID = iconID(original)
        let owner = progressOwner
        let work = owner?.beginItemWork(isEditing ? "Saving changes…" : "Creating item…", ids: [savingDraft.id])
        if owner != nil && work == nil {
            saveError = "This item is being updated. Wait for it to finish."
            return
        }
        isSaving = true
        Task { @MainActor [weak self] in
            defer {
                if let owner, let work { owner.endItemWork(work, success: work.completed == 1) }
            }
            guard let self, work?.running != false else { return }
            saveError = nil
            hasRevisionConflict = false
            do {
                var saved: VaultItem
                if let createUseCase {
                    saved = try await createUseCase.execute(draft: savingDraft)
                } else if let editUseCase {
                    saved = try await editUseCase.execute(draft: savingDraft)
                } else {
                    preconditionFailure("ItemEditViewModel: no use case configured")
                }
                var committedDraft = savingDraft
                if let data = pendingIconData, createUseCase != nil {
                    do {
                        guard let editUseCase else { throw AttachmentIconService.IconError.unavailable }
                        let icon = try await iconTransaction.replace(itemID: saved.id, data: data)
                        committedDraft = DraftVaultItem(saved)
                        var fields = committedDraft.metadataFields
                        ItemMetadata.set(ItemMetadata.iconName, value: icon, in: &fields)
                        committedDraft.metadataFields = fields
                        saved = try await editUseCase.execute(draft: committedDraft)
                    } catch {
                        iconTransaction.rollback(itemID: saved.id)
                        committedDraft = DraftVaultItem(saved)
                        savedNotice = "The item was saved, but its icon could not be saved. Open Edit and choose the image again to retry."
                    }
                }
                guard work?.running != false else { isSaving = false; return }
                work?.advance()
                onSaveSuccess?(saved)
                await iconTransaction.commit(itemID: saved.id, oldID: oldIconID, selectedID: iconID(committedDraft))
                savedNotice = savedNotice ?? iconTransaction.notice
                clearDraft()
                isDismissed = savedNotice == nil
                logger.info("Item saved: \(self.draft.id, privacy: .public)")
            } catch {
                iconTransaction.rollback(itemID: savingDraft.id)
                var fields = draft.metadataFields
                // Restores the icon the item had, read under any name the Icon feature owns.
                let configuration = FieldIntegrations.current
                ItemMetadata.set(configuration.icon.fieldName,
                                 value: ItemMetadata.storedValue(.icon, in: original.metadataFields, configuration: configuration),
                                 in: &fields, configuration: configuration)
                draft.metadataFields = fields
                if let vaultError = error as? VaultError, case .revisionConflict = vaultError { hasRevisionConflict = true }
                saveError = error.localizedDescription
                if let notice = iconTransaction.notice { saveError = (saveError ?? "") + " " + notice }
                logger.error("Item save failed")
            }
            isSaving = false
        }
    }

    // MARK: - Discard

    /// Discards changes and signals the sheet to dismiss. Call only after confirming
    /// with the user when `hasChanges == true`.
    func discard() {
        let id = draft.id
        if !isSaving { Task { await iconTransaction.discard(itemID: id) } }
        clearDraft()
        isDismissed = true
    }

    func acknowledgeSavedNotice() { isDismissed = true }

    private func iconID(_ draft: DraftVaultItem) -> String? {
        guard case .attachment(let id) = draft.itemMetadata.icon else { return nil }
        return id
    }

    // MARK: - Memory cleanup (Constitution §III)

    /// Clears the draft's plaintext field values from memory.
    ///
    /// Called on both the save path (after receiving the server response) and the discard
    /// path. Reduces the window during which plaintext passwords and other secrets are
    /// held in the heap. Swift ARC may retain additional copies; this removes the primary
    /// reference held by this ViewModel.
    func clearDraft() {
        // Replace both draft and original with a blank sentinel to release all
        // string values (passwords, keys, notes) from the heap (Constitution §III).
        // `original` must also be cleared — it holds a full snapshot of the item
        // as it was when the sheet opened, including any sensitive plaintext fields.
        let blank = DraftVaultItem(VaultItem(
            id: original.id,
            name: "",
            isFavorite: false,
            isDeleted: false,
            creationDate: original.creationDate,
            revisionDate: original.revisionDate,
            content: .secureNote(SecureNoteContent(notes: nil, customFields: []))
        ))
        draft    = blank
        original = blank
        metadataItems = []
        pendingIconData = nil
    }

    // MARK: - Vault lock observation

    private func subscribeToVaultLock() {
        lockObserver = NotificationCenter.default.addObserver(
            forName: .vaultDidLock,
            object:  nil,
            queue:   .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // Dismiss immediately — no confirmation prompt (spec §8.10).
                self?.discard()
            }
        }
    }

    deinit {
        if let obs = lockObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }
}

// MARK: - DraftFieldRestore

/// Writes a value into the draft field named by an `ItemFieldChange.fieldKey`
/// (see `ItemFieldDiff` for the key format). Pure, so it is unit-tested.
nonisolated enum DraftFieldRestore {

    // Computed, so no shared stored key paths have to be Sendable.
    private static var identityFields: [String: WritableKeyPath<DraftIdentityContent, String?>] { [
        "title": \.title, "firstName": \.firstName, "middleName": \.middleName, "lastName": \.lastName,
        "address1": \.address1, "address2": \.address2, "address3": \.address3, "city": \.city,
        "state": \.state, "postalCode": \.postalCode, "country": \.country, "company": \.company,
        "email": \.email, "phone": \.phone, "ssn": \.ssn, "username": \.username,
        "passportNumber": \.passportNumber, "licenseNumber": \.licenseNumber,
    ] }
    private static var cardFields: [String: WritableKeyPath<DraftCardContent, String?>] { [
        "cardholderName": \.cardholderName, "brand": \.brand, "number": \.number,
        "expMonth": \.expMonth, "expYear": \.expYear, "code": \.code,
    ] }

    static func apply(key: String, value: String, to draft: inout DraftVaultItem) -> Bool {
        if key == "name" { draft.name = value; return true }
        if key.hasPrefix("field:") { return applyCustomField(key, value: value, to: &draft) }
        let parts = key.split(separator: ".", maxSplits: 1).map(String.init)
        let field = parts.count == 2 ? parts[1] : ""
        switch draft.content {
        case .login(var login):
            switch key {
            case "login.username": login.username = value
            case "login.password": login.password = value
            case "login.totp": login.totp = value
            case "notes": login.notes = value
            default:
                guard parts.first == "uri", let index = Int(field), index >= 0 else { return false }
                if login.uris.indices.contains(index) { login.uris[index].uri = value }
                else { login.uris.append(DraftLoginURI(uri: value)) }
            }
            draft.content = .login(login)
        case .card(var card):
            if key == "notes" { card.notes = value }
            else if parts.first == "card", let path = cardFields[field] { card[keyPath: path] = value }
            else { return false }
            draft.content = .card(card)
        case .identity(var identity):
            if key == "notes" { identity.notes = value }
            else if parts.first == "identity", let path = identityFields[field] { identity[keyPath: path] = value }
            else { return false }
            draft.content = .identity(identity)
        case .secureNote(var note):
            guard key == "notes" else { return false }
            note.notes = value
            draft.content = .secureNote(note)
        case .sshKey(var ssh):
            switch key {
            case "notes": ssh.notes = value
            case "ssh.privateKey": ssh.privateKey = value
            case "ssh.publicKey": ssh.publicKey = value
            default: return false   // The fingerprint is derived from the key, not edited.
            }
            draft.content = .sshKey(ssh)
        }
        return true
    }

    /// `field:<name>#<occurrence>`: the occurrence-th custom field with that name.
    private static func applyCustomField(_ key: String, value: String, to draft: inout DraftVaultItem) -> Bool {
        let body = key.dropFirst("field:".count)
        guard let hash = body.lastIndex(of: "#"), let occurrence = Int(body[body.index(after: hash)...]) else { return false }
        let name = String(body[..<hash])
        func update(_ fields: inout [DraftCustomField]) -> Bool {
            let matches = fields.indices.filter { fields[$0].name == name }
            guard matches.indices.contains(occurrence) else { return false }
            fields[matches[occurrence]].value = value
            return true
        }
        var updated = false
        switch draft.content {
        case .login(var c): updated = update(&c.customFields); draft.content = .login(c)
        case .card(var c): updated = update(&c.customFields); draft.content = .card(c)
        case .identity(var c): updated = update(&c.customFields); draft.content = .identity(c)
        case .secureNote(var c): updated = update(&c.customFields); draft.content = .secureNote(c)
        case .sshKey(var c): updated = update(&c.customFields); draft.content = .sshKey(c)
        }
        return updated
    }
}

// MARK: - DraftTemplateNormalizer

/// Applies `ItemTemplate.normalizing` to whichever content holds the template fields.
///
/// Only values the user changed in this edit are rewritten (compared with `original` by field
/// name and occurrence), so saving never silently reformats untouched fields.
nonisolated enum DraftTemplateNormalizer {
    static func normalized(_ draft: DraftVaultItem, original: DraftVaultItem? = nil) -> DraftVaultItem {
        var copy = draft
        let before = original.map { Self.values(customFields(of: $0.content)) } ?? [:]
        func normalize(_ fields: inout [DraftCustomField]) {
            let stored = fields.map { CustomField(name: $0.name, value: $0.value, type: $0.type, linkedId: $0.linkedId) }
            guard let template = ItemTemplate.parse(stored) else { return }
            let normalized = template.normalizing(fields)
            let keys = Self.keys(fields)
            for index in fields.indices where before[keys[index]] != fields[index].value {
                fields[index] = normalized[index]
            }
        }
        switch copy.content {
        case .login(var c): normalize(&c.customFields); copy.content = .login(c)
        case .card(var c): normalize(&c.customFields); copy.content = .card(c)
        case .identity(var c): normalize(&c.customFields); copy.content = .identity(c)
        case .secureNote(var c): normalize(&c.customFields); copy.content = .secureNote(c)
        case .sshKey(var c): normalize(&c.customFields); copy.content = .sshKey(c)
        }
        return copy
    }

    private static func customFields(of content: DraftItemContent) -> [DraftCustomField] {
        switch content {
        case .login(let c): c.customFields
        case .card(let c): c.customFields
        case .identity(let c): c.customFields
        case .secureNote(let c): c.customFields
        case .sshKey(let c): c.customFields
        }
    }

    /// "name#occurrence" for each field, matching `ItemFieldDiff`'s custom field keys.
    private static func keys(_ fields: [DraftCustomField]) -> [String] {
        var seen: [String: Int] = [:]
        return fields.map { field in
            let occurrence = seen[field.name, default: 0]
            seen[field.name] = occurrence + 1
            return "\(field.name)#\(occurrence)"
        }
    }

    private static func values(_ fields: [DraftCustomField]) -> [String: String?] {
        Dictionary(zip(keys(fields), fields.map(\.value)), uniquingKeysWith: { first, _ in first })
    }
}
