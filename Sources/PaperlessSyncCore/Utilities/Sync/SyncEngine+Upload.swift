// SPDX-License-Identifier: GPL-3.0-only
//
//  SyncEngine+Upload.swift
//  Per-item processing and the upload attempt: size check, routing, upload, mid-upload change
//  detection and completion. Dedup and the confirmation parking live in sibling extensions.
//  These are extensions on the same actor, so isolation is unchanged.

import CryptoKit
import Foundation
import PaperlessSyncShared

extension SyncEngine {
    // MARK: - Single Item Processing

    enum SyncItemResult: Sendable {
        case success
        case failed(String)
        /// A 401/403 on this item: counted as a failure for display but never toward the global breaker.
        case authFailed
        case skipped(String)
        /// The server took the bytes and the row is parked for confirmation: a skip for display, a success for the breaker.
        case accepted(String)
    }

    // swiftlint:disable:next function_parameter_count
    func processItem(
        _ item: QueueItem,
        maxFileSizeBytes: Int64,
        maxRetries: Int,
        showProgress: Bool,
        uploadCfg: UploadConfig,
        watchPaths: [String],
        exclusions: ExclusionEvaluator,
        enableHashDedup: Bool,
        enableServerSideDedup: Bool,
        correspondentMappings: [String: String],
        notificationsEnabled: Bool,
        notifMode: NotificationMode
    ) async -> SyncItemResult {
        let filename = URL(fileURLWithPath: item.filePath).lastPathComponent
        let notify = NotificationTarget(filename: filename, mode: notifMode, enabled: notificationsEnabled)
        activeUploads.insert(item.id)
        defer {
            activeUploads.remove(item.id)
            inFlightUploadHashesByItemID.removeValue(forKey: item.id)
        }

        do {
            if Task.isCancelled { throw CancellationError() }
            if let held = await deferIfServerOutageHold(item) { return held }
            // Item is already marked 'processing' by claimNextPendingBatch; no redundant update needed.

            guard FileManager.default.fileExists(atPath: item.filePath) else {
                return try await handleMissingFile(
                    item, notify: notify, uploadCfg: uploadCfg, watchPaths: watchPaths, enableHashDedup: enableHashDedup
                )
            }

            if let skipped = try skipIfIneligible(
                item, watchPaths: watchPaths, maxFileSizeBytes: maxFileSizeBytes, exclusions: exclusions
            ) {
                return skipped
            }

            if let deferred = try freshnessGuardDeferral(for: item) {
                return deferred
            }

            if enableHashDedup {
                if let dedupResult = try await checkDeduplicate(
                    item: item, notify: notify,
                    uploadCfg: uploadCfg,
                    enableServerSideDedup: enableServerSideDedup
                ) { return dedupResult }
            }

            if Task.isCancelled { throw CancellationError() }
            return try await performUpload(
                item: item, notify: notify,
                uploadCfg: uploadCfg, watchPaths: watchPaths,
                exclusions: exclusions,
                maxFileSizeBytes: maxFileSizeBytes,
                correspondentMappings: correspondentMappings,
                enableHashDedup: enableHashDedup,
                showProgress: showProgress
            )

        } catch where Self.isCancellationError(error) {
            Logger.info("Task cancelled for \(Logger.maskPath(item.filePath)), resetting status to pending.", log: .sync)
            setStatusLoggingFailure(id: item.id, status: .pending, error: "Cancelled")
            await progressReporter.setUploadProgress(nil)
            return .skipped("Cancelled")
        } catch {
            return await handleUploadError(
                error, item: item, notify: notify, maxRetries: maxRetries, uploadCfg: uploadCfg)
        }
    }

    /// True for a row that holds a consume task or has already POSTed: it is settled by the resume paths before any skip rule.
    private func isSettledRow(_ item: QueueItem) -> Bool {
        item.taskID?.isEmpty == false || item.uploadAttempted
    }

    /// Skips a symlink, or a row an exclusion rule or the size limit rules out; `skipIfIneligibleAfterResume` judges
    /// a settled row against the rules later.
    private func skipIfIneligible(
        _ item: QueueItem, watchPaths: [String], maxFileSizeBytes: Int64, exclusions: ExclusionEvaluator
    ) throws -> SyncItemResult? {
        if let skipped = try skipSymlink(item, watchPaths: watchPaths) { return skipped }
        guard !isSettledRow(item) else { return nil }
        return try skipByRule(item, maxFileSizeBytes: maxFileSizeBytes, exclusions: exclusions)
    }

