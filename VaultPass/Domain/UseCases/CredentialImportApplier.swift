import Foundation

/// What to do with one reviewed entry.
nonisolated enum CredentialImportAction: Hashable, Sendable {
    /// A new item.
    case create
    /// Overwrite the item this source item went into last time (same source, same item ID).
    case update(itemID: String)
    /// Write chosen fields into an existing item that looks like the same one (`overwriteTargets`).
    case overwrite(itemID: String)
    /// Add the received item as a new one in the existing item's place, then delete the existing
    /// item for good.
    case replace(itemID: String)
    /// Add the received passkeys to an existing login, after the user confirmed it.
    case addPasskeys(itemID: String)
}

/// What a run reports about one entry while it works, for the progress view.
nonisolated enum CredentialImportEvent: Equatable, Sendable {
    case started(entryID: String)
    case finished(entryID: String, CredentialImportOutcome)
    /// Every item is written; links between them follow.
    case linking
}

nonisolated enum CredentialImportOutcome: Equatable, Sendable {
    case done
    /// Written, but a file, a passkey or the removal of the replaced item did not succeed.
    case doneWithProblems
    case failed
    /// The VaultPass item changed after the review; nothing was written.
    case needsReview
}

/// Where imported items go, chosen in the review step.
nonisolated struct CredentialImportOptions: Equatable, Sendable {
    var folderID: String?
    var organizationID: String?
    var collectionIDs: [String] = []
    /// Put each item in a folder named after its source folder (created when missing).
    var recreateSourceFolders = false
    /// Use an item's first tag as its folder; otherwise tags become a "Tags" text field.
    var tagsAsFolder = false
    /// Names of the fields that hold links between items (Settings › Custom Fields).
    var fieldConfiguration = FieldIntegrationSettings()
    /// VaultPass IDs of source items imported before this run, by source item ID.
    var pendingRevisions: [String: Date] = [:]
    var pendingLinks: [String: CredentialImportOrigin] = [:]
    var knownItems: [String: String] = [:]
    /// Fields to write per entry ID, for `update` and `overwrite`. An entry without a choice gets
    /// `CredentialImportMerge.defaults`.
    var fields: [String: CredentialImportFieldChoice] = [:]
}

/// The outcome of one apply run, including a run that stopped part-way: everything listed
/// here was written to the vault and stays there.
nonisolated struct CredentialImportResult: Equatable, Sendable {
    var created: [String] = []
    var updated: [String] = []
    /// Entries written into a similar existing item.
    var overwritten: [String] = []
    /// Entries added in the place of an existing item.
    var replaced: [String] = []
    /// Names of replaced items that are still in the vault beside the imported copy.
    var replacedKept: [String] = []
    /// Names of replaced items that are in the Trash, because deleting them for good failed.
    var replacedInTrash: [String] = []
    /// The user stopped the run; entries not reached stay in the review.
    var wasStopped = false
    var networkPaused = false
    var unfinished: [String: CredentialImportEntry.Continuation] = [:]
    var resumed: [String] = []
    var uncertain = Set<String>()
    var passkeysAdded: [String] = []
    var failed: [String] = []
    /// Updates not made because the VaultPass item changed after the review; they need a new look.
    var changedDuringReview: [String] = []
    var foldersCreated = 0
    /// Passkeys of updated items that could not be added.
    var passkeysNotAdded = 0
    var attachmentsAdded = 0
    /// One entry per file that could not be added: the item's name and the reason.
    var attachmentFailures: [AttachmentFailure] = []
    /// Items linked to the login they sign in with or to related items.
    var linked = 0
    /// Links that could not be written although both items are in the vault.
    var linksFailed = 0
    /// Links whose other item is not in the vault (not selected, or in the source's trash).
    var linksNotMade = 0
    /// Archived source items left unarchived, because the server has no Archive or refused.
    var notArchived = 0
    /// VaultPass IDs by source item ID, for links made by a later run of the same import.
    var pendingLinks: [String: CredentialImportOrigin] = [:]
    var itemIDs: [String: String] = [:]
    var marks: [CredentialTransferRecord.Mark] = []

    nonisolated struct AttachmentFailure: Equatable, Sendable {
        let itemName: String
        let fileName: String
        let reason: String
    }
    var appliedEntryIDs: Set<String> { Set(created + updated + overwritten + replaced + passkeysAdded + resumed) }
    var appliedCount: Int { created.count + updated.count + overwritten.count + replaced.count + passkeysAdded.count + resumed.count }

    /// Something the user should see before the import closes by itself.
    var needsAttention: Bool {
        wasStopped || networkPaused || !failed.isEmpty || !changedDuringReview.isEmpty || !attachmentFailures.isEmpty
            || passkeysNotAdded > 0 || linksFailed > 0 || linksNotMade > 0 || notArchived > 0 || !replacedKept.isEmpty || !replacedInTrash.isEmpty
    }

    var summary: String {
        var parts = ["Imported \(created.count) new"]
        if !resumed.isEmpty { parts.append("resumed \(resumed.count) saved items") }
        if !updated.isEmpty { parts.append("updated \(updated.count) received before") }
        if !overwritten.isEmpty { parts.append("overwrote \(overwritten.count) existing") }
        if !replaced.isEmpty { parts.append("replaced \(replaced.count) existing") }
        if !passkeysAdded.isEmpty { parts.append("added passkeys to \(passkeysAdded.count) existing") }
        if foldersCreated > 0 { parts.append("created \(foldersCreated) folders") }
        if attachmentsAdded > 0 { parts.append("added \(attachmentsAdded) attached files") }
        if linked > 0 { parts.append("linked \(linked) items") }
        var text = parts.joined(separator: ", ") + "."
        if !attachmentFailures.isEmpty { text += " \(attachmentFailures.count) attached files could not be added; they are listed below." }
        if linksNotMade > 0 { text += " \(linksNotMade) links point to items that were not imported." }
        if linksFailed > 0 { text += " \(linksFailed) links could not be saved." }
        if notArchived > 0 { text += " \(notArchived) archived items are in the main list, because they could not be archived on this server." }
        if passkeysNotAdded > 0 { text += " \(passkeysNotAdded) passkeys of updated items could not be added." }
        if !replacedKept.isEmpty {
            text += " \(replacedKept.count) replaced items could not be removed and are still in your vault beside the imported ones: \(Self.names(replacedKept))."
        }
        if !replacedInTrash.isEmpty {
            text += " \(replacedInTrash.count) replaced items are in the Trash, because they could not be deleted permanently: \(Self.names(replacedInTrash))."
        }
        if wasStopped { text += " You stopped the import; the other items were not imported." }
        if !changedDuringReview.isEmpty {
            text += " \(changedDuringReview.count) items changed in VaultPass after the review and were not overwritten; review them again."
        }
        if networkPaused {
            text += " Connection interrupted. Return to review to resume the remaining items."
            if !uncertain.isEmpty { text += " A save could not be confirmed. Check the vault before importing it again." }
        } else if !failed.isEmpty { text += " \(failed.count) failed; failed items remain selected for retry." }
        return text
    }

    private static func names(_ names: [String]) -> String {
        names.prefix(5).joined(separator: ", ") + (names.count > 5 ? " and \(names.count - 5) more" : "")
    }
}

