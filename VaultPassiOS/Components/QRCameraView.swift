import AVFoundation
import SwiftUI
import UIKit

/// Camera sheet that reads one QR code. Frames stay in the capture session; only the decoded
/// text leaves it, once, and is never logged.
struct QRCameraSheet: View {
    let onCode: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var permission: AVAuthorizationStatus

    init(onCode: @escaping (String) -> Void, permission: AVAuthorizationStatus? = nil) {
        self.onCode = onCode
        _permission = State(initialValue: permission ?? AVCaptureDevice.authorizationStatus(for: .video))
    }

    var body: some View {
        NavigationStack {
            Group {
                switch permission {
                case .authorized:
                    QRCameraView(onCode: onCode)
                        .ignoresSafeArea(edges: .bottom)
                        .accessibilityLabel("Camera. Point it at the QR code.")
                case .notDetermined:
                    ProgressView().task {
                        _ = await AVCaptureDevice.requestAccess(for: .video)
                        permission = AVCaptureDevice.authorizationStatus(for: .video)
                    }
                default:
                    ContentUnavailableView {
                        Label("Camera Access Is Off", systemImage: "camera")
                    } description: {
                        Text("Allow camera access for VaultPass in Settings to scan QR codes.")
                    } actions: {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                }
            }
            .navigationTitle("Scan QR Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

struct QRCameraView: UIViewRepresentable {
    static var isAvailable: Bool { AVCaptureDevice.default(for: .video) != nil }
    let onCode: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.session = context.coordinator.session
        context.coordinator.start()
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}

    static func dismantleUIView(_ view: PreviewView, coordinator: Coordinator) { coordinator.stop() }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        // Started and stopped only on `queue`: startRunning() blocks until the camera is up.
        nonisolated(unsafe) let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "com.vaultpass.qr-camera")
        private let onCode: (String) -> Void
        private var delivered = false

        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func start() {
            guard let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
            queue.async { [session] in session.startRunning() }
        }

        func stop() { queue.async { [session] in session.stopRunning() } }

        nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                                        from connection: AVCaptureConnection) {
            let payload = objects.lazy.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }.first
            guard let payload else { return }
            // Delivered on the main queue, as set in start().
            MainActor.assumeIsolated {
                guard !delivered else { return }
                delivered = true
                stop()
                onCode(payload)
            }
        }
    }
}

#if DEBUG
#Preview("Camera access off") {
    QRCameraSheet(onCode: { _ in }, permission: .denied)
}
#endif
