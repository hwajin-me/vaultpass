#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

@MainActor
struct LoginLinkOpener: LoginLinkOpening {
    /// Security goal: a stored URI must never run script, read local files or reach an
    /// internal handler. `LoginLink.classify` refuses these at entry; this second list is
    /// checked at open as well, so a URI synced from another client is refused even if the
    /// classifier changes. Custom app schemes open only after the user confirms.
    static let refusedSchemes: Set<String> = [
        "javascript", "vbscript", "livescript", "mocha", "data", "file", "blob", "about", "jar",
        "view-source", "applescript", "x-apple.systempreferences", "shortcuts", "help", "ms-msdt"
    ]

    func open(_ value: String) -> String? {
        let kind = LoginLink.classify(value)
        guard kind != .rejected else { return "This link is not supported." }
        guard kind != .mobileApp else { return "This app identifier only matches a login to an app and cannot be opened." }
        let address = kind == .web ? LoginLink.webAddress(value) : value
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              !Self.refusedSchemes.contains(scheme) else { return "This link is not supported." }
        #if canImport(AppKit)
        guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            return "No application is registered to open this link."
        }
        if kind == .deepLink {
            let appName = FileManager.default.displayName(atPath: appURL.path)
            let alert = NSAlert()
            alert.messageText = "Open \(appName)?"
            // The whole address, because server links (ssh, smb…) can start a connection or a
            // login to whatever host an item names.
            let shown = address.count > 300 ? String(address.prefix(300)) + "…" : address
            alert.informativeText = "\(shown)\n\nThis address uses the \(scheme) scheme and opens in \(appName)."
            alert.addButton(withTitle: "Open")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        }
        return NSWorkspace.shared.open(url) ? nil : "The application could not open this link."
        #else
        // iOS does not name the app a custom scheme would open, so the user could not judge the
        // request: only web links open here, anything else is left to copy.
        guard scheme == "https" || scheme == "http" else {
            return "Only web links open on iPhone and iPad. Copy the link to use it in another app."
        }
        UIApplication.shared.open(url)
        return nil
        #endif
    }
}
