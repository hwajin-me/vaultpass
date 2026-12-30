import SwiftUI

/// The guided "Sync with Apple Passwords" flow, shown inside the Import & Export window.
struct AppleSyncView: View {
    @ObservedObject var viewModel: AppleSyncViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            if let error = viewModel.errorMessage { InlineNotice(message: error, isError: true) }
            if let message = viewModel.message { Text(message).font(Typography.fieldValue) }
            if viewModel.busy { progress }
            if viewModel.needsMasterPassword {
                MasterPasswordPrompt(count: 1, error: viewModel.masterPasswordError, busy: viewModel.busy,
                                     verify: { viewModel.verifyMasterPassword($0) },
                                     cancel: { viewModel.cancelMasterPassword() },
                                     text: "Some items in this sync ask for your master password. Enter it once for this sync.",
                                     actionTitle: "Verify")
            }
            switch viewModel.step {
            case .overview, .finished: AppleSyncOverview(viewModel: viewModel)
            case .waiting: waiting
            case .review: AppleSyncReview(viewModel: viewModel)
            case .readyToSend: readyToSend
            }
        }
        .task { await viewModel.refresh(onlyIfUsed: false) }
        .onChange(of: viewModel.errorMessage) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
        .onChange(of: viewModel.message) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }

    @ViewBuilder private var progress: some View {
        if viewModel.total > 0 {
            ProgressView(value: Double(viewModel.completed), total: Double(viewModel.total))
                .accessibilityLabel("Sync progress, \(viewModel.completed) of \(viewModel.total)")
        } else {
            ProgressView("Working…").accessibilityLabel("Sync in progress")
        }
    }

    private var waiting: some View {
        Form {
            Section {
                LabeledContent("1.", value: "Open the Passwords app.")
                LabeledContent("2.", value: "Choose File › Export to an app, select the passwords to compare (all of them gives the full picture), and choose VaultPass.")
                LabeledContent("3.", value: "Approve the transfer. The review opens here.")
            } header: {
                Text("Send your passwords from Passwords to VaultPass")
            } footer: {
                Text("Items you leave out of the export are shown as missing, never deleted.")
            }
            Button("Cancel Sync", role: .cancel) { viewModel.cancel() }
        }
        .formStyle(.grouped)
    }

    private var readyToSend: some View {
        Form {
            Section {
                Text("\(viewModel.sendCount) \(viewModel.sendCount == 1 ? "item is" : "items are") new or changed in VaultPass. Send them to Passwords now: macOS asks you to choose Passwords and approve.")
                    .font(Typography.fieldValue)
                HStack {
                    Button("Send to Passwords…") { viewModel.send() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(viewModel.busy)
                    Button("Not Now") { viewModel.skipSend() }.disabled(viewModel.busy)
                }
            } header: {
                Text("Send VaultPass's changes")
            } footer: {
                Text("macOS does not report what Passwords stored. The next sync confirms each item, or shows it again.")
            }
        }
        .formStyle(.grouped)
    }
}

/// Status between syncs, the start button and the reminder.
private struct AppleSyncOverview: View {
    @ObservedObject var viewModel: AppleSyncViewModel
    @State private var confirmingStartOver = false

