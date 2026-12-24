// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

final class WatchPathInputAndPreviewTests: XCTestCase {
    func testWatchPathInputTrimsAndExpandsTilde() throws {
        let url = try XCTUnwrap(WatchPathInput.normalizedDirectoryURL("  ~\n"))
        XCTAssertEqual(url.path, NSHomeDirectory())
    }

    func testWatchPathInputRejectsMissingFileAndEmpty() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("r2-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertNil(WatchPathInput.normalizedDirectoryURL(file.path))
        XCTAssertNil(WatchPathInput.normalizedDirectoryURL("/nonexistent-\(UUID().uuidString)"))
        XCTAssertNil(WatchPathInput.normalizedDirectoryURL("  \n "))
    }

    func testUploadPreviewReportsExclusionReason() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("a.zip")
        try Data("zz".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: 3, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: UploadConfig(
                paperlessURL: "https://example.com", apiToken: "t", username: "", password: "",
                applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:],
                folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
                documentTypeRules: [:], postUploadAction: "keep", archiveFolderPath: "", extraHeaders: [:]),
            watchPaths: [dir.path], exclusionRules: ExclusionRules(categories: [.archives]),
            networkShouldPause: false, maxConcurrentUploads: 1, enableHashDedup: false,
            enableServerSideDedup: false, correspondentMappings: [:], notificationsEnabled: false,
            notificationMode: "both", pauseOnLowPowerMode: false, pauseOnBattery: false,
            isLowPowerMode: false, isOnBattery: false)
        let item = QueueItem(
            id: 1, filePath: file.path, status: .pending, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: 0, updatedAt: 0, fileSize: 2, skippedReason: nil, fileHash: nil)
        let preview = try await UploadPreviewBuilder.build(
            for: item, runtimeConfig: config, syncRepo: MockQueueRepository())
        XCTAssertEqual(preview.outcome, .likelySkip)
        XCTAssertTrue(preview.outcomeReason?.contains("Excluded by rule") == true)
    }
}