/// Writes reviewed entries into the vault one at a time.
///
/// One failing item never stops the rest. A lock, a switch to read-only, or cancellation stops
/// the run at once; whatever was written before stays written and is listed in `result`, so
/// the caller can report it and record it in the history.
///
/// Attached files are uploaded right after their item. Links between items are written last,
/// because an item created early may point to one created later.
@MainActor
final class CredentialImportApplier {
    private let vault: any VaultRepository
    private let create: any CreateVaultItemUseCase
    private let merger: (any CredentialImportPasskeyMerging)?
    private let uploader: (any UploadAttachmentUseCase)?
    /// Checks a received picture and turns it into VaultPass's icon format.
    private let downloader: (any DownloadAttachmentUseCase)?
    private let processIcon: (@Sendable (Data) async throws -> Data)?
    /// Deletes an uploaded picture (item ID, attachment ID) that no icon field came to name.
    private let discardIcon: ((String, String) async throws -> Void)?
    /// Set when the server refuses attachments for this account: the rest are not tried.
    private var attachmentRefusal: String?
    private(set) var result = CredentialImportResult()
    /// Folders made during this run, so the caller's folder list stays current.
    private(set) var createdFolders: [Folder] = []
    /// Folder IDs by lowercased name, filled from the vault and from folders made in this run.
    private var folderIDs: [String: String] = [:]
    /// Replaced items by ID, for a second entry that takes the same place.
    private var replacedItems: [String: VaultItem] = [:]
    /// New ID by the ID of the item it replaced.
    private var successors: [String: String] = [:]
    /// Items that link to an item, by the linked item's ID; read once, when something is replaced.
    private var referrers: [String: Set<String>]?
    /// Revisions this run gave items by moving their links: such a change is not the user's.
    private var relinked: [String: (before: Date, after: Date)] = [:]

    init(vault: any VaultRepository, create: any CreateVaultItemUseCase,
         merger: (any CredentialImportPasskeyMerging)?, uploader: (any UploadAttachmentUseCase)? = nil,
         downloader: (any DownloadAttachmentUseCase)? = nil,
         processIcon: (@Sendable (Data) async throws -> Data)? = nil,
         discardIcon: ((String, String) async throws -> Void)? = nil,
         folders: [Folder]) {
        self.vault = vault
        self.create = create
        self.merger = merger
        self.uploader = uploader
        self.downloader = downloader
        self.processIcon = processIcon
        self.discardIcon = discardIcon
        for folder in folders where folderIDs[folder.name.lowercased()] == nil {
            folderIDs[folder.name.lowercased()] = folder.id
        }
    }

