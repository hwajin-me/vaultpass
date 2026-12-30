import PhotosUI
import SwiftUI
import UIKit

// MARK: - Countdown ring

/// The share of the current code period that is left. Redraws once a second only while running.
struct CountdownRingView: View {
    let period: Int
    var isRunning = true

    @Environment(\.scenePhase) private var phase

    var body: some View {
        if isRunning && phase == .active {
            // Share a wall-clock boundary across rows instead of running animation schedules.
            TimelineView(.periodic(from: Self.boundary, by: 1)) { context in
                ring(at: context.date)
            }
        } else {
            ring(at: .now)
        }
    }

    private static let boundary = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970))

    private func ring(at date: Date) -> some View {
        let length = Double(max(1, period))
        let left = length - date.timeIntervalSince1970.truncatingRemainder(dividingBy: length)
        let expiring = left <= Double(TOTPCode.warningSeconds)
        return ZStack {
            Circle().stroke(.quaternary, lineWidth: 3)
            Circle().trim(from: 0, to: left / length)
                .stroke(expiring ? Color.red : AccentStyle.text,
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            // The seconds left, as on the Mac; bold in the last seconds so the cue is not color alone.
            Text("\(Int(left.rounded(.up)))")
                .font(Typography.utility.monospacedDigit().weight(expiring ? .bold : .regular))
                .foregroundStyle(expiring ? Color.red : Color.secondary)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .padding(3)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Visibility

enum AppVisibility {
    static var isAnyWindowVisible: Bool { UIApplication.shared.applicationState != .background }
}

extension EnvironmentValues {
    /// macOS pauses codes in covered windows; iOS has no covered windows.
    var windowIsCovered: Bool { false }
}

private struct AppVisibilityModifier: ViewModifier {
    @Environment(\.scenePhase) private var phase
    let onChange: (Bool) -> Void
    func body(content: Content) -> some View {
        content.onChange(of: phase != .background, initial: true) { _, visible in onChange(visible) }
    }
}

extension View {
    /// Calls `action(false)` when the app goes to the background and `action(true)` on return.
    func onAppVisibilityChange(_ action: @escaping (Bool) -> Void) -> some View {
        modifier(AppVisibilityModifier(onChange: action))
    }
}

// MARK: - Scan controls

/// Reads a one-time code QR code from the camera, a photo or the clipboard.
struct OneTimeCodeScanControls: View {
    let apply: (OneTimeCodeSetup) -> Void
    @StateObject private var model: OneTimeCodeScanModel
    @State private var showsCamera = false
    @State private var showsPhotos = false
    @State private var photo: PhotosPickerItem?

    init(detector: any OneTimeCodeQRDetecting, apply: @escaping (OneTimeCodeSetup) -> Void) {
        self.apply = apply
        _model = StateObject(wrappedValue: OneTimeCodeScanModel(detector: detector))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MobileMetrics.labelGap) {
            Menu {
                if QRCameraView.isAvailable {
                    Button("Scan with Camera", systemImage: "camera") { showsCamera = true }
                }
                Button("Choose Photo…", systemImage: "photo") { showsPhotos = true }
                Button("Paste Image", systemImage: "doc.on.clipboard", action: paste)
            } label: {
                Label(model.isScanning ? "Reading QR Code…" : "Scan QR Code", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .disabled(model.isScanning)
            if let message = model.message { InlineNotice(message: message, isError: model.messageIsError) }
        }
        .photosPicker(isPresented: $showsPhotos, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            let started = model.generation
            Task {
                // The picker runs outside the app: no photo library permission is needed.
                if let data = try? await item.loadTransferable(type: Data.self) { await model.scan(data, acquiredAt: started) }
                else { model.fail(OneTimeCodeQRError.unreadableImage.localizedDescription, acquiredAt: started) }
            }
        }
        .sheet(isPresented: $showsCamera) {
            QRCameraSheet { payload in
                showsCamera = false
                do {
                    let setups = try OneTimeCodeQR.setups(from: [payload])
                    if setups.count == 1, let setup = setups.first { model.choose(setup) } else { model.choices = setups }
                } catch { model.fail(error.localizedDescription) }
            }
        }
        .confirmationDialog("Several accounts were found", isPresented: Binding(
            get: { !model.choices.isEmpty }, set: { if !$0 { model.choices = [] } }), titleVisibility: .visible) {
            ForEach(model.choices) { setup in Button(setup.title) { model.choose(setup) } }
        } message: { Text("Choose the account this login is for.") }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in showsCamera = false }
        .onAppear { model.onSetup = apply }
    }

    private func paste() {
        guard let data = UIPasteboard.general.image?.pngData() else {
            model.fail("The clipboard does not contain an image.")
            return
        }
        Task { await model.scan(data) }
    }
}

#if DEBUG
#Preview("One Time Code Components") {
    CountdownRingView(period: 30)
}
#endif
