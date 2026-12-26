import AppKit
import Combine
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import SwiftUI
import XCTest
@testable import VaultPass

/// AppKit traps when a window holds two `NSOcclusionDetectionView`s, and every
/// `LAAuthenticationView` showing Touch ID owns one. SwiftUI keeps an outgoing view in the
/// window while its removal animates, so a re-arm must not leave two of them there.
@MainActor
final class EmbeddedTouchIDViewTests: XCTestCase {

    func testAnimatedRearmKeepsOneAuthenticationViewInTheWindow() async throws {
        let model = RearmModel()
        let window = makeWindow(NSHostingView(rootView: RearmView(model: model)))
        defer { window.close() }
        XCTAssertEqual(authenticationViews(in: window).count, 1)
        let first = try XCTUnwrap(authenticationViews(in: window).first)

        withAnimation(.linear(duration: 5)) { model.rearm() }
        try await Task.sleep(for: .milliseconds(200))
        window.contentView?.layoutSubtreeIfNeeded()

        let remaining = authenticationViews(in: window)
        XCTAssertEqual(remaining.count, 1)
        XCTAssertFalse(remaining.first === first, "The view paired with the new context must be the one kept")
    }

    func testSeparateWindowsKeepTheirOwnAuthenticationView() {
        let first = makeWindow(NSHostingView(rootView: RearmView(model: RearmModel())))
        let second = makeWindow(NSHostingView(rootView: RearmView(model: RearmModel())))
        defer { first.close(); second.close() }

        XCTAssertEqual(authenticationViews(in: first).count, 1)
        XCTAssertEqual(authenticationViews(in: second).count, 1)
    }

    func testReturningToAWindowRestoresTheAuthenticationView() throws {
        let content = NSHostingView(rootView: RearmView(model: RearmModel()))
        let window = makeWindow(content)
        defer { window.close() }
        let original = try XCTUnwrap(authenticationViews(in: window).first)

        window.contentView = NSView()
        window.contentView = content
        content.layoutSubtreeIfNeeded()

        XCTAssertTrue(authenticationViews(in: window).first === original, "The view must stay paired with its context")
    }

    private func makeWindow(_ content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        return window
    }

    private func authenticationViews(in window: NSWindow) -> [LAAuthenticationView] {
        func collect(_ view: NSView) -> [LAAuthenticationView] {
            (view as? LAAuthenticationView).map { [$0] } ?? view.subviews.flatMap(collect)
        }
        return window.contentView.map(collect) ?? []
    }
}

@MainActor
private final class RearmModel: ObservableObject {
    @Published private(set) var version = 0
    private(set) var context = LAContext()

    func rearm() {
        context = LAContext()
        version += 1
    }
}

private struct RearmView: View {
    @ObservedObject var model: RearmModel

    var body: some View {
        EmbeddedTouchIDView(context: model.context)
            .frame(width: 64, height: 64)
            .id(model.version)
    }
}
