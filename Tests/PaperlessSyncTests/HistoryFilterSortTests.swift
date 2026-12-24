// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

/// Exercises `HistoryFilterSort.apply` — the pure filter/sort logic behind the History tab's
/// `Table` — against a fixture of 20 synthetic rows, independent of any live `AppController` or
/// database. Covers the status segmented filter, the free-text search field, and column sorting
/// via `KeyPathComparator`.
struct HistoryFilterSortTests {
    /// 20 rows: 8 done, 4 failed, 4 skipped, 4 awaiting confirmation, with distinct filenames,
    /// sizes, and `updatedAt` timestamps so ordering is unambiguous.
    private func makeFixture() -> [QueueItem] {
        let statuses: [QueueStatus] = [.done, .done, .done, .done, .done, .done, .done, .done,
                                        .failed, .failed, .failed, .failed,
                                        .skipped, .skipped, .skipped, .skipped,
                                        .awaitingConfirmation, .awaitingConfirmation,
                                        .awaitingConfirmation, .awaitingConfirmation]
        return (0..<20).map { index in
            let status = statuses[index]
            return QueueItem(
                id: Int64(index),
                filePath: "/watch/file-\(String(format: "%02d", index)).pdf",
                status: status,
                retries: 0,
                lastError: status == .failed ? "HTTP 500 on attempt \(index)" : nil,
                nextRetryAt: nil,
                createdAt: Double(index),
                updatedAt: Double(1_000 - index),
                fileSize: Int64((index + 1) * 1024),
                skippedReason: status == .skipped ? "Already uploaded" : nil,
                fileHash: nil
            )
        }
    }

    @Test func statusFilterReturnsOnlyMatchingRows() {
        let items = makeFixture()

        let failedOnly = HistoryFilterSort.apply(
            items: items, searchText: "", statusFilter: .failed, sortOrder: []
        )
        #expect(failedOnly.count == 4)
        #expect(failedOnly.allSatisfy { $0.status == .failed })

        let awaitingOnly = HistoryFilterSort.apply(
            items: items, searchText: "", statusFilter: .awaiting, sortOrder: []
        )
        #expect(awaitingOnly.count == 4)
        #expect(awaitingOnly.allSatisfy { $0.status == .awaitingConfirmation })

        let all = HistoryFilterSort.apply(items: items, searchText: "", statusFilter: .all, sortOrder: [])
        #expect(all.count == 20)
    }

    @Test func searchTextFiltersByFilenameCaseInsensitively() {
        let items = makeFixture()

        let byFilename = HistoryFilterSort.apply(
            items: items, searchText: "FILE-05", statusFilter: .all, sortOrder: []
        )
        #expect(byFilename.map(\.id) == [5])

        let byStatusWord = HistoryFilterSort.apply(
            items: items, searchText: "skipped", statusFilter: .all, sortOrder: []
        )
        #expect(byStatusWord.count == 4)
        #expect(byStatusWord.allSatisfy { $0.status == .skipped })
    }

    @Test func sortOrderByFileSizeAscending() {
        let items = makeFixture()

        let sorted = HistoryFilterSort.apply(
            items: items,
            searchText: "",
            statusFilter: .all,
            sortOrder: [KeyPathComparator(\QueueItem.fileSize, order: .forward)]
        )

        #expect(sorted.map(\.id) == Array(0..<20))
        #expect(sorted.first?.fileSize == 1024)
        #expect(sorted.last?.fileSize == Int64(20 * 1024))
    }

    /// The hidden-by-default "Retries" column (see `HistoryView+Toolbar.historyTable`) sorts on
    /// `\.retries` the same way every other column sorts through this pipeline.
    @Test func sortOrderByRetriesAscending() {
        let items: [QueueItem] = (0..<5).map { index in
            QueueItem(
                id: Int64(index), filePath: "/watch/retries-\(index).pdf", status: .failed,
                retries: 4 - index, lastError: "err", nextRetryAt: nil,
                createdAt: 0, updatedAt: 0, fileSize: 0, skippedReason: nil, fileHash: nil
            )
        }

        let sorted = HistoryFilterSort.apply(
            items: items,
            searchText: "",
            statusFilter: .all,
            sortOrder: [KeyPathComparator(\QueueItem.retries, order: .forward)]
        )

        #expect(sorted.map(\.retries) == [0, 1, 2, 3, 4])
        #expect(sorted.map(\.id) == [4, 3, 2, 1, 0])
    }

    @Test func sortOrderByUpdatedAtDescendingMatchesDefaultTableOrdering() {
        let items = makeFixture()

        // updatedAt = 1000 - index, so descending updatedAt means ascending index.
        let sorted = HistoryFilterSort.apply(
            items: items,
            searchText: "",
            statusFilter: .all,
            sortOrder: [KeyPathComparator(\QueueItem.updatedAt, order: .reverse)]
        )

        #expect(sorted.map(\.id) == Array(0..<20))
    }

    @Test func filterThenSortComposesCorrectly() {
        let items = makeFixture()

        // Failed rows are ids 8-11; sorting by fileSize descending should reverse that range.
        let sorted = HistoryFilterSort.apply(
            items: items,
            searchText: "",
            statusFilter: .failed,
            sortOrder: [KeyPathComparator(\QueueItem.fileSize, order: .reverse)]
        )

        #expect(sorted.map(\.id) == [11, 10, 9, 8])
    }
}
