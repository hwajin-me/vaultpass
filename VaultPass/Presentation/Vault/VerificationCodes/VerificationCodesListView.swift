import Combine
import SwiftUI

// MARK: - VerificationCodesListView

/// Middle-column list for the "Verification Codes" sidebar entry (FR-004 to FR-009).
///
/// `list` arrives finished from the view model (filtered, searched, sorted, grouped), so this
/// view never builds rows or compares items itself.
/// One tracker keeps every visible code current. Rows scrolling in and out, and new codes, never
/// invalidate this view: only the row concerned updates (`TOTPCodeSlot`). Anything here that
/// changes while scrolling would make SwiftUI diff every row of the list for every row passed.
struct VerificationCodesListView: View {

    let list: ItemListSnapshot
    @Binding var selection: VaultItem?
    let faviconLoader: FaviconLoader
    var searchQuery: String? = nil
    let onCopy: (String) -> Void
    /// Codes empty state: start a new login, whose editor can scan a setup QR code.
    var onCreateLogin: (() -> Void)?
    /// Opens the Google Authenticator import; nil when read-only or not wired.
    var onImport: (() -> Void)?

    @StateObject private var tracker: VisibleCodesTracker

    init(
        list: ItemListSnapshot,
        selection: Binding<VaultItem?>,
        faviconLoader: FaviconLoader,
        searchQuery: String? = nil,
        makeViewModel: @escaping () -> TOTPCodesViewModel,
        onCreateLogin: (() -> Void)? = nil,
        onImport: (() -> Void)? = nil,
        onCopy: @escaping (String) -> Void
    ) {
        self.onCreateLogin = onCreateLogin
        self.onImport = onImport
        self.list = list
        self._selection = selection
        self.faviconLoader = faviconLoader
        self.searchQuery = searchQuery
        self.onCopy = onCopy
        _tracker = StateObject(wrappedValue: VisibleCodesTracker(codes: makeViewModel()))
    }

    /// Width of the widest code row, measured once from `codeColumnTemplate`.
    @State private var codeColumnWidth: CGFloat?

    /// By ID: tagging rows with whole items made the list hash and compare every field of them.
    private var selectedID: Binding<String?> {
        Binding(get: { selection?.id },
                set: { id in selection = id.flatMap { list.rowsByID[$0]?.item } })
    }

