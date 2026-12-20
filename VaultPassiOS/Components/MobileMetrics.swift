import SwiftUI

/// Sizes that differ from the macOS `Spacing` and `ControlMetrics` because fingers need more
/// room than a pointer. Text uses the system styles directly, so Dynamic Type applies.
enum MobileMetrics {
    /// Minimum touch target (Apple HIG, "Buttons").
    static let touchTarget: CGFloat = 44
    static let touchOverlap: CGFloat = 10
    static let rowGap: CGFloat = 12
    static let labelGap: CGFloat = 3
    static let listIcon: CGFloat = 40
    static let headerIcon: CGFloat = 72
    static let tileHeight: CGFloat = 84
    static let cardCorner: CGFloat = 16
    /// One height for every field and button of the sign-in and unlock forms, so they line up.
    static let authControl: CGFloat = 52
    static let pageMargin: CGFloat = 20
    static let lockIcon: CGFloat = 88
    /// Login and unlock forms stay readable on iPad.
    static let formMaxWidth: CGFloat = 440
}
