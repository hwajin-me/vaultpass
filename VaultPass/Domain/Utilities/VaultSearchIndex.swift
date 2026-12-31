import Foundation

/// Full-text index over the non-secret contents of the decrypted vault.
///
/// Security goal: search must never become a way to read or confirm a secret. The index holds
/// only what the item list and detail view already show without a reveal (names, usernames,
/// websites, notes, visible custom fields, …). Passwords, hidden fields, full card numbers,
/// CVCs, identity numbers, TOTP seeds, private keys and password history are never copied
/// into it; they are matched only by `VaultConcealedSearch`, on demand and transiently.
/// Passkey details are indexed only where `canViewPassword(in:)` allows showing them, and the
/// body of a re-prompt secure note (its secret, as in the item list) is not indexed.
///
/// Lifetime: a value type owned by the vault store, rebuilt after every vault change and
/// emptied on lock and sign-out together with the decrypted items. Nothing here is logged.
///
/// Cost: `rebuild` re-folds only items whose fingerprint changed, so a single edit costs one
/// item, not the vault. A query is a memmem scan per term over one buffer per item.
nonisolated struct VaultSearchIndex: Sendable {

    typealias Needle = VaultSearchQuery.Needle

    /// A folded name with its initial-consonant projection.
    nonisolated struct Name: Sendable {
        let bytes: [UInt8]
        let initials: [UInt8]?

        init(_ text: String) {
            bytes = SearchFolding.foldedBytes(text)
            initials = SearchFolding.initialConsonantProjection(bytes)
        }

        func matches(_ needle: Needle) -> Bool {
            VaultSearchIndex.firstMatch(needle, in: bytes, initials: initials) != nil
        }
    }

    nonisolated struct Hit: Equatable, Sendable {
        let tier: Int
        let field: VaultSearchField
    }

    /// One item's searchable text: every field folded and joined in tier order (name first,
    /// then username/email/host, then the rest), so the first occurrence is the best match.
    nonisolated struct Entry: Sendable {
        let fingerprint: Int
        let name: Name
        let text: [UInt8]
        let initials: [UInt8]?
        let starts: [Int]
        let fields: [VaultSearchField]
        /// Separator-free numbers of the same fields, plus national/international phone forms.
        let digits: [UInt8]
        let digitStarts: [Int]
        let digitFields: [VaultSearchField]
        let typeKey: String
        let folderId: String?
        let organizationId: String?
        let collectionIds: [String]
        let signInTargetId: String?
        let isFavorite: Bool
        let isShared: Bool
        let hasOneTimeCode: Bool
        let hasPasskey: Bool
        let hasAttachment: Bool
        var nameOnly: Bool {
            typeKey == ItemType.sshKey.rawValue || typeKey == ItemTemplate.certificate.rawValue ||
                typeKey == ItemTemplate.apiCredential.rawValue
        }
    }

    private(set) var entries: [String: Entry] = [:]
    private var folderNames: [String: Name] = [:]
    private var collectionNames: [String: Name] = [:]
    private var organizationNames: [String: Name] = [:]
    private var collections: [OrgCollection] = []
    /// Items that some item names as its "Sign in with" target; only their names are
    /// checked per term.
    /// Items that some item names as its "Sign in with" target (ID → number of items naming
    /// it); only their names are checked per term.
    private var signInReferences: [String: Int] = [:]
    /// Revision of the field-integration settings (`FieldIntegrations.revision`) the entries were built with. Renaming or switching off a
    /// custom-field feature changes what is content, so every entry is folded again.
    private(set) var integrationsRevision: Int?
    /// The settings of the last `rebuild`, for items searched before they were indexed.
    private(set) var configuration = FieldIntegrationSettings()

    init() {}

    var count: Int { entries.count }
    func isSignInTarget(_ id: String) -> Bool { signInReferences[id] != nil }

    /// Replaces the indexed vault. Returns how many items had to be folded again; unchanged
    /// items keep their entry.
    @discardableResult
    mutating func rebuild(items: [VaultItem], folders: [Folder], collections: [OrgCollection],
                          organizations: [Organization], configuration: FieldIntegrationSettings,
                          integrationsRevision revision: Int, discardIfCancelled: Bool = false) -> Int {
        folderNames = Dictionary(folders.map { ($0.id, Name($0.name)) }, uniquingKeysWith: { first, _ in first })
        collectionNames = Dictionary(collections.map { ($0.id, Name($0.name)) }, uniquingKeysWith: { first, _ in first })
        organizationNames = Dictionary(organizations.map { ($0.id, Name($0.name)) }, uniquingKeysWith: { first, _ in first })
        self.collections = collections
        if integrationsRevision != revision { entries = [:] }
        integrationsRevision = revision
        self.configuration = configuration
        var next: [String: Entry] = [:]
        next.reserveCapacity(items.count)
        var refolded = 0
        var lastCreation: (date: Date, text: String)?
        for item in items {
            // Only disposable builds may abandon the index. Repository rebuilds always finish.
            if discardIfCancelled && next.count & 255 == 0 && Task.isCancelled { return 0 }
            let canView = item.canViewPassword(in: collections)
            let fingerprint = Self.fingerprint(item, canView: canView, configuration: configuration)
            if let existing = entries[item.id], existing.fingerprint == fingerprint {
                next[item.id] = existing
            } else {
                if lastCreation?.date != item.creationDate {
                    lastCreation = (item.creationDate, Self.dateText(item.creationDate))
                }
                next[item.id] = Self.entry(for: item, canView: canView, fingerprint: fingerprint,
                                           configuration: configuration, creationText: lastCreation?.text)
                refolded += 1
            }
        }
        entries = next
        signInReferences = [:]
        for case let target? in next.values.lazy.map(\.signInTargetId) { signInReferences[target, default: 0] += 1 }
        return refolded
    }

    /// Cold build for a standalone sample vault. Limit both CPU and temporary storage.
    static func sampleIndex(_ rows: [VaultItem], progress: @Sendable (Int) async -> Void) async -> Self {
        var result = Self()
        let config = FieldIntegrationSettings()
        result.integrationsRevision = 0
        result.configuration = config
        result.entries.reserveCapacity(rows.count)
        let system = ProcessInfo.processInfo
        let workers = system.isLowPowerModeEnabled || [.serious, .critical].contains(system.thermalState)
            ? 1 : min(4, max(1, system.activeProcessorCount / 2))
        let size = 2048
        for start in stride(from: 0, to: rows.count, by: size * workers) {
            guard !Task.isCancelled else { return Self() }
            let end = min(start + size * workers, rows.count)
            let chunks = await withTaskGroup(of: (Int, [Entry]).self) { group in
                for base in stride(from: start, to: end, by: size) {
                    group.addTask {
                        var batch: [Entry] = []
                        batch.reserveCapacity(size)
                        var created: (Date, String)?
                        for i in base..<min(base + size, end) {
                            if i.isMultiple(of: 64), Task.isCancelled { break }
                            let item = rows[i]
                            if created?.0 != item.creationDate {
                                created = (item.creationDate, dateText(item.creationDate))
                            }
                            let visible = item.canViewPassword(in: [])
                            batch.append(entry(for: item, canView: visible,
                                               fingerprint: fingerprint(item, canView: visible, configuration: config),
                                               configuration: config, creationText: created?.1))
                        }
                        return (base, batch)
                    }
                }
                var batches: [(Int, [Entry])] = []
                for await batch in group { batches.append(batch) }
                return batches.sorted { $0.0 < $1.0 }
            }
            guard !Task.isCancelled else { return Self() }
            for (base, batch) in chunks {
                for (offset, entry) in batch.enumerated() {
                    let old = result.entries.updateValue(entry, forKey: rows[base + offset].id)
                    result.moveSignInReference(from: old?.signInTargetId, to: entry.signInTargetId)
                }
            }
            await progress(end)
        }
        return result
    }

    /// Re-indexes one added or edited item (folders, collections and organizations unchanged
    /// since `rebuild`). Returns false when a full `rebuild` is needed instead, because the
    /// field-integration settings changed and every entry is stale.
    @discardableResult
    mutating func update(_ item: VaultItem, configuration: FieldIntegrationSettings, integrationsRevision revision: Int) -> Bool {
        guard integrationsRevision == revision else { return false }
        let canView = item.canViewPassword(in: collections)
        let fingerprint = Self.fingerprint(item, canView: canView, configuration: configuration)
        let previous = entries[item.id]
        guard previous?.fingerprint != fingerprint else { return true }
        let entry = Self.entry(for: item, canView: canView, fingerprint: fingerprint, configuration: configuration)
        entries[item.id] = entry
        moveSignInReference(from: previous?.signInTargetId, to: entry.signInTargetId)
        return true
    }

    /// Drops one item that left the vault.
    mutating func remove(id: String) {
        guard let previous = entries.removeValue(forKey: id) else { return }
        moveSignInReference(from: previous.signInTargetId, to: nil)
    }

    private mutating func moveSignInReference(from old: String?, to new: String?) {
        guard old != new else { return }
        if let old, let count = signInReferences[old] {
            signInReferences[old] = count > 1 ? count - 1 : nil
        }
        if let new { signInReferences[new, default: 0] += 1 }
    }

    /// Lock and sign-out: drops every indexed value.
    mutating func removeAll() {
        self = VaultSearchIndex()
    }

    /// The folded text indexed for an item. Tests use it to prove that no secret is indexed;
    /// it must never be logged.
    func indexedText(for id: String) -> String? {
        entries[id].map { String(decoding: $0.text + [0x20] + $0.digits, as: UTF8.self) }
    }

    // MARK: - Search

    /// Ranks `candidates` (already scoped and sorted by name by the caller) against `query`.
    /// `concealedMatches` says which terms (and number-run parts) of each item matched a
    /// concealed value, from `VaultConcealedSearch`. Ties keep the candidates' order.
    /// Throws `CancellationError` when the calling task is cancelled.
    func search(_ query: VaultSearchQuery, in candidates: [VaultItem],
                concealedMatches: [String: VaultConcealedSearch.Match] = [:]) throws -> VaultSearchResults {
        guard !query.isEmpty else { return VaultSearchResults(items: candidates) }
        let resolved = query.terms.map { resolve($0) }
        // A longer term often rules out the row before a common prefix is scored.
        // Keep original positions for concealed masks and equal-tier field attribution.
        let terms = query.terms.enumerated().sorted { $0.element.text.bytes.count > $1.element.text.bytes.count }
        let hasFilters = !query.filters.isEmpty
        let hasConcealed = !concealedMatches.isEmpty
        var scored: [(worst: Int, total: Int, position: Int)] = []
        var matches: [String: VaultSearchMatch] = [:]
        for (position, item) in candidates.enumerated() {
            if position & 255 == 0 { try Task.checkCancellation() }
            let entry = entries[item.id]
                ?? Self.entry(for: item, canView: item.canViewPassword(in: collections), fingerprint: 0,
                              configuration: configuration)
            if hasFilters && !passes(query.filters, entry, item: item) { continue }
            let concealed = hasConcealed ? concealedMatches[item.id] : nil
            var firstWorst = Int.max
            var worst = 0
            var total = 0
            var reported: VaultSearchField? = .name
            var matched = true
            for (index, term) in terms {
                guard case let (tier, field)? = Self.evaluate(term, index: index, in: entry, resolved: resolved[index],
                                                        concealed: concealed)
                        ?? (Self.abbreviates(term.text.bytes, name: entry.name.bytes) ? (Self.abbreviationTier, .name) : nil) else {
                    matched = false
                    break
                }
                total += tier
                if tier > worst || (tier == worst && tier > 0 && index < firstWorst) {
                    firstWorst = index
                    worst = tier
                    reported = field
                }
            }
            guard matched else { continue }
            scored.append((worst, total, position))
            matches[item.id] = VaultSearchMatch(field: reported, inHiddenField: reported == nil)
        }
        // A filter-only query has no ranking tiers. Candidate order is already final.
        if !query.terms.isEmpty {
            scored.sort { ($0.worst, $0.total, $0.position) < ($1.worst, $1.total, $1.position) }
        }
        return VaultSearchResults(items: scored.map { candidates[$0.position] }, matches: matches)
    }

    /// Below every real match (tiers 0–5): a name the term only abbreviates comes last.
    static let abbreviationTier = 6

    /// A term typed as an abbreviation of a name: its letters in order within one stretch of
    /// the name that starts a word ("apl" → "Apple", "gthb" → "GitHub"). Three letters at
    /// least, and the stretch at most three times the term's length, so short or scattered
    /// letters do not match half the vault. Names only: never usernames, notes or secrets.
    static func abbreviates(_ term: [UInt8], name: [UInt8]) -> Bool {
        guard term.count >= 3, term.count <= name.count else { return false }
        let span = term.count * 3
        func wordChar(_ byte: UInt8) -> Bool {
            byte >= 0x80 || (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x41 && byte <= 0x5A)
        }
        for start in name.indices where name[start] == term[0] && (start == 0 || !wordChar(name[start - 1])) {
            var next = 1
            var at = start + 1
            let end = min(name.count, start + span)
            while next < term.count, at < end {
                if name[at] == term[next] { next += 1 }
                at += 1
            }
            if next == term.count { return true }
        }
        return false
    }

    /// IDs whose folder, collection, organization or linked sign-in item matches a term.
    nonisolated private struct Resolved {
        let folders: Set<String>
        let collections: Set<String>
        let organizations: Set<String>
        let signInTargets: Set<String>
    }

    private func resolve(_ term: VaultSearchQuery.Term) -> Resolved {
        func ids(_ names: [String: Name]) -> Set<String> {
            Set(names.lazy.filter { $0.value.matches(term.text) }.map(\.key))
        }
        let targets = Set(signInReferences.keys.filter { entries[$0]?.name.matches(term.text) ?? false })
        return Resolved(folders: ids(folderNames), collections: ids(collectionNames),
                        organizations: ids(organizationNames), signInTargets: targets)
    }

    /// Best place a term matched: tier and non-secret field, or tier 5 and nil for a concealed value.
    private static func evaluate(_ term: VaultSearchQuery.Term, index: Int, in entry: Entry, resolved: Resolved,
                                 concealed: VaultConcealedSearch.Match?) -> (tier: Int, field: VaultSearchField?)? {
        if let hit = entry.bestHit(for: term.text, digits: term.digits) { return (hit.tier, hit.field) }
        if entry.nameOnly { return nil }
        if let id = entry.folderId, resolved.folders.contains(id) { return (VaultSearchField.folder.tier, .folder) }
        if entry.collectionIds.contains(where: { resolved.collections.contains($0) }) { return (VaultSearchField.collection.tier, .collection) }
        if let id = entry.organizationId, resolved.organizations.contains(id) { return (VaultSearchField.organization.tier, .organization) }
        if let id = entry.signInTargetId, resolved.signInTargets.contains(id) { return (VaultSearchField.signInWith.tier, .signInWith) }
        // A number run that is not one number may still be several words that each match,
        // visibly or in a concealed value ("2026 987": username 2026, hidden PIN 987).
        if !term.parts.isEmpty, let parts = partsMatch(term.parts, in: entry, concealed: concealed?.parts[index] ?? 0) {
            return parts
        }
        if let concealed, concealed.terms & (UInt64(1) << UInt64(index)) != 0 { return (5, nil) }
        return nil
    }

    private static func partsMatch(_ parts: [Needle], in entry: Entry,
                                   concealed: UInt64) -> (tier: Int, field: VaultSearchField?)? {
        var worst: (tier: Int, field: VaultSearchField?)?
        for (index, part) in parts.enumerated() {
            let found: (tier: Int, field: VaultSearchField?)
            if let hit = entry.bestHit(for: part, digits: []) {
                found = (hit.tier, hit.field)
            } else if concealed & (UInt64(1) << UInt64(index)) != 0 {
                found = (5, nil)
            } else {
                return nil
            }
            if worst.map({ found.tier > $0.tier }) ?? true { worst = found }
        }
        return worst
    }

    private func passes(_ filters: [VaultSearchQuery.Filter], _ entry: Entry, item: VaultItem) -> Bool {
        for filter in filters {
            let passed: Bool
            switch filter {
            case .type(let needle):
                passed = (Self.typeAliases[entry.typeKey] ?? []).contains { SearchFolding.contains(needle.bytes, in: $0) }
            case .folder(let needle):
                passed = entry.folderId.flatMap { folderNames[$0] }?.matches(needle) ?? false
            case .url(let needle):
                passed = entry.firstMatch(needle, where: \.isWebsite) != nil
            case .user(let needle):
                passed = entry.firstMatch(needle, where: \.isUser) != nil
            case .tag(let needle):
                passed = !entry.nameOnly && ItemTags.item(item, hasTag: needle.text)
            case .has(.oneTimeCode): passed = entry.hasOneTimeCode
            case .has(.passkey): passed = entry.hasPasskey
            case .has(.attachment): passed = entry.hasAttachment
            case .flag(.favorite): passed = entry.isFavorite
            case .flag(.shared): passed = entry.isShared
            }
            guard passed else { return false }
        }
        return true
    }

    /// First occurrence of a needle. A needle with initial consonants (ㄱㅁ) is searched in the
    /// projection, then its full syllables are checked against the folded text at that offset.
    static func firstMatch(_ needle: Needle, in text: [UInt8], initials: [UInt8]?, from start: Int = 0) -> Int? {
        guard let projected = needle.initials else { return SearchFolding.find(needle.bytes, in: text, from: start) }
        let haystack = initials ?? text
        var from = start
        while let hit = SearchFolding.find(projected, in: haystack, from: from) {
            if needle.syllables.allSatisfy({ text[(hit + $0.lowerBound)..<(hit + $0.upperBound)].elementsEqual(needle.bytes[$0]) }) {
                return hit
            }
            from = hit + 1
        }
        return nil
    }

    /// Index of the segment that contains `offset` (segments are sorted by start).
    static func segment(at offset: Int, in starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }
}

