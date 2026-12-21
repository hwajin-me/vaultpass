import Foundation

/// The iCloud key-value store, behind a protocol so tests use memory. Shared by settings sync and
/// the encrypted activity history, in the app and in the AutoFill extension.
@MainActor
protocol SettingsKeyValueStore: AnyObject {
    var onExternalChange: (@MainActor () -> Void)? { get set }
    func data(forKey key: String) -> Data?
    func set(_ data: Data, forKey key: String)
    func remove(forKey key: String)
    func synchronize() -> Bool
    func keys(withPrefix prefix: String) -> [String]
}

@MainActor
final class UbiquitousSettingsStore: SettingsKeyValueStore {
    var onExternalChange: (@MainActor () -> Void)?
    private let store: NSUbiquitousKeyValueStore
    private nonisolated(unsafe) var observer: NSObjectProtocol?

    init(store: NSUbiquitousKeyValueStore = .default) {
        self.store = store
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onExternalChange?() }
        }
    }

    func data(forKey key: String) -> Data? { store.data(forKey: key) }
    func set(_ data: Data, forKey key: String) { store.set(data, forKey: key) }
    func remove(forKey key: String) { store.removeObject(forKey: key) }
    func synchronize() -> Bool { store.synchronize() }
    func keys(withPrefix prefix: String) -> [String] {
        store.dictionaryRepresentation.keys.filter { $0.hasPrefix(prefix) }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}
