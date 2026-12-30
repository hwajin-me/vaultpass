import Combine
import SwiftUI
import os.log

// MARK: - Injection

nonisolated private struct OneTimeCodeQRDetectorKey: EnvironmentKey {
    static var defaultValue: (any OneTimeCodeQRDetecting)? { nil }
}

extension EnvironmentValues {
    /// Set once at the window root by the app (a Data-layer `VisionQRCodeDetector`). Nil hides
    /// the Scan QR Code controls.
    var oneTimeCodeQRDetector: (any OneTimeCodeQRDetecting)? {
        get { self[OneTimeCodeQRDetectorKey.self] }
        set { self[OneTimeCodeQRDetectorKey.self] = newValue }
    }
}

nonisolated private struct OneTimeCodeGeneratorKey: EnvironmentKey {
    static var defaultValue: (any GenerateTOTPCodeUseCase)? { nil }
}

extension EnvironmentValues {
    /// Set once at the window root by the app (the Data-layer generator). Nil hides the live
    /// code preview in the editor; the setup key is still checked and saved.
    var oneTimeCodeGenerator: (any GenerateTOTPCodeUseCase)? {
        get { self[OneTimeCodeGeneratorKey.self] }
        set { self[OneTimeCodeGeneratorKey.self] = newValue }
    }
}

// MARK: - Live preview

/// The code the typed setup key produces right now, so a mistyped key is caught in the editor
/// and not at the next sign-in. Nothing is stored or logged.
///
/// Idle cost: the code is regenerated only when its period ends, not every second, and not at
/// all while every window is covered or the app is hidden or minimized; it is regenerated at
/// once when the window shows again. The seconds come from the shared countdown ring
/// (`CountdownRingView`), which pauses the same way.
struct OneTimeCodePreview: View {
    let seed: String
    let generator: any GenerateTOTPCodeUseCase

    @State private var code: TOTPCode?
    @State private var problem: String?
    @State private var isHovered = false
    @State private var appIsVisible = true
    @Environment(\.windowIsCovered) private var windowIsCovered
    private let logger = Logger(subsystem: "com.vaultpass", category: "OneTimeCodePreview")

    private var isRunning: Bool { appIsVisible && !windowIsCovered }

    /// Restarts the refresh when the key changes or the window is shown or hidden.
    private struct Run: Hashable {
        let seed: String
        let isRunning: Bool
    }

    var body: some View {
        LabeledContent("Current Code") {
            HStack(spacing: Spacing.headerGap) {
                if let code {
                    Text(code.grouped)
                        .font(Typography.fieldValue.monospacedDigit())
                        .accessibilityLabel("Current code")
                        // Digits one by one; the time left is not spoken, it would be stale.
                        .accessibilityValue(code.digits.map(String.init).joined(separator: " "))
                        .accessibilityHint("Changes every \(code.period) seconds")
                        .accessibilityAddTraits(.updatesFrequently)
                    CountdownRingView(period: code.period, isRunning: isRunning)
                        .frame(width: ControlMetrics.countdownRing, height: ControlMetrics.countdownRing)
                        .accessibilityHidden(true)
                    RowActionButton(symbol: "doc.on.doc", label: "Copy current code", emphasized: isHovered) {
                        copyCurrentCode()
                    }
                } else if let problem {
                    InlineNotice(message: problem, isError: true)
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel("Preparing code")
                }
            }
        }
        .onHover { isHovered = $0 }
        .onAppVisibilityChange { appIsVisible = $0 }
        .task(id: Run(seed: seed, isRunning: isRunning)) { await refresh(running: isRunning) }
    }

    /// One code now; then, while running, one per period boundary.
    private func refresh(running: Bool) async {
        problem = nil
        // Paused with a code on screen: keep it; the next visible moment regenerates.
        if !running && code != nil { return }
        while !Task.isCancelled {
            guard let next = await generate(at: Date()) else { return }
            code = next
            guard running else { return }
            let wait = OneTimeCodePreviewSchedule.secondsUntilNextPeriod(period: next.period, now: Date())
            do { try await Task.sleep(for: .seconds(wait)) } catch { return } // Cancelled: key or visibility changed.
        }
    }

    private func generate(at date: Date) async -> TOTPCode? {
        do {
            return try await generator.execute(seed: seed, at: date)
        } catch {
            // Only the error type: its description could quote the key.
            logger.error("Code preview failed: \(String(describing: type(of: error)), privacy: .public)")
            code = nil
            problem = "This setup key cannot make a code."
            return nil
        }
    }

