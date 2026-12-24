// SPDX-License-Identifier: GPL-3.0-only
import Combine
@testable import PaperlessSyncCore
import XCTest

/// Pins behavior from the History-table / grouped-Form / status-menu-summary UI rewrite
/// (commits f17f13e, 4269129, 7bbbdeb, 5a3c407) that has no other headless coverage:
///
/// - `HistoryFilterSort` sorts the History table numerically/by-date rather than lexicographically
///   on the stringified column, and preserves row identity across a re-filter.
/// - The custom-headers table in `ConnectionSettingsView`'s `ServerConfigSection` is backed
///   entirely by `ConnectionSettings.addPrimaryHeader`/`removePrimaryHeader`; this exercises that
///   round trip directly since the SwiftUI `Table` itself has no independent state.
/// - `StatusMenuManager`'s new compact summary line is gated on `showMenuBarBadge` alone (it no
///   longer additionally requires a nonzero pending/failed count, unlike the badge line it
///   replaced) and never touches the database.
final class HistoryFilterAndDisplayTextTests: XCTestCase {

    // MARK: - HistoryFilterSort

    private func makeItem(id: Int64, size: Int64, updatedAt: Double, status: QueueStatus = .done) -> QueueItem {
        QueueItem(
            id: id,
            filePath: "/watch/file-\(id).pdf",
            status: status,
            retries: 0,
            lastError: nil,
            nextRetryAt: nil,
            createdAt: updatedAt,
            updatedAt: updatedAt,
            fileSize: size,
            skippedReason: nil,
            fileHash: nil
        )
    }

    /// Sorting by Size must compare the numeric `Int64`, not the column's string rendering (where
    /// "10" < "2" lexicographically). 2, 10, 100 sorted ascending must stay in numeric order.
    func testHistoryFilterSortOrdersSizeNumericallyNotLexicographically() {
        let items = [
            makeItem(id: 1, size: 100, updatedAt: 1),
            makeItem(id: 2, size: 2, updatedAt: 2),
            makeItem(id: 3, size: 10, updatedAt: 3)
        ]

        let sorted = HistoryFilterSort.apply(
            items: items,
            searchText: "",
            statusFilter: .all,
            sortOrder: [KeyPathComparator(\.fileSize, order: .forward)]
        )

        XCTAssertEqual(sorted.map(\.id), [2, 3, 1], "Size sort must be numeric: 2 < 10 < 100")
    }

    /// Same requirement for the Updated column: it sorts on the raw `Double` timestamp, not a
    /// formatted date string.
    func testHistoryFilterSortOrdersUpdatedAtByRawTimestamp() {
        let items = [
            makeItem(id: 1, size: 1, updatedAt: 2_000_000_000),
            makeItem(id: 2, size: 1, updatedAt: 1_000_000_000),
            makeItem(id: 3, size: 1, updatedAt: 1_500_000_000)
        ]

        let sorted = HistoryFilterSort.apply(
            items: items,
            searchText: "",
            statusFilter: .all,
            sortOrder: [KeyPathComparator(\.updatedAt, order: .forward)]
        )

        XCTAssertEqual(sorted.map(\.id), [2, 3, 1])
    }

    /// Filtering and sorting must not fabricate new identities: the returned rows are the same
    /// `QueueItem` values (by `id`) as went in, just reordered/subset, so a `Table` selection
    /// keyed on `QueueItem.ID` survives a refresh.
    func testHistoryFilterSortPreservesRowIdentity() {
        let items = [
            makeItem(id: 10, size: 5, updatedAt: 5, status: .done),
            makeItem(id: 20, size: 1, updatedAt: 1, status: .failed),
            makeItem(id: 30, size: 3, updatedAt: 3, status: .done)
        ]

        let filtered = HistoryFilterSort.apply(
            items: items,
            searchText: "",
            statusFilter: .done,
            sortOrder: [KeyPathComparator(\.fileSize, order: .forward)]
        )

        XCTAssertEqual(filtered.map(\.id), [30, 10], "Only 'done' rows, sorted by size ascending")
        // Re-running with the identical inputs must yield rows `==` in identity (same id), so a
        // selection Set<QueueItem.ID> computed against the first result still matches the second.
        let selection = Set(filtered.map(\.id))
        let rerun = HistoryFilterSort.apply(
            items: items, searchText: "", statusFilter: .done, sortOrder: [KeyPathComparator(\.fileSize, order: .forward)]
        )
        XCTAssertEqual(Set(rerun.map(\.id)), selection)
    }

