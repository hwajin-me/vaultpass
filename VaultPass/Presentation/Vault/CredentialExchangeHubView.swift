import SwiftUI
import UniformTypeIdentifiers

/// The single Import & Export entry: every route, what each one carries, and what no route can.
struct CredentialExchangeHubView: View {
    @ObservedObject var viewModel: CredentialExchangeViewModel

    var body: some View {
        // Every entry point is a neutral glass button: the hub has no single primary task, and
        // one prominent button would wrongly suggest which way data should flow.
        Form {
            Section {
                Text("In Apple Passwords, or any password manager that can export to another app, choose the items, then choose VaultPass. macOS passes them over directly: passwords, verification codes, notes, cards, identities, SSH keys and passkeys. No file is created, and you review everything here before it is saved.")
                if let problem = viewModel.availabilityProblem {
                    InlineNotice(message: problem, isError: true)
                }
            } header: {
                Text("Receive from another app")
            }
            .disabled(viewModel.readOnly)
            if viewModel.appleSync != nil {
                Section {
                    Button("Sync with Apple Passwords…") { viewModel.open(.appleSync) }
                        .modifier(FloatingActionStyle())
                    Text("Compares both sides, saves Passwords' changes here and sends VaultPass's back. macOS asks for your approval every time.")
                        .font(Typography.fieldLabel).foregroundStyle(.secondary)
                } header: {
                    Text("Two-way sync")
                }
                .disabled(viewModel.readOnly)
            }
            Section("Import from a file") {
                Button("Import from 1Password…") { viewModel.open(.onePassword) }
                    .modifier(FloatingActionStyle())
                Text("Includes the way to bring passkeys over from 1Password.")
                    .font(Typography.fieldLabel).foregroundStyle(.secondary)
                if viewModel.canImportVaultFiles {
                    Button("Import Bitwarden or Browser File…") { viewModel.open(.vaultFile) }
                        .modifier(FloatingActionStyle())
                    Text("Bitwarden and Vaultwarden JSON (also password protected) and CSV exports, and passwords exported from Chrome, Safari or Firefox.")
                        .font(Typography.fieldLabel).foregroundStyle(.secondary)
                }
            }
            .disabled(viewModel.readOnly)
            Section {
                Button("Send Items to Another App…") { viewModel.open(.exporting) }
                    .modifier(FloatingActionStyle())
                if viewModel.keepsHistory {
                    Button("Transfer History") { viewModel.open(.history) }
                        .modifier(FloatingActionStyle())
                }
            } header: {
                Text("Send")
            } footer: {
                Text("Transfers happen only when you start them. VaultPass cannot keep Apple Passwords in sync in the background, because macOS offers no public way to do that. To bring Passwords up to date, send again and show “Changed since last transfer”.")
            }
            .disabled(viewModel.readOnly)
            if viewModel.canExportVault {
                // Reading the vault is enough, so the export stays available offline and read-only.
                Section {
                    Button("Export Vault…") { viewModel.open(.vaultExport) }
                        .modifier(FloatingActionStyle())
                    Text("A backup of your personal vault as a Bitwarden JSON file, encrypted with a file password unless you choose otherwise.")
                        .font(Typography.fieldLabel).foregroundStyle(.secondary)
                } header: {
                    Text("Export")
                }
            }
        }
        .formStyle(.grouped)
        .overlay(alignment: .bottom) {
            if viewModel.readOnly, let notice = viewModel.accessNotice {
                InlineNotice(message: notice)
            }
        }
    }
}

/// Honest guide for 1Password: what each route carries, the one that moves passkeys today,
/// and the .1pux file for everything else.
struct OnePasswordImportGuideView: View {
    @ObservedObject var viewModel: CredentialExchangeViewModel
    @State private var choosingFile = false

    /// 1Password's unencrypted export format, a ZIP archive.
    private static let onePux = UTType(filenameExtension: "1pux", conformingTo: .zip) ?? .zip

