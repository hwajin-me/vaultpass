import Combine
import Foundation

/// Each review session owns a separate, disposable in-memory vault.
@MainActor
final class ReviewDemoStore: ObservableObject {
    enum Account: String, CaseIterable {
        case alex = "Alex · Atlas", sam = "Sam · Atlas", home = "Alex · Home"
        var server: String { self == .home ? "home.example" : "vault.atlas.example" }
        var email: String { self == .sam ? "sam@atlas.example" : "alex@atlas.example" }
    }

    enum Scope: String, CaseIterable {
        case personal = "Personal", team = "Atlas Team", finance = "Finance", bulk = "Large Vault"
    }

    @Published private(set) var items: [VaultItem] = []
    private(set) var account = Account.alex
    private(set) var scope = Scope.personal
    private(set) var signedIn: Set<Account> = [.alex]
    private var personal: [Account: [VaultItem]] = [:]
    private var shared: [Scope: [VaultItem]] = [:]
    private var searchCache = VaultSearchCache()
    private var preparedIndex: VaultSearchIndex?
    private(set) var indexing = Progress(totalUnitCount: 0)
    private var indexTask: Task<VaultSearchIndex, Never>?
    private(set) var revision = 0
    @Published private(set) var hundredThousandQA = false
    @Published private(set) var loadingSamples = false
    private(set) var selectionRevision = 0
    private var qaLoadedRevision: Int?
    private var qaEdits: [String: [String: VaultItem]] = [:]
    private var qaRemoved: [String: Set<String>] = [:]
    private var qaKey: String { scope == .personal ? account.rawValue : scope.rawValue }

    var scopes: [Scope] {
        switch account {
        case .alex: Scope.allCases
        case .sam: [.personal, .team]
        case .home: [.personal]
        }
    }
    var writable: Bool { scope != .bulk && !(scope == .team && account == .sam) }

    /// Only the active vault retains generated rows; edits survive switching as sparse overlays.
    func enableHundredThousandQA() {
        guard !hundredThousandQA else { return }
        hundredThousandQA = true
        select(scope)
    }

    init() { reset() }

    func reset() {
        hundredThousandQA = false
        loadingSamples = false
        qaEdits.removeAll()
        qaRemoved.removeAll()
        account = .alex
        signedIn = [.alex]
        personal = [.alex: Self.samples() + DemoSamples.generate(count: 95, prefix: "Atlas"),
                    .sam: DemoSamples.generate(count: 60, prefix: "Sam"),
                    .home: DemoSamples.generate(count: 80, prefix: "Home")]
        shared = [.team: DemoSamples.generate(count: 120, prefix: "Team"),
                  .finance: DemoSamples.generate(count: 40, prefix: "Finance")]
        select(.personal)
    }

    func login(_ target: Account) {
        signedIn.insert(target)
        account = target
        select(.personal)
    }

    func signOut() {
        guard let next = Account.allCases.first(where: { $0 != account && signedIn.contains($0) }) else { return }
        signedIn.remove(account)
        login(next)
    }

    func select(_ target: Scope) {
        guard scopes.contains(target) else { return }
        selectionRevision &+= 1
        scope = target
        if target == .bulk {
            replace(shared[target] ?? [])
            return
        }
        let source = target == .personal ? personal[account] : shared[target]
        replace((source ?? []).map(scoped))
    }

