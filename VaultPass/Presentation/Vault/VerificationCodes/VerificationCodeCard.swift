import SwiftUI

// MARK: - VerificationCodeCard

/// The "Codes" card in a Login's detail pane (FR-001, FR-006). Titled in the plural with a
/// singular "Code" row, like "Websites" / "Website".
///
/// Starts its own tracker while on screen and stops it when the view goes away or the app is
/// hidden or minimized, so no code lingers or refreshes in the background (FR-010, FR-011).
/// Shown only for a Login with a stored seed; the raw seed is never displayed (FR-017).
struct VerificationCodeCard: View {

    let item: VaultItem
    let onCopy: (String) -> Void

    @StateObject private var codes: TOTPCodesViewModel
    @Environment(\.secretGate) private var gate

    init(item: VaultItem, makeViewModel: @escaping () -> TOTPCodesViewModel, onCopy: @escaping (String) -> Void) {
        self.item = item
        self.onCopy = onCopy
        _codes = StateObject(wrappedValue: makeViewModel())
    }

    var body: some View {
        NativeDetailSection("Codes") {
            Group {
                if gate.hiddenReason != nil {
                    // The collection hides passwords and codes: none is ever generated here.
                    FieldRowView(label: "Code", value: MaskedFieldState.maskedPlaceholder, itemId: item.id,
                                 isMasked: true)
                } else if gate.isLocked {
                    // No code is generated until the master password is verified.
                    FieldRowView(label: "Code", value: MaskedFieldState.maskedPlaceholder, itemId: item.id,
                                 isSecret: true)
                } else if let state = codes.states[item.id] {
                    TOTPCodeRowView(itemId: item.id, name: item.name, state: state,
                                    label: "Code", copiesOnTap: true,
                                    currentCopyValue: { await codes.currentCopyValue(for: item.id) }, onCopy: onCopy)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .task(id: "\(item.id)-\(item.revisionDate.timeIntervalSince1970)-\(generatesCodes)") {
            codes.setVisible(AppVisibility.isAnyWindowVisible && generatesCodes, items: [item])
        }
        .onDisappear { codes.stop() }
        .onAppVisibilityChange { visible in
            codes.setVisible(visible && generatesCodes, items: [item])
        }
    }

    private var generatesCodes: Bool { !gate.isLocked && gate.hiddenReason == nil }
}

#if DEBUG
#Preview("Verification Code Card") {
    CanvasPreview { data in
        VerificationCodeCard(item: data.items[0], makeViewModel: { data.container.makeTOTPCodesViewModel() }, onCopy: { _ in })
    }
}
#endif
