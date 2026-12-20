import Foundation

/// History travels separately from non-secret settings. Values are available only while unlocked.
nonisolated enum HistoryList: String, CaseIterable, Codable { case search, viewed, used }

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
    func remove(_ value: String, from list: HistoryList)
    func clear(_ lists: [HistoryList])
}
