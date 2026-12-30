import SwiftUI
import UniformTypeIdentifiers
import os

extension EnvironmentValues {
    /// Key and certificate conversion, built by the app from the Data layer. Nil hides it.
    @Entry var keyFiles: (any KeyFileConverting)? = nil
}

private let keyFileLogger = Logger(subsystem: "com.vaultpass", category: "KeyFiles")

/// A file the user picked, read with its sandbox access and never beyond the size limit.
private func readPickedFile(_ url: URL, limit: Int) throws -> Data {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() } // Read-only handle: closing cannot lose data.
    let data = try file.read(upToCount: limit + 1) ?? Data()
    guard data.count <= limit else { throw KeyFileError.tooLarge }
    return data
}

private struct ProblemText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(Typography.fieldLabel)
            .foregroundStyle(.red)
    }
}

// MARK: - Import a key

/// Fills an SSH key's private and public key from a file.
struct SSHKeyFileImportRow: View {
    @Binding var draft: DraftSSHKeyContent
    @Environment(\.keyFiles) private var keyFiles
    @State private var choosing = false
    @State private var asksPassword = false
    @State private var password = ""
    /// The P12 file waiting for its password.
    @State private var sealed: Data?
    @State private var problem: String?

    var body: some View {
        if keyFiles != nil {
            VStack(alignment: .leading, spacing: Spacing.compact) {
                Button("Import Key File…", systemImage: "square.and.arrow.down") { choosing = true }
                    .accessibilityHint("Replaces the private and public key in this form")
                    .fileImporter(isPresented: $choosing, allowedContentTypes: [.item]) { result in
                        do {
                            load(try readPickedFile(result.get(), limit: CertificateFile.limit), password: nil)
                        } catch { show(error) }
                    }
                    .fileDialogBrowserOptions(.includeHiddenFiles)
                    .alert("File Password", isPresented: $asksPassword) {
                        SecureField("Password", text: $password)
                        Button("Import") {
                            if let sealed { load(sealed, password: password) }
                            forget()
                        }
                        Button("Cancel", role: .cancel) { forget() }
                    } message: { Text("Enter the password of the P12 or PFX file. It is not saved.") }
                Text("OpenSSH, PEM, P8, P12 or PFX · Ed25519, ECDSA or RSA without a passphrase.")
                    .font(Typography.fieldLabel)
                    .foregroundStyle(.secondary)
                if let problem { ProblemText(problem) }
            }
        }
    }

    private func forget() {
        password = ""
        sealed = nil
    }

    private func load(_ data: Data, password: String?) {
        guard let keyFiles else { return }
        do {
            let contents = try keyFiles.read(data, password: password)
            guard let key = contents.privateKey else { throw contents.missingKeyError }
            draft.privateKey = key.openSSH
            draft.publicKey = key.publicKey
            problem = nil
            AccessibilityNotification.Announcement("Key imported").post()
        } catch KeyFileError.passwordRequired {
            sealed = data
            asksPassword = true
        } catch { show(error) }
    }

    private func show(_ error: any Error) {
        keyFileLogger.error("Key import failed: \(String(describing: type(of: error)), privacy: .public)")
        problem = error.localizedDescription
        AccessibilityNotification.Announcement(error.localizedDescription).post()
    }
}

// MARK: - SSH config

/// Host, HostName, User, Port and IdentityFile, stored as the item's custom fields.
struct SSHConfigEditSection: View {
    @Binding var fields: [DraftCustomField]
    @State private var choosing = false
    @State private var found: [SSHHostConfig] = []
    @State private var problem: String?