    func apply(_ work: [(entry: CredentialImportEntry, action: CredentialImportAction)],
               options: CredentialImportOptions, generation: UInt64,
               shouldStop: () -> Bool = { false },
               progress: (CredentialImportEvent) -> Void) async throws {
        // Checked once up front: with "Remove individual vault" in force an import into the
        // personal vault would fail item by item; refuse it before anything is written.
        // A replacement is a new item too, always in the personal vault.
        let replaces = work.contains { if case .replace = $0.action { true } else { false } }
        if replaces, let refusal = PolicyEvaluator.creationRefusal(organizationId: nil, policies: try await vault.effectivePolicies()) {
            throw VaultError.policyForbids(refusal)
        }
        if work.contains(where: { $0.action == .create && $0.entry.continuation == nil }),
           let refusal = PolicyEvaluator.creationRefusal(organizationId: options.organizationID,
                                                         policies: try await vault.effectivePolicies()) {
            throw VaultError.policyForbids(refusal)
        }
        result.itemIDs = options.knownItems
        result.pendingLinks = options.pendingLinks
        var linkEntries: [String: (id: String, task: CredentialImportEntry.Continuation)] = [:]
        var pendingLinks = options.pendingLinks.sorted { $0.key < $1.key }.map { (itemID: $0.key, origin: $0.value) }
        // Defer removing each replaced item until every entry targeting it has finished cleanly.
        struct PendingRemoval {
            let old: VaultItem
            let primarySuccessorID: String
            var isWhole: Bool
            var entryIDs: [String]
            var waitingForLinks: Set<String> = []
        }
        // Count only successful creates as completed. A failed first sibling has
        // no PendingRemoval yet and must still block deletion by later siblings.
        var remainingReplacements: [String: Int] = [:]
        for (_, action) in work {
            if case .replace(let itemID) = action { remainingReplacements[itemID, default: 0] += 1 }
        }
        var successorPasskeys: [String: Set<PasskeyIdentity>] = [:]
        var pendingRemovals: [String: PendingRemoval] = [:]
        var entryRemovalTarget: [String: String] = [:]
        for (entry, action) in work {
            try await checkSession(generation)
            if result.networkPaused { break }
            if shouldStop() { result.wasStopped = true; break }
            progress(.started(entryID: entry.id))
            let problems = problemCount
            var activeReplaceTarget: String?
            if case .replace(let targetID) = action { activeReplaceTarget = targetID }
            do {
                if let task = entry.continuation {
                    let stored: VaultItem
                    do { stored = try await vault.itemDetail(id: task.itemID) }
                    catch VaultError.itemNotFound { throw VaultError.revisionConflict }
                    let collections = try await vault.collections()
                    try await checkSession(generation)
                    guard !stored.isDeleted, !stored.hasUnreadableFields, stored.canEdit(in: collections),
                          stored.canViewPassword(in: collections), task.reprompt == stored.reprompt,
                          stored.organizationId == task.organizationID, Set(stored.collectionIds) == task.collections,
                          task.existingFiles.isSubset(of: Set(stored.attachments.map(\.id))),
                          task.body == CredentialImportIdentity.signature(name: stored.name, content: stored.content)
                    else { throw VaultError.revisionConflict }
                    // A later server revision can be the lost upload response. Compare files,
                    // but never adopt that revision as a known copy of the source.
                    let source = stored.revisionDate == task.revision ? task.sourceKey : nil
                    result.marks.append(.init(itemID: stored.id, revision: stored.revisionDate, sourceKey: source))
                    if result.pendingLinks[stored.id] != nil { linkEntries[stored.id] = (entry.id, task) }
                    result.resumed.append(entry.id)
                    try await finishSaved(entry, item: stored, task: task, options: options, generation: generation)
                    progress(.finished(entryID: entry.id, problemCount == problems ? .done : .doneWithProblems))
                    if result.networkPaused { break }
                    continue
                }
                var item: VaultItem
                var replaced: VaultItem?
                var replacementDraftUsed: DraftVaultItem?
                // What the user left out of an overwrite.
                var links = true, files = true, icon = true, isCopy = true
                var isRecorded = false
                switch action {
                case .create:
                    let draft = try await prepared(entry, options: options)
                    item = try await createWithRetry(draft, generation: generation, shouldStop: shouldStop)
                    result.created.append(entry.id)
                case .update(let itemID), .overwrite(let itemID):
                    let existing = try await vault.itemDetail(id: itemID)
                    // The review judged the item at one revision; anything newer is an edit made
                    // since, which this import must not overwrite.
                    guard isAsReviewed(existing, entry: entry, action: action) else {
                        result.changedDuringReview.append(entry.id)
                        progress(.finished(entryID: entry.id, .needsReview))
                        continue
                    }
                    let differences = CredentialImportMerge.differences(existing: existing, entry: entry,
                        configuration: options.fieldConfiguration, links: .init(imported: result.itemIDs))
                    let choice = options.fields[entry.id] ?? {
                        let keys = CredentialImportMerge.defaults(differences, action: action)
                        return .init(keys: keys, isComplete: keys.count == differences.count)
                    }()
                    guard var draft = CredentialImportMerge.applying(choice.keys, of: differences, from: entry, to: existing,
                                                                        configuration: options.fieldConfiguration) else {
                        throw CredentialExchangeError.invalidData
                    }
                    if case .update = action, !choice.keys.isEmpty {
                        draft.isFavorite = draft.isFavorite || entry.draft.isFavorite
                    }
                    if case .update = action {
                        links = choice.keys.contains(.links) || !differences.contains { $0.key == .links }
                    } else {
                        links = choice.keys.contains(.links)
                    }
                    if Self.unlinksSignIn(entry, existing: existing, keys: choice.keys, configuration: options.fieldConfiguration) {
                        ItemMetadata.set(options.fieldConfiguration.signIn.fieldName, value: "", in: &draft.metadataFields,
                                         configuration: options.fieldConfiguration)
                    }
                    files = choice.keys.contains(.attachments)
                    icon = choice.keys.contains(.icon)
                    isCopy = choice.isComplete
                    item = draft == DraftVaultItem(existing) ? existing : try await vault.update(draft)
                    if case .update = action { result.updated.append(entry.id) } else { result.overwritten.append(entry.id) }
                    // Before the passkeys: a lock while they are added must not lose the record of
                    // what is already written.
                    result.marks.append(.init(itemID: item.id, revision: item.revisionDate,
                                              sourceKey: isCopy ? entry.origin.sourceKey : nil))
                    isRecorded = true
                    // Received passkeys ride in the received draft's own context, not in this one.
                    if entry.origin.passkeyCount > 0, choice.keys.contains(.passkeys) {
                        do {
                            guard let merger else { throw CredentialExchangeError.unavailable }
                            // Record the item as it ends up, so the next transfer sees no false conflict.
                            item = try await merger.mergeImportedPasskeys(from: entry.draft, into: itemID)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            // The update itself stands; only its passkeys are reported missing.
                            try await checkSession(generation)
                            result.passkeysNotAdded += entry.origin.passkeyCount
                        }
                    }
                case .replace(let itemID):
                    let place: VaultItem
                    // Passkeys the replaced item holds were left out of the draft as already present.
                    var received = entry.replacementDrafts[itemID] ?? entry.draft
                    if let gone = replacedItems[itemID] {
                        // An earlier entry of this run took the item's place; keep any passkeys not
                        // yet preserved by earlier successors instead of blindly using stripped draft.
                        place = gone
                        let alreadyPreserved = successorPasskeys[itemID] ?? []
                        if !alreadyPreserved.isEmpty {
                            if let merger {
                                received = merger.draft(received, excludingPasskeys: alreadyPreserved)
                            } else if case .login(let login) = received.content {
                                let ids = Set(login.passkeys.compactMap(PasskeyIdentity.init))
                                if !ids.isDisjoint(with: alreadyPreserved) {
                                    guard ids.isSubset(of: alreadyPreserved), ids.count == login.passkeys.count else {
                                        throw CredentialExchangeError.unavailable
                                    }
                                    received = entry.draft
                                }
                            }
                            if case .login(let login) = received.content,
                               !alreadyPreserved.isDisjoint(with: login.passkeys.compactMap(PasskeyIdentity.init)) {
                                throw CredentialExchangeError.unavailable
                            }
                        }
                    } else {
                        let existing = try await vault.itemDetail(id: itemID)
                        guard isAsReviewed(existing, entry: entry, action: action), existing.canBeReplacedByImport else {
                            pendingRemovals[itemID]?.isWhole = false
                            result.changedDuringReview.append(entry.id)
                            progress(.finished(entryID: entry.id, .needsReview))
                            continue
                        }
                        place = existing
                        replaced = existing
                    }
                    replacementDraftUsed = received
                    let draft = Self.arranged(entry, draft: received, options: options, replacing: place, folderID: place.folderId)
                    item = try await createWithRetry(draft, generation: generation, shouldStop: shouldStop)
                    result.replaced.append(entry.id)
                    remainingReplacements[itemID, default: 1] -= 1
                    if case .login(let savedLogin) = item.content {
                        successorPasskeys[itemID, default: []].formUnion(savedLogin.passkeys.compactMap { pk in
                            pk.credentialId.map { PasskeyIdentity(rpId: pk.rpId ?? "", credentialId: $0) }
                        })
                    }
                    // From here on another entry for the same item joins this one instead of
                    // replacing it again, whether or not the item is deleted yet.
                    if let replaced { replacedItems[itemID] = replaced }
                case .addPasskeys(let itemID):
                    guard let merger else { throw CredentialExchangeError.unavailable }
                    item = try await merger.mergeImportedPasskeys(from: entry.draft, into: itemID)
                    result.passkeysAdded.append(entry.id)
                    // The rest of the login is the user's own. Recorded as a copy, the next import
                    // would replace it with the source's values without asking.
                    isCopy = CredentialImportMerge.differences(existing: item, entry: entry, configuration: options.fieldConfiguration,
                        links: .init(imported: result.itemIDs)).allSatisfy { $0.key == .passkeys }
                }
                // Recorded before the steps below: the item is written whatever happens to them.
                if isRecorded {
                    setMark(item.id, revision: item.revisionDate)
                } else {
                    result.marks.append(.init(itemID: item.id, revision: item.revisionDate,
                                              sourceKey: isCopy ? entry.origin.sourceKey : nil))
                }
                if let source = entry.origin.sourceItemID { result.itemIDs[source] = item.id }
                if case .addPasskeys = action {
                    // The user agreed to add passkeys to their own login, nothing else.
                    result.attachmentFailures += entry.origin.attachments.map {
                        .init(itemName: item.name, fileName: $0.fileName, reason: "Only the passkey was added to the existing login.")
                    }
                } else {
                    if links, entry.origin.signInSourceID != nil || !entry.origin.relatedSourceIDs.isEmpty {
                        // Retain only IDs, never attachment loaders or the decrypted archive.
                        let request = CredentialImportOrigin(signInSourceID: entry.origin.signInSourceID,
                                                             relatedSourceIDs: entry.origin.relatedSourceIDs)
                        result.pendingLinks[item.id] = request
                        pendingLinks.append((item.id, request))
                    }
                    if entry.origin.missingAttachments > 0 {
                        result.attachmentFailures.append(.init(itemName: item.name, fileName: "Source export",
                            reason: "\(entry.origin.missingAttachments) file(s) unavailable in the export."))
                    }
                    let archives = switch action {
                    case .create: entry.origin.isArchived
                    case .replace(let id): entry.origin.isArchived || (replaced ?? replacedItems[id])?.isArchived == true
                    case .update, .overwrite, .addPasskeys: false
                    }
                    if result.pendingLinks[item.id] != nil || (files && !entry.origin.attachments.isEmpty)
                        || (icon && entry.origin.icon != nil) || archives {
                        let task = CredentialImportEntry.Continuation(itemID: item.id,
                            revision: item.revisionDate, existingFiles: Set(item.attachments.map(\.id)),
                            body: CredentialImportIdentity.signature(name: item.name, content: item.content),
                            organizationID: item.organizationId, collections: Set(item.collectionIds), reprompt: item.reprompt,
                            files: files && !entry.origin.attachments.isEmpty,
                            icon: icon && entry.origin.icon != nil, archive: archives, sourceKey: isCopy ? entry.origin.sourceKey : nil)
                        if result.pendingLinks[item.id] != nil { linkEntries[item.id] = (entry.id, task) }
                        try await finishSaved(entry, item: item, task: task, options: options, generation: generation)
                    }
                }
                if let targetID = activeReplaceTarget {
                    let isWhole = result.unfinished[entry.id] == nil && result.attachmentFailures.count == problems.files && result.notArchived == problems.archive
                        && Self.holdsPasskeys(item, of: replacementDraftUsed ?? entry.draft)
                    if let replaced {
                        result.replacedKept.append(replaced.name)
                        var removal = PendingRemoval(old: replaced, primarySuccessorID: item.id, isWhole: isWhole, entryIDs: [entry.id])
                        if pendingLinks.last?.itemID == item.id {
                            removal.waitingForLinks.insert(item.id)
                            entryRemovalTarget[item.id] = replaced.id
                        }
                        pendingRemovals[replaced.id] = removal
                    } else if pendingRemovals[targetID] != nil {
                        let wasWhole = pendingRemovals[targetID]?.isWhole == true
                        pendingRemovals[targetID]?.isWhole = wasWhole && isWhole
                        pendingRemovals[targetID]?.entryIDs.append(entry.id)
                        if pendingLinks.last?.itemID == item.id {
                            pendingRemovals[targetID]?.waitingForLinks.insert(item.id)
                            entryRemovalTarget[item.id] = targetID
                        }
                    } else {
                        progress(.finished(entryID: entry.id, problemCount == problems ? .done : .doneWithProblems))
                    }
                    continue
                }
                progress(.finished(entryID: entry.id, problemCount == problems ? .done : .doneWithProblems))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A lock or loss of write access is not this item's fault: stop the run.
                try await checkSession(generation)
                if let targetID = activeReplaceTarget {
                    pendingRemovals[targetID]?.isWhole = false
                }
                // Written before the error: it is imported, whatever step after it failed.
                if isWritten(entry.id) {
                    if let targetID = activeReplaceTarget, pendingRemovals[targetID]?.entryIDs.contains(entry.id) != true {
                        pendingRemovals[targetID]?.entryIDs.append(entry.id)
                    } else if activeReplaceTarget == nil {
                        progress(.finished(entryID: entry.id, .doneWithProblems))
                    }
                } else {
                    if case VaultError.revisionConflict = error {
                        if let task = entry.continuation {
                            result.pendingLinks[task.itemID] = nil
                            pendingLinks.removeAll { $0.itemID == task.itemID }
                        }
                        result.changedDuringReview.append(entry.id)
                        progress(.finished(entryID: entry.id, .needsReview))
                        continue
                    }
                    result.failed.append(entry.id)
                    let connection = ImportConnection.failure(error)
                    if connection == .unknown { result.uncertain.insert(entry.id) }
                    progress(.finished(entryID: entry.id, connection == .unknown ? .needsReview : .failed))
                    if connection != nil {
                        result.networkPaused = true
                        break
                    }
                }
            }
        }
        if result.networkPaused {
            // Keep links queued rather than writing against a partially refreshed vault.
            pendingLinks.removeAll()
        }
        if !pendingLinks.isEmpty { progress(.linking) }
        do {
            for (itemID, origin) in pendingLinks {
                if result.networkPaused { break }
                try await checkSession(generation)
                let isLinked = try await link(itemID, origin: origin, configuration: options.fieldConfiguration,
                                              generation: generation, expectedRevision: options.pendingRevisions[itemID])
                if isLinked { result.pendingLinks[itemID] = nil }
                guard let oldID = entryRemovalTarget[itemID], pendingRemovals[oldID] != nil else { continue }
                pendingRemovals[oldID]?.waitingForLinks.remove(itemID)
                if !isLinked { pendingRemovals[oldID]?.isWhole = false }
            }
            if result.networkPaused {
                for (itemID, saved) in linkEntries where result.pendingLinks[itemID] != nil {
                    if result.unfinished[saved.id] == nil {
                        result.unfinished[saved.id] = saved.task
                    }
                }
            }
            for (oldID, removal) in pendingRemovals.sorted(by: { $0.key < $1.key }) {
                try await checkSession(generation)
                let canRemove = !result.networkPaused && !result.wasStopped && removal.isWhole && remainingReplacements[oldID, default: 0] == 0 && removal.waitingForLinks.isEmpty
                let kept = problemCount.kept
                try await remove(removal.old, successorID: removal.primarySuccessorID, isWhole: canRemove,
                                 configuration: options.fieldConfiguration, generation: generation)
                let outcome: CredentialImportOutcome = canRemove && problemCount.kept < kept ? .done : .doneWithProblems
                for entryID in removal.entryIDs { progress(.finished(entryID: entryID, outcome)) }
            }
            pendingRemovals.removeAll()
        } catch {
            // Imported, but the items they replace are still there.
            for removal in pendingRemovals.values {
                for entryID in removal.entryIDs { progress(.finished(entryID: entryID, .doneWithProblems)) }
            }
            throw error
        }
        result.itemIDs = result.itemIDs.mapValues(current)
    }

