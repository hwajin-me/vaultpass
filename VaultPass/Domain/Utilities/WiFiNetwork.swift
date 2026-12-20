import Foundation

/// A Wi-Fi network stored in an item, for the "Wi-Fi" detail section and its join QR code.
///
/// Read from the Router / Wi-Fi template, or from custom fields of any item that has both a
/// network name (SSID) and a Wi-Fi password. The password is a secret: callers show the
/// QR code only behind the item's secret gate and never log `payload`.
nonisolated struct WiFiNetwork: Equatable, Sendable {
    let ssid: String
    let password: String
    let security: String
    let hidden: Bool

    /// The `WIFI:` join string (ZXing format) with `\ ; , : "` escaped (`ItemTemplate.wifiPayload`).
    var payload: String {
        ItemTemplate.wifiPayload(ssid: ssid, password: password, security: security, hidden: hidden)
    }

    init(ssid: String, password: String, security: String = "WPA2", hidden: Bool = false) {
        self.ssid = ssid
        self.password = password
        self.security = security
        self.hidden = hidden
    }

    /// The Router / Wi-Fi template's fields. An open network needs no password.
    init?(template: ItemTemplate, fields: [CustomField]) {
        guard template == .router, let ssid = template.value("ssid", in: fields), !ssid.isEmpty else { return nil }
        self.init(ssid: ssid, password: template.value("wifiPassword", in: fields) ?? "",
                  security: template.value("security", in: fields) ?? "WPA2",
                  hidden: template.value("hidden", in: fields) == "true")
    }

    /// Custom fields named like an SSID and a Wi-Fi password ("SSID", "Wi-Fi Password",
    /// "WLAN key", …), on any item. Both must be present and non-empty.
    init?(customFields fields: [CustomField], itemName: String? = nil, isSecureNote: Bool = false) {
        guard let match = Self.match(fields, itemName: itemName, isSecureNote: isSecureNote) else { return nil }
        self = match.network
    }

    /// The custom fields the Wi-Fi section shows, so the custom field list does not show them a
    /// second time: the name, password, security and hidden fields and the "apple_sync_wifi"
    /// marker. Empty when the fields do not describe a network.
    static func fieldIndices(in fields: [CustomField], itemName: String? = nil, isSecureNote: Bool = false) -> Set<Int> {
        match(fields, itemName: itemName, isSecureNote: isSecureNote)?.indices ?? []
    }

    private static func match(_ fields: [CustomField], itemName: String?, isSecureNote: Bool)
        -> (network: WiFiNetwork, indices: Set<Int>)? {
        func index(_ matches: (String) -> Bool) -> Int? {
            fields.indices.first { i in
                let field = fields[i]
                return field.type != .linked && field.type != .boolean && matches(normalized(field.name))
                    && !(field.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        let markers = Set(fields.indices.filter { normalized(fields[$0].name) == "apple sync wifi" })
        let wifiPassword = index { name in
            isPasswordName(name) && ["wifi", "wlan", "wpa", "psk"].contains(where: name.contains)
        }
        let fallback = (isSecureNote || !markers.isEmpty) && wifiPassword != nil ? itemName : nil
        let explicitSSID = index(isSSIDName)
        // A router item often also stores its admin password: the Wi-Fi one wins when both exist.
        let passwordIndex = explicitSSID == nil ? wifiPassword : (wifiPassword ?? index(isPasswordName))
        guard let ssid = explicitSSID.flatMap({ fields[$0].value }) ?? fallback,
              !ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let passwordIndex, let password = fields[passwordIndex].value else { return nil }
        let hiddenIndex = fields.indices.first { normalized(fields[$0].name).contains("hidden") }
        let hiddenValue = hiddenIndex.flatMap { fields[$0].value }?.lowercased()
        let securityIndex = index { $0.contains("security") || $0.contains("encryption") }
        let network = WiFiNetwork(ssid: ssid, password: password,
                                  security: securityIndex.flatMap { fields[$0].value } ?? "WPA2",
                                  hidden: ["true", "yes", "1"].contains(hiddenValue ?? ""))
        let used = [explicitSSID, passwordIndex, securityIndex, hiddenIndex].compactMap { $0 }
        return (network, markers.union(used))
    }

    private static func normalized(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isSSIDName(_ name: String) -> Bool {
        name.contains("ssid") || ["network name", "wifi name", "wifi network", "wlan name", "wlan"].contains(name)
    }

    static func isPasswordName(_ name: String) -> Bool {
        let network = name.contains("wifi") || name.contains("wlan") || name.contains("wpa") || name.contains("network")
        let secret = name.contains("password") || name.contains("key") || name.contains("passphrase") || name == "psk"
        return (network && secret) || name == "psk"
    }
}
