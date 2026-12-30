import SwiftUI

/// Asks once per export for the master password when re-prompt items are selected.
/// Asks for the master password once for an action on re-prompt items. Shared by export and
/// the Apple Passwords sync.
struct MasterPasswordPrompt: View {
    let count: Int
    let error: String?
    let busy: Bool
    let verify: (Data) -> Void
    let cancel: () -> Void
    var text: String? = nil
    var actionTitle = "Verify and Send"
    @State private var password = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.rowHorizontal) {
            Label(text ?? "\(count) selected \(count == 1 ? "item asks" : "items ask") for your master password before it is shared.",
                  systemImage: "lock")
                .font(Typography.fieldLabel)
            SecureField("Master password", text: $password)
                .focused($focused)
                .onSubmit(submit)
                .disabled(busy)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Master password")
            HStack(spacing: Spacing.rowHorizontal) {
                Button(actionTitle, action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || password.isEmpty)
                Button("Cancel") { password = ""; cancel() }
                    .buttonStyle(.bordered)
            }
            if let error { InlineNotice(message: error, isError: true) }
        }
        .controlSize(.large)
        .padding(Spacing.pageMargin)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Spacing.authCardCornerRadius))
        .onAppear { focused = true }
        .onDisappear { password = "" }
    }

    private func submit() {
        guard !password.isEmpty, !busy else { return }
        var bytes = Data(password.utf8)
        password = ""
        verify(bytes)
        bytes.wipe()
    }
}

#if DEBUG
#Preview("Master Password Prompt") {
    MasterPasswordPrompt(count: 3, error: "Incorrect password", busy: false, verify: { _ in }, cancel: {})
}
#endif
