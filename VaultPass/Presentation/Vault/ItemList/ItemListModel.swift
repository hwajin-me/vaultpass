import Foundation
import Synchronization

// MARK: - Item list display model
//
// Everything a list row shows is derived here once per refresh, never inside a row's `body`.
// A 5,000-item vault would otherwise re-parse custom-field metadata and templates for every
// visible row on every redraw (scrolling, hover, a search keystroke).

nonisolated extension VaultItem {
    /// The cipher type behind the item; templates are Identity or Secure Note ciphers.
    var displayType: ItemType {
        switch content {
        case .login:      .login
        case .card:       .card
        case .identity:   .identity
        case .secureNote: .secureNote
        case .sshKey:     .sshKey
        }
    }

    /// Host of the first website, used for the favicon. Nil for other types.
    var primaryHost: String? {
        guard case .login(let login) = content, let first = login.uris.first else { return nil }
        return URL(string: first.uri)?.host
    }
}

/// One row of the middle column, precomputed.
nonisolated struct ItemListRow: Identifiable, Equatable {
    let item: VaultItem
    let subtitle: String?
    let orgName: String?
    /// Custom icon from item metadata (uploaded image, HTTPS URL or SF Symbol), else an
    /// attachment named `icon.png`, `icon.webp`, `icon.svg`… (`ItemIconAttachment`).
    let customIcon: ItemMetadata.Icon?
    /// Template or type symbol, used when there is no favicon or custom icon.
    let symbol: String
    let automaticIcon: ItemAutomaticIcon
    let host: String?
    let type: ItemType
    let monogram: Monogram
    let hasPasskey: Bool
    /// Attachments other than the item's icon (the paperclip badge).
    let hasFiles: Bool
    /// Built from a template (Identity or Secure Note ciphers); such logins show their symbol.
    let hasTemplate: Bool
    let permissions: ItemPermissions
    /// "Matched in Notes" while searching; never the matched value itself.
    var matchSummary: String? = nil

    var id: String { item.id }
    var name: String { item.name }

    /// `configuration` is read once by the list builder, not per row: it sits behind a lock.
    init(item: VaultItem, orgName: String?, collections: [OrgCollection] = [],
         configuration: FieldIntegrationSettings = FieldIntegrations.current) {
        self.init(item: item, orgName: orgName, index: CollectionIndex(collections), configuration: configuration)
    }

    /// The list builder passes one index for every row of a refresh.
    init(item: VaultItem, orgName: String?, index: CollectionIndex,
         configuration: FieldIntegrationSettings = FieldIntegrations.current) {
        self.item = item
        self.orgName = orgName
        self.permissions = item.organizationId == nil && !item.isCertificate ? .full : ItemPermissions(item: item, collections: index)
        let metadata = ItemMetadata(fields: item.metadataFields, configuration: configuration)
        let template = item.template(configuration: configuration)
        self.hasTemplate = template != nil
        self.customIcon = ItemIconAttachment.icon(metadata: metadata.icon, attachments: item.attachments)
        self.hasFiles = ItemIconAttachment.hasFiles(item.attachments, icon: customIcon)
        self.type = item.displayType
        self.symbol = template?.symbol ?? item.displayType.sfSymbol
        let brand: String?
        if case .card(let card) = item.content {
            let stored = card.brand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            brand = stored.isEmpty ? CardBranding.brand(number: card.number) : stored
        } else { brand = nil }
        automaticIcon = ItemAutomaticIcon.choose(type: item.displayType, websites: Self.iconWebsites(for: item),
                                                name: item.name, brand: brand, symbol: symbol)
        if case .website(let domain) = automaticIcon { host = domain } else { host = nil }
        self.monogram = Monogram(name: item.name)
        if case .login(let login) = item.content { hasPasskey = !login.passkeys.isEmpty } else { hasPasskey = false }
        self.subtitle = Self.subtitle(for: item, template: template)
    }

    private static func iconWebsites(for item: VaultItem) -> [String] {
        var websites: [String] = []
        if case .login(let login) = item.content { websites = login.uris.map(\.uri) }
        // The host goes to the icon service, so only a field the user marked as a URL counts;
        // ordinary text that merely looks like a host name must never leave the device.
        websites += CustomFieldSections.urlValues(in: item.metadataFields)
        if case .card = item.content, let issuer = CardBranding.issuerHost(cardName: item.name) {
            websites.append("https://" + issuer)
        }
        return websites
    }

    /// Preserve list order and URL-field policy without constructing full display rows.
    @concurrent static func iconHosts(_ items: [VaultItem]) async -> [String] {
        var hosts: [String] = []
        for item in items where !item.isDeleted {
            if Task.isCancelled { return [] }
            if let host = ItemAutomaticIcon.websiteHost(in: iconWebsites(for: item)) {
                hosts.append(host)
            }
        }
        return hosts
    }

    /// FR-021 type-specific subtitle, FR-046/FR-047 fallbacks.
    static func subtitle(for item: VaultItem, template: ItemTemplate?) -> String? {
        // Templates and identities have a richer summary (bank name, passport expiry, email).
        if let rich = item.richSubtitle, !rich.isEmpty { return rich }
        switch item.content {
        case .login(let login):
            return login.username
        case .card(let card):
            guard let number = card.number, number.count >= 4 else { return nil }
            return "•••• " + String(number.suffix(4))
        case .identity(let identity):
            let fullName = [identity.firstName, identity.lastName].compactMap { $0 }.filter { !$0.isEmpty }
                .joined(separator: " ")
            if !fullName.isEmpty { return fullName }
            return identity.email.flatMap { $0.isEmpty ? nil : $0 }
        case .secureNote(let note):
            // A re-prompt note's body is its secret, so it gets no preview.
            guard template == nil, item.reprompt == 0, let notes = note.notes, !notes.isEmpty else { return nil }
            return notes.count <= 30 ? notes : String(notes.prefix(30)) + "…"
        case .sshKey(let key):
            if let fingerprint = key.keyFingerprint, !fingerprint.isEmpty { return fingerprint }
            return "No fingerprint"
        }
    }
}

