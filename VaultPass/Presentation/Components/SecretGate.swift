import Combine
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// MARK: - SecretGate

/// Re-prompt protection for the detail pane. Names and ordinary fields stay visible; secrets
/// (concealed values, notes, one-time codes, the Wi-Fi QR code) show a placeholder until the
/// master password is verified. `unlock` runs its closure after a successful verification.
///
/// Security goal: someone at an unlocked Mac cannot read or copy a re-prompt item's secrets
/// without the master password. Intentionally NOT done: hiding usernames and websites, which
/// Bitwarden's re-prompt does not treat as secrets either.
///
/// `hiddenReason` is set when the item's collection hides passwords: concealed values and
/// one-time codes then stay hidden with no way to reveal or copy them, and the reason is shown.
nonisolated struct SecretGate {
    var isLocked = false
    var hiddenReason: String? = nil
    var unlock: (@MainActor (_ then: @escaping @MainActor () -> Void) -> Void)?
}

extension SecretGate {
    /// Gate for another item's values shown inside this item (a "Sign in with" target): this
    /// item's re-prompt still applies, and the target's collection decides what is hidden.
    static func linked(own: SecretGate, target: SecretGate) -> SecretGate {
        SecretGate(isLocked: own.isLocked || target.isLocked, hiddenReason: target.hiddenReason ?? own.hiddenReason,
                   unlock: own.unlock)
    }
}

nonisolated private struct SecretGateKey: EnvironmentKey {
    // Computed, so no shared stored default has to be Sendable.
    static var defaultValue: SecretGate { SecretGate() }
}

extension EnvironmentValues {
    var secretGate: SecretGate {
        get { self[SecretGateKey.self] }
        set { self[SecretGateKey.self] = newValue }
    }
}

/// What a field's link opens, for its symbol, title and VoiceOver hint.
nonisolated enum FieldLinkKind: Equatable {
    case phone, email, maps, web

    init(_ url: URL) {
        if url.scheme?.lowercased() == "tel" { self = .phone }
        else if url.scheme?.lowercased() == "mailto" { self = .email }
        else if url.host?.lowercased() == "maps.apple.com" || url.scheme?.lowercased() == "maps" { self = .maps }
        else { self = .web }
    }

    var symbol: String {
        switch self {
        case .phone: "phone"
        case .email: "envelope"
        case .maps: "map"
        case .web: "safari"
        }
    }

    var menuTitle: String {
        switch self {
        case .phone: "Call"
        case .email: "Send Email"
        case .maps: "Open in Maps"
        case .web: "Open in Browser"
        }
    }

    var hint: String {
        switch self {
        case .phone: "Opens your phone app"
        case .email: "Opens your email app"
        case .maps: "Opens the address in Maps"
        case .web: "Opens in browser"
        }
    }
}

// MARK: - MaskedFieldState

/// Testable value type driving the reveal/mask toggle logic for `MaskedFieldView`.
///
/// Keeping the state logic in a pure struct means it can be unit-tested without
/// rendering a SwiftUI view (FR-026, FR-027).
struct MaskedFieldState {

    /// The eight-bullet placeholder always shown when the field is masked (FR-026).
    static let maskedPlaceholder = "••••••••"

    let value: String
    var isRevealed: Bool

    init(value: String, isRevealed: Bool = false) {
        self.value      = value
        self.isRevealed = isRevealed
    }

    /// The string that should be displayed in the UI.
    var displayValue: String {
        displayValue(peeking: false)
    }

    /// Display value considering an external peek override (e.g. Option-key held).
    func displayValue(peeking: Bool) -> String {
        (isRevealed || peeking) ? value : Self.maskedPlaceholder
    }

    /// Returns a copy with `isRevealed` flipped.
    func toggled() -> MaskedFieldState {
        MaskedFieldState(value: value, isRevealed: !isRevealed)
    }

    /// Returns a new state for a different item, resetting to masked (FR-027).
    func resetForNewItem(value newValue: String) -> MaskedFieldState {
        MaskedFieldState(value: newValue, isRevealed: false)
    }
}

// MARK: - PlatformActivity

/// The moments when something else may see the screen, so revealed secrets hide again.
enum PlatformActivity {
    #if canImport(AppKit)
    static let hidesSecrets = [NSApplication.didResignActiveNotification, NSApplication.didHideNotification,
                               NSWindow.didResignKeyNotification]
    static let didResignActive = NSApplication.didResignActiveNotification
    #else
    /// Posted before iOS takes the app switcher snapshot.
    static let hidesSecrets = [UIApplication.willResignActiveNotification]
    static let didResignActive = UIApplication.willResignActiveNotification
    #endif
}

extension View {
    /// Runs `action` whenever revealed secrets have to hide because the app loses attention.
    func onSecretsMustHide(_ action: @escaping () -> Void) -> some View {
        onReceive(Publishers.MergeMany(PlatformActivity.hidesSecrets.map {
            NotificationCenter.default.publisher(for: $0)
        })) { _ in action() }
    }
}