    // MARK: - Replacing

    private struct Problems: Equatable { var files = 0, passkeys = 0, archive = 0, kept = 0 }
    private var problemCount: Problems {
        .init(files: result.attachmentFailures.count, passkeys: result.passkeysNotAdded, archive: result.notArchived,
              kept: result.replacedKept.count + result.replacedInTrash.count)
    }

    /// The item at the revision the review judged, or changed since only by this run's own links.
    private func isAsReviewed(_ existing: VaultItem, entry: CredentialImportEntry, action: CredentialImportAction) -> Bool {
        guard !existing.isDeleted, let reviewed = Self.reviewedRevision(entry, action: action) else { return false }
        if existing.revisionDate == reviewed { return true }
        guard let own = relinked[existing.id] else { return false }
        return own.before == reviewed && own.after == existing.revisionDate
    }

    private static func hasSameValues(_ item: VaultItem, _ other: VaultItem) -> Bool {
        CredentialImportIdentity.signature(name: item.name, content: item.content)
            == CredentialImportIdentity.signature(name: other.name, content: other.content)
            && Set(item.attachments.map(\.id)) == Set(other.attachments.map(\.id))
    }

    /// The source no longer signs in with another item, and the user takes that over.
    nonisolated static func unlinksSignIn(_ entry: CredentialImportEntry, existing: VaultItem, keys: Set<CredentialImportField.Key>,
                                          configuration: FieldIntegrationSettings) -> Bool {
        keys.contains(.links) && entry.origin.signInSourceID == nil && existing.itemMetadata(configuration: configuration).signInItemID != nil
    }