    var body: some View {
        Section {
            ForEach(SSHHostConfig.Field.allCases, id: \.self) { field in
                EditFieldRow(label: field.keyword, text: Binding(
                    get: { fields.sshHostConfig[field] },
                    set: { fields.sshHostConfig[field] = $0 }))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
            }
            ForEach(fields.sshHostConfig.problems, id: \.self) { ProblemText($0) }
            Button("Import SSH Config…", systemImage: "square.and.arrow.down") { choosing = true }
                .fileImporter(isPresented: $choosing, allowedContentTypes: [.item]) { result in
                    do {
                        // Generous for a config file, small enough to parse at once.
                        let data = try readPickedFile(result.get(), limit: 256 * 1024)
                        found = SSHHostConfig.parse(String(decoding: data, as: UTF8.self))
                        problem = found.isEmpty ? "The file has no Host entries that can be imported." : nil
                        if found.count == 1 { use(found[0]) }
                    } catch KeyFileError.tooLarge {
                        problem = "The file is too large for an SSH config."
                    } catch {
                        keyFileLogger.error("SSH config import failed: \(String(describing: type(of: error)), privacy: .public)")
                        problem = error.localizedDescription
                    }
                }
                .fileDialogBrowserOptions(.includeHiddenFiles)
            if !found.isEmpty {
                Menu("Choose Host (\(found.count))") {
                    ForEach(found.indices, id: \.self) { index in
                        Button(found[index][.host]) { use(found[index]) }
                    }
                }
            }
            if let problem { ProblemText(problem) }
        } header: {
            Text("SSH Config")
        } footer: {
            Text("Used to build a Host entry for ~/.ssh/config. Leave IdentityFile empty to use the item's name.")
        }
    }

    private func use(_ config: SSHHostConfig) {
        fields.sshHostConfig = config
        found = []
    }
}

/// The generated `Host` entry, to copy or save as a file for `Include`.
struct SSHConfigDetailSection: View {
    let config: SSHHostConfig
    let item: VaultItem
    let onCopy: (String) -> Void
    @State private var saving = false
    @State private var problem: String?

    /// Fields this section shows; none when they cannot form an entry, so they stay visible.
    static func shownFieldIndices(in fields: [CustomField]) -> Set<Int> {
        SSHHostConfig(customFields: fields).rendered(defaultIdentityFile: "x") == nil ? [] : SSHHostConfig.indices(in: fields)
    }

    var body: some View {
        let fileName = SSHHostConfig.fileName(for: item.name)
        if let text = config.rendered(defaultIdentityFile: "~/.ssh/" + fileName) {
            ItemDetailSection("SSH Config", headerActions: {
                Button("Save…") { saving = true }
                    .accessibilityLabel("Save SSH config")
                    // Never "config": saving over ~/.ssh/config would drop the user's other hosts.
                    .fileExporter(isPresented: $saving, document: KeyFileDocument(data: Data(text.utf8)),
                                  contentType: .data, defaultFilename: fileName + ".conf") { result in
                        if case .failure(let error) = result {
                            keyFileLogger.error("SSH config export failed: \(String(describing: type(of: error)), privacy: .public)")
                            problem = error.localizedDescription
                        } else { problem = nil }
                    }
            }) {
                FieldRowView(label: "Host Entry", value: text.trimmingCharacters(in: .newlines), itemId: item.id,
                             isMultiLine: true, monospacedValue: true, onCopy: onCopy)
                if let problem { ProblemText(problem) }
            }
        } else if !config.isEmpty {
            ItemDetailSection("SSH Config") {
                ProblemText(config.problems.first ?? "Add a Host or HostName to build the entry.")
            }
        }
    }
}

// MARK: - Export

/// `nonisolated`: SwiftUI writes documents off the main actor.
nonisolated struct KeyFileDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        Self.wrapper(data)
    }

    static func wrapper(_ data: Data) -> FileWrapper {
        let file = FileWrapper(regularFileWithContents: data)
        // ssh refuses private keys that other users can read. Set one attribute: replacing the
        // whole dictionary raises an exception because the file type is then missing.
        file.fileAttributes[FileAttributeKey.posixPermissions.rawValue] = NSNumber(value: 0o600)
        return file
    }
}

/// Saves an SSH key or a stored certificate file in another format.
///
/// Security goal: a private key leaves the vault only after the item's re-prompt, never from a
/// collection that hides passwords, and after the user is told that the file is not protected.
struct KeyFileExportMenu: View {
    enum Source {
        case sshKey(SSHKeyContent)
        case certificate([CustomField])
    }

    private enum Request: Equatable {
        case original
        case format(KeyFileFormat)

