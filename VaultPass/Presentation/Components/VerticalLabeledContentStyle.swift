import SwiftUI

// MARK: - VerticalLabeledContentStyle

/// A `LabeledContentStyle` that stacks the label above the content.
/// Shared by `LoginView` and `UnlockView`.
struct VerticalLabeledContentStyle: LabeledContentStyle {
    private var labelGap: CGFloat {
        #if os(iOS)
        Spacing.fieldLabelGap
        #else
        Spacing.small
        #endif
    }

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: labelGap) {
            configuration.label
                #if os(iOS)
                .font(Typography.fieldLabel)
                #else
                .font(Typography.fieldLabelProminent)
                #endif
                .foregroundStyle(.secondary)
            configuration.content
        }
    }
}

extension LabeledContentStyle where Self == VerticalLabeledContentStyle {
    static var vertical: VerticalLabeledContentStyle { .init() }
}
