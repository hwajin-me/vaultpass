import SwiftUI

// MARK: - CardBackground

/// A `ViewModifier` that renders any view inside a card-style container:
/// rounded corners, a named background color that adapts for light/dark mode,
/// and a soft drop shadow.
///
/// Adapted from: https://danijelavrzan.com/posts/2023/02/card-view-swiftui/
///
/// The background uses the `CardBackground` named color asset (white in light mode,
/// dark gray #212121 in dark mode). A black shadow on a dark background is invisible,
/// so shifting the card background ensures the shadow remains effective in both
/// appearances without requiring `@Environment(\.colorScheme)` logic here.
struct CardBackground: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .background(Color("CardBackground"))
            .clipShape(RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius)
                    .stroke(Color.primary.opacity(Opacity.cardBorder(contrast)), lineWidth: ControlMetrics.cardBorderWidth)
            )
    }
}

/// The item detail's tinted style. Grouped form cards are translucent system fills and macOS
/// ignores `listRowBackground` for them, so the colour goes behind the form and shows through
/// the cards. The system style adds nothing.
private struct DetailSurface: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let accent = DetailCardPalette.tintedAccent
        content
            .scrollContentBackground(accent == nil ? .automatic : .hidden)
            .background {
                if let accent {
                    accent.opacity(Opacity.detailTint(contrast)).ignoresSafeArea()
                }
            }
    }
}

extension View {
    /// Applies the item detail style chosen in Appearance settings.
    func detailSurface() -> some View { modifier(DetailSurface()) }

    /// Applies the card background modifier: rounded corners, adaptive background, and shadow.
    func cardBackground() -> some View {
        modifier(CardBackground())
    }
}

// MARK: - DetailSectionCard

/// A card-style section container for vault item detail views.
///
/// Renders an optional section header label above a group of field rows,
/// all wrapped in a `cardBackground()`. Used by all five type-specific detail
/// views to group related fields visually.
///
/// Usage:
/// ```swift
/// DetailSectionCard("Credentials") {
///     FieldRowView(label: "Username", ...)
///     Divider()
///     FieldRowView(label: "Password", ...)
/// }
/// ```
struct DetailSectionCard<Content: View>: View {

    private let title: String?
    private let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            if Self.hasHeader(title) {
                Text(title!)
                    .font(Typography.sectionHeader)
                    .padding(.leading, Spacing.headerGap)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(
                        AccessibilityID.Detail.cardHeader(title!)
                    )
            }
            VStack(alignment: .leading, spacing: Spacing.none) {
                content
            }
            .cardBackground()
        }
        .padding(.horizontal, Spacing.pageMargin)
        .padding(.top, Spacing.cardTop)
        .padding(.bottom, Spacing.cardBottom)
    }

    // MARK: - Testable header logic

    /// Returns `true` when the card should render a visible section header.
    ///
    /// A nil or whitespace-only title means no header is rendered — the card
    /// appears without a label above it.
    static func hasHeader(_ title: String?) -> Bool {
        guard let title else { return false }
        return !title.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

#if DEBUG
#Preview("Card Background") {
    DetailSectionCard("Profile") { Text("Alex Reed") }
}
#endif
