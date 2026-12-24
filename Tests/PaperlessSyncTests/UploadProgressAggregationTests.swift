// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
import XCTest

@testable import PaperlessSyncCore

private actor LastProgressReporter: SyncProgressReporting {
    private(set) var last: UploadProgress?
    func setSyncing(_ isSyncing: Bool) async {}
    func setUploadProgress(_ progress: UploadProgress?) async { last = progress }
    func setAuthPauseActive(_ isActive: Bool) async {}
    func setEngineStalled(_ isStalled: Bool) async {}
}

struct UploadProgressAggregationTests {
    @Test func singleUploadKeepsItsOwnProgress() {
        var aggregation = UploadProgressAggregation()
        aggregation.set(UploadProgress(filename: "a.pdf", bytesSent: 5, totalBytes: 10), source: UUID())
        #expect(aggregation.combined?.filename == "a.pdf")
    }

    @Test func concurrentUploadsAreByteWeighted() {
        var aggregation = UploadProgressAggregation()
        aggregation.set(UploadProgress(filename: "a", bytesSent: 10, totalBytes: 10), source: UUID())
        aggregation.set(UploadProgress(filename: "b", bytesSent: 0, totalBytes: 30), source: UUID())
        let combined = aggregation.combined
        #expect(combined?.filename == "2 files")
        #expect(combined?.fraction == 0.25)
    }

    @Test func finishingOneUploadDoesNotClearTheOther() async {
        let base = LastProgressReporter()
        let reporter = AggregatingProgressReporter(base: base)
        let first = UUID()
        let second = UUID()
        await reporter.setUploadProgress(UploadProgress(filename: "a", bytesSent: 1, totalBytes: 2), source: first)
        await reporter.setUploadProgress(UploadProgress(filename: "b", bytesSent: 1, totalBytes: 2), source: second)
        await reporter.setUploadProgress(nil, source: first)
        await reporter.setUploadProgress(nil)
        #expect(await base.last?.filename == "b")
        await reporter.setUploadProgress(nil, source: second)
        #expect(await base.last == nil)
    }
}
