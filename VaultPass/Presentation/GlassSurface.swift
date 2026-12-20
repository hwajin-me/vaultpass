import SwiftUI

// MARK: - Liquid Glass surface

/// Liquid Glass for a control that floats above content: the sidebar's account and sync
/// footer, the lock screen's password pill and account chip, the Quick Access panel and the Safari
/// popover's search field.
///
/// Glass belongs to the navigation and control layer (Apple HIG, "Materials"); content such
/// as list rows, cards and text never gets it. With Reduce Transparency or Increase Contrast
/// on, the surface becomes an opaque control background with a hairline border, because a
/// translucent edge is exactly what those settings ask to avoid.
struct GlassSurface<S: Shape>: ViewModifier {
    let shape: S
    /// Reacts to pointer and press (buttons, menus); plain surfaces stay still.
    var interactive = false
    /// A tint for a prominent control; nil keeps the neutral glass.
    var tint: Color? = nil

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content
                // A tinted control keeps its color, so its white label stays readable.
                .background(tint ?? Color.platformControlBackground, in: shape)
                .overlay { shape.stroke(Color.platformSeparator, lineWidth: Spacing.lockFieldBorder) }
        } else {
            content.glassEffect(Glass.regular.tint(tint).interactive(interactive), in: shape)
        }
    }
}

extension View {
    /// See `GlassSurface`.
    func glassSurface<S: Shape>(_ shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        modifier(GlassSurface(shape: shape, interactive: interactive, tint: tint))
    }
}

// MARK: - Highlighted row

/// The row the arrow keys move to in Quick Access and the Safari popover: accent-tinted glass,
/// because the highlight is a control that travels over the list, not part of a row's content.
/// Rows inside one `GlassEffectContainer` let the glass flow from row to row as one shape.
/// With Reduce Transparency or Increase Contrast it becomes an opaque accent fill.
struct GlassRowHighlight: ViewModifier {
    let selected: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Spacing.headerGap, style: .continuous)
        let accent = Color.accentColor.opacity(RowHighlightOpacity.tint(contrast))
        if reduceTransparency || contrast == .increased {
            content.background(selected ? accent : .clear, in: shape)
        } else {
            // `.identity` keeps the row's glass structure when not selected, so selection animates.
            content.glassEffect(selected ? Glass.regular.tint(accent) : .identity, in: shape)
        }
    }
}

extension View {
    /// See `GlassRowHighlight`.
    func glassRowHighlight(_ selected: Bool) -> some View {
        modifier(GlassRowHighlight(selected: selected))
    }
}
