// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
import UserNotifications

@testable import PaperlessSyncCore

/// Wording, masking and presentation rules for the notification, menu, preview, log and History UI.
struct UIPolishTests {
    @Test func notificationBannersShowWhileTheAppIsFrontmost() {
        #expect(NotificationPresenter.presentationOptions == [.banner])
    }

    @Test func menuProgressTitleStaysShortForLongFilenames() {
        let title = StatusMenuManager.progressTitle(filename: String(repeating: "a", count: 300) + ".pdf", fraction: 0.42)
        #expect(title.count <= 60)
        #expect(title.hasSuffix("(42%)"))
        #expect(StatusMenuManager.progressTitle(filename: "short.pdf", fraction: 1) == "↑ short.pdf (100%)")
    }

    @Test func logCopyMasksDirectoriesAndCredentials() {
        let text = LogsView.copyText(for: [
            "ITEM_START path /Users/Test_User/Private Folder/report.pdf",
            "Authorization: Bearer abcdef123456"
        ])
        #expect(!text.contains("someone"))
        #expect(!text.contains("Private Folder"))
        #expect(text.contains("report.pdf"))
        #expect(!text.contains("abcdef123456"))
    }

    @Test func secondaryServerDisplayHidesEmbeddedCredentials() {
        let shown = DiagnosticsExporter.redactedURL("https://u:p@host.example/")
        #expect(!shown.contains("p@"))
        #expect(shown.contains("host.example"))
    }

    @Test func clearHashesConfirmationStatesWhatIsDeleted() {
        let message = HistoryView.confirmMessage(for: .hashes, selectedCount: 0)
        #expect(message.contains("permanently deletes"))
        #expect(message.contains("Stats"))
        #expect(message.contains("cannot be undone"))
    }

    @Test func clearActionsDescribeHidingCancellingAndDeleting() {
        let all = HistoryView.confirmMessage(for: .all, selectedCount: 0)
        #expect(all.contains("hidden"))
        #expect(all.contains("deleted"))
        let pending = HistoryView.confirmMessage(for: .pending, selectedCount: 0)
        #expect(pending.contains("Cancel"))
        #expect(!pending.contains("Delete"))
        #expect(HistoryView.confirmMessage(for: .selected, selectedCount: 3) == "Delete 3 selected items?")
    }

    @Test func previewOfAFinishedItemIsNotJudgedAgainstItsOwnHash() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ui-polish-\(UUID().uuidString).pdf")
        try Data("finished".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let hash = try ChecksumUtility.computeSHA256(path: file.path)
        let repo = MockQueueRepository()
        repo.existingHashes.insert(hash)

        func item(_ status: QueueStatus, excluded: Bool = false) -> QueueItem {
            QueueItem(
                id: 1, filePath: file.path, status: status, retries: 0, lastError: nil, nextRetryAt: nil,
                createdAt: 0, updatedAt: 0, fileSize: 8, skippedReason: nil, fileHash: hash, isExcluded: excluded)
        }
        let done = try await UploadPreviewBuilder.build(for: item(.done), runtimeConfig: Self.config(), syncRepo: repo)
        #expect(done.outcome == .ready)
        let pending = try await UploadPreviewBuilder.build(for: item(.pending), runtimeConfig: Self.config(), syncRepo: repo)
        #expect(pending.outcome == .likelySkip)
        let excluded = try await UploadPreviewBuilder.build(
            for: item(.skipped, excluded: true), runtimeConfig: Self.config(), syncRepo: repo)
        #expect(excluded.outcome == .likelySkip)
        #expect(excluded.outcomeReason == "You excluded this file from uploads in History.")
    }

    private static func config() -> SyncRuntimeConfig {
        SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: 3, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: UploadConfig(
                paperlessURL: "https://example.com", apiToken: "token", username: "", password: "",
                applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:], folderTagRules: [:],
                filenameTagRules: [:], filenameCorrespondentRules: [:], documentTypeRules: [:],
                postUploadAction: PostUploadAction.keep.rawValue, archiveFolderPath: "", extraHeaders: [:]),
            watchPaths: [], exclusionRules: ExclusionRules(), networkShouldPause: false,
            maxConcurrentUploads: 1, enableHashDedup: true, enableServerSideDedup: false,
            correspondentMappings: [:], notificationsEnabled: false, notificationMode: "both",
            pauseOnLowPowerMode: false, pauseOnBattery: false, isLowPowerMode: false, isOnBattery: false)
    }
}
