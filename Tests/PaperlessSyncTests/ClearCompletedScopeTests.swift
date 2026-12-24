// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// "Clear Completed" hides finished uploads only; skipped rows have their own "Clear Skipped".
@MainActor
final class ClearCompletedScopeTests: XCTestCase {

    func testClearCompletedLeavesSkippedRowsVisible() async throws {
        let controller = IsolatedRuntime.makeController()
        let repo = controller.syncRepo
        _ = try repo.addFile("/tmp/scope-done.pdf", fileSize: 10, initialStatus: .done, skippedReason: nil)
        _ = try repo.addFile("/tmp/scope-skipped.pdf", fileSize: 10, initialStatus: .skipped, skippedReason: "Duplicate")

        try await controller.monitoringService.clearHistory(mode: .completed)

        let visible = try repo.getHistory(limit: 50).filter { $0.filePath.hasPrefix("/tmp/scope-") }
        XCTAssertEqual(visible.map(\.status), [.skipped], "only the completed row may be hidden")

        try await controller.monitoringService.clearHistory(mode: .skipped)
        let after = try repo.getHistory(limit: 50).filter { $0.filePath.hasPrefix("/tmp/scope-") }
        XCTAssertTrue(after.isEmpty, "Clear Skipped still hides the skipped row")
    }
}
