// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct UploadPreview: Sendable, Equatable {
    enum Outcome: String, Sendable, Equatable {
        case ready
        case likelySkip
    }

    let filename: String
    let status: String
    let targetServer: String
    let tags: [String]
    let correspondent: String?
    let documentType: String?
    let postUploadAction: String
    let archiveFolderPath: String?
    let localDedupEnabled: Bool
    let serverDedupEnabled: Bool
    let computedHash: String?
    let outcome: Outcome
    let outcomeReason: String?
}

enum UploadPreviewBuilder {
    static func build(
        for item: QueueItem,
        runtimeConfig: SyncRuntimeConfig,
        syncRepo: any SyncRepositoryProtocol
    ) async throws -> UploadPreview {
        let fileURL = URL(fileURLWithPath: item.filePath)
        let filename = fileURL.lastPathComponent
        let routing = SyncRouting.decide(
            filePath: item.filePath,
            watchPaths: runtimeConfig.watchPaths,
            exclusions: ExclusionEvaluator(rules: runtimeConfig.exclusionRules, watchRoots: runtimeConfig.watchPaths),
            applyFolderTags: runtimeConfig.uploadConfig.applyFolderTags,
            rootCorrespondentMappings: runtimeConfig.correspondentMappings,
            folderTagRules: runtimeConfig.uploadConfig.folderTagRules,
            filenameTagRules: runtimeConfig.uploadConfig.filenameTagRules,
            filenameCorrespondentRules: runtimeConfig.uploadConfig.filenameCorrespondentRules,
            documentTypeRules: runtimeConfig.uploadConfig.documentTypeRules
        )

        var computedHash = item.fileHash
        var outcome = UploadPreview.Outcome.ready
        var outcomeReason: String?

        if item.isExcluded {
            outcome = .likelySkip
            outcomeReason = "You excluded this file from uploads in History."
        } else if !FileManager.default.fileExists(atPath: item.filePath) {
            outcome = .likelySkip
            outcomeReason = "File is missing and would fail immediately."
        } else if let reason = ExclusionEvaluator(
            rules: runtimeConfig.exclusionRules, watchRoots: runtimeConfig.watchPaths
        ).reason(forLocalFile: item.filePath) {
            outcome = .likelySkip
            outcomeReason = "\(ExclusionReason.skippedPrefix)\(reason.displayText)."
        } else if runtimeConfig.maxFileSizeBytes > 0 && item.fileSize > runtimeConfig.maxFileSizeBytes {
            outcome = .likelySkip
            outcomeReason = "File exceeds the configured upload size limit."
        } else if runtimeConfig.enableHashDedup {
            if computedHash == nil {
                computedHash = try ChecksumUtility.computeSHA256(path: item.filePath)
            }

            // A finished row's own hash always matches itself, so only other statuses are judged.
            if item.status != .done, let computedHash, try syncRepo.fileHashExists(computedHash) {
                outcome = .likelySkip
                outcomeReason = "A matching local hash already exists, so this upload would likely be skipped."
            }
        }

        if outcomeReason == nil && runtimeConfig.enableServerSideDedup {
            outcomeReason = "Server-side deduplication is enabled and will be checked at upload time."
        }

        return UploadPreview(
            filename: filename,
            status: item.status.rawValue,
            targetServer: runtimeConfig.uploadConfig.paperlessURL,
            tags: routing.tags,
            correspondent: routing.correspondent,
            documentType: routing.documentType,
            postUploadAction: runtimeConfig.uploadConfig.postUploadAction,
            archiveFolderPath: runtimeConfig.uploadConfig.archiveFolderPath.isEmpty ? nil : runtimeConfig.uploadConfig.archiveFolderPath,
            localDedupEnabled: runtimeConfig.enableHashDedup,
            serverDedupEnabled: runtimeConfig.enableServerSideDedup,
            computedHash: computedHash,
            outcome: outcome,
            outcomeReason: outcomeReason
        )
    }
}