    /// The ID an item has now, after replacements.
    private func current(_ id: String) -> String { successors[id] ?? id }

    private static func holdsPasskeys(_ item: VaultItem, of draft: DraftVaultItem) -> Bool {
        guard case .login(let wanted) = draft.content else { return true }
        guard case .login(let stored) = item.content else { return wanted.passkeys.isEmpty }
        let saved = Set(stored.passkeys.compactMap(PasskeyIdentity.init))
        return wanted.passkeys.allSatisfy { PasskeyIdentity($0).map(saved.contains) == true }
    }

    /// Deletes a replaced item for good. The order keeps every value in the vault at all times: the
    /// new item is complete, then links move to it, and only then the old item goes. Any doubt (a
    /// file that did not arrive, a link that could not move, an edit made meanwhile) keeps it.
    /// The caller lists the item in `replacedKept` first, so a lock at any point leaves that true.
    private func remove(_ old: VaultItem, successorID: String, isWhole: Bool, configuration: FieldIntegrationSettings,
                        generation: UInt64) async throws {
        guard isWhole else { return }
        var isInTrash = false
        var moved: [(original: VaultItem, revision: Date)] = []
        do {
            let latest = try await vault.itemDetail(id: old.id)
            let own = relinked[old.id]
            guard !latest.isDeleted, latest.canBeReplacedByImport,
                  latest.revisionDate == old.revisionDate || own.map({ $0.before == old.revisionDate && $0.after == latest.revisionDate }) == true
            else { return }
            try await moveLinks(from: old.id, to: successorID, configuration: configuration,
                                generation: generation, moved: &moved)
            try await checkSession(generation)
            // The repository deletes for good only from the Trash.
            try await vault.deleteItem(id: old.id, expectedRevision: latest.revisionDate)
            isInTrash = true
            successors[old.id] = successorID
            if let index = result.replacedKept.lastIndex(of: old.name) { result.replacedKept.remove(at: index) }
            result.replacedInTrash.append(old.name)
            try await checkSession(generation)
            // Moving it to the Trash read the server's copy back: values another device saved in the
            // meantime are not in the review, so the item then stays in the Trash.
            let trashed = try await vault.itemDetail(id: old.id)
            guard Self.hasSameValues(trashed, latest) else { return }
            try await vault.permanentDeleteItem(id: old.id, expectedRevision: trashed.revisionDate)
            result.replacedInTrash.removeLast()
        } catch {
            // A failed delete may still have reached the server. Revert confirmed
            // writes only while their original target exists and nobody edited them.
            if !isInTrash, !moved.isEmpty {
                await restoreLinks(moved, target: old.id, generation: generation)
            }
            if error is CancellationError { throw CancellationError() }
            // Reported by name; the imported item stands either way.
            if !isInTrash { try await checkSession(generation) }
            else if await vault.sessionGeneration != generation { throw VaultError.vaultLocked }
        }
    }

