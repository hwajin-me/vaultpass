import Foundation
import Observation
import SwiftUI

/// The state of one running import: the whole and every item.
///
/// Each row is observable on its own, so finishing one of 10,000 items redraws that row only.
@MainActor
@Observable
final class CredentialImportProgress {
    @MainActor
    @Observable
    final class Row: Identifiable {
        enum State { case waiting, working, skipped, done, doneWithProblems, failed, needsReview }
        nonisolated let id: String
        let name: String
        let action: String
        fileprivate(set) var state = State.waiting

        init(id: String, name: String, action: String) {
            self.id = id
            self.name = name
            self.action = action
        }

        var status: String {
            switch state {
            case .waiting: "Waiting, \(action)"
            case .working: "Importing, \(action)"
            case .skipped: "Stopped before this item"
            case .done: "Imported"
            case .doneWithProblems: "Imported, with a problem"
            case .failed: "Not imported"
            case .needsReview: "Changed in VaultPass, needs another review"
            }
        }
    }

    let rows: [Row]
    /// Items the import is through with, whatever their outcome.
    private(set) var completed = 0
    private(set) var current: Row?
    private(set) var isLinking = false
    /// Files that did not arrive, by item; set when the run ends.
    var problems: [PendingCredentialImport] = []
    private(set) var isRunning = true
    var foregroundOnly = false
    private var started = 0
    var isStopping = false
    @ObservationIgnored private let index: [String: Row]

    init(_ work: [(entry: CredentialImportEntry, action: String)]) {
        rows = work.map { Row(id: $0.entry.id, name: $0.entry.draft.name.isEmpty ? "Untitled" : $0.entry.draft.name, action: $0.action) }
        index = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Items the run did not get to are not waiting any more.
    func finish() {
        isRunning = false
        current = nil
        for row in rows where row.state == .waiting || row.state == .working { row.state = .skipped }
    }

    /// Every item is written; what is left cannot be stopped.
    var canStop: Bool { isRunning && !isStopping && !isLinking }

    func handle(_ event: CredentialImportEvent) {
        guard isRunning else { return }
        switch event {
        case .started(let id):
            guard !isLinking, index[id]?.state == .waiting else { return }
            started += 1
            current = index[id]
            current?.state = .working
        case .finished(let id, let outcome):
            guard let row = index[id], row.state == .working else { return }
            if current === row { current = nil }
            row.state = switch outcome {
            case .done: .done
            case .doneWithProblems: .doneWithProblems
            case .failed: .failed
            case .needsReview: .needsReview
            }
            completed += 1
        case .linking:
            current = nil
            isLinking = true
        }
    }

    var title: String {
        if isLinking, isRunning { return "Finishing…" }
        if isStopping, isRunning { return "Stopping after this item…" }
        if !isRunning { return "\(completed) of \(rows.count) items processed" }
        return "Importing \(max(started, 1)) of \(rows.count)"
    }
}

/// The import while it runs, and its result when something needs the user's attention. Shared by
/// both platforms; the surrounding screen adds the buttons.
struct CredentialImportProgressView: View {
    let progress: CredentialImportProgress
    /// Off once the user scrolls, so the list is not pulled away while they read it.
    @State private var follows = true
    @State private var lastScroll: ContinuousClock.Instant?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.headerGap) {
            VStack(alignment: .leading, spacing: Spacing.headerGap) {
                Text(progress.title).font(Typography.sectionHeader).monospacedDigit()
                if progress.foregroundOnly && progress.isRunning {
                    Text("Keep VaultPass open until the import finishes.").font(.footnote)
                }
                ProgressView(value: Double(progress.completed), total: Double(max(progress.rows.count, 1)))
                    .accessibilityLabel("Import progress")
                    .accessibilityValue("\(progress.completed) of \(progress.rows.count)")
                    .accessibilityIdentifier("import.progress")
                // Always there, so the list below does not jump between two items.
                Text(progress.isRunning ? progress.current?.name ?? " " : " ")
                    .font(Typography.fieldLabel).foregroundStyle(.secondary).lineLimit(1)
                    .accessibilityHidden(true)
            }
            // The Mac sheet has its margins around everything.
            #if os(iOS)
            .padding(.horizontal, Spacing.pageMargin)
            .padding(.top, Spacing.cardTop)
            #endif
            ScrollViewReader { proxy in
                List {
                    if !progress.isRunning, !progress.problems.isEmpty {
                        Section("Files not added") {
                            ForEach(progress.problems) { problem in
                                VStack(alignment: .leading) {
                                    Text(problem.title).font(Typography.listTitle)
                                    Text(problem.reason).font(Typography.listSubtitle).foregroundStyle(.secondary)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                    Section("Items") { ForEach(progress.rows) { CredentialImportProgressRow(row: $0) } }
                }
                    .onScrollPhaseChange { _, phase in if phase == .tracking || phase == .interacting { follows = false } }
                    .onChange(of: progress.current?.id) { _, id in
                        // Large batches can advance many rows per frame. Keep the text live
                        // without continuously moving the list or interrupting manual scrolling.
                        guard follows, !reduceMotion, let id else { return }
                        let now = ContinuousClock.now
                        if let lastScroll, now - lastScroll < .milliseconds(150), id != progress.rows.last?.id { return }
                        lastScroll = now
                        proxy.scrollTo(id, anchor: .center)
                    }
            }
        }
    }
}

private struct CredentialImportProgressRow: View {
    let row: CredentialImportProgress.Row

    var body: some View {
        HStack(spacing: Spacing.itemRowGap) {
            symbol.frame(width: Spacing.itemRowIconSize)
            VStack(alignment: .leading) {
                Text(row.name).font(Typography.listTitle).lineLimit(1)
                Text(row.state == .waiting || row.state == .working ? row.action : row.status)
                    .font(Typography.listSubtitle).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.name)
        .accessibilityValue(row.status)
    }

    @ViewBuilder private var symbol: some View {
        switch row.state {
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(.secondary)
        case .waiting: Image(systemName: "circle.dotted").foregroundStyle(.tertiary)
        case .working: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .doneWithProblems: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .needsReview: Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90.circle.fill").foregroundStyle(.orange)
        }
    }
}

// MARK: - Completion

/// What is said at home after an import closed by itself.
struct CredentialImportCompletion {
    struct File {
        let url: URL
        let moveToTrash: @MainActor (URL) async throws -> Void
    }
    let summary: String
    /// The unencrypted export file that was read and still exists.
    let file: File?
}

struct CredentialImportCompletionAlert: ViewModifier {
    @ObservedObject var model: CredentialExchangeViewModel

    func body(content: Content) -> some View {
        content.alert("Import", isPresented: Binding(get: { model.completion != nil }, set: { if !$0 { model.completion = nil } }),
                      presenting: model.completion) { completion in
            if let file = completion.file {
                Button("Move File to Trash", role: .destructive) { model.trashCompletedFile(file) }
                Button("Keep File", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { completion in
            Text(completion.summary + (completion.file.map {
                "\n\nThe export file “\($0.url.lastPathComponent)” is not encrypted: anyone who opens it can read every password."
            } ?? ""))
        }
    }
}

#if DEBUG
#Preview("Credential Import Progress") {
    CredentialImportProgressView(progress: CredentialImportProgress(CanvasData.samples.map { (.init(draft: DraftVaultItem($0), isDuplicate: false), "Create") }))
}
#endif
