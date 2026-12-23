import ActivityKit
import SwiftUI
import WidgetKit
import AppIntents

@main
struct QueueWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: QueueAttributes.self) { context in
            QueuePanel(context: context).padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) { QueuePanel(context: context) }
            } compactLeading: {
                Image(systemName: context.state.paused ? "pause.fill" : "lock.shield")
            } compactTrailing: {
                Text("\(context.state.count)/\(context.attributes.total)").monospacedDigit().font(.caption)
            } minimal: {
                ProgressView(value: Double(context.state.count), total: Double(context.attributes.total))
                    .progressViewStyle(.circular)
            }
        }
    }
}

private struct QueuePanel: View {
    let context: ActivityViewContext<QueueAttributes>
    var body: some View {
        let state = context.state
        let attributes = context.attributes
        HStack {
            VStack(alignment: .leading) {
                Label(context.isStale ? "Open VaultPass to check progress" : state.stopping ? "Stopping…" : state.paused ? "Paused" : "Updating vault", systemImage: "lock.shield")
                    .font(.headline)
                ProgressView(value: Double(state.count), total: Double(attributes.total))
                Text("\(state.count) of \(attributes.total)").font(.caption).monospacedDigit()
            }
            if !context.isStale && !state.stopping {
                Button(intent: QueueCommand(attributes.token, state.paused ? "resume" : "pause")) {
                    Image(systemName: state.paused ? "play.fill" : "pause.fill")
                }.accessibilityLabel(state.paused ? "Resume" : "Pause")
                Button(intent: QueueCommand(attributes.token, "stop")) {
                    Image(systemName: "stop.fill")
                }.accessibilityLabel("Cancel remaining requests")
            }
        }
        .buttonStyle(.bordered).buttonBorderShape(.circle).controlSize(.large)
    }
}