    func loadLargeVault() async {
        if hundredThousandQA {
            guard qaLoadedRevision != revision else { return }
            let generation = revision
            loadingSamples = true
            let base = items
            let edits = qaEdits[qaKey] ?? [:]
            let removed = qaRemoved[qaKey] ?? []
            let collection = scope == .team || scope == .finance ? scope.rawValue : nil
            let canEdit = writable
            let build = Task.detached(priority: .userInitiated) {
                var combined = base
                combined.reserveCapacity(base.count + 100_000)
                let samples = DemoSamples.generate(count: 100_000, prefix: "QA", stableIDs: true,
                                                   collection: collection, canEdit: canEdit)
                guard !Task.isCancelled else { return [VaultItem]() }
                combined.append(contentsOf: samples)
                guard !edits.isEmpty || !removed.isEmpty else { return combined }
                var remaining = edits
                combined = combined.compactMap { row in
                    removed.contains(row.id) ? nil : remaining.removeValue(forKey: row.id) ?? row
                }
                combined.append(contentsOf: remaining.values)
                return combined
            }
            var combined = await withTaskCancellationHandler { await build.value } onCancel: { build.cancel() }
            guard generation == revision else { return }
            loadingSamples = false
            guard !Task.isCancelled else { return }
            if collection != nil && !edits.isEmpty {
                for i in combined.indices where edits[combined[i].id] != nil { combined[i] = scoped(combined[i]) }
            }
            replace(combined)
            qaLoadedRevision = revision
            return
        }
        guard scope == .bulk, items.isEmpty else { return }
        let generation = revision
        let rows = await Task.detached(priority: .userInitiated) {
            DemoSamples.generate(count: 10_000, prefix: "Load")
        }.value
        guard !Task.isCancelled, generation == revision, scope == .bulk else { return }
        shared[.bulk] = rows
        replace(rows)
        _ = await prepareSearch()
    }

    private func scoped(_ item: VaultItem) -> VaultItem {
        guard scope == .team || scope == .finance else { return item }
        return VaultItem(id: item.id, name: item.name, isFavorite: item.isFavorite, isDeleted: false,
                         creationDate: item.creationDate, revisionDate: item.revisionDate, content: item.content,
                         organizationId: "atlas", collectionIds: [scope.rawValue],
                         access: ItemAccess(edit: writable, delete: writable))
    }

    private func replace(_ rows: [VaultItem]) {
        revision += 1
        qaLoadedRevision = nil
        loadingSamples = false
        searchCache.removeAll()
        preparedIndex = nil
        cancelPreparation()
        items = rows
    }

    func cancelPreparation() {
        indexTask?.cancel()
        indexTask = nil
        indexing = Progress(totalUnitCount: 0)
    }

    // Build once on first search for this revision. Typing cancels the scan,
    // without repeatedly rebuilding a large vault while the user is typing.
    func prepareSearch() async -> VaultSearchIndex {
        if let preparedIndex { return preparedIndex }
        if let indexTask { return await indexTask.value }
        let generation = revision
        let rows = items
        let meter = Progress(totalUnitCount: Int64(rows.count))
        indexing = meter
        let build = Task.detached(priority: .userInitiated) {
            if rows.count >= 8192 {
                return await VaultSearchIndex.sampleIndex(rows) { count in
                    meter.completedUnitCount = Int64(count)
                }
            }
            var index = VaultSearchIndex()
            guard !Task.isCancelled else { return index }
            index.rebuild(items: rows, folders: [], collections: [], organizations: [],
                          configuration: .init(), integrationsRevision: 0, discardIfCancelled: true)
            return index
        }
        indexTask = build
        let index = await build.value
        if generation == revision && !build.isCancelled {
            preparedIndex = index
            indexTask = nil
        }
        return index
    }

    func search(_ query: String, favorites: Bool) async -> [VaultItem] {
        let generation = revision
        let rows = items
        let parsed = VaultSearchQuery(query)
        let scope: SidebarSelection = favorites ? .favorites : .allItems
        guard !Task.isCancelled else { return [] }
        if let hit = searchCache.lookup(parsed, in: scope, index: preparedIndex) { return hit.items }
        let epoch = searchCache.generation
        let index = parsed.isEmpty ? VaultSearchIndex() : await prepareSearch()
        guard generation == revision, !Task.isCancelled else { return [] }
        guard parsed.isEmpty || rows.isEmpty || index.count > 0 else { return [] }
        let scan = Task.detached(priority: .userInitiated) {
            let candidates = favorites ? rows.filter(\.isFavorite) : rows
            return (try? index.search(parsed, in: candidates)) ?? .empty
        }
        let result = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        guard generation == revision, !Task.isCancelled else { return [] }
        searchCache.insert(result, for: parsed, in: scope, generation: epoch)
        return result.items
    }

