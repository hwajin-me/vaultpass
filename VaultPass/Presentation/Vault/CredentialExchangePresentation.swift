import Combine
import Foundation
import SwiftUI

struct CredentialExchangePresentation: ViewModifier {
    @ObservedObject var viewModel: CredentialExchangeViewModel
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $viewModel.isPresented, onDismiss: { viewModel.sheetClosed() }) { CredentialExchangeView(viewModel: viewModel) }
            .modifier(CredentialImportCompletionAlert(model: viewModel))
            .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in viewModel.locked() }
    }
}