    var body: some View {
        Group {
            if list.items.isEmpty {
                ScrollView {
                    VStack(spacing: Spacing.pageHeaderBottom) {
                        Image(systemName: searchQuery == nil ? "clock" : "magnifyingglass")
                            .font(.largeTitle)
                            .accessibilityHidden(true)
                        Text(searchQuery == nil ? "No Codes" : "No Results")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        Text(searchQuery == nil
                            ? "Scan a QR code or enter a setup key when editing a login."
                            : "No codes match your search.")
                            .fixedSize(horizontal: false, vertical: true)
                        if searchQuery == nil {
                            if let onCreateLogin {
                                Button("New Login…", action: onCreateLogin)
                                    .modifier(FloatingActionStyle(prominent: true))
                            }
                            if let onImport {
                                Button("Import from Google Authenticator…", action: onImport)
                                    .modifier(FloatingActionStyle())
                            }
                        }
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(Spacing.pageMargin)
                }
                .defaultScrollAnchor(.center, for: .alignment)
                .accessibilityIdentifier(AccessibilityID.VerificationCodes.emptyState)
            } else {
                // Clicking a row opens the item in the detail pane (countdown included); the hover
                // copy button on the row copies the code.
                List(selection: selectedID) {
                    if list.items.count > Self.letterHeadersFrom {
                        ForEach(list.sections) { section in
                            Section {
                                ForEach(section.rows) { listRow($0) }
                            } header: {
                                Text(section.letter).accessibilityAddTraits(.isHeader)
                            }
                            .listSectionSeparator(.hidden)
                        }
                    } else {
                        // A few codes read best as one flat list; letters only help a long one.
                        ForEach(list.sections.flatMap(\.rows)) { listRow($0) }
                    }
                }
                // The code column is measured once for the whole list, not in every row.
                .background {
                    codeColumnTemplate
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { codeColumnWidth = $0 }
                }
                .listStyle(.inset)
                .environment(\.defaultMinListRowHeight, ControlMetrics.listRowMinHeight)
                .scrollEdgeEffectStyle(.soft, for: .top)
                .accessibilityIdentifier(AccessibilityID.VerificationCodes.list)
            }
        }
        .onChange(of: list.id, initial: true) { tracker.rows = list.rowsByID }
        .onDisappear { tracker.stop() }
        .onAppVisibilityChange { visible in
            if visible { tracker.resume() } else { tracker.stop() }
        }
    }

    /// Above this many codes the list gets letter headers.
    static let letterHeadersFrom = 20

    private func listRow(_ row: ItemListRow) -> some View {
        self.row(for: row)
            .tag(row.id)
            .listRowSeparator(.hidden)
            .onAppear { tracker.appeared(row.id) }
            .onDisappear { tracker.disappeared(row.id) }
    }

    private func row(for row: ItemListRow) -> some View {
        CodeListRow(row: row, slot: tracker.codes.slot(for: row.id), faviconLoader: faviconLoader,
                    codeColumnWidth: codeColumnWidth,
                    currentCopyValue: { [codes = tracker.codes] in await codes.currentCopyValue(for: row.id) },
                    onCopy: onCopy)
    }

    /// Invisible copy of the widest code row (copy button, "0000 0000" in the code font, ring),
    /// laid out like `TOTPCodeRowView`. It sizes the trailing column, so 8-digit codes never wrap
    /// or meet the ring, at every interface size and in bold for the last seconds.
    private var codeColumnTemplate: some View {
        CodeRowSkeleton().fixedSize().hidden().accessibilityHidden(true)
    }
}

// MARK: - CodeListRow

/// One login with its code. Observes only its own slot.
private struct CodeListRow: View {

    let row: ItemListRow
    let slot: TOTPCodeSlot
    let faviconLoader: FaviconLoader
    let codeColumnWidth: CGFloat?
    let currentCopyValue: @MainActor () async -> String?
    let onCopy: (String) -> Void

    var body: some View {
        // Icon and name lead; the code sits in a fixed trailing column, so digits line up across
        // rows whatever the name length, with clear room between the two.
        HStack(spacing: Spacing.itemRowGap) {
            VaultItemIcon(row: row, faviconLoader: faviconLoader)
            nameStack
            Spacer(minLength: Spacing.codeNameGap)
            Group {
                if !row.permissions.viewSecrets {
                    Label(ItemPermissions.hiddenSecretsReason, systemImage: "eye.slash")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .help(ItemPermissions.hiddenSecretsReason)
                        .accessibilityLabel("Code hidden: \(ItemPermissions.hiddenSecretsReason.lowercased())")
                } else if row.item.reprompt != 0 {
                    Label("Verify to show", systemImage: "lock")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .help("Select the item and verify your master password to see its code")
                        .accessibilityLabel("Code hidden until you verify your master password")
                } else if slot.state == .unavailable {
                    Label("Code unavailable", systemImage: "exclamationmark.triangle")
                        .font(Typography.listSubtitle)
                        .foregroundStyle(.tertiary)
                        .help("The one-time code setup key of this login cannot be read. Edit the login to scan or paste it again.")
                        .accessibilityLabel("Verification code for \(row.name): unavailable")
                        .accessibilityHint("The setup key cannot be read; edit the login to enter it again")
                        .accessibilityIdentifier(AccessibilityID.VerificationCodes.code(row.id))
                } else if let state = slot.state {
                    TOTPCodeRowView(itemId: row.id, name: row.name, state: state, showsName: false,
                                    copiesOnTap: false, showsCountdown: true,
                                    currentCopyValue: currentCopyValue, onCopy: onCopy)
                } else {
                    CodeRowSkeleton()
                }
            }
            .frame(width: codeColumnWidth, alignment: .trailing)
        }
        .padding(.vertical, Spacing.small)
        .frame(minHeight: ControlMetrics.listRowMinHeight)
    }

