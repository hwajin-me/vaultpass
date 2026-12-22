import SwiftUI

/// Services of the App layer that the item detail view needs to show an item before it is saved.
struct CredentialImportPreviewServices {
    let faviconLoader: FaviconLoader
    let loadMetadataIcon: (URL) async -> Data?
    let makeEditViewModel: (VaultItem) -> ItemEditViewModel
    let makeCodesViewModel: () -> TOTPCodesViewModel
    let copy: (String) -> Void
}

/// A received item as it will look in the vault, with the context its detail view needs.
struct CredentialImportPreviewedItem {
    struct Links {
        var signIn: VaultItem?
        var related: [VaultItem] = []
    }

    let item: VaultItem
    /// Items the preview links to; they may not be in the vault yet.
    let linked: [VaultItem]
    /// A folder the import will create.
    let newFolder: Folder?

    /// - Parameters:
    ///   - base: the existing item the draft was made from; nil for a new item.
    ///   - files: received files that will be added.
    ///   - passkeysFrom: the received draft whose passkeys will be added.
    init(draft: DraftVaultItem, base: VaultItem?, files: [CredentialImportAttachment], passkeysFrom source: DraftVaultItem? = nil,
         links: Links, newFolder: Folder? = nil, isArchived: Bool = false, isConcealed: Bool = false, configuration: FieldIntegrationSettings) {
        var draft = draft
        var fields = draft.metadataFields
        if let target = links.signIn {
            ItemMetadata.set(configuration.signIn.fieldName, value: "item:" + target.id, in: &fields, configuration: configuration)
        }
        if !links.related.isEmpty {
            let current = draft.itemMetadata(configuration: configuration).relatedIDs
            let all = current + links.related.map(\.id).filter { !current.contains($0) }
            ItemMetadata.set(configuration.related.fieldName, value: all.joined(separator: ","), in: &fields, configuration: configuration)
        }
        if fields != draft.metadataFields { draft.metadataFields = fields }
        let plain = VaultItem(draft)
        var content = plain.content
        if case .login(let login) = content, let source, case .login(let received) = source.content {
            var joined = LoginContent(username: login.username, password: login.password, uris: login.uris, totp: login.totp,
                                      notes: login.notes, customFields: login.customFields, passkeys: login.passkeys + received.passkeys)
            joined.passwordHistory = login.passwordHistory
            joined.updateContext = login.updateContext
            content = .login(joined)
        }
        let received = files.map {
            Attachment(id: "import-preview-" + $0.id, fileName: $0.fileName, encryptedKey: "", size: $0.size,
                       sizeName: ByteCountFormatter.string(fromByteCount: Int64($0.size), countStyle: .file), url: nil, isUploadIncomplete: false)
        }
        // A draft carries no permissions: without the item's own, a password its collection hides
        // would be shown here.
        let access = isConcealed ? ItemAccess(edit: false, viewPassword: false) : base?.access ?? .unrestricted
        item = VaultItem(id: plain.id, name: plain.name, isFavorite: plain.isFavorite, isDeleted: false, creationDate: plain.creationDate,
                         revisionDate: plain.revisionDate, content: content, reprompt: plain.reprompt,
                         attachments: (base?.attachments ?? []) + received, folderId: plain.folderId, organizationId: plain.organizationId,
                         collectionIds: plain.collectionIds, access: access, archivedDate: base?.archivedDate ?? (isArchived ? Date() : nil))
        linked = [links.signIn].compactMap { $0 } + links.related
        self.newFolder = newFolder
    }
}
