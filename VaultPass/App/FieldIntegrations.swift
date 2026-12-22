import Foundation
import Synchronization

// The field-integration settings in force (Settings > Custom Fields) and the convenience
// overloads that read them. Kept out of the Domain layer, which imports Foundation only and
// takes the configuration as a parameter everywhere (`ItemMetadata`, `ItemTemplate`).
// Compiled into the app and both extensions, like the Domain helpers it completes.

/// The configuration in force, for parsing code that runs off the main actor and cannot
/// receive it by injection. Changed only by the settings layer (`AppLifetimeController`).
nonisolated enum FieldIntegrations {
    private static let state = Mutex(FieldIntegrationSettings())
    private static let revisionState = Mutex(0)

    /// Posted on the main actor after a change, once; caches keyed by item revision
    /// (search index, list rows, field history) rebuild on it.
    static let didChangeNotification = Notification.Name("VaultPassFieldIntegrationsDidChange")

    static var current: FieldIntegrationSettings { state.withLock { $0 } }
    /// Bumped on every change, so a cache can tell whether it was built with the current names.
    static var revision: Int { revisionState.withLock { $0 } }

    /// Returns true when the configuration changed.
    @discardableResult
    static func update(_ settings: FieldIntegrationSettings) -> Bool {
        let changed = state.withLock { value -> Bool in
            guard value != settings else { return false }
            value = settings
            return true
        }
        if changed { revisionState.withLock { $0 &+= 1 } }
        return changed
    }
}

// MARK: - Overloads that read the configuration in force

nonisolated extension ItemMetadata {
    /// Configured names (Settings > Custom Fields). Views read and write these.
    static var signInName: String { FieldIntegrations.current.signIn.fieldName }
    static var iconName: String { FieldIntegrations.current.icon.fieldName }
    static var relatedName: String { FieldIntegrations.current.related.fieldName }
    static var templateName: String { FieldIntegrations.current.itemType.fieldName }

    static func isEnabled(_ feature: FieldIntegrationSettings.Feature) -> Bool {
        FieldIntegrations.current[feature].isEnabled
    }

    init(fields: [CustomField]) { self.init(fields: fields, configuration: FieldIntegrations.current) }

    static func isReserved(_ field: CustomField) -> Bool { isReserved(field, configuration: FieldIntegrations.current) }
    static func isReserved(_ field: DraftCustomField) -> Bool { isReserved(field, configuration: FieldIntegrations.current) }
    static func isReserved(_ name: String) -> Bool { isReserved(name, configuration: FieldIntegrations.current) }

    static func reservedIndices(in fields: [CustomField]) -> Set<Int> {
        reservedIndices(in: fields, configuration: FieldIntegrations.current)
    }
    static func reservedIndices(in fields: [DraftCustomField]) -> Set<Int> {
        reservedIndices(in: fields, configuration: FieldIntegrations.current)
    }
    static func unreservedFields(_ fields: [CustomField]) -> [CustomField] {
        unreservedFields(fields, configuration: FieldIntegrations.current)
    }
    static func storedValue(_ feature: FieldIntegrationSettings.Feature, in fields: [CustomField]) -> String? {
        storedValue(feature, in: fields, configuration: FieldIntegrations.current)
    }
    static func storedValue(_ feature: FieldIntegrationSettings.Feature, in fields: [DraftCustomField]) -> String {
        storedValue(feature, in: fields, configuration: FieldIntegrations.current)
    }
    static func set(_ name: String, value: String, in fields: inout [DraftCustomField]) {
        set(name, value: value, in: &fields, configuration: FieldIntegrations.current)
    }
}

nonisolated extension InternalFieldName {
    static func label(_ name: String) -> String { label(name, configuration: FieldIntegrations.current) }
}

nonisolated extension CustomField {
    var isItemMetadata: Bool { ItemMetadata.isReserved(self) }
}

nonisolated extension VaultItem {
    var itemMetadata: ItemMetadata { itemMetadata(configuration: FieldIntegrations.current) }
    var template: ItemTemplate? { template(configuration: FieldIntegrations.current) }
    var richSubtitle: String? { richSubtitle(configuration: FieldIntegrations.current) }
}

nonisolated extension DraftLoginContent {
    var itemMetadata: ItemMetadata { itemMetadata(configuration: FieldIntegrations.current) }
}

nonisolated extension DraftVaultItem {
    var itemMetadata: ItemMetadata { itemMetadata(configuration: FieldIntegrations.current) }

    /// Factory for new-item menu integrations; wire cipher types remain 4 and 2.
    static func blank(template: ItemTemplate) -> DraftVaultItem {
        blank(template: template, configuration: FieldIntegrations.current)
    }
}

nonisolated extension ItemTemplate {
    static func parse(_ fields: [CustomField]) -> Self? { parse(fields, configuration: FieldIntegrations.current) }

    func serialize(_ values: [String: String], preserving fields: [CustomField] = []) -> [CustomField] {
        serialize(values, preserving: fields, configuration: FieldIntegrations.current)
    }

    func hides(_ name: String) -> Bool { hides(name, configuration: FieldIntegrations.current) }
}
