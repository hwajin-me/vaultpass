import SwiftUI

/// "Wi-Fi" detail section: a QR code that joins the network, and a larger copy in a sheet.
///
/// The code contains the Wi-Fi password, so it follows the item's secret rules: re-prompt
/// items verify first (`SecretGate.unlock`), a collection that hides passwords shows no code
/// at all, the code hides itself after the reveal timeout, and it is discarded on navigation,
/// lock, scene change and field edits. The payload is never logged.
struct WiFiNetworkSection: View {
    let network: WiFiNetwork
    let itemID: String
    /// Shows the network name and password as rows; nil where other rows show them (Router template).
    var onCopy: ((String) -> Void)? = nil

    @State private var showQR = false
    @State private var showLarger = false
    @State private var qrImage: PlatformImage?
    @Preference("secretRevealTimeoutSeconds") private var revealTimeout = SecretDisplay.revealTimeoutSeconds
    @Preference(SecretVisibility.defaultsKey) private var visibleByDefault = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.secretGate) private var gate

    var body: some View {
        ItemDetailSection("Wi-Fi") {
            // Fields found in custom fields are shown here instead of the custom field list.
            if let onCopy {
                FieldRowView(label: "Network", value: network.ssid, itemId: itemID, onCopy: onCopy)
                if !network.password.isEmpty {
                    FieldRowView(label: "Password", value: network.password, itemId: itemID, isMasked: true, onCopy: onCopy)
                }
            }
            // Beside the code on a Mac; under it on a phone, where the buttons need the width.
            #if os(iOS)
            let layout = AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.itemRowGap))
            #else
            let layout = AnyLayout(HStackLayout(alignment: .center, spacing: Spacing.itemRowGap))
            #endif
            layout {
                if showQR, let qrImage {
                    Button { showLarger = true } label: { qrCode(qrImage, side: ControlMetrics.wifiQRThumbnail) }
                        .buttonStyle(.plain)
                        .help("Show larger")
                        .accessibilityHint("Opens the QR code in a larger window")
                }
                VStack(alignment: .leading, spacing: Spacing.compact) {
                    Text(showQR ? "Scan with a phone camera to join “\(network.ssid)”." : "Join from a phone with a QR code.")
                        .font(Typography.fieldLabel)
                        .secondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: Spacing.rowHorizontal) { qrButtons }
                        .buttonStyle(.borderless)
                        .labelStyle(.titleAndIcon)
                        .font(Typography.fieldLabel)
                    if showQR, qrImage == nil {
                        InlineNotice(message: "The QR code could not be generated.", isError: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, Spacing.formRowVertical)
        }
        .sheet(isPresented: $showLarger) { largerSheet }
        .onChange(of: showQR) { if !showQR { hide() } }
        .onChange(of: itemID) { hide() }
        .onChange(of: network) { hide() }
        .onChange(of: gate.hiddenReason) { if gate.hiddenReason != nil { hide() } }
        .onChange(of: scenePhase) { if scenePhase != .active { hide() } }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in hide() }
        .onDisappear { hide() }
        .task(id: showQR) {
            guard showQR else { return }
            qrImage = WiFiQRCode.image(payload: network.payload)
            guard let delay = SecretVisibility.autoHideDelay(visibleByDefault: visibleByDefault, timeout: revealTimeout) else { return }
            do {
                try await Task.sleep(for: .seconds(delay))
                hide()
            } catch {
                // Cancelled because the code was hidden or the view went away; nothing to hide.
            }
        }
    }

    @ViewBuilder private var qrButtons: some View {
        Button(showQR ? "Hide QR Code" : "Show QR Code", systemImage: "qrcode", action: toggle)
            .accessibilityHint(gate.hiddenReason ?? "The QR code contains the network password")
            .help(gate.hiddenReason ?? "Show a QR code that joins this network")
            .disabled(gate.hiddenReason != nil)
        if showQR, qrImage != nil {
            Button("Show Larger", systemImage: "arrow.up.left.and.arrow.down.right") { showLarger = true }
        }
    }

    /// The code's share of the available width: its white tile adds a twelfth on each side.
    private static let largerQRShare: CGFloat = 6.0 / 7.0

    private var largerSheet: some View {
        VStack(spacing: Spacing.cardBottom) {
            #if os(macOS)
            Text(network.ssid).font(Typography.sectionHeader).accessibilityAddTraits(.isHeader)
            if let qrImage {
                qrCode(qrImage, side: ControlMetrics.compactSheetWidth)
            }
            Button("Done") { showLarger = false }
                .keyboardShortcut(.defaultAction)
            #else
            if let qrImage {
                // As large as the phone allows, margins included.
                GeometryReader { area in
                    let side = min(area.size.width, area.size.height) * Self.largerQRShare
                    qrCode(qrImage, side: side).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            #endif
        }
        .padding(Spacing.pageMargin)
        .sheetActions(title: network.ssid, cancel: EmptyView(), confirm: Button("Done") { showLarger = false })
    }

    /// On a white tile with a margin: scanners need the light border around the code, also in Dark Mode.
    private func qrCode(_ image: PlatformImage, side: CGFloat) -> some View {
        Image(platformImage: image)
            .interpolation(.none)
            .resizable()
            .frame(width: side, height: side)
            .padding(side / 12)
            .background(.white, in: RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius, style: .continuous))
            .accessibilityLabel("QR code for the Wi-Fi network \(network.ssid), containing its password")
    }

    private func toggle() {
        // Re-prompt items verify the master password before the password leaves the vault view.
        if gate.isLocked && !showQR {
            gate.unlock?({ showQR = true })
        } else {
            showQR.toggle()
        }
    }

    private func hide() {
        showQR = false
        showLarger = false
        qrImage = nil
    }
}

#if DEBUG
#Preview("Wi Fi Network Section") {
    WiFiNetworkSection(network: .init(ssid: "Studio", password: "sample", security: "WPA", hidden: false), itemID: "sample")
}
#endif