    var body: some View {
        Form {
            Section {
                if let status = viewModel.status {
                    LabeledContent("Last sync") {
                        if let date = status.lastSync { Text(date, format: .relative(presentation: .named)) } else { Text("Never") }
                    }
                    LabeledContent("Waiting to be sent", value: "\(status.waitingToSend)")
                    LabeledContent("Sent, to be confirmed", value: "\(status.awaitingConfirmation)")
                    LabeledContent("Left for review", value: "\(status.toReview)")
                    if let phase = status.interrupted {
                        InlineNotice(message: Self.interruption(phase))
                    }
                }
                if viewModel.needsStartOver {
                    Button("Start Over…", role: .destructive) { confirmingStartOver = true }
                        .accessibilityHint("Clears the sync record on this Mac. Your items are not changed.")
                }
                Button("Sync with Apple Passwords…") { viewModel.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(viewModel.busy || viewModel.readOnly)
                if viewModel.readOnly {
                    InlineNotice(message: VaultAccessError.readOnly.localizedDescription)
                }
            } header: {
                Text("Apple Passwords")
            } footer: {
                Text("macOS asks for your approval every time items move between Passwords and VaultPass.")
            }
            Section {
                Picker("Remind me to sync", selection: Binding(get: { viewModel.reminder },
                                                              set: { viewModel.setReminder($0) })) {
                    ForEach(AppleSyncReminder.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if let notice = viewModel.reminderNotice { InlineNotice(message: notice, isError: true) }
            } footer: {
                Text("The sync record stays on this Mac. Signing out removes it.")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Start the Apple Passwords sync over?", isPresented: $confirmingStartOver) {
            Button("Start Over", role: .destructive) { viewModel.startOver() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("VaultPass forgets which items were linked, for every account on this Mac. No item in VaultPass or Passwords changes. The next sync links identical items again and asks about the rest.")
        }
    }

    private static func interruption(_ phase: AppleSyncAttempt.Phase) -> String {
        switch phase {
        case .sending:
            "The last sync stopped while handing items to macOS. They may or may not have arrived; the next sync checks."
        case .saving:
            "The last sync stopped while saving. What was saved stays saved; sync again to finish."
        default:
            "The last sync stopped during the review. Nothing was changed; sync again."
        }
    }
}

/// The review: what goes where, conflicts side by side, and every held item with its reason.
private struct AppleSyncReview: View {
    @ObservedObject var viewModel: AppleSyncViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            if let name = viewModel.sourceName {
                Text("Received from \(name).").font(Typography.fieldLabel).foregroundStyle(.secondary)
            }
            if let warning = viewModel.sourceWarning {
                InlineNotice(message: warning, isError: true)
                Toggle("This transfer came from Apple Passwords", isOn: $viewModel.sourceConfirmed)
            }
            List {
                ForEach(Self.sections) { section in
                    let rows = viewModel.rows.filter { section.kinds.contains($0.kind) }
                    if !rows.isEmpty {
                        Section(section.title) {
                            ForEach(rows) { row in AppleSyncRowView(viewModel: viewModel, row: row) }
                        }
                    }
                }
            }
            .listStyle(.inset)
            HStack {
                Button("Cancel Sync", role: .cancel) { viewModel.cancel() }
                Spacer()
                Button("Save to VaultPass") { viewModel.save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(viewModel.busy || !viewModel.sourceConfirmed)
                    .accessibilityHint("Saves the chosen changes from Passwords, then offers to send VaultPass's changes")
            }
        }
    }

    private struct ReviewSection: Identifiable {
        let title: String
        let kinds: [AppleSyncRow.Kind]
        var id: String { title }
    }

    private static let sections = [
        ReviewSection(title: "Conflicts: choose a side", kinds: [.conflict]),
        ReviewSection(title: "Possible duplicates", kinds: [.possibleDuplicate]),
        ReviewSection(title: "Missing on one side", kinds: [.missingInApple, .missingInVaultPass]),
        ReviewSection(title: "Held", kinds: [.held]),
        ReviewSection(title: "Changed", kinds: [.update]),
        ReviewSection(title: "New in Passwords", kinds: [.newFromApple]),
        ReviewSection(title: "New in VaultPass", kinds: [.newInVaultPass]),
        ReviewSection(title: "Unchanged", kinds: [.unchanged]),
    ]
}

private struct AppleSyncRowView: View {
    @ObservedObject var viewModel: AppleSyncViewModel
    let row: AppleSyncRow

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            HStack(alignment: .firstTextBaseline) {
                if selectable {
                    Toggle(isOn: Binding(get: { viewModel.selection.contains(row.id) },
                                         set: { on in
                                             if on { viewModel.selection.insert(row.id) } else { viewModel.selection.remove(row.id) }
                                         })) {
                        title
                    }
                    .toggleStyle(.checkbox)
                    // A conflict can be applied only once every group has a chosen side.
                    .disabled(!viewModel.choiceGroups(row).allSatisfy { viewModel.side(for: $0, in: row) != nil })
                } else {
                    title
                }
                Spacer()
                if row.needsMasterPassword {
                    Label("Asks for master password", systemImage: "lock").labelStyle(.iconOnly)
                        .accessibilityLabel("Asks for master password")
                }
            }
            if let summary { Text(summary).font(Typography.listSubtitle).foregroundStyle(.secondary) }
            if let reason = row.reason { Text(reason).font(Typography.listSubtitle).foregroundStyle(.secondary) }
            resolutionPicker
            ForEach(viewModel.choiceGroups(row), id: \.self) { group in
                AppleSyncSideBySide(viewModel: viewModel, row: row, group: group)
            }
        }
        .padding(.vertical, Spacing.compact)
        .accessibilityElement(children: .contain)
    }

    private var title: some View {
        Text(row.title.isEmpty ? "Untitled" : row.title).font(Typography.listTitle)
    }

    private var selectable: Bool {
        [.newFromApple, .newInVaultPass, .update, .conflict].contains(row.kind)
    }

    private var summary: String? {
        var parts: [String] = []
        if !row.toVaultPass.isEmpty { parts.append("From Passwords: " + row.toVaultPass.map(\.label).joined(separator: ", ")) }
        if !row.toApple.isEmpty { parts.append("To Passwords: " + row.toApple.map(\.label).joined(separator: ", ")) }
        switch row.kind {
        case .newFromApple: parts.append("Imported into VaultPass")
        case .newInVaultPass: parts.append("Sent to Passwords")
        default: break
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder private var resolutionPicker: some View {
        let options = resolutionOptions
        if !options.isEmpty {
            Picker("Action for \(row.title)", selection: Binding(get: { viewModel.resolutions[row.id] },
                                                                 set: { viewModel.resolutions[row.id] = $0 })) {
                Text("Leave for later").tag(AppleSyncViewModel.Resolution?.none)
                ForEach(options.indices, id: \.self) { index in
                    Text(options[index].1).tag(AppleSyncViewModel.Resolution?.some(options[index].0))
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: Spacing.pickerWidth)
            if row.kind == .missingInVaultPass {
                Text("VaultPass never deletes in Passwords. To remove it there, delete it in the Passwords app.")
                    .font(Typography.utility).foregroundStyle(.secondary)
            }
        }
    }

    private var resolutionOptions: [(AppleSyncViewModel.Resolution, String)] {
        switch row.kind {
        case .possibleDuplicate:
            row.candidates.map { (AppleSyncViewModel.Resolution.linkTo($0), "Same as “\(viewModel.candidateName($0))”: compare and link") }
                + [(.importAsNew, "Import as a separate item")]
        case .missingInApple:
            [(.sendAgain, "Send to Passwords again"), (.unlink, "Stop syncing this item"),
             (.moveToTrash, "Move to VaultPass's trash")]
        case .missingInVaultPass:
            [(.recreate, "Import again from Passwords"), (.unlink, "Stop syncing this item")]
        default:
            []
        }
    }
}

/// One field group, VaultPass next to Passwords, with the side to keep. Secrets show only on request.
private struct AppleSyncSideBySide: View {
    @ObservedObject var viewModel: AppleSyncViewModel
    let row: AppleSyncRow
    let group: AppleSyncFieldGroup

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: Spacing.rowHorizontal, verticalSpacing: Spacing.small) {
            GridRow {
                Text(group.label).font(Typography.fieldLabel)
                side(.vaultpass, "VaultPass")
                side(.apple, "Passwords")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(group.label): choose VaultPass or Passwords")
    }

    private func side(_ side: AppleSyncViewModel.Side, _ name: String) -> some View {
        let chosen = viewModel.side(for: group, in: row) == side
        return VStack(alignment: .leading, spacing: Spacing.compact) {
            Button {
                viewModel.choose(side, for: group, in: row)
            } label: {
                Label("Keep \(name)", systemImage: chosen ? "checkmark.circle.fill" : "circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Keep \(name)'s \(group.label.lowercased())")
            .accessibilityAddTraits(chosen ? .isSelected : [])
            if let value = viewModel.value(row: row, group: group, side: side) {
                HStack {
                    Text(value.isEmpty ? "Empty" : value).font(Typography.fieldValue).textSelection(.disabled)
                        .lineLimit(3)
                    if group.isSecret {
                        Button("Hide") { viewModel.hide(row: row, group: group, side: side) }
                            .buttonStyle(.borderless).font(Typography.utility)
                            .accessibilityLabel("Hide \(name)'s \(group.label.lowercased())")
                    }
                }
            } else {
                Button("Show") { viewModel.reveal(row: row, group: group, side: side) }
                    .buttonStyle(.borderless).font(Typography.utility)
                    .accessibilityLabel("Show \(name)'s \(group.label.lowercased())")
            }
        }
    }
}

#if DEBUG
#Preview("Apple Sync View") {
    CanvasPreview { data in
        if let model = data.container.credentialExchange.appleSync { AppleSyncView(viewModel: model) }
    }
}
#endif
