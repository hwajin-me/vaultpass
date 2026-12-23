import XCTest
import SwiftUI
@testable import VaultPass

@MainActor
final class SidebarPolishTests: XCTestCase {

    #if os(macOS)
    func testRenameUsesCurrentPathAndRejectsEmptyOrUnchangedNames() {
        let folder = SidebarRename.folder(Folder(id: "f", name: "Work/Old"))
        let collection = SidebarRename.collection(OrgCollection(id: "c", organizationId: "o", name: "Team/Old"))
        XCTAssertEqual(folder.initialName, "Work/Old")
        XCTAssertEqual(collection.initialName, "Team/Old")
        XCTAssertEqual(folder.validated(" Work/New "), "Work/New")
        XCTAssertEqual(collection.validated("Team/New"), "Team/New")
        XCTAssertNil(folder.validated("  "))
        XCTAssertNil(collection.validated(" Team/Old "))
        XCTAssertNil(collection.validated("///"))
    }

    func testSidebarRowsKeepOneHeightAcrossSymbolsAndPlaceholders() {
        for size in [SidebarRowSize.small, .medium, .large] {
            func height(_ view: some View) -> CGFloat {
                NSHostingView(rootView: view.environment(\.sidebarRowSize, size).frame(width: 170)).fittingSize.height
            }
            let standard = height(SidebarLabel("All Items", systemImage: "square.grid.2x2"))
            XCTAssertEqual(height(SidebarLabel("A long folder name", systemImage: "folder")), standard)
            let folder = SidebarActionRow(actionsLabel: "Actions", selectionTag: .folder("a")) {
                SidebarLabel("Folder", systemImage: "folder")
            } actions: { Button("Rename") {} }
            XCTAssertEqual(height(folder), standard)
            XCTAssertEqual(height(folder.environment(\.sidebarSelection, .folder("a"))), standard)
            XCTAssertEqual(height(SidebarPlaceholder("No Folders")), standard)
            XCTAssertEqual(height(SidebarLabel("Codes", systemImage: "clock").font(.caption)), standard)
        }
    }
    #endif

    private let synced = Date(timeIntervalSince1970: 1_700_000_000)

    func testNeverSyncedIsNotAFailure() {
        let status = SyncStatus.make(isSyncing: false, errorMessage: nil, lastSyncedAt: nil,
                                     accessMode: .online, statusLabel: "Never synced")
        XCTAssertEqual(status, .notSyncedYet)
        XCTAssertEqual(status.title, "Not synced yet")
    }

    func testAFailureWinsOverAnOlderSuccess() {
        let status = SyncStatus.make(isSyncing: false, errorMessage: "The server could not be reached.",
                                     lastSyncedAt: synced, accessMode: .online, statusLabel: "Synced 2 minutes ago")
        XCTAssertEqual(status, .failed(detail: "The server could not be reached."))
        XCTAssertEqual(status.title, "Sync failed")
    }

    func testSyncingWinsAndSuccessShowsTheRelativeLabel() {
        XCTAssertEqual(SyncStatus.make(isSyncing: true, errorMessage: "old", lastSyncedAt: nil,
                                       accessMode: .online, statusLabel: "x"), .syncing)
        XCTAssertEqual(SyncStatus.make(isSyncing: false, errorMessage: nil, lastSyncedAt: synced,
                                       accessMode: .online, statusLabel: "Synced 2 minutes ago"),
                       .status("Synced 2 minutes ago"))
    }

    func testOfflineExplainsItselfInsteadOfNotSynced() {
        XCTAssertEqual(SyncStatus.make(isSyncing: false, errorMessage: nil, lastSyncedAt: nil,
                                       accessMode: .offlineReadOnly, statusLabel: "Offline — read-only vault"),
                       .status("Offline — read-only vault"))
    }

    func testEveryHideableCategoryHasASettingsToggle() {
        XCTAssertEqual(SidebarCategoryOption.all.map(\.key), HiddenSidebarCategories.all)
        XCTAssertTrue(SidebarCategoryOption.all.allSatisfy { !$0.title.isEmpty && !$0.symbol.isEmpty })
    }

    func testNamesKeepClearOfCodes() {
        XCTAssertGreaterThan(Spacing.codeNameGap, Spacing.small)
    }

    func testOneClockServesEveryRingAndStopsWithTheLast() {
        let clock = CountdownClock.shared
        let first = CountdownRingNSView()
        let second = CountdownRingNSView()
        clock.add(first)
        clock.add(second)
        XCTAssertTrue(clock.isTicking)
        XCTAssertEqual(clock.count, 2)
        clock.remove(first)
        XCTAssertTrue(clock.isTicking, "one ring is still visible")
        clock.remove(second)
        XCTAssertFalse(clock.isTicking)
    }

    func testShortTemplateTitlesStayDistinctAndShort() {
        let titles = ItemTemplate.allCases.map(SidebarTemplateTitle.short)
        XCTAssertEqual(Set(titles).count, titles.count)
        XCTAssertTrue(titles.allSatisfy { $0.count <= 20 }, titles.description)
    }

    func testMetadataSnapshotSkipsUnchangedListsAndTrash() async {
        let note = { (id: String, deleted: Bool) in
            VaultItem(id: id, name: id, isFavorite: false, isDeleted: deleted, creationDate: .distantPast,
                      revisionDate: .distantPast,
                      content: .secureNote(SecureNoteContent(notes: nil, customFields: [
                          CustomField(name: "Tags", value: "Work", type: .text, linkedId: nil)])))
        }
        let items = [note("a", false), note("b", true)]
        let snapshot = await VaultBrowserViewModel.metadataSnapshot(items, previous: [])
        XCTAssertEqual(snapshot?.items.map(\.id), ["a"])
        XCTAssertEqual(snapshot?.byID.keys.sorted(), ["a"])
        XCTAssertEqual(snapshot?.tagTree.map(\.path), ["Work"])
        let unchanged = await VaultBrowserViewModel.metadataSnapshot(items, previous: [note("a", false)])
        XCTAssertNil(unchanged)
    }

    /// The keyboard highlight (Quick Access, Safari popover) is tinted glass behind primary text:
    /// light enough to keep that text readable, and stronger, never weaker, with Increase Contrast.
    func testRowHighlightTintStaysLightAndGrowsWithIncreasedContrast() {
        let standard = RowHighlightOpacity.tint(.standard)
        let increased = RowHighlightOpacity.tint(.increased)
        XCTAssertGreaterThan(standard, 0)
        XCTAssertGreaterThan(increased, standard)
        XCTAssertLessThanOrEqual(increased, 0.5, "a stronger accent would compete with the row's text")
    }
}