nonisolated extension VaultSearchIndex.Entry {
    func hit(at offset: Int) -> VaultSearchIndex.Hit {
        let index = VaultSearchIndex.segment(at: offset, in: starts)
        let field = fields[index]
        return VaultSearchIndex.Hit(tier: field == .name && offset == 0 ? 0 : field.tier, field: field)
    }

    func bestHit(for needle: VaultSearchQuery.Needle, digits forms: [[UInt8]]) -> VaultSearchIndex.Hit? {
        let first = VaultSearchIndex.firstMatch(needle, in: text, initials: initials)
        var best = first.map(hit(at:))
        // Name prefix, then a word boundary, then an infix. A later word may be
        // a better match than an earlier substring ("Embankment Bank").
        if var offset = first, offset > 0, best?.field == .name {
            let end = starts.dropFirst().first ?? text.count
            while offset < end {
                switch text[offset - 1] {
                case 9...13, 32...47, 58...64, 91...96, 123...126:
                    return .init(tier: 1, field: .name)
                default: break
                }
                guard offset + needle.bytes.count < end,
                      let next = VaultSearchIndex.firstMatch(needle, in: text, initials: initials, from: offset + 1) else { break }
                offset = next
            }
        }
        for form in forms {
            guard let offset = SearchFolding.find(form, in: digits) else { continue }
            let field = digitFields[VaultSearchIndex.segment(at: offset, in: digitStarts)]
            if best.map({ field.tier < $0.tier }) ?? true { best = VaultSearchIndex.Hit(tier: field.tier, field: field) }
        }
        return best
    }

    /// First occurrence inside a field that satisfies `accept` (for `url:` and `user:`).
    func firstMatch(_ needle: VaultSearchQuery.Needle, where accept: (VaultSearchField) -> Bool) -> Int? {
        var from = 0
        while let offset = VaultSearchIndex.firstMatch(needle, in: text, initials: initials, from: from) {
            if accept(fields[VaultSearchIndex.segment(at: offset, in: starts)]) { return offset }
            from = offset + 1
        }
        return nil
    }
}