    /// Search still runs over already-loaded rows only (no simulated DB call — `apply` is a pure
    /// function of its `items` argument).
    func testHistoryFilterSortSearchIsCaseInsensitiveAndPure() {
        let items = [
            makeItem(id: 1, size: 1, updatedAt: 1),
            makeItem(id: 2, size: 1, updatedAt: 1)
        ]
        var renamed = items
        renamed[0] = QueueItem(
            id: 1, filePath: "/watch/Invoice-March.pdf", status: .done, retries: 0, lastError: nil,
            nextRetryAt: nil, createdAt: 1, updatedAt: 1, fileSize: 1, skippedReason: nil, fileHash: nil
        )

        let result = HistoryFilterSort.apply(
            items: renamed, searchText: "invoice", statusFilter: .all, sortOrder: []
        )
        XCTAssertEqual(result.map(\.id), [1])
    }

    // MARK: - errorOrReason

    func testErrorOrReasonPrefersLastErrorOverSkippedReason() {
        let item = QueueItem(
            id: 1, filePath: "/f.pdf", status: .failed, retries: 1, lastError: "network timeout",
            nextRetryAt: nil, createdAt: 0, updatedAt: 0, fileSize: 0, skippedReason: "duplicate", fileHash: nil
        )
        XCTAssertEqual(item.errorOrReason, "network timeout")
    }

    func testErrorOrReasonFallsBackToSkippedReason() {
        let item = QueueItem(
            id: 1, filePath: "/f.pdf", status: .skipped, retries: 0, lastError: nil,
            nextRetryAt: nil, createdAt: 0, updatedAt: 0, fileSize: 0, skippedReason: "duplicate", fileHash: nil
        )
        XCTAssertEqual(item.errorOrReason, "duplicate")
    }

    func testErrorOrReasonEmptyWhenNeitherPresent() {
        let item = QueueItem(
            id: 1, filePath: "/f.pdf", status: .done, retries: 0, lastError: nil,
            nextRetryAt: nil, createdAt: 0, updatedAt: 0, fileSize: 0, skippedReason: nil, fileHash: nil
        )
        XCTAssertEqual(item.errorOrReason, "")
    }

    // MARK: - HistoryView.errorReasonDisplayText (the
    // awaiting-confirmation task id / checksum state)

    /// An `awaiting_confirmation` row has neither `lastError` nor `skippedReason` set, so
    /// `errorOrReason` alone is empty — the display text must surface the consume-task id instead
    /// of falling back to "—".
    func testErrorReasonDisplayTextShowsTaskIDForAwaitingConfirmationRow() {
        let item = QueueItem(
            id: 1, filePath: "/f.pdf", status: .awaitingConfirmation, retries: 0, lastError: nil,
            nextRetryAt: nil, createdAt: 0, updatedAt: 0, fileSize: 0, skippedReason: nil, fileHash: nil,
            taskID: "abc-123"
        )
        XCTAssertEqual(HistoryView.errorReasonDisplayText(for: item), "Awaiting confirmation (task abc-123)")
    }

    /// A row parked for checksum confirmation (very old server / a proxy that rewrote the response
    /// body — see `UploadConfirmation.swift`) has no task id at all; the display text must still
    /// say something rather than silently showing "—".
    func testErrorReasonDisplayTextShowsChecksumFallbackWhenNoTaskID() {
        let item = QueueItem(
            id: 1, filePath: "/f.pdf", status: .awaitingConfirmation, retries: 0, lastError: nil,
            nextRetryAt: nil, createdAt: 0, updatedAt: 0, fileSize: 0, skippedReason: nil, fileHash: nil,
            taskID: nil
        )
        XCTAssertEqual(HistoryView.errorReasonDisplayText(for: item), "Awaiting confirmation (by checksum)")
    }

