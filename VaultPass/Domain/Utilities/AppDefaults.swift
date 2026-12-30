import Foundation

/// The preferences store for code that cannot receive one by injection.
///
/// Unit tests run inside the app process and share its bundle identifier, so writing to
/// `UserDefaults.standard` there changes the developer's real VaultPass preferences (it used to
/// switch Touch ID unlock off) and lets parallel test hosts overwrite each other.
/// Under XCTest, debug builds therefore use a store that never reaches disk.
nonisolated enum AppDefaults {
    nonisolated(unsafe) static let store: UserDefaults = {
        #if DEBUG
        if isTesting { return InMemoryDefaults() }
        if FixtureIsolation.isActive { return FixtureIsolation.defaults }
        #endif
        return .standard
    }()

    /// A store for one test double; the shared `store` would leak state between tests.
    static func ephemeral() -> UserDefaults {
        #if DEBUG
        InMemoryDefaults()
        #else
        .standard
        #endif
    }

    /// Local item field history (Settings > Security). On unless the user turns it off;
    /// turning it off stops recording and keeps what is already stored.
    static let itemHistoryEnabledKey = "itemHistoryEnabled"
    static var itemHistoryEnabled: Bool { (store.object(forKey: itemHistoryEnabledKey) as? Bool) ?? true }

    static var isTesting: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
}

/// Whether this process is a fixture run (any `--ui-test…` launch argument).
///
/// Security goal: a Debug build shares VaultPass's bundle identifier, App Group and keychain
/// access group with the copy the user relies on. A fixture run once showed the real server
/// and email on its sign-in form, macOS AutoFill filled the saved master password and the
/// sign-in went to the real server. While this is true, `AppContainer` wires only in-memory
/// and temporary stores and a network that refuses every request, `AppDefaults.store` is
/// `defaults`, and `SharedPreferences.store` is nil.
///
/// Release builds have no fixtures, so it is always false there.
nonisolated enum FixtureIsolation {
    /// Also matches `--ui-testing`, which older UI journeys pass: never the real stores there either.
    static let argumentPrefix = "--ui-test"

    static func isFixture(arguments: [String]) -> Bool {
        arguments.contains { $0.hasPrefix(argumentPrefix) }
    }

    #if DEBUG
    #if VAULTPASS_CANVAS
    // The local Canvas build remains isolated even when launched directly with Run.
    static let isCanvas = true
    #else
    static let isCanvas = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    #endif
    static let isActive: Bool = isCanvas || isFixture(arguments: CommandLine.arguments)
    /// The fixture's preferences: never `.standard`, never the App Group, never on disk.
    nonisolated(unsafe) static let defaults: UserDefaults = InMemoryDefaults()
    #else
    static let isActive = false
    #endif

    /// Preferences for an isolated `AppContainer`. A fixture's container must share one store
    /// with `AppDefaults.store`, or a setting written through one is not seen by the other. The
    /// built-in demo runs beside the user's real container instead: it gets a store of its own,
    /// new each time, so nothing carries over from an earlier demo.
    static func isolatedDefaults(forDemo: Bool) -> UserDefaults {
        #if DEBUG
        if !forDemo { return defaults }
        #endif
        return InMemoryDefaults()
    }

    /// Called before every real keychain operation (`SystemSecItemClient`). A fixture that
    /// gets here was wired to the real keychain by mistake: stop the Debug build at once
    /// rather than read or overwrite the user's saved sessions.
    static func assertRealKeychainAllowed() {
        assert(!isActive, "Fixture run reached the real keychain; it must use its in-memory keychain.")
    }
}

/// `UserDefaults(suiteName:)` leaves a plist in ~/Library/Preferences for every name, even
/// after its domain is removed. Tests create hundreds per run, so they use this instead.
/// Every accessor is overridden: Foundation does not document which ones call each other.
nonisolated final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() { super.init(suiteName: nil)! }

    private func store(_ value: Any?, _ key: String) {
        lock.withLock { values[key] = value }
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func set(_ value: Any?, forKey key: String) { store(value, key) }
    override func set(_ value: Bool, forKey key: String) { store(NSNumber(value: value), key) }
    override func set(_ value: Int, forKey key: String) { store(NSNumber(value: value), key) }
    override func set(_ value: Double, forKey key: String) { store(NSNumber(value: value), key) }
    override func set(_ value: Float, forKey key: String) { store(NSNumber(value: value), key) }
    override func set(_ url: URL?, forKey key: String) { store(url, key) }
    override func removeObject(forKey key: String) { store(nil, key) }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    override func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? 0 }
    override func float(forKey key: String) -> Float { (object(forKey: key) as? NSNumber)?.floatValue ?? 0 }
    override func string(forKey key: String) -> String? {
        let value = object(forKey: key)
        return value as? String ?? (value as? NSNumber)?.stringValue
    }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func url(forKey key: String) -> URL? { object(forKey: key) as? URL }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    override func dictionaryRepresentation() -> [String: Any] { lock.withLock { values } }
    override func synchronize() -> Bool { true }
}