    private func restoreLinks(_ moved: [(original: VaultItem, revision: Date)], target: String,
                              generation: UInt64) async {
        referrers = nil
        guard await vault.sessionGeneration == generation,
              let original = try? await vault.itemDetail(id: target), !original.isDeleted else {
            result.linksFailed += moved.count
            return
        }
        for (before, revision) in moved.reversed() {
            do {
                try await checkSession(generation)
                let current = try await vault.itemDetail(id: before.id)
                guard !current.isDeleted, current.revisionDate == revision else {
                    result.linksFailed += 1
                    continue
                }
                var draft = DraftVaultItem(current)
                draft.metadataFields = DraftVaultItem(before).metadataFields
                let restored = try await vault.update(draft)
                relinked[before.id] = (relinked[before.id]?.before ?? before.revisionDate, restored.revisionDate)
                setMark(before.id, revision: restored.revisionDate)
            } catch { result.linksFailed += 1 }
        }
    }

    /// Points "Sign in with" and related-item links at the successor.
    private func moveLinks(from old: String, to new: String, configuration: FieldIntegrationSettings, generation: UInt64,
                           moved: inout [(original: VaultItem, revision: Date)]) async throws {
        if referrers == nil {
            var found: [String: Set<String>] = [:]
            for item in try await vault.itemsIncludingArchived() where !item.isDeleted {
                let metadata = item.itemMetadata(configuration: configuration)
                for target in metadata.relatedIDs + [metadata.signInItemID].compactMap({ $0 }) where target != item.id {
                    found[target, default: []].insert(item.id)
                }
            }
            referrers = found
        }
        for id in (referrers?[old] ?? []).map(current).sorted() where id != old && id != new {
            try await checkSession(generation)
            let item: VaultItem
            do { item = try await vault.itemDetail(id: id) } catch VaultError.itemNotFound { continue }
            guard !item.isDeleted else { continue }
            let metadata = item.itemMetadata(configuration: configuration)
            var draft = DraftVaultItem(item)
            var fields = draft.metadataFields
            if metadata.signInItemID == old {
                ItemMetadata.set(configuration.signIn.fieldName, value: "item:" + new, in: &fields, configuration: configuration)
            }
            if metadata.relatedIDs.contains(old) {
                var seen = Set<String>()
                let related = metadata.relatedIDs.map { $0 == old ? new : $0 }.filter { seen.insert($0).inserted }
                ItemMetadata.set(configuration.related.fieldName, value: related.joined(separator: ","), in: &fields, configuration: configuration)
            }
            guard fields != draft.metadataFields else { continue }
            draft.metadataFields = fields
            let updated = try await vault.update(draft)
            moved.append((item, updated.revisionDate))
            referrers?[new, default: []].insert(id)
            let before = relinked[id].flatMap { $0.after == item.revisionDate ? $0.before : nil } ?? item.revisionDate
            relinked[id] = (before, updated.revisionDate)
            setMark(id, revision: updated.revisionDate)
        }
    }

    // MARK: - After the item

    /// Stage the retry before suspending. A later run reads the server copy and
    /// verifies the bytes, icon and archive state before repeating any work.
    private func finishSaved(_ entry: CredentialImportEntry, item: VaultItem, task: CredentialImportEntry.Continuation,
                             options: CredentialImportOptions, generation: UInt64) async throws {
        guard task.files || task.icon || task.archive else { return }
        result.unfinished[entry.id] = task
        if task.files { try await upload(entry.origin.attachments, to: item, generation: generation) }
        if result.networkPaused { return }
        if task.icon, let picture = entry.origin.icon {
            try await setIcon(picture, on: item, configuration: options.fieldConfiguration, generation: generation)
        }
        if result.networkPaused { return }
        if task.archive && !item.isArchived { try await archive(item.id, generation: generation) }
        if !result.networkPaused { result.unfinished[entry.id] = nil }
    }

    private func shouldResumeTransfer(_ error: Error) -> Bool {
        if let transfer = error as? AttachmentTransferError {
            return transfer == .uploadFailedRolledBack || transfer == .uploadFailedNeedsCleanup
        }
        return ImportConnection.failure(error) != nil
    }

