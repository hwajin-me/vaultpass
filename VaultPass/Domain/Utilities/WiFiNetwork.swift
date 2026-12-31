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
        guard template == .router else { return nil }
        func stored(_ key: String) -> String? {
            template.value(key, in: fields).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        // Complete partial legacy transfers only from one matching network.
        let ssid = stored("ssid")
        let password = stored("wifiPassword")
        let security = stored("security")
        let hidden = stored("hidden")
        let extra = fields.filter { !LegacyNames.current($0.name).hasPrefix(template.prefix) }
        let custom = Self.match(extra, itemName: nil, isSecureNote: false)?.network
        if let custom, ssid == nil || custom.ssid == ssid {
            let resolvedSecurity = security ?? custom.security
            let resolvedPassword = password ?? custom.password
            guard !resolvedPassword.isEmpty || Self.isOpen(resolvedSecurity) else { return nil }
            self.init(ssid: ssid ?? custom.ssid, password: resolvedPassword, security: resolvedSecurity,
                      hidden: hidden.map { Self.isTrue($0) } ?? custom.hidden)
            return
        }
        func unique(_ matches: (String) -> Bool, allowSecret: Bool = false) -> String? {
            let values = extra.filter {
                ($0.type == .text || (allowSecret && $0.type == .hidden)) && matches(Self.normalized($0.name))
                    && $0.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
            return values.count == 1 ? values.first?.value : nil
        }
        guard let name = ssid ?? unique(Self.isSSIDName) else { return nil }
        let key = password ?? (ssid != nil && !extra.contains { Self.isSSIDName(Self.normalized($0.name)) }
                               ? unique(Self.isPasswordName, allowSecret: true) : nil)
        let mode = security ?? (custom == nil ? unique(Self.isSecurityName) : nil) ?? "WPA2"
        guard key != nil || Self.isOpen(mode) else { return nil }
        self.init(ssid: name, password: key ?? "", security: mode, hidden: Self.isTrue(hidden))
    }

    /// Custom fields named like an SSID and a Wi-Fi password ("SSID", "Wi-Fi Password",
    /// "WLAN key", …), on any item. Explicitly open networks need no password.
    init?(customFields fields: [CustomField], itemName: String? = nil, isSecureNote: Bool = false) {
        guard let match = Self.match(fields, itemName: itemName, isSecureNote: isSecureNote) else { return nil }
        self = match.network
    }

    /// The custom fields the Wi-Fi section replaces: the name, password and "apple_sync_wifi"
    /// marker. Empty when the fields do not describe a network.
    static func fieldIndices(in fields: [CustomField], itemName: String? = nil, isSecureNote: Bool = false) -> Set<Int> {
        match(fields, itemName: itemName, isSecureNote: isSecureNote)?.indices ?? []
    }

    private static func match(_ fields: [CustomField], itemName: String?, isSecureNote: Bool)
        -> (network: WiFiNetwork, indices: Set<Int>)? {
        // Preserve section boundaries when an export contains more than one network.
        let layout = CustomFieldSections.layout(fields, displayFallback: false)
        let groups = Dictionary(grouping: fields.indices) { i -> String in
            if let section = layout.member[i] { return "section:\(section)" }
            let name = fields[i].name
            guard let separator = name.range(of: " · ", options: .backwards) else { return "" }
            return "path:" + name[..<separator.lowerBound]
        }
        let ordered = groups.values.sorted { $0[0] < $1[0] }
        let hasSSID = fields.contains { $0.type == .text && isSSIDName(normalized($0.name)) }
        for indices in ordered {
            if let found = matchGroup(fields, indices: indices, itemName: hasSSID ? nil : itemName, isSecureNote: isSecureNote) {
                return found
            }
        }
        return nil
    }

    private static func matchGroup(_ fields: [CustomField], indices: [Int], itemName: String?, isSecureNote: Bool)
        -> (network: WiFiNetwork, indices: Set<Int>)? {
        func index(allowSecret: Bool = false, _ matches: (String) -> Bool) -> Int? {
            indices.first { i in
                let field = fields[i]
                return (field.type == .text || (allowSecret && field.type == .hidden)) && matches(normalized(field.name))
                    && !(field.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        let markers = Set(indices.filter { normalized(fields[$0].name) == "apple sync wifi" })
        let wifiPassword = index(allowSecret: true) { name in
            isPasswordName(name) && ["wifi", "wlan", "wpa", "psk"].contains(where: name.contains)
        }
        let fallback = (isSecureNote || !markers.isEmpty) && wifiPassword != nil ? itemName : nil
        let explicitSSID = index(isSSIDName)
        // A router item often also stores its admin password: the Wi-Fi one wins when both exist.
        let passwordIndex = explicitSSID == nil ? wifiPassword : (wifiPassword ?? index(allowSecret: true, isPasswordName))
        let securityIndex = index(isSecurityName)
        let security = securityIndex.flatMap { fields[$0].value } ?? "WPA2"
        guard let ssid = explicitSSID.flatMap({ fields[$0].value }) ?? fallback,
              !ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              passwordIndex != nil || isOpen(security) else { return nil }
        let hiddenIndex = indices.first { isHiddenName(normalized(fields[$0].name)) && fields[$0].type != .hidden }
        let network = WiFiNetwork(ssid: ssid, password: passwordIndex.flatMap { fields[$0].value } ?? "",
                                  security: security, hidden: isTrue(hiddenIndex.flatMap { fields[$0].value }))
        // Only the SSID and password are rendered by the QR section.
        let used = [explicitSSID, passwordIndex].compactMap { $0 }
        return (network, markers.union(used))
    }

    private static func normalized(_ name: String) -> String {
        CustomFieldSections.displayLabel(name).lowercased().replacingOccurrences(of: "‑", with: "").replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isSSIDName(_ name: String) -> Bool {
        ["ssid", "network name (ssid)", "wifi ssid", "wlan ssid", "network ssid", "network name", "wifi name",
         "wifi network", "wlan name", "wlan", "네트워크 이름", "와이파이 이름"].contains(name)
    }

    private static func isSecurityName(_ name: String) -> Bool {
        ["security", "security type", "wifi security", "wireless security", "encryption", "보안"].contains(name)
    }

    private static func isHiddenName(_ name: String) -> Bool {
        ["hidden", "hidden network", "hidden ssid", "ssid hidden", "wifi hidden", "숨겨진 네트워크"].contains(name)
    }

    private static func isTrue(_ value: String?) -> Bool {
        ["true", "yes", "1"].contains(value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "")
    }

    private static func isOpen(_ security: String) -> Bool {
        ["none", "open", "nopass"].contains(security.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    static func isPasswordName(_ name: String) -> Bool {
        if ["wifi 비밀번호", "와이파이 비밀번호", "무선 암호", "wifi 암호", "wireless password", "wifi psk"].contains(name) { return true }
        let network = name.contains("wifi") || name.contains("wlan") || name.contains("wpa") || name.contains("network")
        let secret = name.contains("password") || name.contains("key") || name.contains("passphrase") || name == "psk"
        return (network && secret) || name == "psk"
    }
}
