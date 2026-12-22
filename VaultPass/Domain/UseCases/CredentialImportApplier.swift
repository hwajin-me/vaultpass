import Foundation

/// What to do with one reviewed entry.
nonisolated enum CredentialImportAction: Hashable, Sendable {
    /// A new item.
    case create
    /// Overwrite the item this source item went into last time (same source, same item ID).
    case update(itemID: String)
    /// Write chosen fields into an existing item that looks like the same one (`overwriteTargets`).
    case overwrite(itemID: String)
    /// Add the received passkeys to an existing login, after the user confirmed it.
    case addPasskeys(itemID: String)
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
    /// Links whose other item is not in the vault (not selected, or in the source's trash).
    var linksNotMade = 0
    /// Archived source items left unarchived, because the server has no Archive or refused.
    var notArchived = 0
    /// VaultPass IDs by source item ID, for links made by a later run of the same import.
    var itemIDs: [String: String] = [:]
    var marks: [CredentialTransferRecord.Mark] = []

    nonisolated struct AttachmentFailure: Equatable, Sendable {
        let itemName: String
        let fileName: String
        let reason: String
    }
    var appliedEntryIDs: Set<String> { Set(created + updated + overwritten + passkeysAdded) }
    var appliedCount: Int { created.count + updated.count + overwritten.count + passkeysAdded.count }

    var summary: String {
        var parts = ["Imported \(created.count) new"]
        if !updated.isEmpty { parts.append("updated \(updated.count) received before") }
        if !overwritten.isEmpty { parts.append("overwrote \(overwritten.count) existing") }
        if !passkeysAdded.isEmpty { parts.append("added passkeys to \(passkeysAdded.count) existing") }
        if foldersCreated > 0 { parts.append("created \(foldersCreated) folders") }
        if attachmentsAdded > 0 { parts.append("added \(attachmentsAdded) attached files") }
        if linked > 0 { parts.append("linked \(linked) items") }
        var text = parts.joined(separator: ", ") + "."
        if !attachmentFailures.isEmpty { text += " \(attachmentFailures.count) attached files could not be added; they are listed below." }
        if linksNotMade > 0 { text += " \(linksNotMade) links point to items that were not imported." }
        if notArchived > 0 { text += " \(notArchived) archived items are in the main list, because they could not be archived on this server." }
        if passkeysNotAdded > 0 { text += " \(passkeysNotAdded) passkeys of updated items could not be added." }
        if !changedDuringReview.isEmpty {
            text += " \(changedDuringReview.count) items changed in VaultPass after the review and were not overwritten; review them again."
        }
        if !failed.isEmpty { text += " \(failed.count) failed; failed items remain selected for retry." }
        return text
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

    init(vault: any VaultRepository, create: any CreateVaultItemUseCase,
         merger: (any CredentialImportPasskeyMerging)?, uploader: (any UploadAttachmentUseCase)? = nil,
         processIcon: (@Sendable (Data) async throws -> Data)? = nil,
         discardIcon: ((String, String) async throws -> Void)? = nil,
         folders: [Folder]) {
        self.vault = vault
        self.create = create
        self.merger = merger
        self.uploader = uploader
        self.processIcon = processIcon
        self.discardIcon = discardIcon
        for folder in folders where folderIDs[folder.name.lowercased()] == nil {
            folderIDs[folder.name.lowercased()] = folder.id
        }
    }

    func apply(_ work: [(entry: CredentialImportEntry, action: CredentialImportAction)],
               options: CredentialImportOptions, generation: UInt64,
               progress: (Int) -> Void) async throws {
        // Checked once up front: with "Remove individual vault" in force an import into the
        // personal vault would fail item by item; refuse it before anything is written.
        if work.contains(where: { $0.action == .create }),
           let refusal = PolicyEvaluator.creationRefusal(organizationId: options.organizationID,
                                                         policies: try await vault.effectivePolicies()) {
            throw VaultError.policyForbids(refusal)
        }
        result.itemIDs = options.knownItems
        var pendingLinks: [(itemID: String, origin: CredentialImportOrigin)] = []
        for (entry, action) in work {
            try await checkSession(generation)
            do {
                var item: VaultItem
                // What the user left out of an overwrite.
                var links = true, files = true, icon = true, isCopy = true
                var isRecorded = false
                switch action {
                case .create:
                    item = try await create.execute(draft: try await prepared(entry, options: options))
                    result.created.append(entry.id)
                case .update(let itemID), .overwrite(let itemID):
                    let existing = try await vault.itemDetail(id: itemID)
                    // The review judged the item at one revision; anything newer is an edit made
                    // since, which this import must not overwrite.
                    guard let reviewed = Self.reviewedRevision(entry, action: action), existing.revisionDate == reviewed,
                          !existing.isDeleted else {
                        result.changedDuringReview.append(entry.id)
                        progress(result.appliedCount)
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
                    if case .update = action {
                        draft.isFavorite = draft.isFavorite || entry.draft.isFavorite
                        links = choice.keys.contains(.links) || !differences.contains { $0.key == .links }
                    } else {
                        links = choice.keys.contains(.links)
                    }
                    if links, entry.origin.signInSourceID == nil, existing.itemMetadata(configuration: options.fieldConfiguration).signInItemID != nil,
                       choice.keys.contains(.links) {
                        // The source no longer signs in with another item.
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
                        pendingLinks.append((item.id, entry.origin))
                    }
                    if files { try await upload(entry.origin.attachments, to: item, generation: generation) }
                    if icon, let picture = entry.origin.icon {
                        try await setIcon(picture, on: item, configuration: options.fieldConfiguration, generation: generation)
                    }
                    if action == .create, entry.origin.isArchived { try await archive(item.id, generation: generation) }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A lock or loss of write access is not this item's fault: stop the run.
                try await checkSession(generation)
                result.failed.append(entry.id)
            }
            progress(result.appliedCount)
        }
        for (itemID, origin) in pendingLinks {
            try await checkSession(generation)
            try await link(itemID, origin: origin, configuration: options.fieldConfiguration, generation: generation)
        }
    }

    // MARK: - After the item

    /// Uploads the files the item does not have yet (an update may repeat an earlier import).
    /// A failed upload is reported and never undoes the item. The history mark is renewed after
    /// every attempt, not at the end: a lock between two files must not leave an old revision,
    /// and a failed upload changes the revision too (it is registered, then removed).
    private func upload(_ files: [CredentialImportAttachment], to item: VaultItem, generation: UInt64) async throws {
        for file in CredentialImportAttachment.missing(files, from: item.attachments) {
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
            result.notArchived += 1
        }
    }

    /// Writes the item's links with the VaultPass IDs of the items they point to.
    private func link(_ itemID: String, origin: CredentialImportOrigin, configuration: FieldIntegrationSettings,
                      generation: UInt64) async throws {
        let signIn = origin.signInSourceID.flatMap { result.itemIDs[$0] }.flatMap { $0 == itemID ? nil : $0 }
        let related = origin.relatedSourceIDs.compactMap { result.itemIDs[$0] }.filter { $0 != itemID }
        let wanted = (origin.signInSourceID == nil ? 0 : 1) + origin.relatedSourceIDs.count
        let found = (signIn == nil ? 0 : 1) + related.count
        result.linksNotMade += wanted - found
        guard found > 0 else { return }
        do {
            var draft = DraftVaultItem(try await vault.itemDetail(id: itemID))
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
            }
            result.linked += 1
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try await checkSession(generation)
            result.linksNotMade += found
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

    private func setMark(_ itemID: String, revision: Date) {
        guard let index = result.marks.lastIndex(where: { $0.itemID == itemID }) else { return }
        result.marks[index] = .init(itemID: itemID, revision: revision, sourceKey: result.marks[index].sourceKey)
    }

    private func checkSession(_ generation: UInt64) async throws {
        try Task.checkCancellation()
        guard generation == (await vault.sessionGeneration) else { throw VaultError.vaultLocked }
        guard !(await vault.isReadOnly()) else { throw VaultAccessError.readOnly }
    }

    private func prepared(_ entry: CredentialImportEntry, options: CredentialImportOptions) async throws -> DraftVaultItem {
        var draft = entry.draft
        draft.organizationId = options.organizationID
        draft.collectionIds = options.organizationID == nil ? [] : options.collectionIDs
        draft.folderId = options.folderID
        if options.tagsAsFolder, let tag = entry.origin.tags.first {
            draft.folderId = try await folder(named: tag)
        } else if options.recreateSourceFolders, let path = entry.origin.folderPath {
            draft.folderId = try await folder(named: path)
        }
        if !options.tagsAsFolder, !entry.origin.tags.isEmpty {
            let tags = DraftCustomField(CustomField(name: "Tags", value: entry.origin.tags.joined(separator: ", "),
                                                    type: .text, linkedId: nil))
            switch draft.content {
            case .login(var content): content.customFields.append(tags); draft.content = .login(content)
            case .card(var content): content.customFields.append(tags); draft.content = .card(content)
            case .identity(var content): content.customFields.append(tags); draft.content = .identity(content)
            case .secureNote(var content): content.customFields.append(tags); draft.content = .secureNote(content)
            case .sshKey(var content): content.customFields.append(tags); draft.content = .sshKey(content)
            }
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
        if case .overwrite(let itemID) = action { return entry.overwriteTargets.first { $0.itemID == itemID }?.reviewedRevision }
        return entry.prior?.reviewedRevision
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