    /// Uploads the files the item does not have yet (an update may repeat an earlier import).
    /// A failed upload is reported and never undoes the item. The history mark is renewed after
    /// every attempt, not at the end: a lock between two files must not leave an old revision,
    /// and a failed upload changes the revision too (it is registered, then removed).
    private func upload(_ files: [CredentialImportAttachment], to item: VaultItem, generation: UInt64) async throws {
        var candidates = item.attachments.filter { !$0.isUploadIncomplete }
        for file in files {
            func failed(_ reason: String) {
                result.attachmentFailures.append(.init(itemName: item.name, fileName: file.fileName, reason: reason))
            }
            if let attachmentRefusal { failed(attachmentRefusal); continue }
            guard let uploader else { failed("Attachments are not available here."); continue }
            try await checkSession(generation)
            do {
                // Off the main actor: inflating a large file takes a moment.
                var data = try await Task.detached(priority: .userInitiated) { try file.load() }.value
                defer { data.wipe() }
                try await checkSession(generation)
                if downloader == nil, candidates.contains(where: file.isCandidate) {
                    failed("A matching file could not be verified. Review it before uploading again.")
                    continue
                }
                if let downloader {
                    var matched: Int?
                    for (index, candidate) in candidates.enumerated()
                        where file.isCandidate(candidate) {
                        var stored = try await downloader.execute(cipherId: item.id, attachment: candidate)
                        defer { stored.wipe() }
                        try await checkSession(generation)
                        if stored == data { matched = index; break }
                    }
                    if let matched { candidates.remove(at: matched); continue }
                }
                _ = try await uploader.execute(cipherId: item.id, fileName: file.fileName, data: data)
                result.attachmentsAdded += 1
                try await refreshMark(item.id, generation: generation)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await checkSession(generation)
                let reason = (error as? LocalizedError)?.errorDescription ?? "The file could not be read or uploaded."
                if case AttachmentError.premiumRequired = error { attachmentRefusal = reason }
                failed(reason)
                if shouldResumeTransfer(error) { result.networkPaused = true; return }
                try await refreshMark(item.id, generation: generation)
            }
        }
    }

    /// Stores the picture as VaultPass stores an icon chosen by hand: an attachment that the item's
    /// icon field names. A failure is reported and leaves the item with its automatic icon.
    private func setIcon(_ picture: CredentialImportAttachment, on item: VaultItem, configuration: FieldIntegrationSettings,
                         generation: UInt64) async throws {
        func failed(_ reason: String) {
            result.attachmentFailures.append(.init(itemName: item.name, fileName: "Custom icon", reason: reason))
        }
        if let attachmentRefusal { failed(attachmentRefusal); return }
        guard let uploader, let processIcon else { failed("Icons are not available here."); return }
        try await checkSession(generation)
        var unused: Attachment?
        do {
            // An icon set since the review wins, as every edit does in this run.
            guard !CredentialImportMerge.hasIcon(try await vault.itemDetail(id: item.id), configuration: configuration) else { return }
            let source = try await Task.detached(priority: .userInitiated) { try picture.load() }.value
            let image = try await processIcon(source)
            try await checkSession(generation)
            let stored = try await uploader.execute(cipherId: item.id, fileName: "vaultpass-icon.png", data: image)
            unused = stored
            var draft = DraftVaultItem(try await vault.itemDetail(id: item.id))
            guard !CredentialImportMerge.hasIcon(VaultItem(draft), configuration: configuration) else {
                await discard(stored, of: item, generation: generation)
                try await refreshMark(item.id, generation: generation)
                return
            }
            ItemMetadata.set(configuration.icon.fieldName, value: ItemMetadata.attachmentIconPrefix + stored.id,
                             in: &draft.metadataFields, configuration: configuration)
            // A failed save may still have reached the server (a lost answer, a failed collection
            // step), and then the item names this picture. From here on it is never removed.
            unused = nil
            setMark(item.id, revision: try await vault.update(draft).revisionDate)
        } catch is CancellationError {
            if let unused { await discard(unused, of: item, generation: generation) }
            throw CancellationError()
        } catch {
            if let unused { await discard(unused, of: item, generation: generation) }
            try await checkSession(generation)
            let reason = (error as? LocalizedError)?.errorDescription ?? "The picture could not be read or uploaded."
            if case AttachmentError.premiumRequired = error { attachmentRefusal = reason }
            failed(reason)
            if shouldResumeTransfer(error) { result.networkPaused = true; return }
            try await refreshMark(item.id, generation: generation)
        }
    }

    /// Runs in a task of its own so that cancelling the import does not cancel the cleanup.
    private func discard(_ attachment: Attachment, of item: VaultItem, generation: UInt64) async {
        guard let discardIcon, await vault.sessionGeneration == generation else { return }
        let removed = await Task { () -> Bool in
            do { try await discardIcon(item.id, attachment.id); return true } catch { return false }
        }.value
        if !removed {
            result.attachmentFailures.append(.init(itemName: item.name, fileName: attachment.fileName,
                                                   reason: "This unused picture could not be removed. Delete it from the item's attachments."))
        }
    }

    private func archive(_ itemID: String, generation: UInt64) async throws {
        do {
            guard await vault.isArchiveSupported() else { result.notArchived += 1; return }
            try await vault.setArchived(true, id: itemID)
            try await refreshMark(itemID, generation: generation)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try await checkSession(generation)
            if ImportConnection.failure(error) != nil { result.networkPaused = true }
            result.notArchived += 1
        }
    }

    /// Writes the item's links with the VaultPass IDs of the items they point to.
    /// - Returns: false when a link between two items of the vault could not be saved.
    private func link(_ itemID: String, origin: CredentialImportOrigin, configuration: FieldIntegrationSettings,
                      generation: UInt64, expectedRevision: Date?) async throws -> Bool {
        let signIn = origin.signInSourceID.flatMap { result.itemIDs[$0] }.map(current).flatMap { $0 == itemID ? nil : $0 }
        let related = origin.relatedSourceIDs.compactMap { result.itemIDs[$0] }.map(current).filter { $0 != itemID }
        let wanted = (origin.signInSourceID == nil ? 0 : 1) + origin.relatedSourceIDs.count
        let found = (signIn == nil ? 0 : 1) + related.count
        result.linksNotMade += wanted - found
        guard found > 0 else { return wanted == 0 }
        do {
            let stored = try await vault.itemDetail(id: itemID)
            guard !stored.isDeleted, expectedRevision == nil || stored.revisionDate == expectedRevision else {
                result.linksFailed += found
                return false
            }
            var draft = DraftVaultItem(stored)
            var fields = draft.metadataFields
            if let signIn {
                ItemMetadata.set(configuration.signIn.fieldName, value: "item:" + signIn, in: &fields, configuration: configuration)
            }
            if !related.isEmpty {
                let current = draft.itemMetadata(configuration: configuration).relatedIDs
                let all = current + related.filter { !current.contains($0) }
                ItemMetadata.set(configuration.related.fieldName, value: all.joined(separator: ","), in: &fields,
                                 configuration: configuration)
            }
            if fields != draft.metadataFields {
                draft.metadataFields = fields
                let updated = try await vault.update(draft)
                setMark(itemID, revision: updated.revisionDate)
                // A target may still be replaced; its removal then has to move this link too.
                if referrers != nil {
                    for target in related + [signIn].compactMap({ $0 }) { referrers?[target, default: []].insert(itemID) }
                }
            }
            result.linked += 1
            return found == wanted
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try await checkSession(generation)
            if ImportConnection.failure(error) != nil { result.networkPaused = true }
            result.linksFailed += found
            return false
        }
    }

