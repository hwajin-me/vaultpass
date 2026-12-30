import SwiftUI

// MARK: - AttachmentRowView

/// A single row in the Attachments section card displaying an attachment's name and size.
///
/// When `attachment.isUploadIncomplete` is true the row shows an "Upload incomplete" warning
/// and a Retry button instead of the normal Open / Save to Disk actions. Normal action buttons
/// (Open, Save to Disk, Delete) are added by `AttachmentRowViewModel` in task 7.
struct AttachmentRowView: View {

    let attachment: Attachment

    // Action callbacks — wired by the parent view.
    // Default no-ops keep task-5 callers (no ViewModel yet) compiling.
    var onOpen:       () -> Void = {}
    var onPreview:    () -> Void = {}
    var onSaveToDisk: () -> Void = {}
    var onDelete:     () -> Void = {}
    var onRetry:      () -> Void = {}

    @State private var isHovered = false

    var body: some View {
        Group {
            if attachment.isUploadIncomplete {
                HStack { Label(attachment.fileName, systemImage: "doc"); Spacer(); incompleteActions }
            } else {
                NativeAttachmentRow(name: attachment.fileName, bytes: Int64(attachment.size),
                                    quickLook: onPreview, open: Self.platform(onOpen), save: Self.platform(onSaveToDisk), remove: onDelete,
                                    attachmentID: attachment.id)
            }
        }
        .padding(.vertical, Spacing.formRowVertical)
        .accessibilityIdentifier(AccessibilityID.Attachment.row(attachment.id))
    }

    /// Opening in another app and saving go through Quick Look's share sheet on iOS, so the
    /// decrypted copy is removed when the preview closes.
    private static func platform(_ action: @escaping () -> Void) -> (() -> Void)? {
        #if os(macOS)
        action
        #else
        nil
        #endif
    }

    private var incompleteActions: some View {
        HStack(spacing: Spacing.readOnlyField) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .imageScale(.small)
            Text("Upload incomplete")
                .font(Typography.utility)
                .foregroundStyle(.orange)
            #if os(macOS)
            Button("Retry") {
                onRetry()
            }
            .buttonStyle(.borderless)
            .font(Typography.utility)
            .foregroundStyle(AccentStyle.text)
            .accessibilityIdentifier(AccessibilityID.Attachment.retryButton(attachment.id))
            .vaultMutationControl()
            #else
            // Retrying needs the original file again; on iOS removing the stub and attaching the
            // file anew is the one path.
            Button("Remove", role: .destructive, action: onDelete)
                .buttonStyle(.borderless)
                .font(Typography.utility)
                .vaultMutationControl()
            #endif
        }
    }
}

#if DEBUG
#Preview("Attachment Row View") {
    AttachmentRowView(attachment: CanvasData.attachment)
}
#endif