    /// For a settled row whose resume paths found nothing to settle (its task, if any, is dead): skips it when excluded or oversized.
    private func skipIfIneligibleAfterResume(
        _ item: QueueItem, maxFileSizeBytes: Int64, exclusions: ExclusionEvaluator
    ) throws -> SyncItemResult? {
        guard isSettledRow(item) else { return nil }
        if let skipped = try skipExcluded(item, exclusions: exclusions) { return skipped }
        return try skipOversized(item, maxFileSizeBytes: maxFileSizeBytes)
    }

    private func skipByRule(
        _ item: QueueItem, maxFileSizeBytes: Int64, exclusions: ExclusionEvaluator
    ) throws -> SyncItemResult? {
        if let skipped = try skipExcluded(item, exclusions: exclusions) { return skipped }
        return try skipOversized(item, maxFileSizeBytes: maxFileSizeBytes)
    }

    private func skipExcluded(_ item: QueueItem, exclusions: ExclusionEvaluator) throws -> SyncItemResult? {
        guard let rule = exclusions.reason(forLocalFile: item.filePath) else { return nil }
        let reason = ExclusionReason.skippedPrefix + rule.displayText
        Logger.info("Skipping excluded file: \(Logger.maskPath(item.filePath))", log: .sync)
        try syncRepo.setSkipped(id: item.id, reason: reason)
        return .skipped(reason)
    }

    private func skipOversized(_ item: QueueItem, maxFileSizeBytes: Int64) throws -> SyncItemResult? {
        if maxFileSizeBytes > 0 && item.fileSize > maxFileSizeBytes {
            let reason = "File size \(item.fileSize / 1_048_576)MB exceeds \(maxFileSizeBytes / 1_048_576)MB limit"
            Logger.info("Skipping oversized file: \(Logger.maskPath(item.filePath))", log: .sync)
            try syncRepo.setSkipped(id: item.id, reason: reason)
            return .skipped(reason)
        }
        return nil
    }

    /// The folder may have been removed during hashing or a server lookup, after the batch was checked.
    private func skipIfFolderRemoved(_ item: QueueItem) async -> SyncItemResult? {
        guard !isSettledRow(item) else { return nil }
        let removed = await removedFoldersNow()
        return await cancelRemoved([item], in: removed, debounce: 0).isEmpty ? nil : .skipped("Watch folder removed")
    }

    /// Scans and file events never queue a symlink, so one met here replaced the file or a folder after it was queued.
    private func skipSymlink(_ item: QueueItem, watchPaths: [String]) throws -> SyncItemResult? {
        guard Self.reachesThroughSymlink(item.filePath, watchPaths: watchPaths) else { return nil }
        let reason = QueueRepository.symlinkSkipReason
        Logger.info("Skipping symbolic link: \(Logger.maskPath(item.filePath))", log: .sync)
        try syncRepo.setSkipped(id: item.id, reason: reason)
        return .skipped(reason)
    }

    /// True when the file, or a folder between it and its watch root, is a symlink. The root itself may be one.
    private static func reachesThroughSymlink(_ path: String, watchPaths: [String]) -> Bool {
        let root = (watchPaths + FileMonitor.canonicalRoots(watchPaths))
            .map { URL(fileURLWithPath: $0).path }
            .filter { path.hasPrefix($0 + "/") }
            .max { $0.count < $1.count }
        var current = path
        repeat {
            if FileMonitor.pathIsSymbolicLink(current) { return true }
            current = (current as NSString).deletingLastPathComponent
        } while root.map { current.count > $0.count } ?? false
        return false
    }

    /// While an outage hold is active, returns the row to `pending` until the hold ends without touching the network or a retry.
    private func deferIfServerOutageHold(_ item: QueueItem) async -> SyncItemResult? {
        guard let until = await circuitBreaker.outageHold() else { return nil }
        requeueForServerOutage(item, until: until)
        return .skipped(ServerOutage.lastError)
    }

    /// Re-queues a row at `until` with the outage message; the retry count and terminal flag are untouched.
    func requeueForServerOutage(_ item: QueueItem, until: Date) {
        do {
            try syncRepo.setStatus(
                id: item.id, status: .pending, error: ServerOutage.lastError,
                nextRetry: until.timeIntervalSince1970, incrementRetry: false
            )
        } catch {
            Logger.error("Failed to re-queue after server outage: \(error.localizedDescription)", log: .database)
        }
    }