        /// An original certificate file may hold a private key, so it is treated as one.
        var isSecret: Bool {
            switch self {
            case .original: true
            case .format(let format): format.isPrivateKey
            }
        }
    }

    let source: Source
    let itemName: String

    /// A choice waiting for confirmation or the stored file's password.
    private struct Pending: Identifiable {
        let id = UUID()
        let request: Request
        let needsPassword: Bool
    }

    @Environment(\.keyFiles) private var keyFiles
    @Environment(\.secretGate) private var gate
    @State private var pending: Pending?
    @State private var document: KeyFileDocument?
    @State private var publicFileName = ""
    @State private var saving = false
    @State private var problem: String?

    var body: some View {
        if keyFiles != nil, !requests.isEmpty {
            Menu("Export…") {
                ForEach(requests.indices, id: \.self) { index in
                    let choice = requests[index]
                    Button(title(choice)) { start(choice) }
                        .disabled(choice.isSecret && gate.hiddenReason != nil)
                }
            }
            .fixedSize()
            .accessibilityLabel("Export key or certificate")
            .sheet(item: $pending) { pending in
                KeyFileExportSheet(title: pending.request.isSecret ? "Export Private Key" : title(pending.request),
                                   message: message(pending), needsPassword: pending.needsPassword,
                                   isSecret: pending.request.isSecret, fileName: fileName(pending.request)) { password in
                    try converted(pending.request, password: password)
                }
            }
            .fileExporter(isPresented: $saving, document: document, contentTypes: [.data], defaultFilename: publicFileName,
                          onCompletion: { result in
                              document = nil
                              if case .failure(let error) = result { fail(error) }
                          }, onCancellation: { document = nil })
            .alert("Export", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK") { problem = nil }
            } message: { Text(problem ?? "") }
        }
    }

    private var requests: [Request] {
        switch source {
        case .sshKey(let key):
            KeyFileFormat.sshKeyFormats
                .filter { $0 == .publicKey ? key.publicKey?.isEmpty == false : key.privateKey?.isEmpty == false }
                .map(Request.format)
        case .certificate:
            [.original] + (KeyFileFormat.certificateFormats + [.p8, .pem, .openSSH]).map(Request.format)
        }
    }

    private func title(_ request: Request) -> String {
        switch request {
        case .original: "Original File"
        case .format(let format): format.title
        }
    }

    private func message(_ pending: Pending) -> String {
        let password = pending.needsPassword ? "Enter the password of the stored file. " : ""
        return switch pending.request {
        case .original: "The file is saved as it was imported and may contain a private key."
        case .format(let format) where format.isPrivateKey:
            password + "The saved file is not encrypted. Anyone who can read it can use the key."
        default: password
        }
    }

    private func fileName(_ request: Request) -> String {
        let base = SSHHostConfig.fileName(for: itemName)
        switch request {
        case .original:
            if case .certificate(let fields) = source, let name = ItemTemplate.certificate.value("file", in: fields) {
                return (name as NSString).lastPathComponent
            }
            return base
        case .format(let format):
            guard let suffix = format.fileExtension else { return base }
            // The item is often named after its file: "server.pem" becomes "server.crt".
            let known = ["pem", "p8", "p12", "pfx", "crt", "cer", "der", "pub"]
            let stem = known.contains((base as NSString).pathExtension) ? (base as NSString).deletingPathExtension : base
            return stem + "." + suffix
        }
    }

    // MARK: Steps

    private func start(_ choice: Request) {
        if choice.isSecret, gate.isLocked { gate.unlock?({ prepare(choice) }) } else { prepare(choice) }
    }

    /// Reads the file once first, so a damaged or unsupported key is reported before anything
    /// is asked. Secret output is dropped here and made again after the confirmation.
    private func prepare(_ choice: Request) {
        do {
            let data = try converted(choice, password: nil)
            guard !choice.isSecret else {
                pending = Pending(request: choice, needsPassword: false)
                return
            }
            publicFileName = fileName(choice)
            document = KeyFileDocument(data: data)
            saving = true
        } catch KeyFileError.passwordRequired {
            pending = Pending(request: choice, needsPassword: true)
        } catch { fail(error) }
    }

