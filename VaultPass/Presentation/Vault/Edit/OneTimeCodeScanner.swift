import Combine
import AppKit
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers
import os.log

// MARK: - Image sources

@MainActor
enum OneTimeCodeImageSource {
    /// Open panel limited to images; the size is checked before the file is read.
    static func chooseFile() -> Result<Data, OneTimeCodeQRError>? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose an image of the one-time code QR code."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return read(url)
    }

    static func read(_ url: URL) -> Result<Data, OneTimeCodeQRError> {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= OneTimeCodeQR.maxImageBytes else { return .failure(.imageTooLarge) }
        guard let data = try? Data(contentsOf: url) else { return .failure(.unreadableImage) }
        return .success(data)
    }

    /// The general pasteboard's image, as PNG or TIFF bytes.
    static func pastedImage() -> Data? {
        let pasteboard = NSPasteboard.general
        return pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff)
    }
}

/// One window, chosen by the user in the system picker, captured once.
///
/// Uses `SCContentSharingPicker`, so macOS asks for consent per capture and VaultPass never sees
/// a screen or window the user did not pick. No stream is started; `SCScreenshotManager` takes
/// a single frame, which is handed to the detector and then dropped.
@MainActor
final class ScreenQRCapture: NSObject, SCContentSharingPickerObserver {
    private var continuation: CheckedContinuation<SCContentFilter?, Error>?

    /// Returns PNG bytes, or nil when the user cancels.
    func pickAndCapture() async throws -> Data? {
        guard continuation == nil else { return nil }
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow]
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        defer {
            picker.remove(self)
            picker.isActive = false
        }
        let picked: SCContentFilter? = try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            picker.present()
        }
        guard let filter = picked else { return nil }
        let stream = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        let width = filter.contentRect.width * scale, height = filter.contentRect.height * scale
        let shrink = min(1, CGFloat(OneTimeCodeQR.maxPixelDimension) / max(width, height, 1))
        stream.width = max(1, Int(width * shrink))
        stream.height = max(1, Int(height * shrink))
        stream.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: stream)
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    private func finish(_ result: sending Result<SCContentFilter?, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                          for stream: SCStream?) {
        // SCContentFilter is not Sendable; it is handed over once and not touched here again.
        nonisolated(unsafe) let filter = filter
        Task { @MainActor in self.finish(.success(filter)) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in self.finish(.success(nil)) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        let message = error.localizedDescription
        Task { @MainActor in self.finish(.failure(ScreenCaptureFailure(message: message))) }
    }
}

nonisolated struct ScreenCaptureFailure: LocalizedError {
    let message: String
    var errorDescription: String? { "Screen capture is unavailable: \(message)" }
}

// MARK: - Controls

/// "Scan QR Code" menu plus a drop target, for the login editor's one-time code row.
struct OneTimeCodeScanControls: View {
    let detector: any OneTimeCodeQRDetecting
    let apply: (OneTimeCodeSetup) -> Void
    @StateObject private var model: OneTimeCodeScanModel
    @State private var capture = ScreenQRCapture()
    @State private var isDropTargeted = false
    @Environment(\.colorSchemeContrast) private var contrast

    init(detector: any OneTimeCodeQRDetecting, apply: @escaping (OneTimeCodeSetup) -> Void) {
        self.detector = detector
        self.apply = apply
        _model = StateObject(wrappedValue: OneTimeCodeScanModel(detector: detector))
    }

    var body: some View {
        // One row: the scan menu at the leading edge, where the other row actions start, and
        // the drop hint trailing. The whole row is the drop target.
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            HStack(spacing: Spacing.headerGap) {
                Menu {
                    Button("Choose Image…", systemImage: "photo") { chooseFile() }
                    Button("Paste Image", systemImage: "doc.on.clipboard") { paste() }
                    Button("Capture from Screen…", systemImage: "macwindow") { captureScreen() }
                } label: {
                    Label("Scan QR Code…", systemImage: "qrcode.viewfinder")
                        .font(Typography.fieldValue)
                        .foregroundStyle(AccentStyle.text)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(model.isScanning)
                .help("Read the setup key from a QR code image or from the screen")
                if model.isScanning { ProgressView().controlSize(.small).accessibilityLabel("Reading QR code") }
                Spacer(minLength: Spacing.headerGap)
                Label("Or drop a QR code image here", systemImage: "square.and.arrow.down")
                    .font(Typography.utility)
                    .secondaryText()
                    .lineLimit(1)
            }
            if let message = model.message {
                InlineNotice(message: message, isError: model.messageIsError)
            }
        }
        .background(isDropTargeted ? Color.accentColor.opacity(Opacity.dropTarget(contrast)) : .clear, in: .rect(cornerRadius: Spacing.headerGap))
        .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted, perform: drop)
        .confirmationDialog("Several QR codes were found", isPresented: Binding(
            get: { !model.choices.isEmpty }, set: { if !$0 { model.choices = [] } })) {
            ForEach(model.choices) { setup in Button(setup.title) { model.choose(setup) } }
            Button("Cancel", role: .cancel) { model.choices = [] }
        } message: {
            Text("Choose the account this login is for.")
        }
        .onAppear { model.onSetup = apply }
        .onDisappear { model.cancel() }
    }

    private func run(_ data: Data) { Task { await model.scan(data) } }

    private func chooseFile() {
        switch OneTimeCodeImageSource.chooseFile() {
        case .success(let data)?: run(data)
        case .failure(let error)?: model.fail(error.localizedDescription)
        case nil: break
        }
    }

    private func paste() {
        guard let data = OneTimeCodeImageSource.pastedImage() else {
            model.fail("The clipboard does not contain an image.")
            return
        }
        run(data)
    }

    private func captureScreen() {
        let started = model.generation
        Task {
            do {
                guard let data = try await capture.pickAndCapture() else { return }
                await model.scan(data, acquiredAt: started)
            } catch {
                model.fail(error.localizedDescription, acquiredAt: started)
            }
        }
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        let model = self.model
        let started = model.generation
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    switch OneTimeCodeImageSource.read(url) {
                    case .success(let data): await model.scan(data, acquiredAt: started)
                    case .failure(let error): model.fail(error.localizedDescription, acquiredAt: started)
                    }
                }
            }
            return true
        }
        provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
            Task { @MainActor in
                if let data { await model.scan(data, acquiredAt: started) }
                else { model.fail(OneTimeCodeQRError.unreadableImage.localizedDescription, acquiredAt: started) }
            }
        }
        return true
    }
}

#if DEBUG
#Preview("Scan controls") {
    OneTimeCodeScanControls(detector: VisionQRCodeDetector(), apply: { _ in })
}
#endif
