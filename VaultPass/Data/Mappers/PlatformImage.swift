import CoreGraphics

// The Data layer hands decoded images to SwiftUI views, whose native image class differs per
// platform. One name keeps loaders and generators shared between the macOS and iOS apps.
#if canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage

nonisolated extension NSImage {
    /// An image drawn at half its pixel size, so it is sharp on a 2× display.
    convenience init(retinaImage image: CGImage) {
        self.init(cgImage: image, size: NSSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2))
    }
    /// An image drawn at its pixel size.
    convenience init(fullSize image: CGImage) { self.init(cgImage: image, size: .zero) }
    static func hasSystemSymbol(_ name: String) -> Bool {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
    }
}
#else
import UIKit
typealias PlatformImage = UIImage

nonisolated extension UIImage {
    /// An image drawn at half its pixel size, so it is sharp on a 2× display.
    convenience init(retinaImage image: CGImage) {
        self.init(cgImage: image, scale: 2, orientation: .up)
    }
    /// An image drawn at its pixel size.
    convenience init(fullSize image: CGImage) { self.init(cgImage: image) }
    static func hasSystemSymbol(_ name: String) -> Bool { UIImage(systemName: name) != nil }
}
#endif