    private func commit(_ rows: [VaultItem], id: String, updated: VaultItem?) {
        if hundredThousandQA {
            if let updated {
                qaEdits[qaKey, default: [:]][id] = updated
                qaRemoved[qaKey]?.remove(id)
            } else {
                qaEdits[qaKey]?[id] = nil
                qaRemoved[qaKey, default: []].insert(id)
            }
        } else if scope == .personal {
            personal[account] = rows
        } else {
            shared[scope] = rows
        }
        guard let index = preparedIndex else {
            let wasLoaded = qaLoadedRevision == revision
            replace(rows)
            if wasLoaded { qaLoadedRevision = revision }
            return
        }
        searchCache.changed([(id, updated)], index: index)
        if let updated {
            guard preparedIndex?.update(updated, configuration: .init(), integrationsRevision: 0) == true else {
                replace(rows)
                return
            }
        } else {
            preparedIndex?.remove(id: id)
        }
        let wasLoaded = qaLoadedRevision == revision
        revision += 1
        if wasLoaded { qaLoadedRevision = revision }
        items = rows
    }

    @discardableResult
    func save(_ draft: DraftVaultItem) throws -> VaultItem {
        guard writable else { throw CocoaError(.fileWriteNoPermission) }
        let item = scoped(VaultItem(draft))
        var rows = items
        if let index = rows.firstIndex(where: { $0.id == item.id }) { rows[index] = item }
        else { rows.append(item) }
        commit(rows, id: item.id, updated: item)
        return item
    }

    func remove(_ id: String) {
        guard writable else { return }
        commit(items.filter { $0.id != id }, id: id, updated: nil)
    }

    func toggleFavorite(_ id: String) {
        guard writable, let item = items.first(where: { $0.id == id }) else { return }
        var draft = DraftVaultItem(item)
        draft.isFavorite.toggle()
        _ = try? save(draft)
    }

    private static func samples() -> [VaultItem] {
        let now = Date()
        func sample(_ name: String, favorite: Bool = false, _ content: ItemContent) -> VaultItem {
            VaultItem(id: UUID().uuidString, name: name, isFavorite: favorite, isDeleted: false,
                      creationDate: now, revisionDate: now, content: content)
        }

        let email = "alex@atlas.example"
        // Intentional reuse for the security report.
        let password = "Demo-Orbit-47!Maple"
        var directory = CustomFieldSectionDraft([])
        directory.addActiveDirectory()
        let values = [
            "Domain": "atlas.example",
            "LDAP Server": "dc01.atlas.example",
            "Port": "636",
            "Base DN": "DC=atlas,DC=example",
            "Bind DN": "CN=Alex Reed,OU=People,DC=atlas,DC=example",
            "User Principal Name": email,
            "sAMAccountName": "areed"
        ]
        let fields = directory.fields().map { field in
            var populated = field
            if let value = values[field.name] { populated.value = value }
            return populated.customField
        }

        return [
            sample("Atlas Workspace", favorite: true, .login(LoginContent(
                username: email, password: password,
                uris: [LoginURI(uri: "https://workspace.atlas.example", matchType: nil)],
                totp: "JBSWY3DPEHPK3PXP", notes: "Team projects and calendars.", customFields: []
            ))),
            sample("Active Directory LDAP", .login(LoginContent(
                username: "areed", password: password,
                uris: [LoginURI(uri: "https://directory.atlas.example", matchType: nil)],
                totp: nil, notes: nil, customFields: fields
            ))),
            sample("Travel Visa", .card(CardContent(
                cardholderName: "Alex Reed", brand: "Visa", number: "4242424242424242",
                expMonth: "09", expYear: "2032", code: "123", notes: nil, customFields: []
            ))),
            sample("Work profile", .identity(IdentityContent(
                title: nil, firstName: "Alex", middleName: nil, lastName: "Reed",
                address1: "42 Example Avenue", address2: nil, address3: nil,
                city: "Portland", state: "OR", postalCode: "97205", country: "United States",
                company: "Atlas Studio", email: email, phone: "+1 503 555 0142",
                ssn: nil, username: "areed", passportNumber: nil, licenseNumber: nil,
                notes: nil, customFields: []
            ))),
            sample("Studio locker", .secureNote(SecureNoteContent(
                notes: "Second floor, locker 18.\nCombination: 32–14–08", customFields: []
            )))
        ]
    }
}