    private func converted(_ request: Request, password: String?) throws -> Data {
        guard let keyFiles else { throw KeyFileError.unsupported }
        switch (source, request) {
        case (.certificate(let fields), _):
            guard CertificateFile.intact(fields), let data = CertificateFile.decode(fields) else { throw KeyFileError.damaged }
            guard case .format(let format) = request else { return data }
            return try keyFiles.write(keyFiles.read(data, password: password), as: format)
        case (.sshKey(let key), .format(.publicKey)):
            return Data(((key.publicKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines) + "\n").utf8)
        case (.sshKey(let key), .format(let format)):
            let text = (key.privateKey ?? "").replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
            // As stored, which also covers OpenSSH keys that keep their own passphrase.
            if format == .openSSH, text.hasPrefix("-----BEGIN OPENSSH ") { return Data(text.utf8) }
            return try keyFiles.write(keyFiles.read(Data(text.utf8), password: nil), as: format)
        case (.sshKey, .original):
            throw KeyFileError.unsupported
        }
    }

    private func fail(_ error: any Error) {
        keyFileLogger.error("Key export failed: \(String(describing: type(of: error)), privacy: .public)")
        problem = error.localizedDescription
    }
}

/// Confirms an export, asks for a P12 password and saves the file. One sheet owns all three steps,
/// so no alert or save panel has to be presented while another one closes.
private struct KeyFileExportSheet: View {
    let title: String
    let message: String
    let needsPassword: Bool
    let isSecret: Bool
    let fileName: String
    let convert: (String?) throws -> Data

    @Environment(\.dismiss) private var dismiss
    @Environment(\.secretGate) private var gate
    @State private var password = ""
    @State private var document: KeyFileDocument?
    @State private var saving = false
    @State private var problem: String?
    /// The file is saved and `problem` only explains its permissions.
    @State private var saved = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(message)
                    if needsPassword, !saved {
                        SecureField("File Password", text: $password)
                            .onSubmit(export)
                    }
                    if let problem { ProblemText(problem) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(saved ? "Done" : "Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Export", action: export)
                        .disabled(saved || (needsPassword && password.isEmpty))
                }
            }
        }
        #if os(macOS)
        .frame(width: ControlMetrics.keyExportSheetWidth, height: ControlMetrics.keyExportSheetHeight)
        #else
        .presentationDetents([.medium])
        #endif
        .fileExporter(isPresented: $saving, document: document, contentTypes: [.data], defaultFilename: fileName,
                      onCompletion: completed, onCancellation: { document = nil })
        .onDisappear {
            password = ""
            document = nil
        }
    }

    private func export() {
        // The re-prompt can expire, or the collection's rules change, while the sheet is open.
        guard !isSecret || (!gate.isLocked && gate.hiddenReason == nil) else {
            report("This item is protected again. Close this window and export once more.")
            return
        }
        do {
            document = KeyFileDocument(data: try convert(needsPassword ? password : nil))
            problem = nil
            saving = true
        } catch {
            keyFileLogger.error("Key export failed: \(String(describing: type(of: error)), privacy: .public)")
            report(error.localizedDescription)
        }
    }

    private func report(_ text: String) {
        problem = text
        AccessibilityNotification.Announcement(text).post()
    }

    private func completed(_ result: Result<URL, any Error>) {
        document = nil
        switch result {
        case .failure(let error):
            keyFileLogger.error("Key export failed: \(String(describing: type(of: error)), privacy: .public)")
            report(error.localizedDescription)
        case .success(let url):
            #if os(macOS)
            if isSecret {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    // The save panel may replace a file and keep that file's wider permissions.
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                } catch {
                    keyFileLogger.error("Could not restrict an exported key: \(String(describing: type(of: error)), privacy: .public)")
                    saved = true
                    password = ""
                    report("The file was saved, but other users of this Mac may be able to read it. Run “chmod 600” on it.")
                    return
                }
            }
            #endif
            dismiss()
        }
    }
}

#if DEBUG
#Preview("Key File Views", traits: CanvasData.itemLayout) {
    CanvasPreview { data in
        ItemEditView(viewModel: data.editor(data.items[5]), isPresented: .constant(true))
    }
}
#endif
