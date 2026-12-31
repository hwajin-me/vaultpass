import ActivityKit
import AppIntents
import Foundation

nonisolated struct QueueAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let count: Int
        let paused: Bool
        let stopping: Bool
    }
    let token: String
    let total: Int
    var isImport: Bool? = nil
}

struct QueueCommand: LiveActivityIntent {
    static var title: LocalizedStringResource { "Control vault operation" }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }
    @Parameter(title: "Operation") var token: String
    @Parameter(title: "Command") var command: String
    init() {}
    init(_ token: String, _ command: String) {
        self.token = token
        self.command = command
    }
    @MainActor static var handle: ((String, String) -> Void)?
    @MainActor func perform() async throws -> some IntentResult {
        Self.handle?(token, command)
        return .result()
    }
}

/// No server strings, account identifiers, or item counts on the Lock Screen.
nonisolated struct ManualSyncAttributes: ActivityAttributes {
    enum ContentState: Int, Codable, Hashable {
        case downloading = 1, processing, saving

        var symbol: String {
            switch self {
            case .downloading: "arrow.down.circle.fill"
            case .processing: "lock.shield.fill"
            case .saving: "tray.and.arrow.down.fill"
            }
        }

        private var korean: Bool { Locale.current.language.languageCode?.identifier == "ko" }
        var title: String { korean ? "VaultPass 동기화 중" : "Syncing VaultPass" }
        var label: String {
            switch self {
            case .downloading: korean ? "금고 데이터 다운로드 중" : "Downloading vault data"
            case .processing: korean ? "기기에서 복호화 중" : "Decrypting on this device"
            case .saving: korean ? "변경 사항 저장 중" : "Saving changes"
            }
        }
        var stepLabel: String { korean ? "3단계 중 \(rawValue)단계" : "Step \(rawValue) of 3" }
        var subtitle: String { "\(rawValue)/3 · \(label)" }
        var staleLabel: String {
            korean ? "VaultPass에서 동기화 상태를 확인하세요" : "Open VaultPass to check sync status"
        }
    }
}