/// Fictional bulk samples, independent of UI actor state.
nonisolated enum DemoSamples {
    nonisolated static func generate(count: Int, prefix: String, stableIDs: Bool = false,
                                     collection: String? = nil, canEdit: Bool = true) -> [VaultItem] {
        guard count > 0 else { return [] }
        let now = Date()
        let domain = prefix == "Home" ? "home.example" : "atlas.example"
        let people = [
            ("민서", "김", "Seoul", "South Korea"),
            ("Yuki", "Tanaka", "Tokyo", "Japan"),
            ("Sofía", "García", "Madrid", "Spain"),
            ("Amélie", "Martin", "Lyon", "France"),
            ("ليلى", "حسن", "Amman", "Jordan"),
            ("Arjun", "Mehta", "Pune", "India"),
            ("Chloé", "Dubois", "Montréal", "Canada"),
            ("Lukas", "Müller", "Berlin", "Germany")
        ]
        let services = ["Bank", "Workspace", "Library", "Travel", "Garden", "Studio", "Journal", "Market"]
        let passwords = ["Demo-Orbit-47!Maple", "short", "Fictional-River-92!Cloud", "demo123", "Lantern!Meadow!72"]
        var items: [VaultItem] = []
        items.reserveCapacity(count)

        for offset in 0..<count {
            if offset & 255 == 0 && Task.isCancelled { return [] }
            let index = offset + 1
            let digits = String(index)
            let padded = String(repeating: "0", count: max(0, 5 - digits.count)) + digits
            let person = people[(offset / 4 + offset) % people.count]
            let service = services[(offset / 4) % services.count]
            let email = "member\(index)@\(domain)"
            let content: ItemContent
            let label: String

            switch offset % 4 {
            case 0:
                label = service
                content = .login(LoginContent(
                    username: email, password: passwords[(offset / 4) % passwords.count],
                    uris: [LoginURI(uri: "https://service\(index).\(domain)", matchType: nil)],
                    totp: offset % 100 == 0 ? "JBSWY3DPEHPK3PXP" : nil,
                    notes: "Fictional \(service.lowercased()) account for \(person.0) \(person.1).",
                    customFields: []
                ))
            case 1:
                label = "\(service) notes"
                content = .secureNote(SecureNoteContent(
                    notes: "Demo journal — \(person.2)\nProject \(index): reserve the community room.\n메모 · Notes · Notas",
                    customFields: []
                ))
            case 2:
                label = "\(service) card"
                content = .card(CardContent(
                    cardholderName: "\(person.0) \(person.1)",
                    brand: offset % 8 == 2 ? "Visa" : "Mastercard",
                    number: offset % 8 == 2 ? "4242424242424242" : "5555555555554444",
                    expMonth: String((offset % 12) + 1),
                    expYear: offset % 12 == 2 ? "2020" : "2035",
                    code: String(100 + offset % 900),
                    notes: "Fictional test card; not for payments.", customFields: []
                ))
            default:
                label = "\(person.0) \(person.1) profile"
                content = .identity(IdentityContent(
                    title: nil, firstName: person.0, middleName: nil, lastName: person.1,
                    address1: "\(index) Example Lane", address2: nil, address3: nil,
                    city: person.2, state: nil, postalCode: nil, country: person.3,
                    company: "\(service) Example Studio", email: email, phone: nil,
                    ssn: nil, username: "member\(index)", passportNumber: nil, licenseNumber: nil,
                    notes: "Fictional review identity.", customFields: []
                ))
            }

            items.append(VaultItem(
                id: stableIDs ? "review-qa-\(index)" : UUID().uuidString, name: "\(prefix) \(padded) \(label)",
                isFavorite: offset % 7 == 0, isDeleted: false,
                creationDate: now, revisionDate: now, content: content,
                organizationId: collection == nil ? nil : "atlas", collectionIds: collection.map { [$0] } ?? [],
                access: ItemAccess(edit: canEdit, delete: canEdit)
            ))
        }
        return items
    }
}
