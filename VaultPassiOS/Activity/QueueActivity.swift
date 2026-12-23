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