// MARK: - Building entries

nonisolated extension VaultSearchIndex {

    /// Key records support title lookup and structural filters only, including when
    /// hidden-field search is enabled or Item Type integration has been switched off.
    static func keyRecordType(_ item: VaultItem, configuration: FieldIntegrationSettings) -> String? {
        switch item.content {
        case .sshKey: return ItemType.sshKey.rawValue
        case .secureNote(let note):
            guard !note.customFields.isEmpty else { return nil }
            if item.isCertificate { return ItemTemplate.certificate.rawValue }
            // Follow configured marker priority. Conflicting legacy markers must
            // never make a key searchable, even when a different type wins.
            let markers = configuration.ownedNames(.itemType)
            var preferred: (rank: Int, key: String)?
            var fallback: String?
            for field in note.customFields {
                let name = LegacyNames.current(field.name)
                if name.hasPrefix("vaultpass:certificate.") { fallback = ItemTemplate.certificate.rawValue }
                if name.hasPrefix("vaultpass:api-credential.") { fallback = ItemTemplate.apiCredential.rawValue }
                guard field.type == .text, let value = field.value,
                      let rank = markers.firstIndex(of: field.name), rank < (preferred?.rank ?? Int.max) else { continue }
                let key = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if key == ItemTemplate.certificate.rawValue || key == ItemTemplate.apiCredential.rawValue {
                    if rank == 0 { return key }
                    preferred = (rank, key)
                }
            }
            return preferred?.key ?? fallback
        default: return nil
        }
    }

    /// Changes whenever anything indexed changes. Content edits always reach us with a new
    /// server `revisionDate` (Bitwarden bumps it on every cipher write), so long notes are
    /// represented by their length rather than hashed in full on every rebuild; local-only
    /// changes (favorite, folder, trash, attachments, collections, permissions) are hashed.
    /// Concealed values are never hashed.
    static func fingerprint(_ item: VaultItem, canView: Bool, configuration: FieldIntegrationSettings) -> Int {
        var hasher = Hasher()
        hasher.combine(item.id)
        hasher.combine(item.name)
        hasher.combine(item.revisionDate)
        hasher.combine(item.creationDate)
        hasher.combine(item.isFavorite)
        hasher.combine(item.isDeleted)
        hasher.combine(item.folderId)
        hasher.combine(item.organizationId)
        hasher.combine(item.collectionIds)
        hasher.combine(item.reprompt)
        hasher.combine(canView)
        if let type = keyRecordType(item, configuration: configuration) {
            hasher.combine(type)
            hasher.combine(item.attachments.contains { !$0.isItemIcon })
            return hasher.finalize()
        }
        hasher.combine(item.attachments.map(\.fileName))
        for field in item.metadataFields {
            hasher.combine(field.name)
            hasher.combine(field.type.rawValue)
            hasher.combine(field.linkedId?.rawValue)
            if !VaultConcealedSearch.isConcealed(field) { hasher.combine(field.value) }
        }
        switch item.content {
        case .login(let login):
            hasher.combine(login.username)
            hasher.combine(login.uris.map(\.uri))
            hasher.combine(login.notes?.utf8.count)
            hasher.combine(item.hasSearchableCode)
            for passkey in login.passkeys {
                hasher.combine(passkey.rpId)
                hasher.combine(passkey.userName)
            }
        case .card(let card):
            hasher.combine(card.cardholderName)
            hasher.combine(card.brand)
            hasher.combine(card.number.map { String($0.suffix(4)) })
            hasher.combine(card.expMonth)
            hasher.combine(card.expYear)
            hasher.combine(card.notes?.utf8.count)
        case .identity(let identity):
            for value in [identity.title, identity.firstName, identity.middleName, identity.lastName,
                          identity.address1, identity.address2, identity.address3, identity.city,
                          identity.state, identity.postalCode, identity.country, identity.company,
                          identity.email, identity.phone, identity.username] {
                hasher.combine(value)
            }
            hasher.combine(identity.notes?.utf8.count)
        case .secureNote(let note):
            hasher.combine(note.notes?.utf8.count)
        case .sshKey: break
        }
        return hasher.finalize()
    }

    static func entry(for item: VaultItem, canView: Bool, fingerprint: Int,
                      configuration: FieldIntegrationSettings, creationText: String? = nil) -> Entry {
        if let type = keyRecordType(item, configuration: configuration) {
            let name = Name(item.name)
            let digits = SearchFolding.digitRuns(name.bytes)
            return Entry(fingerprint: fingerprint, name: name, text: name.bytes, initials: name.initials,
                         starts: [0], fields: [.name], digits: digits, digitStarts: [0], digitFields: [.name],
                         typeKey: type, folderId: item.folderId, organizationId: item.organizationId,
                         collectionIds: item.collectionIds, signInTargetId: nil, isFavorite: item.isFavorite,
                         isShared: item.organizationId != nil, hasOneTimeCode: false, hasPasskey: false,
                         hasAttachment: item.attachments.contains { !$0.isItemIcon })
        }
        var sources: [(field: VaultSearchField, value: String)] = [(.name, item.name)]
        var phones: [(field: VaultSearchField, value: String)] = []
        func add(_ field: VaultSearchField, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            sources.append((field, value))
        }
        var typeKey: String
        var hasPasskey = false
        var notes: String?
        switch item.content {
        case .login(let login):
            typeKey = ItemType.login.rawValue
            add(.username, login.username)
            for uri in login.uris { add(.websiteHost, host(of: uri.uri)) }
            for uri in login.uris { add(.website, uri.uri) }
            notes = login.notes
            hasPasskey = !login.passkeys.isEmpty
            if canView {
                for passkey in login.passkeys {
                    add(.passkeySite, passkey.rpId)
                    add(.passkeyUser, passkey.userName)
                }
            }
        case .card(let card):
            typeKey = ItemType.card.rawValue
            add(.cardholderName, card.cardholderName)
            add(.cardBrand, card.brand)
            // Only the last four digits, which the list already shows ("•••• 4242").
            if let number = card.number, number.count >= 4 { add(.cardNumberEnding, String(number.suffix(4))) }
            add(.cardExpiry, expiry(month: card.expMonth, year: card.expYear))
            notes = card.notes
        case .identity(let identity):
            typeKey = ItemType.identity.rawValue
            add(.username, identity.username)
            add(.email, identity.email)
            add(.identity("Title"), identity.title)
            add(.identity("Full Name"), [identity.firstName, identity.middleName, identity.lastName]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " "))
            add(.identity("Address"), [identity.address1, identity.address2, identity.address3]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " "))
            add(.identity("City"), identity.city)
            add(.identity("State"), identity.state)
            add(.identity("Postal Code"), identity.postalCode)
            add(.identity("Country"), identity.country)
            add(.identity("Company"), identity.company)
            add(.phone, identity.phone)
            if let phone = identity.phone, !phone.isEmpty { phones.append((.phone, phone)) }
            notes = identity.notes
        case .secureNote(let note):
            typeKey = ItemType.secureNote.rawValue
            // A re-prompt note's body is its secret (the list shows no preview either).
            // The body is a secure note's payload, as the password is a login's.
            notes = canView ? note.notes : nil
        case .sshKey: typeKey = ItemType.sshKey.rawValue
        }
        let fields = item.metadataFields
        let template = fields.isEmpty ? nil : item.template(configuration: configuration)
        if let template { typeKey = template.rawValue }
        // Every detail view keeps notes behind master-password re-prompt (they often hold
        // recovery codes), so a re-prompt item's notes are never searchable.
        if item.reprompt == 0 { add(.notes, notes) }

        var signInTargetId: String?
        if !fields.isEmpty {
            let metadata = ItemMetadata(fields: fields, configuration: configuration)
            // Feature fields (under configured or default names) are not content while the feature
            // is on; switched off, they are ordinary custom fields and searchable like any other.
            let markerNames = Set(configuration.readNames(.itemType))
            for field in ItemMetadata.unreservedFields(fields, configuration: configuration)
                where !markerNames.contains(field.name) {
                let label = template.flatMap { template in
                    template.fields.first { template.prefix + $0.key == field.name }?.label
                } ?? InternalFieldName.label(field.name, configuration: configuration)
                add(.customField(label), label)
                // Concealed values (`isConcealed`) stay out; booleans and linked fields carry no text.
                if field.type == .text && !VaultConcealedSearch.isConcealed(field) {
                    add(.customField(label), field.value)
                    if let value = field.value, value.trimmingCharacters(in: .whitespaces).hasPrefix("+") {
                        phones.append((.customField(label), value))
                    }
                }
            }
            signInTargetId = metadata.signInItemID
            if signInTargetId == nil, let provider = metadata.signInWith { add(.signInWith, provider) }
        }

        let attachments = item.attachments.filter { !$0.isItemIcon }
        for attachment in attachments { add(.attachment, attachment.fileName) }
        add(.itemType, typeText[typeKey])
        let flags = Flags(isFavorite: item.isFavorite, isShared: item.organizationId != nil,
                          hasOneTimeCode: item.hasSearchableCode, hasPasskey: hasPasskey,
                          hasAttachment: !attachments.isEmpty, isReprompt: item.reprompt != 0)
        add(.label, labels(flags))
        let created = creationText ?? dateText(item.creationDate)
        add(.created, created)
        add(.modified, item.revisionDate == item.creationDate ? created : dateText(item.revisionDate))

        // Tier order makes the first occurrence the best one; the sort is stable.
        let ordered = sources.enumerated().sorted { ($0.element.field.tier, $0.offset) < ($1.element.field.tier, $1.offset) }
        var text: [UInt8] = []
        var starts: [Int] = []
        var segmentFields: [VaultSearchField] = []
        var digits: [UInt8] = []
        var digitStarts: [Int] = []
        var digitFields: [VaultSearchField] = []
        func appendDigits(_ run: [UInt8], _ field: VaultSearchField) {
            guard !run.isEmpty else { return }
            if !digits.isEmpty { digits.append(SearchFolding.fieldSeparator) }
            digitStarts.append(digits.count)
            digitFields.append(field)
            digits += run
        }
        let name = Name(item.name)
        starts.reserveCapacity(ordered.count)
        segmentFields.reserveCapacity(ordered.count)
        for (offset, source) in ordered {
            // Source zero is always the item name, also used by linked sign-in searches.
            let folded: [UInt8]
            if offset == 0 { folded = name.bytes }
            else if case .itemType = source.field, let cached = foldedTypes[typeKey] { folded = cached }
            else { folded = SearchFolding.foldedBytes(source.value) }
            guard !folded.isEmpty else { continue }
            if !text.isEmpty { text.append(SearchFolding.fieldSeparator) }
            starts.append(text.count)
            segmentFields.append(source.field)
            text += folded
            // Dates are not numbers people search for without their separators.
            if source.field != .created && source.field != .modified {
                appendDigits(SearchFolding.digitRuns(folded), source.field)
            }
        }
        for phone in phones {
            guard let number = PhoneNumber(parsing: phone.value), let code = number.callingCode else { continue }
            appendDigits(Array(number.nationalWithTrunk.utf8), phone.field)
            appendDigits(Array((code + number.national).utf8), phone.field)
        }
        return Entry(fingerprint: fingerprint, name: name, text: text,
                     initials: SearchFolding.initialConsonantProjection(text), starts: starts, fields: segmentFields,
                     digits: digits, digitStarts: digitStarts, digitFields: digitFields, typeKey: typeKey,
                     folderId: item.folderId, organizationId: item.organizationId, collectionIds: item.collectionIds,
                     signInTargetId: signInTargetId, isFavorite: flags.isFavorite, isShared: flags.isShared,
                     hasOneTimeCode: flags.hasOneTimeCode, hasPasskey: flags.hasPasskey, hasAttachment: flags.hasAttachment)
    }

    nonisolated private struct Flags {
        let isFavorite: Bool
        let isShared: Bool
        let hasOneTimeCode: Bool
        let hasPasskey: Bool
        let hasAttachment: Bool
        let isReprompt: Bool
    }

    // Type aliases are constant across vaults. Fold the joined names once per type.
    private static let typeText = typeAliases.mapValues { names in
        names.map { String(decoding: $0, as: UTF8.self) }.joined(separator: ", ")
    }

    private static let foldedTypes = typeText.mapValues(SearchFolding.foldedBytes)

    /// Words a person might type for an item's badges, in English, Korean and Japanese.
    private static func labels(_ flags: Flags) -> String {
        var words: [String] = []
        if flags.isFavorite { words.append("favorite, favourite, 즐겨찾기, お気に入り") }
        if flags.isShared { words.append("shared, 공유, 共有") }
        if flags.hasPasskey { words.append("passkey, 패스키, パスキー") }
        if flags.hasOneTimeCode { words.append("one-time code, otp, totp, 2fa, 일회용 코드, 인증 코드, ワンタイムパスワード, 認証コード") }
        if flags.hasAttachment { words.append("attachment, 첨부 파일, 添付ファイル") }
        if flags.isReprompt { words.append("master password re-prompt, 마스터 비밀번호 재확인, マスターパスワード再入力") }
        return words.joined(separator: ", ")
    }

    /// Type names (English, Korean, Japanese and the raw keys typed after `type:`), keyed by
    /// `ItemType.rawValue` or `ItemTemplate.rawValue`; a template also answers to its cipher type.
    static let typeAliases: [String: [[UInt8]]] = {
        let base: [ItemType: [String]] = [
            .login: ["Login", "로그인", "ログイン"],
            .card: ["Card", "Credit Card", "카드", "신용카드", "カード", "クレジットカード"],
            .identity: ["Identity", "신원", "身元", "アイデンティティ"],
            .secureNote: ["Secure Note", "Note", "보안 메모", "메모", "セキュアメモ", "メモ"],
            .sshKey: ["SSH Key", "SSH 키", "SSH鍵", "SSHキー"],
        ]
        let templates: [ItemTemplate: [String]] = [
            .person: ["인물", "人物"],
            .bankAccount: ["은행 계좌", "銀行口座"],
            .router: ["Wi-Fi", "라우터", "와이파이", "ルーター"],
            .apiCredential: ["API 자격 증명", "API認証情報"],
            .passport: ["여권", "パスポート"],
            .softwareLicense: ["소프트웨어 라이선스", "ソフトウェアライセンス"],
            .idCard: ["ID Card", "신분증", "身分証明書"],
            .driversLicense: ["Driver's License", "운전면허증", "運転免許証"],
            .jpMyNumberCard: ["マイナンバーカード", "My Number"],
            .jpResidenceCard: ["在留カード", "Residence Card"],
            .jpDriversLicense: ["運転免許証"],
            .krDriversLicense: ["운전면허증"],
            .krResidentRegistrationCard: ["주민등록증", "Resident Registration Card"],
        ]
        func folded(_ names: [String]) -> [[UInt8]] { names.map(SearchFolding.foldedBytes) }
        var table: [String: [[UInt8]]] = [:]
        for type in ItemType.allCases {
            table[type.rawValue] = folded([type.rawValue, type.displayName] + (base[type] ?? []))
        }
        for template in ItemTemplate.allCases {
            let cipher: ItemType = template.isIdentity ? .identity : .secureNote
            table[template.rawValue] = folded([template.rawValue, template.title] + (templates[template] ?? []))
                + (table[cipher.rawValue] ?? [])
        }
        return table
    }()

    static func host(of uri: String) -> String? {
        let trimmed = uri.trimmingCharacters(in: .whitespaces)
        if let host = URL(string: trimmed)?.host, !host.isEmpty { return host }
        guard !trimmed.contains("://"), let host = URL(string: "https://" + trimmed)?.host, !host.isEmpty else { return nil }
        return host
    }

    /// "03/27 03/2027 2027-03" so the expiry matches however it is written.
    static func expiry(month: String?, year: String?) -> String? {
        let month = month?.trimmingCharacters(in: .whitespaces) ?? ""
        let year = year?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !month.isEmpty || !year.isEmpty else { return nil }
        let mm = month.count == 1 ? "0" + month : month
        let yyyy = year.count == 2 ? "20" + year : year
        let yy = String(yyyy.suffix(2))
        guard !mm.isEmpty, !yyyy.isEmpty else { return [month, year].filter { !$0.isEmpty }.joined(separator: " ") }
        return "\(mm)/\(yy) \(mm)/\(yyyy) \(yyyy)-\(mm)"
    }

    /// ISO date plus the user's medium style, e.g. "2026-12-16 Dec 16, 2026".
    static func dateText(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day()) + " " + date.formatted(date: .abbreviated, time: .omitted)
    }
}

