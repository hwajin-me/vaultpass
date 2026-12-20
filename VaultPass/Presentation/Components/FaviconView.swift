import SwiftUI

// MARK: - FaviconView

/// Displays a favicon for a given domain, falling back to a per-type SF Symbol (FR-009, FR-032).
///
/// The image is loaded asynchronously via `FaviconLoader`. If the load fails or
/// the domain is nil, the SF Symbol for `itemType` is shown instead.
///
/// Usage:
/// ```swift
/// FaviconView(domain: "github.com", itemType: .login, loader: container.faviconLoader)
///     .frame(width: 16, height: 16)
/// ```
struct FaviconView: View {

    let domain:   String?
    let itemType: ItemType
    let loader:   FaviconLoader
    var size:     CGFloat = ControlMetrics.iconSmall
    /// Shown instead of the type symbol when no favicon loads, so logins stay distinguishable.
    var monogram: Monogram? = nil

    @State private var image: PlatformImage? = nil

    var body: some View {
        Group {
            if let img = image {
                Image(platformImage: img)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
                    .iconTile(size: size)
            } else if let monogram {
                MonogramTile(monogram: monogram, size: size)
            } else {
                Image(systemName: itemType.sfSymbol)
                    .resizable()
                    .scaledToFill()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: domain) {
            guard let domain else {
                image = nil
                return
            }
            image = nil
            let loaded = await loader.favicon(for: domain, deferMiss: true)
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}

extension Image {
    /// The same image view for AppKit and UIKit images.
    init(platformImage: PlatformImage) {
        #if canImport(AppKit)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}
