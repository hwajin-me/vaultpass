import SwiftUI

/// Settings line for "Show VaultPass in form fields": the Safari extension's icon and menu in
/// focused sign-in, card and address fields (off by default). The value lives in the App
/// Group the extension reads (`SafariInlineMenuPreference`); a page asks once, at its first
/// focused field, so the change applies to pages opened or reloaded afterwards.
struct SafariInlineMenuToggle: View {
    @State private var isOn = SafariInlineMenuPreference.isEnabled()

    #if os(iOS)
    static let footnote = "Safari shows VaultPass’s icon in sign-in fields; tap it, confirm with Face ID and choose a login. Off by default: a page can focus its own fields, so the icon appears where the page decides. Safari also asks which websites VaultPass may use. Applies to pages opened or reloaded afterwards."
    #else
    static let footnote = "Safari shows VaultPass’s icon in sign-in, card and address fields; click it or press ⌥↓ to fill. Off by default: a page can focus its own fields, so the icon appears where the page decides. ⌘\\ and the toolbar button work either way. Applies to pages opened or reloaded afterwards."
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Toggle("Show VaultPass in form fields", isOn: $isOn)
                .onChange(of: isOn) { _, enabled in SafariInlineMenuPreference.setEnabled(enabled) }
            Text(Self.footnote)
                .font(Typography.utility)
                .foregroundStyle(.secondary)
        }
    }
}

/// Settings line for "Sign in with passkeys automatically" (off by default). The value lives in
/// the App Group the Safari extension reads at every page load
/// (`SafariPasskeyAutoSignInPreference`).
struct SafariPasskeyAutoSignInToggle: View {
    @State private var isOn = SafariPasskeyAutoSignInPreference.isEnabled()

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Toggle("Sign in with passkeys automatically", isOn: $isOn)
                .onChange(of: isOn) { _, enabled in SafariPasskeyAutoSignInPreference.setEnabled(enabled) }
            Text("When a sign-in page offers a passkey and VaultPass holds exactly one for the site, Safari’s passkey sheet opens once as the page loads. HTTPS pages in the active tab only; after you close the sheet, VaultPass waits 10 minutes before offering it on that site again.")
                .font(Typography.utility)
                .foregroundStyle(.secondary)
        }
    }
}

/// Settings line for "Submit forms after filling" (off by default), read by the Safari extension
/// after each fill (`SafariAutoSubmitPreference`).
struct SafariAutoSubmitToggle: View {
    @State private var isOn = SafariAutoSubmitPreference.isEnabled()

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Toggle("Submit forms after filling", isOn: $isOn)
                .onChange(of: isOn) { _, enabled in SafariAutoSubmitPreference.setEnabled(enabled) }
            Text("After VaultPass fills a complete sign-in form, it presses that form’s own sign-in button once. Not when another form on the page also asks for a password, or when VaultPass filled only part of the form.")
                .font(Typography.utility)
                .foregroundStyle(.secondary)
        }
    }
}

#if DEBUG
#Preview("SafariInlineMenuToggle") {
    CanvasPreview { _ in
        Form {
            SafariInlineMenuToggle()
            SafariPasskeyAutoSignInToggle()
            SafariAutoSubmitToggle()
        }
    }
}
#endif
