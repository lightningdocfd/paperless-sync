// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore

// Factories for the fixtures every SyncEngine test needs.
//
// `UploadConfig` and `SyncRuntimeConfig` have ~15 and ~19 stored properties respectively, and
// almost every test varies one or two of them. Spelling all of them out per test buried the one
// line that actually mattered to the test, so these supply the defaults and take overrides.

func makeTestUploadConfig(
    paperlessURL: String = "https://example.com",
    postUploadAction: String = PostUploadAction.keep.rawValue,
    archiveFolderPath: String = "",
    applyFolderTags: Bool = false,
    correspondentMappings: [String: String] = [:],
    folderTagRules: [String: String] = [:],
    filenameTagRules: [String: String] = [:],
    filenameCorrespondentRules: [String: String] = [:],
    documentTypeRules: [String: String] = [:]
) -> UploadConfig {
    UploadConfig(
        paperlessURL: paperlessURL,
        apiToken: "token",
        username: "",
        password: "",
        applyFolderTags: applyFolderTags,
        skipDuplicates: false,
        correspondentMappings: correspondentMappings,
        folderTagRules: folderTagRules,
        filenameTagRules: filenameTagRules,
        filenameCorrespondentRules: filenameCorrespondentRules,
        documentTypeRules: documentTypeRules,
        postUploadAction: postUploadAction,
        archiveFolderPath: archiveFolderPath,
        extraHeaders: [:]
    )
}

func makeTestRuntimeConfig(
    uploadConfig: UploadConfig = makeTestUploadConfig(),
    watchPaths: [String] = [],
    debounceInterval: Double = 0,
    maxRetries: Int = 3,
    maxFileSizeBytes: Int64 = 0,
    showUploadProgress: Bool = true,
    maxConcurrentUploads: Int = 1,
    enableHashDedup: Bool = false,
    enableServerSideDedup: Bool = false,
    correspondentMappings: [String: String] = [:],
    networkShouldPause: Bool = false,
    notificationsEnabled: Bool = false,
    pauseOnLowPowerMode: Bool = false,
    pauseOnBattery: Bool = false,
    isLowPowerMode: Bool = false,
    isOnBattery: Bool = false,
    exclusionRules: ExclusionRules = ExclusionRules()
) -> SyncRuntimeConfig {
    SyncRuntimeConfig(
        debounceInterval: debounceInterval,
        maxRetries: maxRetries,
        maxFileSizeBytes: maxFileSizeBytes,
        showUploadProgress: showUploadProgress,
        uploadConfig: uploadConfig,
        watchPaths: watchPaths,
        exclusionRules: exclusionRules,
        networkShouldPause: networkShouldPause,
        maxConcurrentUploads: maxConcurrentUploads,
        enableHashDedup: enableHashDedup,
        enableServerSideDedup: enableServerSideDedup,
        correspondentMappings: correspondentMappings,
        notificationsEnabled: notificationsEnabled,
        notificationMode: "both",
        pauseOnLowPowerMode: pauseOnLowPowerMode,
        pauseOnBattery: pauseOnBattery,
        isLowPowerMode: isLowPowerMode,
        isOnBattery: isOnBattery
    )
}

/// A queue row in the state `claimNextPendingBatch` would hand back.
func makePendingQueueItem(
    id: Int64 = 1,
    path: String,
    fileSize: Int64 = 4,
    retries: Int = 0,
    fileHash: String? = nil,
    taskID: String? = nil
) -> QueueItem {
    let now = Date().timeIntervalSince1970
    return QueueItem(
        id: id,
        filePath: path,
        status: .pending,
        retries: retries,
        lastError: nil,
        nextRetryAt: nil,
        createdAt: now,
        updatedAt: now,
        fileSize: fileSize,
        skippedReason: nil,
        fileHash: fileHash,
        taskID: taskID
    )
}

/// A temporary file that removes itself when the returned closure runs.
func makeTempPDF(prefix: String, contents: String = "test") throws -> (url: URL, cleanup: () -> Void) {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString).pdf")
    try Data(contents.utf8).write(to: url)
    return (url, { try? FileManager.default.removeItem(at: url) })
}