    var body: some View {
        Form {
            Section {
                Text("1Password puts passkeys only into a direct app-to-app transfer, and today only 1Password on iPhone, iPad and Android offers it. 1Password for Mac cannot send them yet, and its export files leave passkeys out.")
            } header: {
                Text("Passkeys")
            }
            Section("Route 1: everything including passkeys") {
                LabeledContent("1.", value: "On iPhone or iPad, in 1Password, export your items to another app and choose Passwords.")
                LabeledContent("2.", value: "Wait for iCloud Keychain to bring them to this Mac.")
                LabeledContent("3.", value: "In Passwords on this Mac, export the items to an app and choose VaultPass. Review them here.")
                Text("Logins you already imported from a 1Password file are recognised: VaultPass offers to add each passkey to its login instead of making a second item. When 1Password for Mac offers the same transfer, choose VaultPass there directly.")
                    .font(Typography.fieldLabel).foregroundStyle(.secondary)
            }
            if viewModel.canReadOnePasswordFiles {
                Section {
                    Text("In 1Password for Mac, choose File › Export, pick the account and the 1PUX format. Logins, cards, notes, identities, documents, sections and custom fields, verification codes, several website addresses, tags, favourites, archived items and previous passwords are read. Attached files and custom icons included in the archive are uploaded with the items. Transfer passkeys directly from 1Password on iPhone or iPad.")
                    InlineNotice(message: "The export file is not encrypted. VaultPass reads it in memory and never copies it, but anyone with the file can read every password. Delete it after the import; VaultPass offers to move it to the Trash.", isError: true)
                    Button("Choose .1pux File…") { choosingFile = true }
                        .modifier(FloatingActionStyle(prominent: true))
                        .disabled(viewModel.busy || viewModel.readOnly)
                } header: {
                    Text("Route 2: a 1Password export file, without passkeys")
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [Self.onePux], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): if let url = urls.first { viewModel.importOnePasswordFile(url) }
            case .failure: viewModel.fileSelectionFailed()
            }
        }
    }
}

/// What was sent and received, kept only on this Mac.
struct CredentialTransferHistoryView: View {
    @ObservedObject var viewModel: CredentialExchangeViewModel
    @State private var confirmingClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            Text("Kept only on this Mac, for the signed-in account. It holds item IDs and dates, no names, addresses or secrets, and is used to spot items sent or received before.")
                .font(Typography.fieldLabel)
            if viewModel.history.isEmpty {
                ContentUnavailableView("No Transfers Yet", systemImage: "arrow.left.arrow.right",
                                       description: Text("Transfers you make appear here."))
            } else {
                List(viewModel.history) { record in
                    VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
                        Text(Self.headline(record)).font(Typography.listTitle)
                        Text(Self.detail(record)).font(Typography.listSubtitle).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Button("Clear History…", role: .destructive) { confirmingClear = true }
                .modifier(FloatingActionStyle())
                .disabled(viewModel.busy || viewModel.history.isEmpty && viewModel.historyNotice == nil)
        }
        .confirmationDialog("Clear the transfer history for this account?", isPresented: $confirmingClear) {
            Button("Clear History", role: .destructive) { viewModel.clearHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Items stay in your vault. Later transfers will no longer recognise items sent or received before.")
        }
    }

    static func headline(_ record: CredentialTransferRecord) -> String {
        let count = record.marks.count
        return record.direction == .sent
            ? "Sent \(count) items to \(record.counterpart)" : "Received \(count) items from \(record.counterpart)"
    }

    static func detail(_ record: CredentialTransferRecord) -> String {
        let outcome: String
        switch record.outcome {
        case .handedOff: outcome = "Handed to macOS; the receiving app decides what it keeps"
        case .resultUnknown: outcome = "macOS did not confirm; check the receiving app before sending again"
        case .completed: outcome = "Completed"
        case .partial: outcome = record.failed > 0 ? "Partly completed, \(record.failed) failed" : "Stopped part-way; imported items were kept"
        }
        return record.date.formatted(date: .abbreviated, time: .shortened) + " · " + outcome
    }
}

/// Bitwarden JSON (plain or password protected), Bitwarden CSV and browser password CSV files.
struct VaultFileImportView: View {
    @ObservedObject var viewModel: CredentialExchangeViewModel
    @State private var choosingFile = false
    @State private var password = ""
    @FocusState private var passwordFocused: Bool

    private static let fileTypes: [UTType] = [.json, .commaSeparatedText]

