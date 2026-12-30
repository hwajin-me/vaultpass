import SwiftUI

struct ItemMetadataIcon: View {
    let icon: ItemMetadata.Icon
    let load: ((URL) async -> Data?)?
    var item: VaultItem? = nil
    var fallbackSymbol: String = "key.fill"
    var size: CGFloat = Spacing.pageTop
    var faviconLoader: FaviconLoader? = nil
    var fallbackDomain: String? = nil
    var fallbackType: ItemType = .login
    /// Shown while the custom image loads or when it cannot be shown, as the row would without it.
    var fallbackMonogram: Monogram? = nil
    /// Called with the reason a custom web icon failed, or nil once it loaded. Only the detail
    /// header passes this; list rows stay quiet.
    var onFailure: ((String?) -> Void)? = nil
    @State private var image: PlatformImage?

    @State private var shown: LoadKey?
    private var key: LoadKey { LoadKey(itemID: item?.id, revision: item?.revisionDate, icon: icon) }

    init(icon: ItemMetadata.Icon, load: ((URL) async -> Data?)?, item: VaultItem? = nil, fallbackSymbol: String = "key.fill",
         size: CGFloat = Spacing.pageTop, faviconLoader: FaviconLoader? = nil, fallbackDomain: String? = nil,
         fallbackType: ItemType = .login, fallbackMonogram: Monogram? = nil,
         onFailure: ((String?) -> Void)? = nil) {
        self.icon = icon; self.load = load; self.item = item; self.fallbackSymbol = fallbackSymbol
        self.size = size; self.faviconLoader = faviconLoader; self.fallbackDomain = fallbackDomain
        self.fallbackType = fallbackType; self.fallbackMonogram = fallbackMonogram; self.onFailure = onFailure
        _shown = State(initialValue: LoadKey(itemID: item?.id, revision: item?.revisionDate, icon: icon))
        _image = State(initialValue: Self.cached(icon, item: item))
    }

    private func cachedImage() -> PlatformImage? { Self.cached(icon, item: item) }

    private static func cached(_ icon: ItemMetadata.Icon, item: VaultItem?) -> PlatformImage? {
        switch icon {
        case .attachment(let id): item.flatMap { AttachmentIconService.shared.cachedImage(item: $0, id: id) }
        case .url(let url): AttachmentIconService.shared.cachedImage(url: url)
        case .symbol: nil
        }
    }

    var body: some View {
        Group {
            switch icon {
            case .symbol(let name):
                SymbolTile(symbol: name, size: size)
            case .url, .attachment:
                if let image = shown == key ? image : cachedImage() {
                    Image(platformImage: image).resizable().interpolation(.high).scaledToFill().iconTile(size: size)
                } else if let faviconLoader, fallbackType == .login || fallbackDomain != nil {
                    // While loading, or when the image cannot be shown: what the item would show
                    // without a custom icon.
                    FaviconView(domain: fallbackDomain, itemType: fallbackType, loader: faviconLoader, size: size,
                                monogram: fallbackMonogram)
                } else {
                    SymbolTile(symbol: fallbackSymbol, size: size)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        // A typed key: building a string from the enum on every redraw cost time while scrolling.
        .task(id: key) {
            guard !Task.isCancelled else { return }
            shown = key
            // In memory already (the row was drawn before): shown at once, no fallback flash.
            if let cached = cachedImage() { image = cached; onFailure?(nil); return }
            image = nil
            if case .attachment(let id) = icon, let item {
                // Right after unlocking, the session may not be ready for downloads yet. A row that
                // stays on screen has no other reason to ask again, so it kept its fallback.
                for delay in [0, 1, 4, 15] {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    let loaded = await AttachmentIconService.shared.image(item: item, id: id)
                    guard !Task.isCancelled else { return }
                    image = loaded
                    if loaded != nil || !AttachmentIconService.shared.canRetry(item: item, id: id) { break }
                }
            }
            if case .url(let url) = icon {
                if AttachmentIconService.shared.urlLoader != nil || load == nil {
                    for delay in [0, 2, 10, 60] {
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                        do {
                            let loaded = try await AttachmentIconService.shared.loadImage(url: url)
                            if !Task.isCancelled { image = loaded; onFailure?(nil) }
                            return
                        } catch is CancellationError {
                            return
                        } catch {
                            guard !Task.isCancelled else { return }
                            onFailure?((error as? LocalizedError)?.errorDescription ?? MetadataIconError.unavailable.localizedDescription)
                            // Only an unreachable image can appear later; a refused one stays refused.
                            guard case MetadataIconError.unavailable = error else { return }
                        }
                    }
                } else if let load {
                    // Decoded off the main actor and only at display size, like every other icon.
                    if let data = await load(url), let thumbnail = await AttachmentIconService.displayThumbnail(data),
                       !Task.isCancelled {
                        image = PlatformImage(retinaImage: thumbnail)
                    }
                }
            } else {
                onFailure?(nil)
            }
        }
    }

    /// What the load depends on: the item's revision and the icon.
    private struct LoadKey: Equatable {
        let itemID: String?
        let revision: Date?
        let icon: ItemMetadata.Icon
    }
}

#if DEBUG
#Preview("Item Metadata Icon") {
    ItemMetadataIcon(icon: .symbol("star.fill"), load: nil)
}
#endif