/// Letter tile shown when a login has no favicon, so logins are told apart at a glance.
/// `tint` indexes a fixed palette in the view; it is derived from the name with a stable sum,
/// not `hashValue`, which is randomized per launch.
nonisolated struct Monogram: Equatable {
    static let paletteCount = 8
    let letter: String
    let tint: Int

    init(name: String) {
        let first = name.trimmingCharacters(in: .whitespacesAndNewlines).first
        letter = first.map { $0.isLetter || $0.isNumber ? String($0).uppercased() : "#" } ?? "#"
        tint = name.unicodeScalars.reduce(0) { ($0 &+ Int($1.value)) % 9_973 } % Self.paletteCount
    }
}

/// Alphabetical group of rows. `id` is the letter, which is unique within one list.
nonisolated struct ItemListSection: Identifiable, Equatable {
    let letter: String
    let rows: [ItemListRow]
    var id: String { letter }
}

/// Rows from earlier rebuilds. A search keystroke, filter or sort change re-lists items that
/// did not change, and a row costs a metadata, template and website parse: 5,000 of them per
/// keystroke kept typing behind. A row is reused only for an equal item and organization
/// name; everything else a row depends on (collections, field settings) resets the cache.
///
/// Thread safe: large lists are built off the main actor while the main actor may start another
/// build or lock the vault. Each build works through the `Session` that `prepare` returned, which
/// goes dead once the cache is emptied for a lock, other permissions or other settings. A late
/// build therefore can neither put decrypted rows back after a lock nor leave rows with
/// outdated permissions for the next build.
nonisolated final class ItemListRowCache: Sendable {
    private nonisolated struct State {
        var rows: [String: ItemListRow] = [:]
        // FIFO slots keep eviction constant-time without touching recency on each scroll.
        var slots: [String] = []
        var nextSlot = 0
        var limit = 1_000

        mutating func clearRows() {
            rows.removeAll()
            slots.removeAll()
            nextSlot = 0
            epoch &+= 1
        }

        mutating func insert(_ row: ItemListRow) {
            if rows.updateValue(row, forKey: row.id) != nil { return }
            if slots.count < limit {
                slots.append(row.id)
            } else {
                rows.removeValue(forKey: slots[nextSlot])
                slots[nextSlot] = row.id
                nextSlot = (nextSlot + 1) % slots.count
            }
        }
        var collections: [OrgCollection] = []
        var configurationRevision: Int?
        /// Bumped whenever existing rows become invalid.
        var epoch = 0
    }
    private let state = Mutex(State())

    init() {}

    /// One build's access to the cache; see the type's comment.
    nonisolated struct Session: Sendable {
        fileprivate let cache: ItemListRowCache
        fileprivate let epoch: Int

        func row(for item: VaultItem, orgName: String?) -> ItemListRow? {
            let id = item.id
            let cached = cache.state.withLock { $0.epoch == epoch ? $0.rows[id] : nil }
            // Compared outside the lock: equality walks the whole decrypted item.
            guard var row = cached, row.orgName == orgName, row.item == item else { return nil }
            row.matchSummary = nil
            return row
        }

        func store(_ row: ItemListRow) {
            var row = row
            row.matchSummary = nil
            let stored = row
            cache.state.withLock { if $0.epoch == epoch { $0.insert(stored) } }
        }
    }

    /// Call before each rebuild, on the actor that decided to rebuild. Clears rows built with
    /// other permissions or field settings. Shrink in batches after a large deletion.
    @discardableResult
    func prepare(collections: [OrgCollection], configurationRevision: Int, itemCount: Int) -> Session {
        let epoch = state.withLock { state in
            if collections != state.collections || configurationRevision != state.configurationRevision {
                state.clearRows()
            }
            state.limit = 2 * min(5_000, max(500, itemCount))
            for _ in 0..<min(128, max(0, state.slots.count - state.limit)) {
                state.rows.removeValue(forKey: state.slots.removeLast())
            }
            if state.nextSlot >= state.slots.count { state.nextSlot = 0 }
            state.collections = collections
            state.configurationRevision = configurationRevision
            return state.epoch
        }
        return Session(cache: self, epoch: epoch)
    }

    func removeAll() {
        state.withLock { $0.clearRows() }
    }

    var count: Int { state.withLock { $0.rows.count } }
}

