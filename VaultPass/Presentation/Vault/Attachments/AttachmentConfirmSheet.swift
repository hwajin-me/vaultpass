import SwiftUI

// MARK: - AttachmentConfirmSheet

/// Sheet shown after the user selects a file to attach (task 6.3).
///
/// Displays the file name, formatted size, any advisory or error messages,
/// a progress indicator during upload, and Confirm / Cancel buttons.
///
/// Wired to `AttachmentAddViewModel` — all state flows from the ViewModel.
/// The sheet dismisses itself when `viewModel.isDismissed` becomes true.
struct AttachmentConfirmSheet: View {

    let viewModel: AttachmentAddViewModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.none) {

            #if os(macOS)
            Text("Add Attachment")
                .font(Typography.pageTitle)
                .padding(.top, Spacing.pageTop)
                .padding(.horizontal, Spacing.pageMargin)
                .padding(.bottom, Spacing.pageHeaderBottom)

            Divider()
            #endif

            // File details
            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                LabeledContent("File name", value: viewModel.fileName)
                    .font(Typography.fieldValue)

                LabeledContent("Size") {
                    Text(ByteCountFormatter.string(
                        fromByteCount: Int64(viewModel.fileSizeBytes),
                        countStyle: .file
                    ))
                    .font(Typography.fieldValue)
                }
            }
            .padding(.horizontal, Spacing.pageMargin)
            .padding(.vertical, Spacing.rowVertical * 2)

            // Advisory (large file warning)
            if let advisory = viewModel.sizeAdvisory {
                InlineNotice(message: advisory)
                .padding(.horizontal, Spacing.pageMargin)
                .padding(.bottom, Spacing.rowVertical)
            }

            // Upload error
            if let error = viewModel.uploadError {
                InlineNotice(message: error, isError: true)
                .padding(.horizontal, Spacing.pageMargin)
                .padding(.vertical, Spacing.rowVertical)
                .frame(maxWidth: .infinity, alignment: .leading)

            }

            // Progress during encryption (indeterminate) and upload (determinate)
            if viewModel.isUploading {
                Group {
                    if let progress = viewModel.uploadProgress {
                        ProgressView(value: progress) {
                            Text("Uploading…").font(Typography.progressLabel)
                        } currentValueLabel: {
                            Text(progress, format: .percent.precision(.fractionLength(0)))
                                .font(Typography.utility)
                        }
                    } else {
                        HStack(spacing: Spacing.headerGap) {
                            ProgressView().controlSize(.small)
                            Text("Encrypting…")
                                .font(Typography.progressLabel)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, Spacing.pageMargin)
                .padding(.bottom, Spacing.rowVertical)
                .accessibilityElement(children: .combine)
            }

            #if os(macOS)
            Divider()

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
        .interactiveDismissDisabled(viewModel.isUploading)
        .onChange(of: viewModel.isDismissed) { _, dismissed in
            if dismissed { dismiss() }
        }
        .sheetActions(title: "Add Attachment", cancel: cancelButton, confirm: uploadButton)
    }

    /// Remains enabled during upload.
    private var cancelButton: some View {
        Button("Cancel") { viewModel.cancel() }
            .keyboardShortcut(.cancelAction)
            .accessibilityHint(viewModel.isUploading ? "Stops the upload. Nothing is added to the item." : "")
    }

    private var uploadButton: some View {
        Button(viewModel.uploadError == nil ? "Upload" : "Try Again") { viewModel.confirm() }
            .keyboardShortcut(.defaultAction)
            .disabled(viewModel.isUploading)
            .vaultMutationControl()
    }
}

#if DEBUG
private final class CanvasUpload: UploadAttachmentUseCase {
    func execute(cipherId: String, fileName: String, data: Data) async throws -> Attachment { CanvasData.attachment }
}

#Preview("Sample file") {
    let model = AttachmentAddViewModel(cipherId: "sample", uploadUseCase: CanvasUpload(), filePicker: { [] })
    AttachmentConfirmSheet(viewModel: model).onAppear { model.stageCanvasFiles() }
}
#endif