    /// Every other status must be unaffected: the display text is exactly `errorOrReason` (or "—"
    /// when empty), matching pre-existing behavior.
    func testErrorReasonDisplayTextMatchesErrorOrReasonForNonAwaitingRows() {
        let failed = QueueItem(
            id: 1, filePath: "/f.pdf", status: .failed, retries: 2, lastError: "boom",
            nextRetryAt: nil, createdAt: 0, updatedAt: 0, fileSize: 0, skippedReason: nil, fileHash: nil
        )
        XCTAssertEqual(HistoryView.errorReasonDisplayText(for: failed), "boom")

        let done = QueueItem(
            id: 2, filePath: "/g.pdf", status: .done, retries: 0, lastError: nil,
            nextRetryAt: nil, createdAt: 0, updatedAt: 0, fileSize: 0, skippedReason: nil, fileHash: nil
        )
        XCTAssertEqual(HistoryView.errorReasonDisplayText(for: done), "—")
    }

    // MARK: - ConnectionSettings custom-headers round trip (backs the ServerConfigSection Table)

    @MainActor
    func testConnectionSettingsPrimaryHeaderAddRemoveRoundTrip() {
        let settings = ConnectionSettings(syncRepo: nil)
        XCTAssertTrue(settings.primaryHeaders.isEmpty)

        settings.addPrimaryHeader(key: "X-Api-Token", value: "secret-value")
        XCTAssertEqual(settings.primaryHeaders["X-Api-Token"], "secret-value")

        settings.removePrimaryHeader(key: "X-Api-Token")
        XCTAssertNil(settings.primaryHeaders["X-Api-Token"])
    }

    @MainActor
    func testConnectionSettingsSecondaryHeaderAddRemoveRoundTrip() {
        let settings = ConnectionSettings(syncRepo: nil)
        settings.addSecondaryHeader(key: "X-Custom", value: "abc")
        XCTAssertEqual(settings.secondaryHeaders["X-Custom"], "abc")

        settings.removeSecondaryHeader(key: "X-Custom")
        XCTAssertNil(settings.secondaryHeaders["X-Custom"])
    }

    // MARK: - Status menu summary line

    @MainActor
    func testStatusMenuSummaryLineHiddenWhenBadgeDisabled() throws {
        try IsolatedRuntime.skipIfNoWindowServer()
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }

        controller.generalSettings.showMenuBarBadge = false
        let manager = StatusMenuManager(controller: controller)
        let menu = manager.menu
        manager.menuNeedsUpdate(menu)

        // Item 1 (index 1) is the summary line: statusMenuItem, summaryMenuItem, progressMenuItem, ...
        let summaryItem = menu.items[1]
        XCTAssertTrue(summaryItem.isHidden, "Summary line must stay hidden when showMenuBarBadge is off")
    }

    /// Unlike the badge line it replaced (which additionally required a nonzero pending/failed
    /// count), the new summary line is visible whenever the setting is on — even fully idle with
    /// no history — because it always has a "last upload ..." fallback to show.
    @MainActor
    func testStatusMenuSummaryLineVisibleWhenIdleIfBadgeEnabled() throws {
        try IsolatedRuntime.skipIfNoWindowServer()
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }

        controller.generalSettings.showMenuBarBadge = true
        controller.uiOrchestrator.failedCount = 0
        let manager = StatusMenuManager(controller: controller)
        let menu = manager.menu
        manager.menuNeedsUpdate(menu)

        let summaryItem = menu.items[1]
        XCTAssertFalse(summaryItem.isHidden)
        XCTAssertTrue(
            summaryItem.title.contains("no uploads yet") || summaryItem.title.contains("last upload"),
            "Expected a 'last upload' fallback in an idle summary, got: \(summaryItem.title)"
        )
    }
}
