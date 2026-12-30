import SwiftUI
import UniformTypeIdentifiers

// MARK: - Organization sharing

/// Moves a personal item into an organization (Bitwarden "share"/"move to organization").
///
/// Only organizations whose role may manage collections are offered (the repository refuses
/// others), and only collections `canWrite` accepts. Errors stay inside the sheet. On success
/// the caller replaces the open item with the shared copy and the sheet closes.
struct ShareItemSheet: View {
    let item: VaultItem
    let organizations: [Organization]
    let collections: [OrgCollection]
    let onShare: (String, [String]) async throws -> Void
    /// Collections the user may add items to. Callers pass `{ !$0.readOnly }`. Declared after
    /// `onShare` so a trailing closure still binds to `onShare`.
    var canWrite: (OrgCollection) -> Bool = { _ in true }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.vaultReadOnly) private var readOnly
    @State private var organizationId = ""
    @State private var selected: Set<String> = []
    @State private var busy = false
    @State private var error: String?
    /// The server accepted the share but the local copy could not be refreshed.
    @State private var finishedWithWarning = false
    @FocusState private var pickerFocused: Bool

    /// Moving an item into an organization needs a collection the user may add items to, not
    /// a management role: Bitwarden lets any member share into a collection that is not
    /// read-only. The role gate here used to hide that from regular members.
    private var eligibleOrganizations: [Organization] {
        organizations.filter { org in
            collections.contains { $0.organizationId == org.id && canWrite($0) }
        }
    }

    private var availableCollections: [OrgCollection] {
        collections.filter { $0.organizationId == organizationId && canWrite($0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var organizationName: String {
        organizations.first { $0.id == organizationId }?.name ?? "the organization"
    }

    private var movedAttachments: [Attachment] { item.attachments.filter { !$0.isItemIcon } }

    /// Attachments without their own key were encrypted with the personal key by older apps.
    private var legacyAttachmentCount: Int { item.attachments.filter { $0.encryptedKey.isEmpty }.count }

    var body: some View {
        Group {
            if eligibleOrganizations.isEmpty { unavailable } else { mover }
        }
        .interactiveDismissDisabled(busy)
        .onAppear {
            if eligibleOrganizations.count == 1, let only = eligibleOrganizations.first { organizationId = only.id }
            pickerFocused = true
        }
    }

    /// No organization takes new items: a short explanation sized to its text, not an empty form.
    private var unavailable: some View {
        VStack(spacing: Spacing.authCardGap) {
            Image(systemName: "building.2")
                .font(Typography.screenIcon)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(spacing: Spacing.authHeaderGap) {
                Text("Can\u{2019}t Move to an Organization")
                    .font(Typography.screenHeading)
                    .accessibilityAddTraits(.isHeader)
                Text("None of your organizations lets you add \u{201C}\(item.name)\u{201D}. Ask an organization admin for a role that can manage collections.")
                    .font(Typography.screenBody)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("OK") { dismiss() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
        .padding(Spacing.authCardPadding)
        #if os(macOS)
        .frame(width: ControlMetrics.compactSheetWidth)
        #else
        .presentationDetents([.medium])
        #endif
    }

    private var mover: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            Text("Move \u{201C}\(item.name)\u{201D} to Organization").font(Typography.sectionHeader).accessibilityAddTraits(.isHeader)
                .sheetTextInset()
            Form {
                Picker("Organization", selection: $organizationId) {
                    Text("Choose an organization").tag("")
                    ForEach(eligibleOrganizations) { Text($0.name).tag($0.id) }
                }
                .focused($pickerFocused)
                .onChange(of: organizationId) { selected.removeAll() }
                Section("Collections") {
                    if organizationId.isEmpty {
                        Text("Choose an organization to see its collections.").font(Typography.fieldLabel)
                    } else {
                        ForEach(availableCollections) { collection in
                            NativeToggle(title: collection.name, isOn: Binding(
                                get: { selected.contains(collection.id) },
                                set: { if $0 { selected.insert(collection.id) } else { selected.remove(collection.id) } }
                            ))
                            .accessibilityLabel("Add to collection \(collection.name)")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(busy || finishedWithWarning)
            Group {
                summary
                if legacyAttachmentCount > 0 {
                    InlineNotice(message: "\(legacyAttachmentCount) attachment(s) use an older format. If the move is refused, save them to disk, delete them from the item, move it, then attach them again.")
                }
                if let error { InlineNotice(message: error, isError: true) }
                if busy {
                    HStack(spacing: Spacing.headerGap) {
                        ProgressView().controlSize(.small)
                        Text("Moving…").font(Typography.progressLabel)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .sheetTextInset()
            #if os(macOS)
            // Both buttons trailing, the action last, as macOS sheets place them.
            HStack {
                Spacer()
                cancelButton
                moveButton
            }
            #endif
        }
        #if os(macOS)
        .padding(Spacing.pageMargin)
        #endif
        .sheetFrame(minWidth: ControlMetrics.sheetMinWidth, idealWidth: ControlMetrics.sheetIdealWidth, minHeight: ControlMetrics.sheetMinHeight)
        .sheetActions(title: "Move to Organization", cancel: cancelButton, confirm: moveButton)
    }

    @ViewBuilder private var cancelButton: some View {
        if !finishedWithWarning {
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
        }
    }

    @ViewBuilder private var moveButton: some View {
        if finishedWithWarning {
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        } else {
            Button("Move") { share() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(readOnly || busy || organizationId.isEmpty || selected.isEmpty)
                .vaultMutationControl()
        }
    }

    /// Plain-language consequences, updated as the user chooses.
    @ViewBuilder
    private var summary: some View {
        VStack(alignment: .leading, spacing: Spacing.compact) {
            if organizationId.isEmpty {
                Text("The item moves from your personal vault into the organization you choose.")
            } else {
                Text("\u{201C}\(item.name)\u{201D} moves from your personal vault into \(organizationName). It cannot be moved back.")
                if selected.isEmpty {
                    Text("Select at least one collection. Members of the selected collections can see and use the item.")
                } else {
                    let names = availableCollections.filter { selected.contains($0.id) }.map(\.name)
                    Text("Members with access to \(names.formatted(.list(type: .and))) can see and use it.")
                }
                if !movedAttachments.isEmpty {
                    Text("Its \(movedAttachments.count) attachment(s) move with it; their keys are re-encrypted with the organization key.")
                }
            }
        }
        .font(Typography.fieldLabel)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func share() {
        guard !busy else { return }
        busy = true
        error = nil
        let org = organizationId
        let ids = selected.sorted()
        Task {
            do {
                try await onShare(org, ids)
                busy = false
                dismiss()
            } catch let sharing as SharingError {
                busy = false
                if case .sharedButRefreshNeeded = sharing { finishedWithWarning = true }
                show(sharing.localizedDescription)
            } catch {
                busy = false
                show(error.localizedDescription)
            }
        }
    }

    private func show(_ message: String) {
        error = message
        AccessibilityNotification.Announcement(message).post()
    }
}

// MARK: - Send creation and editing

/// "New Send" sheet. `init(list:)` supports text and file Sends; the closure initializer is
/// kept for callers that only create text Sends.
struct CreateSendSheet: View {
    @State private var model: SendEditorModel

    init(list: SendListViewModel) {
        _model = State(initialValue: SendEditorModel(mode: .create, actions: list.editorActions))
    }

    init(createdLink: (() -> URL?)? = nil, onCreate: @escaping (TextSendDraft) async throws -> Void) {
        let actions = SendEditorActions(
            createText: { draft in
                try await onCreate(draft)
                guard let link = createdLink?() else { return nil }
                return TextSend(id: link.absoluteString, name: draft.name, link: link)
            },
            createFile: nil, details: nil, update: nil, download: nil,
            copyLink: { SecretClipboard.shared.copy($0.absoluteString) })
        _model = State(initialValue: SendEditorModel(mode: .create, actions: actions))
    }

    var body: some View {
        SendEditorSheet(model: model)
    }
}

/// Create or edit form for one Send.
///
/// Keyboard: the name field has focus first, Return saves, Escape stops a running transfer
/// or closes the sheet. Validation messages appear after the first save attempt.
struct SendEditorSheet: View {
    @State private var model: SendEditorModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.vaultReadOnly) private var readOnly
    @FocusState private var nameFocused: Bool
    @State private var importing = false
    @State private var dropTargeted = false
    @State private var copied = false
    /// What the user typed in the access-limit field; nil while it simply shows `model.limit`.
    /// Kept apart from the model so a half-typed or invalid number never reaches it.
    @State private var limitText: String?

    init(model: SendEditorModel) {
        _model = State(initialValue: model)
    }

    init(list: SendListViewModel, editing send: TextSend) {
        _model = State(initialValue: SendEditorModel(mode: .edit(send), actions: list.editorActions))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            if let created = model.created {
                createdView(created).sheetTextInset()
            } else {
                form
            }
        }
        #if os(macOS)
        .padding(Spacing.pageMargin)
        #endif
        .sheetFrame(minWidth: ControlMetrics.sheetMinWidth, idealWidth: ControlMetrics.sheetIdealWidth,
                    minHeight: ControlMetrics.listSheetMinHeight, idealHeight: ControlMetrics.listSheetIdealHeight)
        .modifier(SendSheetBar(title: model.created == nil ? model.title : "Send Created", showsActions: model.created == nil,
                               cancel: cancelButton, submit: submitButton))
        .interactiveDismissDisabled(model.busy)
        .task {
            nameFocused = true
            await model.loadDetails()
        }
        .onChange(of: model.isFinished) { _, finished in if finished { dismiss() } }
        .onChange(of: model.statusAnnouncement) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in model.handleVaultLock() }
        .onDisappear { model.handleVaultLock() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url): model.chooseFile(url)
            case .failure: break // The panel reports its own errors; cancelling is not an error.
            }
        }
        .fileExporter(isPresented: Binding(get: { model.exportFile != nil },
                                           set: { if !$0 { model.finishExport(error: nil) } }),
                      document: model.exportFile.map { DecryptedFileDocument(url: $0.url) },
                      contentType: .data,
                      defaultFilename: model.exportName) { result in
            if case .failure(let error) = result { model.finishExport(error: error) }
            else { model.finishExport(error: nil) }
        }
    }

    // MARK: Form

    @ViewBuilder
    private var form: some View {
        #if os(macOS)
        Text(model.title).font(Typography.sectionHeader).accessibilityAddTraits(.isHeader)
        #endif
        Group { formNotices }.sheetTextInset()
        Form {
            if !model.isEditing && model.canCreateFiles {
                Picker("Type", selection: $model.kind) {
                    Text("Text").tag(SendKind.text)
                    Text("File").tag(SendKind.file)
                }
                .pickerStyle(.segmented)
            }
            TextField("Name", text: $model.name, prompt: Text("Required"))
                .focused($nameFocused)
                .accessibilityLabel("Send name")
                .disabled(model.editBlockedReason != nil)
            switch model.kind {
            case .text:
                Group {
                    NotesInput(title: "Text to share", text: $model.text)
                    NativeToggle(title: "Hide the text until the recipient reveals it", isOn: $model.hideText)
                }
                .disabled(model.editBlockedReason != nil)
            case .file:
                fileSection
            }
            Section("Availability") {
                DatePicker("Delete on", selection: $model.deletion)
                NativeToggle(title: "Expire before the deletion date", isOn: $model.expirationEnabled)
                if model.expirationEnabled {
                    DatePicker("Expires on", selection: $model.expiration)
                }
                NativeToggle(title: "Limit the number of accesses", isOn: $model.limitEnabled)
                if model.limitEnabled {
                    limitField
                }
                if let original = model.original {
                    LabeledContent("Accessed so far", value: "\(original.accessCount)")
                }
                // Only an existing Send has a link to switch off; a new one is simply not created.
                if model.isEditing {
                    NativeToggle(title: "Disable this Send (the link stops working)", isOn: $model.disabled)
                }
                // Dates alone hide the time zone they are read in; say it, and the limits, in words.
                Text(SendAvailability.summary(
                    deletion: model.deletion,
                    expiration: model.expirationEnabled ? model.expiration : nil,
                    limit: model.limitEnabled ? model.limit : nil))
                    .font(Typography.fieldLabel)
                    .secondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(model.editBlockedReason != nil)
            if model.canEditPassword {
                Section("Password") {
                    SecretInput(title: model.original?.hasPassword == true ? "New password" : "Password",
                                text: $model.password, isOptional: true)
                    if model.original?.hasPassword == true {
                        NativeToggle(title: "Remove the password", isOn: $model.removePassword)
                            .disabled(!model.password.isEmpty)
                    }
                    Text("Recipients must enter the password to open the Send. It is never stored in VaultPass.")
                        .font(Typography.utility)
                        .foregroundStyle(.secondary)
                }
                .disabled(model.editBlockedReason != nil)
            }
        }
        .formStyle(.grouped)
        .font(Typography.fieldValue)
        .disabled(model.busy || model.isLoadingDetails)
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isEditing, model.canCreateFiles, let url = urls.first else { return false }
            model.kind = .file
            model.chooseFile(url)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius)
                .stroke(Color.accentColor, lineWidth: ControlMetrics.dropOutlineWidth)
                .opacity(dropTargeted ? 1 : 0)
                .allowsHitTesting(false)
        }
        Group {
            if let message = model.visibleValidationMessage ?? model.errorMessage {
                InlineNotice(message: message, isError: true)
            }
            if model.busy { progressView }
        }
        .sheetTextInset()
        // The sheet's action bar is the control layer: neutral glass to leave, prominent glass
        // for the one action the sheet exists for. The form above stays plain content.
        #if os(macOS)
        HStack {
            cancelButton.modifier(FloatingActionStyle())
            Spacer()
            submitButton.modifier(FloatingActionStyle(prominent: true))
        }
        #endif
    }

    /// What the user should know before filling in the form.
    @ViewBuilder private var formNotices: some View {
        if model.isLoadingDetails {
            HStack(spacing: Spacing.headerGap) {
                ProgressView().controlSize(.small)
                Text("Loading Send…").font(Typography.fieldLabel)
            }
        }
        if let reason = model.editBlockedReason {
            InlineNotice(message: reason)
        } else if readOnly {
            // Offline: say why Save is disabled instead of leaving a dead button.
            InlineNotice(message: VaultAccessError.readOnly.localizedDescription)
        }
        if let summary = model.accessSummary {
            Label(summary, systemImage: "envelope.badge.shield.half.filled")
                .font(Typography.fieldLabel)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Access limited. \(summary)")
        }
    }

    private var cancelButton: some View {
        Button(model.busy ? "Stop" : "Cancel", role: .cancel) { model.cancel() }
            .keyboardShortcut(.cancelAction)
            .accessibilityHint(model.busy ? "Stops the transfer. Nothing is created." : "Closes without saving")
    }

    private var submitButton: some View {
        Button(model.isEditing ? "Save" : "Create Send") { model.submit() }
            .keyboardShortcut(.defaultAction)
            .disabled(readOnly || model.busy || model.isLoadingDetails || model.editBlockedReason != nil
                      || limitTextIsInvalid)
            .vaultMutationControl()
    }

    /// The typed limit cannot be used; Save waits so the last valid value is not saved silently.
    private var limitTextIsInvalid: Bool {
        guard model.limitEnabled, let limitText else { return false }
        return SendAvailability.parseLimit(limitText) == nil
    }

    /// Typed value for large limits (the stepper alone would take thousands of clicks), with
    /// the stepper beside it for small changes. Both edit the same `model.limit`.
    @ViewBuilder
    private var limitField: some View {
        LabeledContent("Maximum accesses") {
            HStack(spacing: Spacing.headerGap) {
                TextField(text: Binding(
                    get: { limitText ?? model.limit.formatted() },
                    set: { typed in
                        limitText = typed
                        if let value = SendAvailability.parseLimit(typed) { model.limit = value }
                    }), prompt: Text(verbatim: "1")) { Text("Maximum accesses") }
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: ControlMetrics.countFieldWidth)
                    .accessibilityLabel("Maximum accesses")
                    .onSubmit { if !limitTextIsInvalid { limitText = nil } }
                Stepper("Maximum accesses", value: Binding(
                    get: { model.limit },
                    set: { model.limit = $0; limitText = nil }),
                        in: SendAvailability.limitRange)
                    .labelsHidden()
            }
        }
        if limitTextIsInvalid {
            InlineNotice(message: "Enter a whole number from 1 to \(SendAvailability.limitRange.upperBound.formatted()).",
                         isError: true)
        }
    }

    @ViewBuilder
    private var fileSection: some View {
        if model.isEditing {
            LabeledContent("File") {
                Text([model.fileName, model.original?.fileSize].compactMap { $0 }.joined(separator: " · "))
                    .textSelection(.enabled)
            }
            if model.canDownload {
                if model.original?.hasPassword == true {
                    SecretInput(title: "Send password to download", text: $model.downloadPassword)
                }
                Button("Download File…", systemImage: "arrow.down.circle") { model.requestDownload() }
                    .disabled(model.busy || !model.hasAccessesLeft)
                    .accessibilityHint("Uses one access of the Send. You are asked to confirm first.")
                    .confirmationDialog("Use one access?",
                                        isPresented: Binding(get: { model.downloadConfirmation != nil },
                                                             set: { if !$0 { model.cancelDownloadConfirmation() } }),
                                        titleVisibility: .visible) {
                        Button("Download") { model.confirmDownload() }
                        Button("Cancel", role: .cancel) { model.cancelDownloadConfirmation() }
                    } message: {
                        Text(model.downloadConfirmation ?? "")
                    }
                Text("Bitwarden has no owner download, so downloading counts as one access of the Send.")
                    .font(Typography.utility)
                    .foregroundStyle(.secondary)
            }
        } else {
            LabeledContent("File") {
                HStack(spacing: Spacing.headerGap) {
                    Text(model.fileURL.map { "\($0.lastPathComponent) · \(model.fileSizeText ?? "")" } ?? "No file chosen")
                        .foregroundStyle(model.fileURL == nil ? .secondary : .primary)
                        .lineLimit(1)
                    Button("Choose File…") { importing = true }
                }
            }
            if let fileError = model.fileError { InlineNotice(message: fileError, isError: true) }
            Text("Choose or drop one file of up to 500 MB. It is encrypted before it leaves \(DeviceWording.thisDevice).")
                .font(Typography.utility)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var progressView: some View {
        Group {
            if let progress = model.progress {
                ProgressView(value: progress) {
                    Text(model.statusText ?? "Working…").font(Typography.progressLabel)
                } currentValueLabel: {
                    Text(progress, format: .percent.precision(.fractionLength(0))).font(Typography.utility)
                }
            } else {
                HStack(spacing: Spacing.headerGap) {
                    ProgressView().controlSize(.small)
                    Text(model.statusText ?? "Working…").font(Typography.progressLabel)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Created

    @ViewBuilder
    private func createdView(_ send: TextSend) -> some View {
        #if os(macOS)
        Text("Send created").font(Typography.sectionHeader).accessibilityAddTraits(.isHeader)
        #endif
        Text("Anyone with this link can open the Send until it is deleted, expires or reaches its access limit. The link contains the key, so share it only with the recipient.")
            .font(Typography.fieldLabel)
            .fixedSize(horizontal: false, vertical: true)
        Text(send.link.absoluteString)
            .font(Typography.fieldValue)
            .textSelection(.enabled)
            .lineLimit(4)
            .accessibilityLabel("Send link")
        if copied {
            Text("Link copied. The clipboard is cleared automatically.")
                .font(Typography.utility)
                .foregroundStyle(.secondary)
        }
        Spacer(minLength: Spacing.none)
        HStack {
            GlassEffectContainer(spacing: Spacing.headerGap) {
                HStack(spacing: Spacing.headerGap) {
                    Button("Copy Link", systemImage: "doc.on.doc") {
                        model.copyCreatedLink()
                        copied = true
                        AccessibilityNotification.Announcement("Link copied").post()
                    }
                    ShareLink(item: send.link)
                }
                .modifier(FloatingActionStyle())
            }
            Spacer()
            Button("Done") { model.finish() }
                .modifier(FloatingActionStyle(prominent: true))
                .keyboardShortcut(.defaultAction)
        }
    }
}

/// Wraps a decrypted Send file (a private scratch file) for the save panel. The contents are
/// read lazily when the user picks a destination; the editor shreds the file when the panel closes.
nonisolated struct DecryptedFileDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let url: URL

    init(url: URL) { self.url = url }

    init(configuration: ReadConfiguration) throws {
        // Export only; this document is never opened.
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        // No `.immediate`: the system copies from disk instead of loading the whole file.
        try FileWrapper(url: url, options: [])
    }
}

// MARK: - Send availability

/// Wording and validation for a Send's availability limits, kept out of the view for testing.
nonisolated enum SendAvailability {
    /// Bitwarden accepts any positive count; the upper bound keeps the field and stepper sane.
    static let limitRange = 1...1_000_000

    /// "Deleted on Thu, Dec 24 at 8:47 PM (KST). Expires on …. Max 5 accesses."
    /// The zone is named because a Send is usually opened by someone elsewhere, and a bare
    /// time would read as theirs. The year appears only when it is not this year.
    static func summary(deletion: Date, expiration: Date?, limit: Int?, now: Date = Date(),
                        timeZone: TimeZone = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent) -> String {
        var sentences = ["Deleted on \(moment(deletion, now: now, timeZone: timeZone, locale: locale))."]
        if let expiration {
            sentences.append("Expires on \(moment(expiration, now: now, timeZone: timeZone, locale: locale)).")
        }
        if let limit {
            sentences.append(limit == 1 ? "Max 1 access." : "Max \(limit.formatted(.number.locale(locale))) accesses.")
        }
        return sentences.joined(separator: " ")
    }

    /// The typed access limit, or nil when it is not a whole number in `limitRange`.
    /// The locale's grouping separator is accepted ("1,000"); anything else is refused rather
    /// than guessed at, so "1.5" or "10x" never becomes a different limit.
    static func parseLimit(_ text: String, locale: Locale = .autoupdatingCurrent) -> Int? {
        var digits = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let grouping = locale.groupingSeparator, !grouping.isEmpty {
            digits = digits.replacingOccurrences(of: grouping, with: "")
        }
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), let value = Int(digits),
              limitRange.contains(value) else { return nil }
        return value
    }

    private static func moment(_ date: Date, now: Date, timeZone: TimeZone, locale: Locale) -> String {
        // The locale's own calendar, so the year check agrees with the year that is shown.
        var calendar = locale.calendar
        calendar.timeZone = timeZone
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
        var dayStyle = style.weekday(.abbreviated).month(.abbreviated).day()
        if calendar.component(.year, from: date) != calendar.component(.year, from: now) {
            dayStyle = dayStyle.year()
        }
        let day = date.formatted(dayStyle)
        let time = date.formatted(style.hour().minute())
        let zone = date.formatted(style.timeZone(.specificName(.short)))
        return "\(day) at \(time) (\(zone))"
    }
}

/// The Send editor's iOS navigation bar. The "Send created" page keeps its own buttons, so the
/// bar shows only the title there.
private struct SendSheetBar<Cancel: View, Submit: View>: ViewModifier {
    let title: String
    let showsActions: Bool
    let cancel: Cancel
    let submit: Submit

    func body(content: Content) -> some View {
        content.sheetActions(title: title, cancel: Group { if showsActions { cancel } },
                             confirm: Group { if showsActions { submit } })
    }
}

#if DEBUG
#Preview("Sharing Sheets") {
    ShareItemSheet(item: CanvasData.samples[0], organizations: [], collections: [], onShare: { _, _ in })
}
#endif