    var body: some View {
        Form {
            Section {
                Text("Choose a Bitwarden or Vaultwarden export (JSON, also password protected, or CSV), or a passwords file exported from Chrome, Safari or Firefox. You review every item before anything is saved. Lines that cannot be read are listed with their line number; the rest still import.")
                InlineNotice(message: "Files that are not encrypted hold every password in readable form. VaultPass reads them in memory and never copies them. Delete the file after the import; VaultPass offers to move it to the Trash.")
                Button("Choose File…") { choosingFile = true }
                    .modifier(FloatingActionStyle(prominent: !viewModel.filePasswordNeeded))
                    .disabled(viewModel.busy || viewModel.readOnly)
            } header: {
                Text("Import a file")
            }
            if viewModel.filePasswordNeeded, let file = viewModel.pendingVaultFile {
                Section {
                    Text("“\(file.lastPathComponent)” is protected with a file password: the one chosen when it was exported.")
                    HStack {
                        SecureField("File password", text: $password)
                            .focused($passwordFocused)
                            .onSubmit(submit)
                            .disabled(viewModel.busy)
                            .frame(maxWidth: Spacing.pickerWidth)
                        // Once a file waits for its password, opening it is the primary action.
                        Button("Open File", action: submit)
                            .modifier(FloatingActionStyle(prominent: true))
                            .disabled(viewModel.busy || password.isEmpty)
                    }
                    if let error = viewModel.filePasswordError { InlineNotice(message: error, isError: true) }
                } header: {
                    Text("File password")
                }
                .onAppear { passwordFocused = true }
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: Self.fileTypes, allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                password = ""
                if let url = urls.first { viewModel.importVaultFile(url) }
            case .failure:
                viewModel.fileSelectionFailed()
            }
        }
        .onDisappear { password = "" }
    }

    private func submit() {
        guard let file = viewModel.pendingVaultFile, !password.isEmpty, !viewModel.busy else { return }
        var bytes = Data(password.utf8)
        password = ""
        viewModel.importVaultFile(file, password: bytes)
        bytes.wipe()
    }
}

/// "Export Vault…": encrypted Bitwarden JSON by default, plain JSON only behind a warning, and
/// always after the master password.
struct VaultExportView: View {
    @ObservedObject var viewModel: CredentialExchangeViewModel
    @State private var filePassword = ""
    @State private var confirmation = ""

    var body: some View {
        Form {
            Section {
                Text("Writes your personal vault to a Bitwarden JSON file that VaultPass, Bitwarden and Vaultwarden can import. Organization items, items in the trash, attachments and passkeys are not included.")
                Picker("Format", selection: $viewModel.vaultExportFormat) {
                    ForEach(VaultExportFormat.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .disabled(viewModel.busy)
            } header: {
                Text("Export your vault")
            }
            switch viewModel.vaultExportFormat {
            case .passwordProtectedJSON:
                Section {
                    SecureField("File password", text: $filePassword)
                    SecureField("Confirm file password", text: $confirmation)
                    Text("At least \(VaultFilePolicy.minimumPasswordLength) characters, different from your master password. It is needed to import the file, and VaultPass cannot recover it.")
                        .font(Typography.fieldLabel).foregroundStyle(.secondary)
                    if let error = viewModel.exportPasswordError { InlineNotice(message: error, isError: true) }
                } header: {
                    Text("File password")
                }
                .disabled(viewModel.busy || viewModel.needsMasterPassword)
            case .plainJSON:
                Section {
                    InlineNotice(message: "A file that is not encrypted holds every password in readable form. Anyone who can open it, or any backup or sync service that copies it, can read your vault.", isError: true)
                }
            }
            Section {
                if viewModel.needsMasterPassword {
                    MasterPasswordPrompt(count: 0, error: viewModel.masterPasswordError, busy: viewModel.busy,
                                         verify: { viewModel.verifyMasterPasswordAndExportVault($0) },
                                         cancel: { viewModel.cancelMasterPassword() },
                                         text: "Enter your master password to export your vault.",
                                         actionTitle: "Verify and Choose Location…")
                } else {
                    Button("Export Vault…", action: start)
                        .modifier(FloatingActionStyle(prominent: true))
                        .disabled(viewModel.busy || !viewModel.canExportVault)
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Export your vault without encryption?", isPresented: $viewModel.confirmingPlainExport) {
            Button("Export Without Encryption", role: .destructive) { viewModel.confirmPlainExport() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every password, card number and note will be readable by anyone who gets the file. Choose the encrypted format unless another app needs plain JSON.")
        }
        .onChange(of: viewModel.vaultExportFormat) { _, _ in
            filePassword = ""
            confirmation = ""
        }
        .onDisappear {
            filePassword = ""
            confirmation = ""
        }
    }

    private func start() {
        var password = Data(filePassword.utf8)
        var repeated = Data(confirmation.utf8)
        viewModel.beginVaultExport(filePassword: password, confirmation: repeated)
        password.wipe()
        repeated.wipe()
        if viewModel.exportPasswordError == nil {
            filePassword = ""
            confirmation = ""
        }
    }
}

#if DEBUG
#Preview("Credential Exchange Hub View") {
    CanvasPreview { data in
        CredentialExchangeHubView(viewModel: data.container.credentialExchange)
    }
}
#endif
