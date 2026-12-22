import SwiftUI

extension EnvironmentValues {
    /// The preferences of the built-in demo while it is on screen, otherwise nil.
    @Entry var demoPreferences: UserDefaults?
}

extension View {
    /// Keeps what is changed below this view out of the user's own preferences.
    func demoPreferences(_ store: UserDefaults) -> some View {
        environment(\.demoPreferences, store).defaultAppStorage(store)
    }
}

/// `@AppStorage` for a view that the demo shows too: `AppDefaults.store`, or the demo's own store
/// inside the demo.
///
/// The demo runs the same screens as the real vault. `@AppStorage(_, store:)` fixes its store
/// before the environment is known, so sorting the demo's list also sorted the user's.
@MainActor
@propertyWrapper
struct Preference<Value>: DynamicProperty {
    @Environment(\.demoPreferences) private var demo
    @AppStorage private var saved: Value
    /// No store named: `defaultAppStorage` gives it the demo's.
    @AppStorage private var sample: Value

    var wrappedValue: Value {
        get { demo == nil ? saved : sample }
        nonmutating set { if demo == nil { saved = newValue } else { sample = newValue } }
    }

    var projectedValue: Binding<Value> { demo == nil ? $saved : $sample }

    init(wrappedValue: Value, _ key: String) where Value == Bool {
        _saved = AppStorage(wrappedValue: wrappedValue, key, store: AppDefaults.store)
        _sample = AppStorage(wrappedValue: wrappedValue, key)
    }

    init(wrappedValue: Value, _ key: String) where Value == Double {
        _saved = AppStorage(wrappedValue: wrappedValue, key, store: AppDefaults.store)
        _sample = AppStorage(wrappedValue: wrappedValue, key)
    }

    init(wrappedValue: Value, _ key: String) where Value == String {
        _saved = AppStorage(wrappedValue: wrappedValue, key, store: AppDefaults.store)
        _sample = AppStorage(wrappedValue: wrappedValue, key)
    }

    init(wrappedValue: Value, _ key: String) where Value: RawRepresentable, Value.RawValue == String {
        _saved = AppStorage(wrappedValue: wrappedValue, key, store: AppDefaults.store)
        _sample = AppStorage(wrappedValue: wrappedValue, key)
    }
}