    private var nameStack: some View {
        VStack(alignment: .leading, spacing: Spacing.itemRowTextGap) {
            Text(row.name).font(Typography.listTitle).lineLimit(1)
                // UI tests find the row by its name, as before the code moved to its own column.
                .accessibilityIdentifier(AccessibilityID.VerificationCodes.row(row.id))
            if let subtitle = row.subtitle, !subtitle.isEmpty {
                Text(subtitle).font(Typography.listSubtitle).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

// MARK: - VisibleCodesTracker

/// Generates codes for the rows on screen only, so a large vault does not compute codes for
/// thousands of rows nobody can see.
///
/// Publishes nothing on purpose: the list owns it, and must not update while it scrolls.
@MainActor
final class VisibleCodesTracker: ObservableObject {

    let codes: TOTPCodesViewModel

    /// Every row of the list by ID. Set when the list changes.
    var rows: [String: ItemListRow] = [:] {
        didSet { schedule() }
    }

    private var visibleIDs: Set<String> = []
    private var isActive = false
    private var scheduled: Task<Void, Never>?
    private var tracked: [VaultItem] = []
    /// Rows pass many times a second while scrolling; codes follow at most this often. Not a
    /// debounce: during a long scroll that would leave every row without its code.
    static let interval: Duration = .milliseconds(60)

    private var lockObserver: AnyCancellable?

    init(codes: TOTPCodesViewModel) {
        self.codes = codes
        // `codes` stops itself on lock; forget what was tracked, or the same rows would not restart.
        lockObserver = NotificationCenter.default.publisher(for: .vaultDidLock).sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.tracked = [] }
        }
    }

    func appeared(_ id: String) {
        if visibleIDs.insert(id).inserted { schedule() }
    }

    func disappeared(_ id: String) {
        if visibleIDs.remove(id) != nil { schedule() }
    }

    func resume() {
        isActive = true
        schedule()
    }

    /// Stops generating and clears every code (list gone, app hidden or minimized).
    func stop() {
        isActive = false
        scheduled?.cancel()
        scheduled = nil
        tracked = []
        codes.stop()
    }

    /// Re-prompt items never get a code in the list; the detail pane verifies first. Items in a
    /// collection that hides passwords never get one at all.
    var trackableItems: [VaultItem] {
        visibleIDs.sorted().compactMap { rows[$0] }
            .filter { $0.permissions.viewSecrets && $0.item.reprompt == 0 }.map(\.item)
    }

    private func schedule() {
        guard isActive, scheduled == nil else { return }
        scheduled = Task { [weak self] in
            do { try await Task.sleep(for: Self.interval) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.scheduled = nil
            let items = self.trackableItems
            guard items != self.tracked else { return }
            self.tracked = items
            self.codes.start(items: items)
        }
    }
}

#if DEBUG
#Preview("Verification codes") {
    CanvasPreview { data in
        let source = ItemListInput.Source(items: [data.items[0]], pane: .verificationCodes)
        VerificationCodesListView(list: ItemListSnapshot(.init(source: source)), selection: .constant(nil),
            faviconLoader: data.container.faviconLoader, makeViewModel: { data.container.makeTOTPCodesViewModel() },
            onCopy: { _ in })
    }
}

#Preview("Empty") {
    CanvasPreview { data in
        VerificationCodesListView(list: .init(), selection: .constant(nil), faviconLoader: data.container.faviconLoader, makeViewModel: { data.container.makeTOTPCodesViewModel() }, onCopy: { _ in })
    }
}
#endif