nonisolated enum ItemListBuilder {
    /// "#" collects names that do not start with a letter and sorts last.
    /// Accents and widths fold away ("É" files under "E"), Hangul files under its initial
    /// consonant and kana under its gojūon row, the way Contacts indexes them.
    static func letter(for name: String) -> String {
        guard var first = name.first, first.isLetter else { return "#" }
        // Runs per row on every build: plain ASCII skips the folding work below.
        if first.isASCII { return first.uppercased() }
        // Decomposed Hangul (jamo, as some sources paste it) must land with the composed form.
        if let composed = String(first).precomposedStringWithCanonicalMapping.first { first = composed }
        if let scalar = first.unicodeScalars.first?.value {
            if (0xAC00...0xD7A3).contains(scalar) {
                return hangulInitials[Int((scalar - 0xAC00) / 588)]
            }
            if (0x1100...0x1112).contains(scalar) {
                return hangulInitials[Int(scalar - 0x1100)]
            }
            // Hiragana, katakana and half-width katakana only: the transforms are slow.
            if (0x3040...0x30FF).contains(scalar) || (0xFF66...0xFF9F).contains(scalar),
               let row = kanaRow(String(first)) {
                return row
            }
        }
        let folded = String(first).folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
            .uppercased()
        guard let letter = folded.first, letter.isLetter else { return "#" }
        return String(letter)
    }

    // Initial consonants in syllable order (Unicode §3.12); tense ones file with their plain
    // consonant so the index stays at fourteen entries.
    private static let hangulInitials = ["ㄱ", "ㄱ", "ㄴ", "ㄷ", "ㄷ", "ㄹ", "ㅁ", "ㅂ", "ㅂ", "ㅅ",
                                         "ㅅ", "ㅇ", "ㅈ", "ㅈ", "ㅊ", "ㅋ", "ㅌ", "ㅍ", "ㅎ"]

    private static let kanaRows: [Character: String] = {
        let rows = ["あ": "ぁあぃいぅうぇえぉおゔ", "か": "かがきぎくぐけげこごゕゖ", "さ": "さざしじすずせぜそぞ",
                    "た": "ただちぢっつづてでとど", "な": "なにぬねの", "は": "はばぱひびぴふぶぷへべぺほぼぽ",
                    "ま": "まみむめも", "や": "ゃやゅゆょよ", "ら": "らりるれろ", "わ": "ゎわゐゑをん"]
        var table: [Character: String] = [:]
        for (row, members) in rows { for kana in members { table[kana] = row } }
        return table
    }()

    private static func kanaRow(_ character: String) -> String? {
        // Katakana and half-width katakana read as the same hiragana.
        let hiragana = character.applyingTransform(.fullwidthToHalfwidth, reverse: true)?
            .applyingTransform(.hiraganaToKatakana, reverse: true) ?? character
        return hiragana.first.flatMap { kanaRows[$0] }
    }

    /// Groups already-sorted items by first letter, keeping their order inside each group.
    static func sections(for items: [VaultItem], organizations: [Organization] = [],
                         collections: [OrgCollection] = [], cache: ItemListRowCache.Session? = nil) -> [ItemListSection] {
        let orgNames = Dictionary(organizations.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var order: [String] = []
        var groups: [String: [ItemListRow]] = [:]
        let configuration = FieldIntegrations.current
        let index = CollectionIndex(collections)
        for item in items {
            let key = letter(for: item.name)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(row(item, orgName: item.organizationId.flatMap { orgNames[$0] },
                                                collections: index, configuration: configuration, cache: cache))
        }
        // The items arrive in the user's sort order, so sections follow first appearance:
        // folded letters ("É" under "E") and other scripts land where their names sort.
        // A code-point sort would put "ㄱ" and "あ" in Unicode order instead.
        return (order.filter { $0 != "#" } + order.filter { $0 == "#" })
            .map { ItemListSection(letter: $0, rows: groups[$0] ?? []) }
    }
}

// MARK: - Sort and filter

nonisolated enum ItemListSort: String, CaseIterable, Identifiable {
    case name, modified, created
    var id: String { rawValue }
    var title: String {
        switch self {
        case .name: "Name"
        case .modified: "Date Modified"
        case .created: "Date Created"
        }
    }
    static let defaultsKey = "vaultSortField"
    /// Shared with the View menu and the list toolbar.
    static let descendingKey = "vaultSortDescending"
}

nonisolated enum ItemListFilter: String, CaseIterable, Identifiable {
    case all, oneTimeCode, passkey, attachments, shared, reprompt
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "All Items"
        case .oneTimeCode: "With One-Time Code"
        case .passkey: "With Passkey"
        case .attachments: "With Attachments"
        case .shared: "Shared"
        case .reprompt: "Master Password Re-prompt"
        }
    }
    static let defaultsKey = "vaultListFilter"

    func includes(_ item: VaultItem) -> Bool {
        switch self {
        case .all: return true
        case .oneTimeCode: return item.hasTOTPSeed
        case .passkey:
            if case .login(let login) = item.content { return !login.passkeys.isEmpty }
            return false
        case .attachments:
            // The item's own icon is not a file (same rule as the row's paperclip badge).
            guard !item.attachments.isEmpty else { return false }
            let metadata = ItemMetadata(fields: item.metadataFields, configuration: FieldIntegrations.current)
            let icon = ItemIconAttachment.icon(metadata: metadata.icon, attachments: item.attachments)
            return ItemIconAttachment.hasFiles(item.attachments, icon: icon)
        case .shared: return item.organizationId != nil
        case .reprompt: return item.reprompt != 0
        }
    }
}

nonisolated struct ItemListOptions: Hashable {
    var sort: ItemListSort = .name
    var descending = false
    var filter: ItemListFilter = .all
}

