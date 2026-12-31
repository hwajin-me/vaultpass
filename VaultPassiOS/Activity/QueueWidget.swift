import ActivityKit
import SwiftUI
import WidgetKit
import AppIntents

@main
struct VaultPassActivities: WidgetBundle {
    var body: some Widget {
        QueueWidget()
        ManualSyncWidget()
    }
}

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
                let title = attributes.isImport == true ? "Importing items" : "Updating vault"
                Label(context.isStale ? "Open VaultPass to check progress" : state.stopping ? "Stopping…" : state.paused ? "Paused" : title, systemImage: "lock.shield")
                    .font(.headline)
                ProgressView(value: Double(state.count), total: Double(attributes.total))
                Text("\(state.count) of \(attributes.total)").font(.caption).monospacedDigit()
            }
            if attributes.isImport != true && !context.isStale && !state.stopping {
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

private struct ManualSyncWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ManualSyncAttributes.self) { context in
            SyncPanel(context: context)
                .activitySystemActionForegroundColor(.primary)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        SyncMark(context: context).accessibilityHidden(true)
                        Text("VaultPass").font(.headline)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) { SyncStep(context: context) }
                DynamicIslandExpandedRegion(.bottom) {
                    SyncPanel(context: context, island: true)
                }
            } compactLeading: {
                SyncMark(context: context)
            } compactTrailing: {
                SyncStep(context: context)
            } minimal: {
                SyncMark(context: context)
            }
            .keylineTint(.cyan)
        }
        .supplementalActivityFamilies([.small])
    }
}

private struct SyncMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let context: ActivityViewContext<ManualSyncAttributes>
    var body: some View {
        Image(systemName: context.isStale ? "clock.fill" : context.state.symbol)
            .fontWeight(.semibold)
            .foregroundStyle(context.isStale ? Color.orange : .cyan)
            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            .accessibilityLabel(context.isStale ? context.state.staleLabel : "VaultPass · \(context.state.label)")
    }
}

private struct SyncStep: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let context: ActivityViewContext<ManualSyncAttributes>
    var body: some View {
        if context.isStale {
            Text("–").foregroundStyle(.secondary).accessibilityHidden(true)
        } else {
            Text("\(context.state.rawValue)/3")
                .font(.caption.weight(.semibold)).monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText())
                .accessibilityLabel(context.state.stepLabel)
        }
    }
}

private struct SyncPanel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let context: ActivityViewContext<ManualSyncAttributes>
    var island = false
    @Environment(\.activityFamily) private var family
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let small = family == .small || typeSize.isAccessibilitySize
        HStack(spacing: 14) {
            if !small && !island {
                ZStack {
                    let accent: Color = context.isStale ? .orange : .blue
                    Circle().fill(accent.opacity(0.13))
                    Image(systemName: context.isStale ? "clock.fill" : context.state.symbol)
                        .font(.title2).foregroundStyle(accent.gradient)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                }
                .frame(width: 46, height: 46)
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                if !island {
                    HStack {
                        if small { SyncMark(context: context).accessibilityHidden(true) }
                        Text("VaultPass").font(.headline).lineLimit(1).minimumScaleFactor(0.8)
                        Spacer(minLength: 4)
                        if !small && !context.isStale { SyncStep(context: context) }
                    }
                }
                Text(context.isStale ? context.state.staleLabel : context.state.label)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(2).minimumScaleFactor(0.85)
                if !context.isStale {
                    HStack(spacing: 4) {
                        ForEach(1...3, id: \.self) { step in
                            let accent: Color = island ? .cyan : .blue
                            Capsule().fill(step < context.state.rawValue ? accent :
                                step == context.state.rawValue ? accent.opacity(0.55) : Color.secondary.opacity(0.22))
                                .frame(height: 4)
                        }
                    }
                    .accessibilityHidden(true)
                }
            }
        }
        .padding(island ? 4 : small ? 8 : 14)
        .accessibilityElement(children: .combine)
        .accessibilityValue(small && !island && !context.isStale ? context.state.stepLabel : "")
    }
}

#if DEBUG
#Preview("Queue", as: .content, using: QueueAttributes(token: "sample", total: 10)) {
    QueueWidget()
} contentStates: {
    QueueAttributes.ContentState(count: 4, paused: false, stopping: false)
    QueueAttributes.ContentState(count: 6, paused: true, stopping: false)
}

#Preview("Sync", as: .content, using: ManualSyncAttributes()) {
    ManualSyncWidget()
} contentStates: {
    ManualSyncAttributes.ContentState.downloading
    ManualSyncAttributes.ContentState.processing
    ManualSyncAttributes.ContentState.saving
}
#endif