// MARK: - Concealed values

/// On-demand match of concealed values for the "Include passwords and hidden fields" option.
///
/// Security goal: let the owner find an item by a secret they already know without keeping
/// secrets in a search structure. Values are folded one item at a time on the calling task
/// (the vault store's actor, never the main actor), compared, and released; only a per-item
/// bit mask of matching terms leaves this function, never a value or field name.
/// Items behind master-password re-prompt, and items whose passwords the organization hides
/// (`canViewPassword(in:)`), are skipped entirely: a match would disclose their content.
/// Not done: zeroing the transient Swift strings (they are ordinary heap strings, like the
/// decrypted items they were read from).
nonisolated enum VaultConcealedSearch {
    /// Which terms of one item matched a concealed value. Only bits leave the scan.
    nonisolated struct Match: Equatable, Sendable {
        /// Bit n: term n matched as a whole.
        var terms: UInt64 = 0
        /// Term index → bit n: part n of that number run matched on its own, so it can AND
        /// with parts that matched visible fields.
        var parts: [Int: UInt64] = [:]

        var isEmpty: Bool { terms == 0 && parts.isEmpty }
    }

    /// Concealed matches per item ID. Throws `CancellationError` when the calling task is
    /// cancelled (checked every 32 items).
    static func matches(_ query: VaultSearchQuery, in items: [VaultItem],
                        collections: [OrgCollection], configuration: FieldIntegrationSettings = .init()) throws -> [String: Match] {
        guard !query.terms.isEmpty else { return [:] }
        var result: [String: Match] = [:]
        for (position, item) in items.enumerated() {
            if position & 31 == 0 { try Task.checkCancellation() }
            guard item.reprompt == 0, item.canViewPassword(in: collections) else { continue }
            let values = concealedValues(of: item, configuration: configuration)
            guard !values.isEmpty else { continue }
            let folded = values.map { value -> (text: [UInt8], initials: [UInt8]?, digits: [UInt8]) in
                let bytes = SearchFolding.foldedBytes(value)
                return (bytes, SearchFolding.initialConsonantProjection(bytes), SearchFolding.digitRuns(bytes))
            }
            func found(_ needle: VaultSearchQuery.Needle, _ forms: [[UInt8]]) -> Bool {
                folded.contains { value in
                    VaultSearchIndex.firstMatch(needle, in: value.text, initials: value.initials) != nil
                        || forms.contains { SearchFolding.contains($0, in: value.digits) }
                }
            }
            var match = Match()
            for (index, term) in query.terms.enumerated() {
                if found(term.text, term.digits) { match.terms |= UInt64(1) << UInt64(index) }
                var parts: UInt64 = 0
                for (part, needle) in term.parts.enumerated() where found(needle, []) {
                    parts |= UInt64(1) << UInt64(part)
                }
                if parts != 0 { match.parts[index] = parts }
            }
            if !match.isEmpty { result[item.id] = match }
        }
        return result
    }

    /// Custom fields whose values are concealed: hidden fields, and national or document
    /// numbers stored by templates (some clients store those as text fields).
    static func isConcealed(_ field: CustomField) -> Bool {
        field.type == .hidden || ItemTemplate.isNationalNumberField(field.name)
    }

    /// Everything the detail view keeps masked until a reveal.
    static func concealedValues(of item: VaultItem, configuration: FieldIntegrationSettings = .init()) -> [String] {
        guard VaultSearchIndex.keyRecordType(item, configuration: configuration) == nil else { return [] }
        var values = item.metadataFields.filter(isConcealed).compactMap(\.value)
        switch item.content {
        case .login(let login):
            values += [login.password, login.totp].compactMap { $0 }
            values += login.passwordHistory.map(\.password)
        case .card(let card):
            values += [card.number, card.code].compactMap { $0 }
        case .identity(let identity):
            values += [identity.ssn, identity.passportNumber, identity.licenseNumber].compactMap { $0 }
        case .secureNote:
            break
        case .sshKey: break
        }
        return values.filter { !$0.isEmpty }
    }
}

private extension VaultItem {
    /// AutoFill listings retain the validation result but omit the seed. In the full
    /// vault a malformed, nonempty seed is still searchable so it can be corrected.
    nonisolated var hasSearchableCode: Bool {
        guard case .login(let login) = content else { return false }
        return login.hasUsableOneTimeCode || hasTOTPSeed
    }
}