    /// True when a missing file was deleted: its watch root still exists, so vanished subfolders count as gone.
    /// With no watch root covering the path (or none on disk) it falls back to the parent-folder check.
    func missingFileIsDeleted(_ item: QueueItem, watchPaths: [String]) -> Bool {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: item.filePath) else { return false }
        let roots = watchPaths + FileMonitor.canonicalRoots(watchPaths)
        let covering = roots.map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
            .filter { item.filePath.hasPrefix($0 == "/" ? "/" : $0 + "/") }
        guard !covering.isEmpty else { return confirmedFileIsGone(item) }
        return covering.contains { root in
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: root, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    /// A claimed row whose file is missing: a missing watch folder (unmounted volume) keeps the row,
    /// a stored task or checksum is resolved first so a confirmed upload keeps its dedup proof,
    /// and anything else is removed quietly because there is nothing left to retry.
    private func handleMissingFile(
        _ item: QueueItem,
        notify: NotificationTarget,
        uploadCfg: UploadConfig,
        watchPaths: [String],
        enableHashDedup: Bool
    ) async throws -> SyncItemResult {
        guard missingFileIsDeleted(item, watchPaths: watchPaths) else {
            Logger.info("File and its watch folder are missing; keeping the row: \(Logger.maskPath(item.filePath))", log: .sync)
            try syncRepo.deferWithoutRetry(
                id: item.id, until: Date().addingTimeInterval(60), freshFileSize: item.fileSize,
                freshFileMtime: item.fileMtime, clearFileIdentity: false
            )
            return .skipped("Folder unavailable")
        }
        if let resumed = try await resumeStoredTaskIfAny(
            item: item, notify: notify, uploadCfg: uploadCfg, watchPaths: watchPaths
        ) {
            return resumed
        }
        do {
            if let resumed = try await resumeByChecksumIfAny(
                item: item, notify: notify, uploadCfg: uploadCfg, watchPaths: watchPaths,
                enableHashDedup: enableHashDedup, rethrowLookupFailure: true
            ) {
                return resumed
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let netError as NetworkError where netError.isAuthRejection {
            return await handleAuthFailure(netError, item: item, notify: notify)
        } catch {
            // The server could not be asked, so the row and its hash stay until it can.
            Logger.info("Checksum lookup for a missing file failed; keeping the row: \(error)", log: .sync)
            try syncRepo.deferWithoutRetry(
                id: item.id, until: Date().addingTimeInterval(60), freshFileSize: item.fileSize,
                freshFileMtime: item.fileMtime, clearFileIdentity: false
            )
            return .skipped("Server unavailable")
        }
        // Nothing to retry: a `.failed` row for a vanished file would be re-claimed and re-notified every cycle.
        Logger.info("File missing, removing from queue: \(Logger.maskPath(item.filePath))", log: .sync)
        try? syncRepo.deleteItem(id: item.id)
        return .skipped("File not found")
    }

    /// Detects a write that landed while the bytes were in flight, and re-queues the row so the
    /// new content is uploaded instead of the version the server just took. Returns nil when the
    /// file is unchanged and the upload may be recorded.
    ///
    /// Runs before any post-upload action, so a mid-upload edit can never cause the original to be
    /// moved or trashed on the strength of a stale copy.
    private func requeueIfFileChangedDuringUpload(
        item: QueueItem,
        preSize: Int64?,
        preMtime: TimeInterval?
    ) async throws -> SyncItemResult? {
        let postAttrs = try? FileManager.default.attributesOfItem(atPath: item.filePath)
        let postSize = postAttrs?[.size] as? Int64
        let postMtime = (postAttrs?[.modificationDate] as? Date)?.timeIntervalSince1970

        let change: String?
        if let pre = preSize, let post = postSize, pre != post {
            Logger.info(
                "File changed during upload (size \(pre)→\(post)), re-queuing: \(Logger.maskPath(item.filePath))",
                log: .sync
            )
            change = "File changed during upload"
        } else if let pre = preMtime, let post = postMtime, pre != post {
            Logger.info("File mtime changed during upload, re-queuing: \(Logger.maskPath(item.filePath))", log: .sync)
            change = "File modified during upload"
        } else {
            change = nil
        }

        guard let reason = change else { return nil }
        // Re-judge the row against the content now on disk: fresh size/mtime, no stale hash or task id.
        try syncRepo.deferWithoutRetry(
            id: item.id, until: Date(), freshFileSize: postSize ?? preSize ?? item.fileSize,
            freshFileMtime: postMtime, clearFileIdentity: true
        )
        await progressReporter.setUploadProgress(nil)
        return .skipped(reason)
    }

    /// Resolves the tags, correspondent, and document type for this file from the folder and
    /// filename rules, and logs what it decided.
    private func decideRouting(
        item: QueueItem,
        uploadCfg: UploadConfig,
        watchPaths: [String],
        exclusions: ExclusionEvaluator,
        correspondentMappings: [String: String]
    ) -> SyncRoutingDecision {
        let routing = SyncRouting.decide(
            filePath: item.filePath,
            watchPaths: watchPaths,
            exclusions: exclusions,
            applyFolderTags: uploadCfg.applyFolderTags,
            rootCorrespondentMappings: correspondentMappings,
            folderTagRules: uploadCfg.folderTagRules,
            filenameTagRules: uploadCfg.filenameTagRules,
            filenameCorrespondentRules: uploadCfg.filenameCorrespondentRules,
            documentTypeRules: uploadCfg.documentTypeRules
        )
        Logger.debug(
            "Routing \(Logger.maskPath(item.filePath)): tags=\(routing.tags) "
                + "correspondent=\(routing.correspondent ?? "none") docType=\(routing.documentType ?? "none")",
            log: .sync
        )
        return routing
    }

    /// Settles a row from a stored task or checksum before any bytes are sent.
    private func settleBeforeUpload(
        item: QueueItem, notify: NotificationTarget, uploadCfg: UploadConfig, watchPaths: [String], enableHashDedup: Bool
    ) async throws -> SyncItemResult? {
        // Resume a stored task regardless of the configured action: a `keep` upload can now park on
        // a task id too (see below), and a retry of that row must re-poll before ever re-uploading.
        if let resumed = try await resumeStoredTaskIfAny(
            item: item, notify: notify, uploadCfg: uploadCfg, watchPaths: watchPaths
        ) {
            return resumed
        }

        // A hash-only park (no task id) has no task to re-poll, but it may still have a checksum
        // the server already accepted — check that once before sending the bytes again.
        if let resumed = try await resumeByChecksumIfAny(
            item: item, notify: notify, uploadCfg: uploadCfg, watchPaths: watchPaths,
            enableHashDedup: enableHashDedup
        ) {
            return resumed
        }

        return nil
    }

    // swiftlint:disable:next function_parameter_count
    func performUpload(
        item: QueueItem,
        notify: NotificationTarget,
        uploadCfg: UploadConfig,
        watchPaths: [String],
        exclusions: ExclusionEvaluator,
        maxFileSizeBytes: Int64,
        correspondentMappings: [String: String],
        enableHashDedup: Bool,
        showProgress: Bool
    ) async throws -> SyncItemResult {
        Logger.info("Syncing file: \(Logger.maskPath(item.filePath))", log: .sync)

        let needsConfirmation = UploadConfirmationPolicy
            .requiresConfirmation(postUploadAction: uploadCfg.postUploadAction)
        if let settled = try await settleBeforeUpload(
            item: item, notify: notify, uploadCfg: uploadCfg, watchPaths: watchPaths, enableHashDedup: enableHashDedup
        ) {
            return settled
        }
        if let skipped = try skipIfIneligibleAfterResume(item, maxFileSizeBytes: maxFileSizeBytes, exclusions: exclusions) {
            return skipped
        }

        if let removed = await skipIfFolderRemoved(item) { return removed }

        let routing = decideRouting(
            item: item, uploadCfg: uploadCfg,
            watchPaths: watchPaths, exclusions: exclusions,
            correspondentMappings: correspondentMappings
        )

        if let drifted = try deferIfIdentityDrifted(item) { return drifted }
        // Checked again here: hashing and server lookups leave time for the file to be swapped.
        if let skipped = try skipSymlink(item, watchPaths: watchPaths) { return skipped }

        // Capture pre-upload stat so a mid-upload write is detectable.
        let preUploadAttrs = try? FileManager.default.attributesOfItem(atPath: item.filePath)
        let preSize = preUploadAttrs?[.size] as? Int64
        let preMtime = (preUploadAttrs?[.modificationDate] as? Date)?.timeIntervalSince1970

        let startIdentity = Self.fileIdentity(atPath: item.filePath)
        try syncRepo.markUploadAttempted(
            id: item.id, device: startIdentity?.deviceToken,
            inode: startIdentity.map { Int64(truncatingIfNeeded: $0.fileID) })
        let receipt = try await uploadReportingProgress(
            item: item, routing: routing, uploadCfg: uploadCfg, showProgress: showProgress
        )

        if let changed = try await requeueIfFileChangedDuringUpload(
            item: item, preSize: preSize, preMtime: preMtime
        ) {
            return changed
        }

        // The server already held this content, so this upload produced no document. Leave the
        // original alone and record it the same way the local dedup path does.
        if case .duplicate = receipt.confirmation {
            Logger.info("Server reported \(Logger.fileLabel(notify.filename)) as a duplicate", log: .sync)
            await progressReporter.setUploadProgress(nil)
            return try markAsDuplicate(
                item: item,
                hash: item.fileHash,
                reason: "Duplicate (rejected by the server during processing)",
                notify: notify
            )
        }

        await circuitBreaker.recordAuthSuccess()
        await circuitBreaker.recordServerReachable()
        await progressReporter.setAuthPauseActive(false)

        // A 2xx from `post_document` only means the bytes were queued. Where the post-upload action
        // would move or trash the user's original, act on the consume task's verdict instead —
        // but wait for that verdict on a later cycle, not here: the server's consume pipeline
        // includes OCR, and blocking on it would hold one of the few upload slots for minutes.
        //
        // A `keep` upload does not need that wait to protect the original file, but it still needs
        // it to protect local dedup: recording `done` on a bare 2xx seeds the row's hash into local
        // dedup immediately, and if the consume task later fails, every future copy of that content
        // is then silently skipped as a duplicate forever. So whenever the server did return a task
        // id, park and settle it the same way — only a `keep` upload with no task id at all (no
        // `/api/tasks/` support, etc.) has nothing to poll and is recorded done immediately below.
        let hasTaskID = receipt.taskID?.isEmpty == false
        if case .unverified(let reason) = receipt.confirmation, needsConfirmation || hasTaskID {
            return try await parkForConfirmation(item: item, receipt: receipt, reason: reason)
        }

        var confirmedDocumentID: Int?
        if case .confirmed(let documentID) = receipt.confirmation { confirmedDocumentID = documentID }
        return try await recordCompletedUpload(
            item: item, notify: notify, uploadCfg: uploadCfg,
            watchPaths: watchPaths, documentID: confirmedDocumentID
        )
    }

    /// Closes out a row whose document the server is known to hold: marks the row done, then
    /// runs the post-upload action; the hash behind local dedup was persisted by `checkDeduplicate`.
    func recordCompletedUpload(
        item: QueueItem,
        notify: NotificationTarget,
        uploadCfg: UploadConfig,
        watchPaths: [String],
        documentID: Int? = nil
    ) async throws -> SyncItemResult {
        // A file deleted or moved during the upload leaves nothing to act on; the server holds the document.
        try closeOutAsDone(
            item: item, notify: notify, context: PostUploadContext(uploadCfg: uploadCfg, watchPaths: watchPaths),
            documentID: documentID, mode: .directUpload
        )
        await progressReporter.setUploadProgress(nil)
        return .success
    }

    /// Re-queues the row, or fails it for good once retries are spent; true only when it wrote the terminal failure.
    func requeueAfterConfirmationFailure(
        item: QueueItem, maxRetries: Int, reason: String, incrementRetry: Bool
    ) -> Bool {
        // An edited file is judged fresh instead of spending a retry on the old content's verdict.
        if requeueIfEditedSinceUpload(item: item) { return false }
        do {
            if incrementRetry, RetryPolicy(maxRetries: maxRetries).isTerminal(retries: item.retries) {
                try syncRepo.setTerminalFailure(id: item.id, error: "Max retries exceeded: \(reason)")
                return true
            } else {
                let backoff = CycleScheduler.calculateBackoff(retries: item.retries)
                try syncRepo.setStatus(
                    id: item.id, status: .pending, error: reason,
                    nextRetry: Date().timeIntervalSince1970 + backoff, incrementRetry: incrementRetry
                )
            }
        } catch {
            Logger.error("Failed to re-queue unconfirmed upload: \(error.localizedDescription)", log: .database)
        }
        return false
    }

    /// A status write with no retry bookkeeping; a database error is logged, never swallowed.
    func setStatusLoggingFailure(id: Int64, status: QueueStatus, error: String) {
        do {
            try syncRepo.setStatus(id: id, status: status, error: error, nextRetry: nil, incrementRetry: false)
        } catch {
            Logger.error("Failed to record \(status.rawValue) status: \(error.localizedDescription)", log: .database)
        }
    }
}
