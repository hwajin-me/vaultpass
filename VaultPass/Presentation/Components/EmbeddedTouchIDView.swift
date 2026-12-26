import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import SwiftUI

/// An `NSViewRepresentable` wrapper for `LAAuthenticationView`.
///
/// This view is entirely passive — it contains no delegate or callbacks. Its sole
/// purpose is to be paired with an `LAContext` before `evaluatePolicy` is called.
/// Once paired, any `evaluatePolicy` call on that context routes its UI through
/// this view rather than showing the standard system modal dialog.
///
/// The caller is responsible for calling `evaluatePolicy` on the same `LAContext`
/// after this view is rendered (e.g. via `.task(id:)`). Results are delivered via
/// the normal `evaluatePolicy` completion handler.
///
/// Re-arming: use `.id(version)` on this view and supply a new `LAContext` when
/// the version changes. SwiftUI will recreate `LAAuthenticationView` with the new
/// context, ready for the next `evaluatePolicy` call.
struct EmbeddedTouchIDView: NSViewRepresentable {

    let context: LAContext

    func makeNSView(context: Context) -> TouchIDHostView {
        TouchIDHostView(context: self.context)
    }

    func updateNSView(_ nsView: TouchIDHostView, context: Context) {}
}

/// Holds an `LAAuthenticationView` and lets only the newest one stay in a window.
///
/// Once it shows Touch ID, `LAAuthenticationView` contains an `NSOcclusionDetectionView`, and
/// AppKit traps when a window has two ("There may only be 1 NSOcclusionDetectionView per
/// window"). Changing `.id()` in an animated transaction gives it two: SwiftUI inserts the new
/// view while the old one is still animating out. The old context is spent by then, so its view
/// is detached before the new one enters the window.
final class TouchIDHostView: NSView {

    /// Weak, so a host that SwiftUI discards needs no unregistering.
    private static let hosts = NSHashTable<TouchIDHostView>.weakObjects()

    private let authenticationView: LAAuthenticationView

    init(context: LAContext) {
        authenticationView = LAAuthenticationView(context: context, controlSize: .regular)
        super.init(frame: .zero)
        authenticationView.autoresizingMask = [.width, .height]
        Self.hosts.add(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { authenticationView.intrinsicContentSize }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Detached outside a window too: a host must never carry its view into a window that
        // already has one, because AppKit checks before this method could remove the other.
        guard let window else {
            authenticationView.removeFromSuperview()
            return
        }
        for host in Self.hosts.allObjects where host !== self && host.window === window {
            host.authenticationView.removeFromSuperview()
        }
        authenticationView.frame = bounds
        addSubview(authenticationView)
    }
}
