import SwiftUI

// MARK: - AttachmentBatchSheet

/// Sheet shown when files are dropped onto the Attachments section card (task 6b.3).
///
/// Lists all dropped files with name, size, and per-row state indicators:
/// - Too-large or folder: warning badge
/// - Uploading: per-file progress bar, plus one combined bar above the buttons
/// - Succeeded: checkmark
/// - Failed: inline error message
///
/// Confirm/Cancel buttons are driven by `viewModel.canConfirm`.
/// Cancel remains enabled during upload and cancels all in-flight tasks (task 6b.7).
/// After a partial failure the default button becomes "Retry Failed".
struct AttachmentBatchSheet: View {

    let viewModel: AttachmentBatchViewModel

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.none) {

            #if os(macOS)
            Text("Add Attachments")
                .font(Typography.pageTitle)
                .padding(.top, Spacing.pageTop)
                .padding(.horizontal, Spacing.pageMargin)
                .padding(.bottom, Spacing.pageHeaderBottom)

            Divider()
            #endif

            // File list
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Spacing.none) {
                    ForEach(viewModel.items) { item in
                        if item.id != viewModel.items.first?.id { Divider() }
                        batchItemRow(item)
                    }
                }
            }
            #if os(macOS)
            .frame(minHeight: ControlMetrics.batchListMinHeight, maxHeight: ControlMetrics.batchListMaxHeight)
            #endif

            Divider()

            if let overall = viewModel.overallProgress {
                ProgressView(value: overall) {
                    Text("Uploading \(viewModel.items.filter { $0.state == .uploading }.count) file(s)…")
                        .font(Typography.progressLabel)
                }
                .padding(.horizontal, Spacing.pageMargin)
                .padding(.top, Spacing.rowVertical)
                .accessibilityValue(Text("\(Int(overall * 100)) percent"))
            }

            #if os(macOS)
            HStack {
                cancelButton
                Spacer()
                uploadButton
            }
            .padding(.horizontal, Spacing.pageMargin)
            .padding(.vertical, Spacing.rowVertical * 1.5)
            #endif
        }
        .sheetFrame(minWidth: ControlMetrics.sheetMinWidth, idealWidth: ControlMetrics.sheetIdealWidth)
        .onChange(of: viewModel.isDismissed) { _, dismissed in
            if dismissed { dismiss() }
        }
        .sheetActions(title: "Add Attachments", cancel: cancelButton, confirm: uploadButton)
    }

    /// Stays enabled during upload; unfinished files are rolled back.
    private var cancelButton: some View {
        Button("Cancel") { viewModel.cancel() }
            .keyboardShortcut(.cancelAction)
            .accessibilityHint(viewModel.isUploading ? "Stops the uploads. Files not finished are not added." : "")
    }

    private var uploadButton: some View {
        Button(viewModel.hasFailures ? "Retry Failed" : "Upload") { viewModel.confirm() }
            .keyboardShortcut(.defaultAction)
            .disabled(!viewModel.canConfirm)
            .vaultMutationControl()
    }

    // MARK: - Row

    @ViewBuilder
    private func batchItemRow(_ item: AttachmentBatchItem) -> some View {
        HStack(spacing: Spacing.headerGap) {
            Image(systemName: "doc")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Spacing.compact) {
                Text(item.fileName)
                    .font(Typography.fieldValue)
                    .lineLimit(1)
                Text(item.sizeName)
                    .font(Typography.listSubtitle)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            stateView(for: item)
        }
        .padding(.vertical, Spacing.rowVertical)
        .padding(.horizontal, Spacing.rowHorizontal)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func stateView(for item: AttachmentBatchItem) -> some View {
        switch item.state {
        case .valid:
            EmptyView()

        case .tooLarge:
            rejection("Larger than the 500 MB limit")

        case .notAFile:
            rejection("Folders cannot be attached")

        case .uploading:
            if let progress = item.progress {
                ProgressView(value: progress)
                    .frame(width: ControlMetrics.batchProgressWidth)
                    .accessibilityLabel("Uploading \(item.fileName)")
                    .accessibilityValue(Text("\(Int(progress * 100)) percent"))
            } else {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Preparing \(item.fileName)")
            }

        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityLabel("Uploaded")

        case .failed(let message):
            InlineNotice(message: message, isError: true)
                .frame(maxWidth: ControlMetrics.batchStatusMaxWidth, alignment: .trailing)
        }
    }

    private func rejection(_ message: String) -> some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(message)
                .font(Typography.utility)
                .foregroundStyle(.orange)
        }
    }
}

#if DEBUG
#Preview("Sample files") {
    CanvasPreview { data in
        let model = data.container.makeBatchAttachmentViewModel(for: "sample")
        AttachmentBatchSheet(viewModel: model).onAppear { model.stageCanvasFiles() }.disabled(true)
    }
}
#endif
