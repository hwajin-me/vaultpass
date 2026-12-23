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
        guard let work = beginItemWork("Updating favorite…", ids: [item.id]) else { return }
        Task {
            defer { endItemWork(work, success: work.completed == work.total) }
            guard work.running else { return }
            var draft = DraftVaultItem(item)
            draft.isFavorite.toggle()
            do {
                let updated = try await vault.update(draft)
                guard owns(work) else { return }
                work.advance(by: work.total)
                handleItemSaved(updated)
            } catch {
                guard owns(work) else { return }
                logger.error("Toggle favorite failed: \(error.localizedDescription, privacy: .public)")
                actionError = error.localizedDescription
            }
        }
    }
}
