// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
import XCTest

@testable import PaperlessSyncCore

/// What History offers and says for excluded files.
struct HistoryExclusionTests {
    private static func item(
        _ id: Int64, _ status: QueueStatus, error: String? = nil, reason: String? = nil, excluded: Bool = false
    ) -> QueueItem {
        QueueItem(
            id: id, filePath: "/a/\(id).pdf", status: status, retries: 0, lastError: error, nextRetryAt: nil,
            createdAt: 0, updatedAt: 0, fileSize: 1, skippedReason: reason, fileHash: nil, isExcluded: excluded)
    }

    @Test func onlyFailedSkippedAndRetryingRowsCanBeExcluded() {
        let items = [
            Self.item(1, .failed), Self.item(2, .skipped), Self.item(3, .pending, error: "HTTP 500"),
            Self.item(4, .pending), Self.item(5, .done), Self.item(6, .processing),
            Self.item(7, .awaitingConfirmation), Self.item(8, .skipped, excluded: true)
        ]
        #expect(HistoryView.excludableIDs(in: items) == [1, 2, 3])
    }

    @Test func titlesCountOnlyWhenThereAreSeveral() {
        #expect(HistoryView.countedTitle("Exclude from Uploads", count: 1) == "Exclude from Uploads")
        #expect(HistoryView.countedTitle("Exclude from Uploads", count: 3) == "Exclude from Uploads (3)")
        #expect(HistoryView.excludedToggleTitle(count: 2, showsExcluded: false) == "Excluded by You (2)")
        #expect(HistoryView.excludedToggleTitle(count: 2, showsExcluded: true) == "Back to History")
    }

    @Test func theBarExplainsASelectionItCannotExclude() {
        let done = Self.item(1, .done)
        #expect(HistoryView.exclusionBarText(for: [done, Self.item(2, .failed)], showsExcluded: false) == "2 selected")
        #expect(HistoryView.exclusionBarText(for: [done], showsExcluded: false).contains("Only failed or skipped"))
        #expect(HistoryView.exclusionBarText(for: [], showsExcluded: false).contains("Select failed or skipped"))
    }

    @Test func rowsThatWereNotExcludedAreReported() {
        #expect(HistoryView.notExcludedMessage(count: 0) == nil)
        #expect(HistoryView.notExcludedMessage(count: 1)?.contains("1 file was not excluded") == true)
        #expect(HistoryView.notExcludedMessage(count: 2)?.contains("2 files were not excluded") == true)
    }

    @Test func anExcludedRowReadsAsTheUsersChoiceAndKeepsItsReason() {
        let skipped = Self.item(1, .skipped, reason: "Duplicate", excluded: true)
        #expect(HistoryView.labelForStatus(skipped) == "Excluded")
        #expect(HistoryView.errorReasonDisplayText(for: skipped) == "Excluded by you. Before that: Duplicate")
        #expect(HistoryView.errorReasonDisplayText(for: Self.item(2, .skipped, excluded: true)) == "Excluded by you")
        #expect(HistoryView.labelForStatus(Self.item(3, .skipped)) == "Skipped")
    }

    @Test func excludedRowsAreNotDeletable() {
        let items = [Self.item(1, .skipped), Self.item(2, .skipped, excluded: true)]
        #expect(HistoryView.deletableIDs(in: items, selected: [1, 2]) == [1])
    }

    @Test func searchFindsExcludedRowsByLabel() {
        let items = [Self.item(1, .skipped), Self.item(2, .skipped, excluded: true)]
        let found = HistoryFilterSort.apply(items: items, searchText: "excluded", statusFilter: .all, sortOrder: [])
        #expect(found.map(\.id) == [2])
    }

    @Test(arguments: [HistoryView.ClearMode.all, .skipped, .hashes])
    func clearConfirmationsSayExcludedFilesAreKept(mode: HistoryView.ClearMode) {
        #expect(HistoryView.confirmMessage(for: mode, selectedCount: 0).contains("you excluded"))
    }
}

/// The excluded list History shows comes from the database on every refresh.
@MainActor
final class HistoryExcludedListTests: XCTestCase {
    func testRefreshLoadsExcludedFilesIntoTheirOwnList() async throws {
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }
        _ = try controller.syncRepo.addFile("/w/a.pdf", fileSize: 1, initialStatus: .skipped, skippedReason: "Unsupported file type")
        let id = try XCTUnwrap(try controller.syncRepo.getHistory(limit: 10).first).id
        _ = try await controller.monitoringService.excludeFromUploads(ids: [id])

        controller.refreshState()
        try await waitUntil {
            controller.uiOrchestrator.excludedUploads.map(\.id) == [id] && controller.recentUploads.isEmpty
        }

        _ = try await controller.monitoringService.allowUploads(ids: [id])
        controller.refreshState()
        try await waitUntil { controller.uiOrchestrator.excludedUploads.isEmpty }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition was not met in time")
    }
}
