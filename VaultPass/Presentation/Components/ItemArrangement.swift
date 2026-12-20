import SwiftUI

/// The user's section and field order and folder icons, read by every view that shows them.
/// `SettingsSyncViewModel` fills it and receives the changes, so they are saved and synced like
/// any other setting without passing the settings through each view.
@Observable
final class ItemArrangement {
    static let shared = ItemArrangement()

    private(set) var orders: DetailLayout.Orders = [:]
    private(set) var folderIcons: [String: String] = [:]
    @ObservationIgnored private var save: (((inout AppSettings) -> Void) -> Void)?

    /// False in previews and fixtures without settings: changes could not be kept.
    private(set) var canEdit = false

    func connect(_ save: @escaping ((inout AppSettings) -> Void) -> Void) {
        self.save = save
        canEdit = true
    }

    func update(from settings: AppSettings) {
        // Assign only on change: every view reading a value redraws on assignment.
        if orders != settings.detailOrders { orders = settings.detailOrders }
        if folderIcons != settings.folderIcons { folderIcons = settings.folderIcons }
    }

    func setOrders(_ orders: DetailLayout.Orders) {
        save? { $0.detailOrders = orders }
    }

    /// `nil` restores the standard folder icon.
    func setIcon(_ symbol: String?, forFolder id: String) {
        var icons = folderIcons
        icons[id] = symbol
        save? { $0.folderIcons = FolderIcons.bounded(icons) }
    }

    /// A symbol this system cannot draw (chosen on a newer one) shows as a plain folder.
    func folderSymbol(_ id: String) -> String {
        let symbol = FolderIcons.symbol(for: id, in: folderIcons)
        return ItemIconSymbols.isValid(symbol) ? symbol : FolderIcons.standard
    }
}
