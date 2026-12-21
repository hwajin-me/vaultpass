import Foundation

/// History travels separately from non-secret settings. Values are available only while unlocked.
nonisolated enum HistoryList: String, CaseIterable, Codable { case search, viewed, used }

/// How much of each list is kept. Searches keep a long record for searching again; the item
/// lists stay short, as only their newest rows are ever shown.
nonisolated enum HistoryLimits {
    static let searches = 200
    static let items = 10
    /// The 10 newest searches show as labels to search again.
    static let shownSearches = 10
    /// The values of one list stay within this many bytes, so a device's sealed record of all
    /// three lists stays under the 65,536-byte cap.
    static let listBytes = 40_000

    static func count(_ list: HistoryList) -> Int { list == .search ? searches : items }
}

nonisolated struct HistorySnapshot: Equatable {
    var search: [String] = []
    var viewed: [String] = []
    var used: [String] = []
}

@MainActor
protocol ActivityHistoryRepository: AnyObject {
    var enabled: Bool { get }
    /// The lists as last read; empty until the history has opened.
    var snapshot: HistorySnapshot { get }
    var onReady: ((Bool) -> Void)? { get set }
    var onSnapshot: ((HistorySnapshot) -> Void)? { get set }
    var onError: ((String?) -> Void)? { get set }
    func setEnabled(_ value: Bool)
    func open(_ account: Account)
    func close()
    func record(_ value: String, in list: HistoryList)
    func recordViewed(_ id: String)
    func remove(_ value: String, from list: HistoryList)
    func clear(_ lists: [HistoryList])
}

extension ActivityHistoryRepository {
    func recordViewed(_ id: String) { record(id, in: .viewed) }
}
