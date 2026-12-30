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

    @State private var image: PlatformImage?
    /// The domain `image` belongs to, so a redraw for the same domain keeps it.
    @State private var shown: String?

    init(domain: String?, itemType: ItemType, loader: FaviconLoader, size: CGFloat = ControlMetrics.iconSmall,
         monogram: Monogram? = nil) {
        self.domain = domain
        self.itemType = itemType
        self.loader = loader
        self.size = size
        self.monogram = monogram
        // Already in memory: drawn in the first frame, so a recycled row never flickers.
        let cached = domain.flatMap { loader.cachedFavicon(for: $0) }
        _image = State(initialValue: cached)
        _shown = State(initialValue: cached == nil ? nil : domain)
    }

    var body: some View {
        Group {
            if let img = shown == domain ? image : domain.flatMap({ loader.cachedFavicon(for: $0) }) {
                Image(platformImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .iconTile(size: size)
            } else if let monogram {
                MonogramTile(monogram: monogram, size: size)
            } else {
                // The same tile as every other symbol icon; a bare symbol filled the frame and
                // looked out of place next to tiles.
                SymbolTile(symbol: itemType.sfSymbol, size: size)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: domain) {
            guard let domain else {
                image = nil; shown = nil
                return
            }
            if shown == domain, image != nil { return }
            if let cached = loader.cachedFavicon(for: domain) { image = cached; shown = domain; return }
            // Another domain's icon must not stay while this one loads; the tile shows meanwhile.
            if shown != domain { image = nil }
            // Fix: a request that failed once (offline after wake, the server not known yet right
            // after unlocking, a full queue) left the fallback tile until the row was rebuilt.
            for delay in [0, 1, 6, 15, 60] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                let loaded = await loader.favicon(for: domain, deferMiss: true)
                guard !Task.isCancelled else { return }
                image = loaded
                shown = domain
                if loaded != nil { return }
                guard await loader.canRetry(domain) else { return }
            }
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

#if DEBUG
#Preview("Favicon View") {
    CanvasPreview { data in
        FaviconView(domain: nil, itemType: .login, loader: data.container.faviconLoader)
    }
}
#endif