    /// Copies the code valid at the moment of the click: the one on screen may belong to a
    /// period that ended while the window was covered.
    private func copyCurrentCode() {
        Task {
            guard let current = await generate(at: Date()) else { return }
            code = current
            SecretClipboard.shared.copy(current.digits)
        }
    }
}

/// When the preview's next code is due.
nonisolated enum OneTimeCodePreviewSchedule {
    /// Past the boundary by this much, so the regenerated code belongs to the new period even
    /// if the sleep wakes a little early.
    static let boundaryMargin: TimeInterval = 0.05

    static func secondsUntilNextPeriod(period: Int, now: Date) -> TimeInterval {
        let length = Double(max(1, period))
        let elapsed = now.timeIntervalSince1970.truncatingRemainder(dividingBy: length)
        return length - elapsed + boundaryMargin
    }
}

// MARK: - Fill rules

nonisolated enum OneTimeCodeFill {
    /// Stores the setup key and fills only empty name and username fields from the QR label.
    /// Existing text is never overwritten.
    static func apply(_ setup: OneTimeCodeSetup, totp: inout String?, username: inout String?, name: inout String) {
        totp = setup.uri
        if (username ?? "").trimmingCharacters(in: .whitespaces).isEmpty, let account = setup.account {
            username = account
        }
        if name.trimmingCharacters(in: .whitespaces).isEmpty, let issuer = setup.issuer {
            name = issuer
        }
    }
}

// MARK: - Model

/// Runs detection and turns its result into one setup, a choice, or a message.
/// Image bytes live only inside `scan(_:)`; nothing is logged or kept.
@MainActor
final class OneTimeCodeScanModel: ObservableObject {
    @Published private(set) var isScanning = false
    @Published var message: String?
    @Published private(set) var messageIsError = false
    @Published var choices: [OneTimeCodeSetup] = []

    private let detector: any OneTimeCodeQRDetecting
    private let logger = Logger(subsystem: "com.vaultpass", category: "OneTimeCodeScan")
    var onSetup: ((OneTimeCodeSetup) -> Void)?

    /// Bumped by `cancel()` (editor closed, vault locked); a detection that finishes later is
    /// dropped instead of filling a closed editor or showing secrets as choices.
    private(set) var generation = 0
    private var lockObserver: NSObjectProtocol?

    init(detector: any OneTimeCodeQRDetecting) {
        self.detector = detector
        lockObserver = NotificationCenter.default.addObserver(forName: .vaultDidLock, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    isolated deinit {
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }
    }

    func cancel() {
        generation &+= 1
        choices = []
        message = nil
        isScanning = false
    }

    /// - Parameter acquiredAt: `generation` read when image acquisition began (drop, screen
    ///   capture). A cancel or lock since then makes the late image be ignored.
    func scan(_ imageData: Data, acquiredAt: Int? = nil) async {
        guard acquiredAt == nil || acquiredAt == generation else { return }
        guard !isScanning else { return }
        isScanning = true
        message = nil
        messageIsError = false
        choices = []
        let started = generation
        defer { if started == generation { isScanning = false } }
        do {
            let payloads = try await detector.qrPayloads(in: imageData)
            guard started == generation else { return }
            let setups = try OneTimeCodeQR.setups(from: payloads)
            if setups.count == 1, let setup = setups.first { choose(setup) } else { choices = setups }
        } catch let error as OneTimeCodeQRError {
            guard started == generation else { return }
            fail(error.localizedDescription)
        } catch let error as AuthenticatorMigrationError {
            guard started == generation else { return }
            fail(error.localizedDescription)
        } catch {
            guard started == generation else { return }
            // Only the error type is logged; its text could echo image metadata.
            logger.error("QR scan failed: \(String(describing: type(of: error)), privacy: .public)")
            fail(OneTimeCodeQRError.unreadableImage.localizedDescription)
        }
    }

    func choose(_ setup: OneTimeCodeSetup) {
        choices = []
        message = "One-time code added from \(setup.title)."
        messageIsError = false
        onSetup?(setup)
    }

    func fail(_ text: String, acquiredAt: Int? = nil) {
        guard acquiredAt == nil || acquiredAt == generation else { return }
        message = text
        messageIsError = true
    }
}

#if DEBUG
#Preview("One Time Code Setup Model") {
    CanvasPreview { data in
        OneTimeCodePreview(seed: UITestFixtures.rfcSeed, generator: data.container.generateTOTPCodeUseCase)
    }
}
#endif