    /// Uploads and archiving change the item's revision. The history must hold the newest one,
    /// or the next import would take our own change for an edit by the user.
    private func refreshMark(_ itemID: String, generation: UInt64) async throws {
        do { setMark(itemID, revision: try await vault.itemDetail(id: itemID).revisionDate) }
        catch is CancellationError { throw CancellationError() }
        // The item itself is written and recorded; at worst the next import asks about it.
        catch { try await checkSession(generation) }
    }

    /// Only the last entry of each list can be the one being worked on.
    private func isWritten(_ entryID: String) -> Bool {
        [result.created, result.updated, result.overwritten, result.replaced, result.passkeysAdded, result.resumed].contains { $0.last == entryID }
    }

    private func setMark(_ itemID: String, revision: Date) {
        guard let index = result.marks.lastIndex(where: { $0.itemID == itemID }) else { return }
        result.marks[index] = .init(itemID: itemID, revision: revision, sourceKey: result.marks[index].sourceKey)
    }

    // Only retry a create when transport failed before a connection existed.
    // A timeout or a lost reply may follow a committed POST.
    private func createWithRetry(_ draft: DraftVaultItem, generation: UInt64,
                                 shouldStop: () -> Bool) async throws -> VaultItem {
        for delay in [250, 750] {
            try await checkSession(generation)
            do { return try await create.execute(draft: draft) }
            catch {
                guard ImportConnection.failure(error) == .notSent, !shouldStop() else { throw error }
                try await Task.sleep(for: .milliseconds(delay))
                guard !shouldStop() else { throw error }
            }
        }
        try await checkSession(generation)
        return try await create.execute(draft: draft)
    }

    private func checkSession(_ generation: UInt64) async throws {
        try Task.checkCancellation()
        guard generation == (await vault.sessionGeneration) else { throw VaultError.vaultLocked }
        guard !(await vault.isReadOnly()) else { throw VaultAccessError.readOnly }
    }

    private func prepared(_ entry: CredentialImportEntry, options: CredentialImportOptions) async throws -> DraftVaultItem {
        var folderID = options.folderID
        if let name = Self.sourceFolder(entry, options: options) { folderID = try await folder(named: name) }
        return Self.arranged(entry, draft: entry.draft, options: options, replacing: nil, folderID: folderID)
    }

    /// The folder named by the source, when the user chose to use it.
    nonisolated static func sourceFolder(_ entry: CredentialImportEntry, options: CredentialImportOptions) -> String? {
        if options.tagsAsFolder, let tag = entry.origin.tags.first { return tag }
        return options.recreateSourceFolders ? entry.origin.folderPath : nil
    }

    /// The new item as it is saved. The preview shows the result of this same function.
    ///
    /// A replacement takes the existing item's place: its folder, its favorite mark, and its
    /// master-password re-prompt, so that protection chosen in VaultPass never gets lost.
    nonisolated static func arranged(_ entry: CredentialImportEntry, draft received: DraftVaultItem, options: CredentialImportOptions,
                                     replacing existing: VaultItem?, folderID: String?) -> DraftVaultItem {
        var draft = received
        draft.organizationId = existing == nil ? options.organizationID : nil
        draft.collectionIds = draft.organizationId == nil ? [] : options.collectionIDs
        draft.folderId = folderID
        if let existing {
            draft.isFavorite = draft.isFavorite || existing.isFavorite
            draft.reprompt = max(draft.reprompt, existing.reprompt)
        }
        if existing != nil || !options.tagsAsFolder, !entry.origin.tags.isEmpty {
            let currentFields = draft.metadataFields.map(\.customField)
            let merged = ItemTags.setting(ItemTags.tags(in: currentFields) + entry.origin.tags, in: currentFields)
            draft.metadataFields = DraftCustomField.rebuilding(merged, preserving: draft.metadataFields)
        }
        return draft
    }

    /// Bitwarden nests folders by "/" in the name, so a path needs only one folder.
    private func folder(named raw: String) async throws -> String {
        let name = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(256))
        if let id = folderIDs[name.lowercased()] { return id }
        let folder = try await vault.createFolder(name: name)
        folderIDs[name.lowercased()] = folder.id
        createdFolders.append(folder)
        result.foldersCreated += 1
        return folder.id
    }

    private static func reviewedRevision(_ entry: CredentialImportEntry, action: CredentialImportAction) -> Date? {
        switch action {
        case .overwrite(let itemID): return entry.overwriteTargets.first { $0.itemID == itemID }?.reviewedRevision
        case .replace(let itemID):
            return entry.overwriteTargets.first { $0.itemID == itemID }?.reviewedRevision
                ?? (entry.prior?.itemID == itemID ? entry.prior?.reviewedRevision : nil)
        case .create, .update, .addPasskeys: return entry.prior?.reviewedRevision
        }
    }

    nonisolated static func kind(_ content: ItemContent) -> ItemType {
        switch content {
        case .login: .login
        case .card: .card
        case .identity: .identity
        case .secureNote: .secureNote
        case .sshKey: .sshKey
        }
    }
}

nonisolated extension VaultItem {
    /// Whether an import may delete this item in favor of the received one. Never a shared item:
    /// others use it, and the new copy could not reach collections this user does not see. Never one
    /// with values that did not decrypt: nobody could tell what is lost.
    var canBeReplacedByImport: Bool { organizationId == nil && !isDeleted && !hasUnreadableFields }
}
