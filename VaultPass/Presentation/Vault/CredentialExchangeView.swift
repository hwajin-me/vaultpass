import Combine
import Foundation
import SwiftUI

struct CredentialExchangeView: View {
    @ObservedObject var viewModel: CredentialExchangeViewModel
    @Environment(\.dismiss) private var dismiss
    // Internal, not private: the import review in CredentialExchangeView+Import.swift binds it.
    @State var previewed: CredentialImportEntry?
    @State var sortOrder = [ImportReviewComparator(key: .name)]

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                progress
                if let error = viewModel.errorMessage { InlineNotice(message: error, isError: true) }
                if let message = viewModel.message { Text(message).font(Typography.fieldValue) }
                if let notice = viewModel.historyNotice { InlineNotice(message: notice) }
                if viewModel.readOnly, viewModel.mode == .importing || viewModel.mode == .exporting {
                    // Says why the confirm button is disabled instead of leaving it dead.
                    InlineNotice(message: VaultAccessError.readOnly.localizedDescription)
                }
                switch viewModel.mode {
                case .hub: CredentialExchangeHubView(viewModel: viewModel)
                case .onePassword: OnePasswordImportGuideView(viewModel: viewModel)
                case .history: CredentialTransferHistoryView(viewModel: viewModel)
                case .vaultFile: VaultFileImportView(viewModel: viewModel)
                case .vaultExport: VaultExportView(viewModel: viewModel)
                case .appleSync:
                    if let appleSync = viewModel.appleSync {
                        AppleSyncView(viewModel: appleSync)
                    } else {
                        ContentUnavailableView("Apple Passwords Sync Unavailable", systemImage: "key.icloud",
                                               description: Text("Open Import & Export from the VaultPass window to sync with Apple Passwords."))
                    }
                case .importing:
                    if let progress = viewModel.progress { CredentialImportProgressView(progress: progress) } else { importReview }
                case .exporting: exportSelection
                }
            }
            .padding(Spacing.pageMargin)
            .navigationTitle(title)
            .toolbar { toolbar }
        }
        .frame(minWidth: ControlMetrics.exchangeMinWidth, minHeight: ControlMetrics.exchangeMinHeight)
        .interactiveDismissDisabled(viewModel.busy || viewModel.progress != nil)
        .confirmationDialog("Add passkeys to existing logins?", isPresented: $viewModel.confirmingPasskeyMerge) {
            Button("Add Passkeys") { viewModel.confirmPasskeyMerge() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The selected passkeys are added to the logins named in the review. Those logins keep their own username, password and other values.")
        }
        .modifier(CredentialImportOverwriteConfirmation(model: viewModel))
        .onChange(of: viewModel.errorMessage) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
        .onChange(of: viewModel.message) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }

    private var title: String {
        switch viewModel.mode {
        case .hub: "Import & Export"
        case .onePassword: "Import from 1Password"
        case .history: "Transfer History"
        case .vaultFile: "Import a File"
        case .vaultExport: "Export Vault"
        case .appleSync: "Sync with Apple Passwords"
        case .exporting: "Send to Another App"
        case .importing:
            viewModel.preview.map { "Import from \($0.source.displayName)" } ?? "Import"
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if let progress = viewModel.progress { progressToolbar(progress) } else { standardToolbar }
    }

    /// While it runs the import can only be stopped; its result leads back to the rest or home.
    @ToolbarContentBuilder
    private func progressToolbar(_ progress: CredentialImportProgress) -> some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            if viewModel.busy {
                Button("Stop") { viewModel.stopImport() }.disabled(!progress.canStop)
                    .help("Stop after the item being imported; what was imported stays")
            } else if viewModel.preview?.entries.isEmpty == false {
                Button("Back to Review") { viewModel.returnToReview() }
            }
        }
        if !viewModel.busy {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { viewModel.finishImport() }.keyboardShortcut(.defaultAction).accessibilityIdentifier("import.finish")
            }
        }
    }

    @ToolbarContentBuilder
    private var standardToolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            if viewModel.message != nil || viewModel.mode == .hub || viewModel.mode == .history || viewModel.mode == .vaultExport {
                Button("Done") { viewModel.clear(); dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") { viewModel.clear(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        if viewModel.mode != .hub {
            ToolbarItem(placement: .navigation) {
                Button("All Import & Export Options", systemImage: "chevron.backward") { viewModel.open(.hub) }
                    .disabled(viewModel.busy)
                    .help("Back to all import and export options")
            }
        }
        if viewModel.mode == .importing || viewModel.mode == .exporting {
            ToolbarItem(placement: .confirmationAction) {
                Button(viewModel.mode == .importing ? "Import Selected" : "Send Selected…") { viewModel.perform() }
                    .disabled(!viewModel.canProceed)
                    .accessibilityLabel(viewModel.mode == .importing ? "Import selected credentials" : "Send selected credentials")
            }
        }
    }

    @ViewBuilder private var progress: some View {
        if viewModel.busy, viewModel.progress == nil {
            ProgressView(viewModel.mode == .exporting ? "Waiting for macOS approval…" : "Working…")
                .accessibilityLabel("Credential transfer in progress")
        }
    }

    /// Row selection shared by the import review and the export list.
    func selected(_ id: String) -> Binding<Bool> {
        Binding(get: { viewModel.selection.contains(id) }, set: { selected in
            if selected { viewModel.selection.insert(id) } else { viewModel.selection.remove(id) }
        })
    }
}

#if DEBUG
#Preview("Credential Exchange View") {
    CanvasPreview { data in
        CredentialExchangeView(viewModel: data.exchange)
    }
}
#endif
