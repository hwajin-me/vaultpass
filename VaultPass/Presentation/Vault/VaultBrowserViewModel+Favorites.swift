#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import Combine
import Foundation
import os.log
import SwiftUI

extension VaultBrowserViewModel {
    // MARK: - Toggle Favorite

    func toggleFavorite(item: VaultItem) {
        guard !item.isCertificate else { return }
        if let demoStore { demoStore.toggleFavorite(item.id); return }
        guard allowMutation() else { return }
        Task {
            var draft = DraftVaultItem(item)
            draft.isFavorite.toggle()
            do {
                let updated = try await vault.update(draft)
                handleItemSaved(updated)
            } catch {
                logger.error("Toggle favorite failed: \(error.localizedDescription, privacy: .public)")
                actionError = error.localizedDescription
            }
        }
    }
}