nonisolated extension ItemListBuilder {
    /// While searching, results keep the search ranking in one "Results" section; the list
    /// filter still applies and each row says where it matched.
    static func resultSections(for items: [VaultItem], organizations: [Organization], filter: ItemListFilter,
                               collections: [OrgCollection] = [],
                               matches: [String: VaultSearchMatch], cache: ItemListRowCache.Session? = nil) -> [ItemListSection] {
        let kept = filter == .all ? items : items.filter(filter.includes)
        guard !kept.isEmpty else { return [] }
        let orgNames = Dictionary(organizations.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let configuration = FieldIntegrations.current
        let index = CollectionIndex(collections)
        let rows = kept.map { item in
            var result = row(item, orgName: item.organizationId.flatMap { orgNames[$0] }, collections: index,
                             configuration: configuration, cache: cache)
            result.matchSummary = matches[item.id]?.summary
            return result
        }
        return [ItemListSection(letter: ItemListBuilder.resultsTitle, rows: rows)]
    }

    static let resultsTitle = "Results"

    private static func row(_ item: VaultItem, orgName: String?, collections: CollectionIndex,
                            configuration: FieldIntegrationSettings, cache: ItemListRowCache.Session?) -> ItemListRow {
        if let cached = cache?.row(for: item, orgName: orgName) { return cached }
        let row = ItemListRow(item: item, orgName: orgName, index: collections, configuration: configuration)
        cache?.store(row)
        return row
    }

    /// Filters, orders and groups in one pass over already-loaded items. Name order keeps the
    /// repository's A to Z order (reversed for Z to A) under letter headers; date orders use
    /// Today / Yesterday / Previous 7 Days / Previous 30 Days / month headers.
    static func sections(for items: [VaultItem], organizations: [Organization], options: ItemListOptions,
                         collections: [OrgCollection] = [], cache: ItemListRowCache.Session? = nil,
                         now: Date = Date(), calendar: Calendar = .current) -> [ItemListSection] {
        let kept = options.filter == .all ? items : items.filter(options.filter.includes)
        switch options.sort {
        case .name:
            let sections = Self.sections(for: kept, organizations: organizations, collections: collections, cache: cache)
            guard options.descending else { return sections }
            return sections.reversed().map { ItemListSection(letter: $0.letter, rows: $0.rows.reversed()) }
        case .modified, .created:
            let date: (VaultItem) -> Date = options.sort == .modified ? { $0.revisionDate } : { $0.creationDate }
            // Newest first by default; "descending" flips to oldest first, like Finder's toggle.
            let sorted = kept.sorted { options.descending ? date($0) < date($1) : date($0) > date($1) }
            let orgNames = Dictionary(organizations.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            var order: [String] = []
            var groups: [String: [ItemListRow]] = [:]
            let configuration = FieldIntegrations.current
            let index = CollectionIndex(collections)
            var monthTitles: [Int: String] = [:]
            for item in sorted {
                let key = period(for: date(item), now: now, calendar: calendar, monthTitles: &monthTitles)
                if groups[key] == nil { order.append(key) }
                groups[key, default: []].append(row(item, orgName: item.organizationId.flatMap { orgNames[$0] },
                                                    collections: index, configuration: configuration, cache: cache))
            }
            return order.map { ItemListSection(letter: $0, rows: groups[$0] ?? []) }
        }
    }

    static func period(for date: Date, now: Date, calendar: Calendar) -> String {
        var titles: [Int: String] = [:]
        return period(for: date, now: now, calendar: calendar, monthTitles: &titles)
    }

    /// - Parameter monthTitles: formatted month titles by year and month, so a build formats
    ///   each month once instead of once per item.
    static func period(for date: Date, now: Date, calendar: Calendar, monthTitles: inout [Int: String]) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days >= 0 && days < 7 { return "Previous 7 Days" }
        if days >= 0 && days < 30 { return "Previous 30 Days" }
        let parts = calendar.dateComponents([.year, .month], from: date)
        let key = (parts.year ?? 0) * 100 + (parts.month ?? 0)
        if let title = monthTitles[key] { return title }
        let title = date.formatted(.dateTime.month(.wide).year())
        monthTitles[key] = title
        return title
    }
}

// MARK: - Built list

/// Everything one build of the list depends on.
nonisolated struct ItemListInput: Sendable {
    /// What a search or category load returned, with the pane it was loaded for.
    nonisolated struct Source: Sendable {
        var items: [VaultItem] = []
        var matches: [String: VaultSearchMatch] = [:]
        /// Ranked search results instead of letter or date groups.
        var isRanked = false
        /// The category on screen; `.allItems` during a global search, whose results always use
        /// the regular list. Nil until something was loaded (and again after a lock).
        var pane: SidebarSelection?
    }
    var source = Source()
    var organizations: [Organization] = []
    var collections: [OrgCollection] = []
    var options = ItemListOptions()
}

/// The finished middle column: items, rows and lookups that belong together. Built in one go,
/// off the main actor for large vaults, and published as one value, so no view ever sees the
/// items of one list with the rows of another.
nonisolated struct ItemListSnapshot: Sendable {
    /// New for every build, so a view notices another list without comparing its items.
    let id = UUID()
    private(set) var source = ItemListInput.Source()
    var isPartial = false
    private(set) var sections: [ItemListSection] = []
    /// Rows by ID, so menus, bulk actions and codes look rows up in O(1).
    private(set) var rowsByID: [String: ItemListRow] = [:]
    /// Position in `items`, filtered-out items included.
    private(set) var indexByID: [String: Int] = [:]
    /// IDs the search returned (before the list filter); nil without a query.
    private(set) var searchResultIDs: Set<String>?

    var items: [VaultItem] { source.items }
    var pane: SidebarSelection? { source.pane }

    /// Everything shown and looked up is the same (everything else is derived from these), so
    /// publishing `other` again would only make the list view diff itself for nothing.
    func hasSameContent(as other: ItemListSnapshot) -> Bool {
        isPartial == other.isPartial && source.pane == other.source.pane && source.isRanked == other.source.isRanked
            && searchResultIDs == other.searchResultIDs && sections == other.sections
            && source.matches == other.source.matches && source.items == other.source.items
    }

    /// Nothing loaded yet.
    init() {}

    init(_ input: ItemListInput, cache: ItemListRowCache.Session? = nil) {
        source = input.source
        sections = input.source.isRanked
            ? ItemListBuilder.resultSections(for: input.source.items, organizations: input.organizations,
                                             filter: input.options.filter, collections: input.collections,
                                             matches: input.source.matches, cache: cache)
            : ItemListBuilder.sections(for: input.source.items, organizations: input.organizations,
                                       options: input.options, collections: input.collections, cache: cache)
        rowsByID = Dictionary(sections.lazy.flatMap(\.rows).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        indexByID = Dictionary(input.source.items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        searchResultIDs = input.source.isRanked ? Set(input.source.items.map(\.id)) : nil
    }

    func item(id: String) -> VaultItem? { indexByID[id].map { items[$0] } }

    /// Resolve only displayed rows, in source order so merge previews stay stable.
    func visibleSelection(_ ids: Set<String>) -> [VaultItem] {
        guard !ids.isEmpty else { return [] }
        if ids.count > items.count / 4 {
            return items.filter { ids.contains($0.id) && rowsByID[$0.id] != nil }
        }
        return ids.compactMap { rowsByID[$0] == nil ? nil : indexByID[$0] }
            .sorted().map { items[$0] }
    }

    /// Builds off the main actor. Nil when a newer build replaced this one.
    @concurrent static func build(_ input: ItemListInput, cache: ItemListRowCache.Session) async -> ItemListSnapshot? {
        guard !Task.isCancelled else { return nil }
        let snapshot = ItemListSnapshot(input, cache: cache)
        return Task.isCancelled ? nil : snapshot
    }
}

// MARK: - Recently used

/// Most-recent-first item IDs. Only IDs are kept: names and secrets stay in the vault.
nonisolated enum RecentItems {
    static let limit = 10

    static func recording(_ id: String, in ids: [String]) -> [String] {
        Array(([id] + ids.filter { $0 != id }).prefix(limit))
    }

    /// Resolves IDs against the current vault, dropping deleted or missing items.
    static func resolve(_ ids: [String], in itemsByID: [String: VaultItem]) -> [VaultItem] {
        ids.compactMap { itemsByID[$0] }.filter { !$0.isDeleted }
    }
}

// MARK: - Custom field naming and order

nonisolated enum CustomFieldNaming {
    static func baseName(for type: CustomFieldType) -> String {
        switch type {
        case .text: "Text"
        case .hidden: "Hidden"
        case .boolean: "Checkbox"
        case .linked: "Linked"
        }
    }

    /// "Text", then "Text 2", "Text 3"… so new fields never share a name.
    static func nextName(for type: CustomFieldType, existing: [String]) -> String {
        let base = baseName(for: type)
        let taken = Set(existing)
        guard taken.contains(base) else { return base }
        var number = 2
        while taken.contains("\(base) \(number)") { number += 1 }
        return "\(base) \(number)"
    }

    /// Swaps the field at `visible[position]` with its visible neighbour. Reserved metadata and
    /// template fields that sit between them in storage keep their places.
    static func move(_ fields: inout [DraftCustomField], visible: [Int], position: Int, by offset: Int) {
        let target = position + offset
        guard visible.indices.contains(position), visible.indices.contains(target),
              fields.indices.contains(visible[position]), fields.indices.contains(visible[target]) else { return }
        fields.swapAt(visible[position], visible[target])
    }
}

// MARK: - Duplicate

/// The draft itself comes from `ItemDuplicate.draft(from:)` in the Domain layer.
nonisolated enum DuplicateNotice {
    static let text = "This is an unsaved copy. Passkeys and attachments are not copied."
}

// MARK: - Collection permissions

/// What the user may do with one item, from its organization collections. Computed once per
/// list refresh (stored on each row) or once per detail render, never per row body.
nonisolated struct ItemPermissions: Equatable {
    private var certificate = false
    var edit = true
    var viewSecrets = true
    var delete = true
    var restore = true

    static let full = ItemPermissions()
    static let readOnlyReason = "Read-only collection"
    static let hiddenSecretsReason = "Passwords are hidden in this collection"

    init(edit: Bool = true, viewSecrets: Bool = true, delete: Bool = true, restore: Bool = true) {
        self.edit = edit
        self.viewSecrets = viewSecrets
        self.delete = delete
        self.restore = restore
    }

    init(item: VaultItem, collections: [OrgCollection]) {
        self.init(item: item, collections: CollectionIndex(collections))
    }

    /// Four rules over the same collections: callers with many items pass one shared index.
    init(item: VaultItem, collections: CollectionIndex) {
        certificate = item.isCertificate
        edit = item.canEdit(in: collections)
        viewSecrets = item.canViewPassword(in: collections)
        delete = item.canDelete(in: collections)
        restore = item.canRestore(in: collections)
    }

    /// Restoring an earlier password both reveals it and changes the item.
    var canRestorePassword: Bool { edit && viewSecrets }

    /// Why `action` cannot run for this item, or nil when it can. Menus show the reason;
    /// keyboard shortcuts report it instead of failing after the request.
    func blockedReason(for action: VaultMenuAction) -> String? {
        if certificate {
            switch action {
            case .favorite, .duplicate: return Self.readOnlyReason
            default: break
            }
        }
        return switch action {
        case .password, .code, .duplicate:
            viewSecrets ? nil : Self.hiddenSecretsReason
        case .edit:
            // The editor shows the password, so hidden passwords also keep the editor closed.
            !edit ? Self.readOnlyReason : (viewSecrets ? nil : Self.hiddenSecretsReason)
        case .share, .changeIcon, .removeIcon:
            edit ? nil : Self.readOnlyReason
        case .trash:
            delete ? nil : Self.readOnlyReason
        case .restore:
            restore ? nil : Self.readOnlyReason
        case .archive, .unarchive:
            edit ? nil : Self.readOnlyReason
        // Filling stays allowed where passwords are hidden (`VaultItem.offersAutoFill`).
        case .openWebsite, .openAndFill, .username, .website, .favorite:
            nil
        case .showHistory:
            // Earlier secrets stay behind the item's secret gate inside the history views.
            nil
        }
    }
}

// MARK: - New item placement

/// Where a new item goes when it is created with a sidebar folder or collection selected.
nonisolated enum NewItemPlacement: Equatable {
    case collection(String)
    /// A personal item, optionally in a folder.
    case folder(String?)

    /// A read-only collection cannot take new items (the server refuses the save), so the
    /// editor starts as a personal item there instead of failing only at Save. An ID that is
    /// a collection is never passed on as a folder ID.
    static func resolve(contextId: String?, collections: [OrgCollection]) -> NewItemPlacement {
        guard let contextId else { return .folder(nil) }
        guard let collection = collections.first(where: { $0.id == contextId }) else { return .folder(contextId) }
        return collection.readOnly ? .folder(nil) : .collection(contextId)
    }
}

// MARK: - Search operators

/// Words the search understands besides plain text (see `VaultSearchQuery`), for help text,
/// suggestions and highlighting.
nonisolated enum SearchOperators {
    static let keys: Set<String> = ["type", "folder", "url", "user", "tag", "has", "is"]

    static let help = """
        Searches names, usernames, websites, notes and fields. Narrow with type:login, \
        folder:Work, url:example.com, user:alice, tag:Work (and tags under it), has:otp, \
        has:passkey, has:attachment, is:favorite or is:shared. Put a phrase in quotes.
        """

    /// Short lines for menus, which do not wrap.
    static let helpLines = [
        "type:login  type:card  type:note",
        "folder:Work  url:example.com  user:alice",
        "tag:Work  tag:Work/Clients  tag:\"Two Words\"",
        "has:otp  has:passkey  has:attachment",
        "is:favorite  is:shared  \"exact phrase\"",
    ]

    nonisolated struct Suggestion: Hashable, Identifiable {
        /// The whole query after choosing the suggestion.
        let completion: String
        let title: String
        let symbol: String
        var id: String { completion }
    }

    static let fixed: [(token: String, title: String, symbol: String)] = [
        ("type:login", "Logins", "key"), ("type:card", "Cards", "creditcard"),
        ("type:identity", "Identities", "person.crop.rectangle"), ("type:note", "Secure Notes", "note.text"),
        ("type:ssh", "SSH Keys", "terminal"),
        ("has:otp", "Has a one-time code", "clock"), ("has:passkey", "Has a passkey", "person.badge.key"),
        ("has:attachment", "Has attachments", "paperclip"),
        ("is:favorite", "Favorites", "star"), ("is:shared", "Shared items", "person.2"),
    ]

    /// Preserve quoted terms (including operator-looking text) when editing filters.
    static func filterParts(in query: String) -> [String] {
        var parts: [String] = []
        var part = ""
        var closing: Character?
        let quotes: [Character: Character] = ["\"": "\"", "“": "”", "「": "」", "『": "』"]
        for c in query {
            if let end = closing {
                if c == end || c == "\"" { closing = nil }
            } else if c.isWhitespace {
                if !part.isEmpty { parts.append(part); part = "" }
                continue
            } else { closing = quotes[c] }
            part.append(c)
        }
        if !part.isEmpty { parts.append(part) }
        return parts
    }

    static func toggling(_ token: String, in query: String) -> String {
        var parts = filterParts(in: query)
        let remove = parts.contains { $0.lowercased() == token }
        parts.removeAll { word in
            let key = word.lowercased()
            return key == token || (token.hasPrefix("type:") && key.hasPrefix("type:") &&
                                    fixed.contains { $0.token == key })
        }
        if !remove { parts.insert(token, at: 0) }
        return parts.joined(separator: " ")
    }

    /// Resolve metadata only for the operator being edited. Keep quoted names together.
    static func suggestions(for query: String, folderNames: @autoclosure () -> [String],
                            tagNames: @autoclosure () -> [String] = [], limit: Int = 8) -> [Suggestion] {
        guard limit > 0 else { return [] }
        var start = query.startIndex
        var quoted = false
        for i in query.indices {
            let c = query[i]
            if c == "\"" { quoted.toggle() }
            else if c.isWhitespace && !quoted { start = query.index(after: i) }
        }
        let raw = query[start...].lowercased()
        guard !raw.hasPrefix("\""), raw.contains(":") ||
                (raw.count >= 2 && keys.contains { $0.hasPrefix(raw) }) else { return [] }
        let word = raw.replacingOccurrences(of: "\"", with: "")
        let head = String(query[..<start])
        var results: [Suggestion] = []
        var seen = Set<String>()
        func offer(_ token: String, _ title: String, _ symbol: String) {
            let lower = token.lowercased()
            guard lower != raw, lower.replacingOccurrences(of: "\"", with: "").hasPrefix(word),
                  seen.insert(lower).inserted else { return }
            results.append(Suggestion(completion: head + token + " ", title: title, symbol: symbol))
        }
        for candidate in fixed {
            offer(candidate.token, candidate.title, candidate.symbol)
            if results.count == limit { return results }
        }
        for key in ["folder:", "tag:"] where key.hasPrefix(word) || word.hasPrefix(key) {
            let folder = key == "folder:"
            for name in folder ? folderNames() : tagNames() {
                guard !name.isEmpty, !name.contains("\"") else { continue }
                let value = name.contains(where: \.isWhitespace) ? "\"\(name)\"" : name
                offer(key + value, (folder ? "In " : "Tagged ") + name, folder ? "folder" : "tag")
                if results.count == limit { return results }
            }
        }
        return results
    }

}

// MARK: - Item metadata index

/// Links between items (related items, "Sign in with" targets), built once per vault change
/// instead of on every selection. Lookups for one item are then dictionary reads.
/// The vault list with everything derived from it, built together off the main actor.
nonisolated struct VaultMetadataSnapshot: Sendable {
    let items: [VaultItem]
    let byID: [String: VaultItem]
    let index: ItemMetadataIndex
    #if os(iOS)
    let homeFavorites: [VaultItem]
    #endif
    let tagTree: [ItemTagNode]

    init(items: [VaultItem]) {
        self.items = items
        byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        index = ItemMetadataIndex(items: items)
        #if os(iOS)
        homeFavorites = items.filter { $0.isFavorite && $0.isInActiveVault }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        #endif
        tagTree = ItemTags.tree(of: items)
    }
}

nonisolated struct ItemMetadataIndex: Sendable {
    private(set) var itemsByID: [String: VaultItem] = [:]
    private(set) var metadata: [String: ItemMetadata] = [:]
    /// Item IDs that list the key in their related items.
    private var relatedFrom: [String: [String]] = [:]
    /// Item IDs that sign in with the key.
    private var dependentsOf: [String: [String]] = [:]

    init() {}

    /// Reads with one field configuration (Settings > Custom Fields): taken once here, not per
    /// item, because it sits behind a lock. Rebuilt when the configuration changes.
    init(items: [VaultItem], configuration: FieldIntegrationSettings = FieldIntegrations.current) {
        for item in items where !item.isDeleted {
            let meta = ItemMetadata(fields: item.metadataFields, configuration: configuration)
            itemsByID[item.id] = item
            metadata[item.id] = meta
            for related in meta.relatedIDs where related != item.id { relatedFrom[related, default: []].append(item.id) }
            if let target = meta.signInItemID { dependentsOf[target, default: []].append(item.id) }
        }
    }

    /// Items linked either way, by name.
    func related(to item: VaultItem) -> [VaultItem] {
        // The indexed metadata matches the index's configuration; an item not indexed (new,
        // deleted) is read with the current one.
        var ids = (metadata[item.id] ?? item.itemMetadata).relatedIDs + (relatedFrom[item.id] ?? [])
        var seen = Set<String>()
        ids = ids.filter { $0 != item.id && seen.insert($0).inserted }
        return ids.compactMap { itemsByID[$0] }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Items that use `id` to sign in, by name.
    func dependents(of id: String) -> [VaultItem] {
        (dependentsOf[id] ?? []).compactMap { itemsByID[$0] }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

// MARK: - Sign-in providers

/// "Sign in with" providers the Safari flow recognises (SafariExtension/SafariSignInRules.swift),
/// with the provider's own account page for the detail pane's link.
nonisolated enum SignInProviders {
    static let websites: [(name: String, url: String)] = [
        ("Google", "https://accounts.google.com"),
        ("Apple", "https://account.apple.com"),
        ("Microsoft", "https://account.microsoft.com"),
        ("GitHub", "https://github.com/login"),
        ("Facebook", "https://www.facebook.com"),
        ("Kakao", "https://accounts.kakao.com"),
        ("NAVER", "https://nid.naver.com"),
        ("LINE", "https://access.line.me"),
    ]

    static var names: [String] { websites.map(\.name) }

    /// The provider's page, case-insensitively by name; nil for unknown providers.
    static func website(for provider: String) -> URL? {
        websites.first { $0.name.caseInsensitiveCompare(provider) == .orderedSame }.flatMap { URL(string: $0.url) }
    }

    /// The first web address of a linked login, used when the item signs in with another item.
    static func website(of item: VaultItem) -> URL? {
        guard case .login(let login) = item.content else { return nil }
        for uri in login.uris where LoginLink.classify(uri.uri) == .web {
            let address = uri.uri.contains("://") ? uri.uri : "https://" + uri.uri
            if let url = URL(string: address), url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http" {
                return url
            }
        }
        return nil
    }
}

/// Small, session-only pane cache. Its epoch prevents a cancelled build repopulating it after lock.
nonisolated struct ItemListPaneCache {
    private(set) var generation = 0
    private struct Key: Hashable {
        let pane: SidebarSelection
        let options: ItemListOptions
    }
    private var recency: [Key] = []
    private var rowCount = 0
    private var refreshing = false
    /// `day` is the start of the day the snapshot was built: date-sorted panes title their
    /// sections "Today" and "Yesterday", which are wrong once the day has turned.
    private var entries: [Key: (snapshot: ItemListSnapshot, revision: Int, day: Date)] = [:]
    private var collections: [OrgCollection] = []
    private var organizations: [Organization] = []
    private var configurationRevision = -1

    mutating func configure(collections: [OrgCollection], organizations: [Organization], revision: Int) {
        if self.collections != collections || self.organizations != organizations || configurationRevision != revision {
            removeAll()
            self.collections = collections
            self.organizations = organizations
            configurationRevision = revision
        }
    }

    mutating func snapshot(for pane: SidebarSelection, options: ItemListOptions, revision: Int = 0,
                           now: Date = Date(), calendar: Calendar = .current) -> ItemListSnapshot? {
        let key = Key(pane: pane, options: options)
        guard !refreshing, let entry = entries[key], entry.revision == revision else { return nil }
        guard options.sort == .name || entry.day == calendar.startOfDay(for: now) else {
            remove(key)
            return nil
        }
        recency.removeAll { $0 == key }
        recency.append(key)
        return entry.snapshot
    }

    /// A new revision can arrive before the UI receives its metadata notification.
    /// Only reuse a complete name-sorted snapshot backed by the exact same immutable array.
    mutating func reusable(for input: ItemListInput, revision: Int) -> ItemListSnapshot? {
        guard let pane = input.source.pane, !input.source.isRanked, input.options.sort == .name,
              let cached = snapshot(for: pane, options: input.options, revision: revision),
              cached.items.count == input.source.items.count else { return nil }
        let same = cached.items.withUnsafeBufferPointer { old in
            input.source.items.withUnsafeBufferPointer { old.baseAddress == $0.baseAddress }
        }
        return same ? cached : nil
    }

    mutating func store(_ snapshot: ItemListSnapshot, options: ItemListOptions, generation: Int, revision: Int = 0,
                        now: Date = Date(), calendar: Calendar = .current) {
        let count = snapshot.items.count
        guard !refreshing, count <= 12_000, generation == self.generation, let pane = snapshot.pane,
              !snapshot.isPartial, !snapshot.source.isRanked else { return }
        let key = Key(pane: pane, options: options)
        remove(key)
        while entries.count >= 8 || rowCount + count > 12_000 {
            guard let oldest = recency.first else { return }
            remove(oldest)
        }
        recency.append(key)
        entries[key] = (snapshot, revision, calendar.startOfDay(for: now))
        rowCount += count
    }

    private mutating func remove(_ key: Key) {
        guard let removed = entries.removeValue(forKey: key) else { return }
        recency.removeAll { $0 == key }
        rowCount -= removed.snapshot.items.count
    }

    /// Hide snapshots during a refresh. Unchanged active items can reuse their panes.
    /// Trash and Archive are outside the active metadata comparison.
    mutating func beginRefresh() {
        generation &+= 1
        refreshing = true
        for key in recency where key.pane == .trash || key.pane == .archive { remove(key) }
    }

    mutating func endRefresh(revision: Int) {
        for key in recency where entries[key]?.revision != revision { remove(key) }
        refreshing = false
    }

    mutating func reset() {
        removeAll()
        collections.removeAll()
        organizations.removeAll()
        configurationRevision = -1
    }

    mutating func removeAll() {
        generation &+= 1
        entries.removeAll()
        recency.removeAll()
        rowCount = 0
        refreshing = false
    }
}

nonisolated extension ItemListInput {
    /// Repository name order and search ranking already put the first visible items first.
    /// Date and reverse sorts need the complete set before choosing a prefix.
    @concurrent func buildFirstBatch(cache: ItemListRowCache.Session) async -> ItemListSnapshot? {
        guard !Task.isCancelled, let input = firstBatch() else { return nil }
        var snapshot = ItemListSnapshot(input, cache: cache)
        snapshot.isPartial = true
        return Task.isCancelled ? nil : snapshot
    }

    func firstBatch(limit: Int = 80) -> ItemListInput? {
        guard source.items.count > limit, source.isRanked || (options.sort == .name && !options.descending) else { return nil }
        var batch = self
        if source.isRanked {
            let filter = options.filter
            batch.source.items = Array(source.items.lazy.filter(filter.includes).prefix(limit))
        } else {
            let kept = options.filter == .all ? source.items : source.items.filter(options.filter.includes)
            let groups = Dictionary(grouping: kept) { ItemListBuilder.letter(for: $0.name) }
            let letters = groups.keys.sorted { lhs, rhs in
                if lhs == "#" { return false }
                if rhs == "#" { return true }
                return lhs < rhs
            }
            batch.source.items = Array(letters.lazy.flatMap { groups[$0] ?? [] }.prefix(limit))
        }
        return batch
    }
}
