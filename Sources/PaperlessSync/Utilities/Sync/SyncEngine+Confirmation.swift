// SPDX-License-Identifier: GPL-3.0-only
//
//  SyncEngine+Confirmation.swift
//  Settling uploads the server accepted but has not finished consuming, plus the
//  post-upload action and the error/retry policy those paths share.
//  Split out of SyncEngine.swift: the actor's body had grown past the point where the
//  upload path and the deferred-confirmation path could be read independently.
//  These are extensions on the same actor, so isolation is unchanged.

import CryptoKit
import Foundation

extension SyncEngine {
    // MARK: - Deferred confirmation

    /// Polls every row parked in `awaiting_confirmation` once and settles the ones that have an
    /// answer. Runs outside the upload task group, so a slow consume task costs no upload slot.
    func processAwaitingConfirmations(
        syncCfg: SyncRuntimeConfig,
        notifMode: NotificationMode
    ) async -> BatchResult {
        let pending: [QueueItem]
        do {
            pending = try syncRepo.fetchAwaitingConfirmation(limit: Self.confirmationBatchLimit)
        } catch {
            Logger.error("Could not read awaiting-confirmation rows: \(error.localizedDescription)", log: .sync)
            return .empty
        }
        guard !pending.isEmpty else { return .empty }

        var result = BatchResult.empty
        for item in pending {
            if Task.isCancelled { break }
            guard !activeUploads.contains(item.id) else { continue }
            result = result.adding(
                await settleConfirmation(item: item, syncCfg: syncCfg, notifMode: notifMode)
            )
        }
        return result
    }

    func settleConfirmation(
        item: QueueItem,
        syncCfg: SyncRuntimeConfig,
        notifMode: NotificationMode
    ) async -> BatchResult {
        let notify = NotificationTarget(
            filename: URL(fileURLWithPath: item.filePath).lastPathComponent,
            mode: notifMode,
            enabled: syncCfg.notificationsEnabled
        )
        guard let taskID = item.taskID, !taskID.isEmpty else {
            return await settleByChecksum(item: item, notify: notify, syncCfg: syncCfg)
        }

        let state: PaperlessTaskState
        do {
            state = try await client.taskState(taskID: taskID, uploadConfig: syncCfg.uploadConfig)
        } catch {
            // A cancelled poll tells us nothing: leave the row alone.
            if Self.isCancellationError(error) { return .empty }
            if let netError = error as? NetworkError, netError.isAuthRejection {
                // A dead token says nothing about the upload: no retry spent.
                await recordAuthRejection(netError, notify: notify)
                return expireConfirmationIfStale(
                    item: item, syncCfg: syncCfg,
                    reason: "authentication failed while polling", incrementRetry: false, notify: notify
                )
            }
            Logger.info(
                "Confirmation poll for \(Logger.maskPath(item.filePath)) told us nothing: \(error.localizedDescription)",
                log: .sync
            )
            // A failed poll says nothing about the upload, so it never costs a retry.
            return expireConfirmationIfStale(
                item: item, syncCfg: syncCfg,
                reason: "could not poll: \(error.localizedDescription)", incrementRetry: false, notify: notify
            )
        }

        switch state {
        case .success(let documentID):
            return settleConfirmedSuccess(item: item, notify: notify, syncCfg: syncCfg, documentID: documentID)
        case .failure(let message):
            return settleConfirmedFailure(item: item, notify: notify, syncCfg: syncCfg, message: message)
        case .incomplete:
            // Still running is expected, not a failure, so it never costs a retry however slow the queue.
            return expireConfirmationIfStale(
                item: item, syncCfg: syncCfg,
                reason: "the server had not finished processing it", incrementRetry: false, notify: notify
            )
        case .unknown:
            // The server answered but does not recognise the task: a genuine signal, so it counts
            // against `maxRetries` once past the timeout, like an explicit `.failure`.
            return expireConfirmationIfStale(
                item: item, syncCfg: syncCfg,
                reason: "the server no longer recognises this task", incrementRetry: true, notify: notify
            )
        }
    }

    /// Settles a row parked with no consume-task id (a very old server, or a proxy that rewrote
    /// the response body) by asking whether the server holds a document with its checksum instead.
    ///
    /// Found is treated exactly like a `.success` task verdict. Not found is treated like a task
    /// still running: expected, not a failure, so it never costs a retry. A lookup error tells us
    /// nothing either way, same as a poll error.
    /// Only a row with neither a task id nor a hash falls back to the original "nothing to confirm,
    /// send it back to pending" behaviour.
    private func settleByChecksum(
        item: QueueItem, notify: NotificationTarget, syncCfg: SyncRuntimeConfig
    ) async -> BatchResult {
        guard let hash = item.fileHash, !hash.isEmpty else {
            do {
                try syncRepo.setStatus(
                    id: item.id, status: .pending, error: "No consume task or checksum to confirm",
                    nextRetry: nil, incrementRetry: false
                )
            } catch {
                Logger.error("Failed to re-queue unconfirmable upload: \(error.localizedDescription)", log: .database)
                return BatchResult(success: 0, failed: 1, skipped: 0)
            }
            return BatchResult(success: 0, failed: 0, skipped: 1)
        }
        guard let baseURL = URL(string: syncCfg.uploadConfig.paperlessURL) else {
            return expireConfirmationIfStale(
                item: item, syncCfg: syncCfg, reason: "invalid Paperless URL", incrementRetry: false, notify: notify
            )
        }
        do {
            try validateURLScheme(baseURL)
        } catch {
            return expireConfirmationIfStale(
                item: item, syncCfg: syncCfg, reason: "invalid Paperless URL: \(error.localizedDescription)",
                incrementRetry: false, notify: notify
            )
        }

        let found: (exists: Bool, documentID: Int?)
        do {
            found = try await client.findDocumentByHash(
                hash: hash, baseURL: baseURL,
                credentials: syncCfg.uploadConfig.credentials,
                extraHeaders: syncCfg.uploadConfig.extraHeaders
            )
        } catch {
            if Self.isCancellationError(error) { return .empty }
            if let netError = error as? NetworkError, netError.isAuthRejection {
                await recordAuthRejection(netError, notify: notify)
                return expireConfirmationIfStale(
                    item: item, syncCfg: syncCfg,
                    reason: "authentication failed while polling", incrementRetry: false, notify: notify
                )
            }
            Logger.info(
                "Checksum confirmation poll for \(Logger.maskPath(item.filePath)) told us nothing: "
                    + "\(error.localizedDescription)",
                log: .sync
            )
            return expireConfirmationIfStale(
                item: item, syncCfg: syncCfg,
                reason: "could not poll checksum: \(error.localizedDescription)", incrementRetry: false, notify: notify
            )
        }

        if found.exists {
            return settleConfirmedSuccess(
                item: item, notify: notify, syncCfg: syncCfg, documentID: found.documentID
            )
        }
        return expireConfirmationIfStale(
            item: item, syncCfg: syncCfg,
            reason: "the server does not yet show this checksum", incrementRetry: false, notify: notify
        )
    }

    private func settleConfirmedSuccess(
        item: QueueItem, notify: NotificationTarget, syncCfg: SyncRuntimeConfig, documentID: Int?
    ) -> BatchResult {
        do {
            let outcome = try finalizeConfirmedUpload(
                item: item, notify: notify, syncCfg: syncCfg, documentID: documentID
            )
            switch outcome {
            case .completed: return BatchResult(success: 1, failed: 0, skipped: 0)
            case .fileChangedSinceUpload: return BatchResult(success: 0, failed: 0, skipped: 1)
            case .fileUnreadable:
                // Storage is confirmed but the file cannot be inspected: stay parked, keep the task id.
                let backoff = UploadConfirmationPolicy.confirmationPollBackoff(
                    elapsedSinceParked: Date().timeIntervalSince1970 - item.updatedAt
                )
                try? syncRepo.setConfirmationPollAfter(id: item.id, date: Date().addingTimeInterval(backoff))
                return .empty
            }
        } catch {
            Logger.error("Failed to record confirmed upload: \(error.localizedDescription)", log: .database)
            return BatchResult(success: 0, failed: 1, skipped: 0)
        }
    }

    private func settleConfirmedFailure(
        item: QueueItem, notify: NotificationTarget, syncCfg: SyncRuntimeConfig, message: String
    ) -> BatchResult {
        if PaperlessTaskState.failure(message: message).isDuplicateVerdict {
            // The content is on the server, but this upload stored nothing — keep the file.
            if requeueIfEditedSinceUpload(item: item) { return BatchResult(success: 0, failed: 0, skipped: 1) }
            do {
                _ = try markAsDuplicate(
                    item: item, hash: item.fileHash,
                    reason: "Duplicate (rejected by the server during processing)",
                    notify: notify
                )
                try syncRepo.setTaskID(id: item.id, taskID: nil)
            } catch {
                // The row stays parked, so the next cycle settles it again.
                Logger.error("Failed to record duplicate verdict: \(error.localizedDescription)", log: .database)
                return BatchResult(success: 0, failed: 1, skipped: 0)
            }
            return BatchResult(success: 0, failed: 0, skipped: 1)
        }
        // The requeue or terminal write clears the task id itself, so a failed write keeps the row
        // parked with its id and the next cycle settles the same verdict again.
        // A real FAILURE verdict from a successful poll is a genuine, actionable signal, so it
        // does count against `maxRetries`; only the failure that ends the retries notifies.
        let isTerminal = requeueAfterConfirmationFailure(
            item: item, maxRetries: syncCfg.maxRetries, reason: message, incrementRetry: true
        )
        if isTerminal {
            notifier.notifyFailure(
                filename: notify.filename, error: message, mode: notify.mode, enabled: notify.enabled
            )
        }
        return BatchResult(success: 0, failed: 1, skipped: 0)
    }

    /// Leaves a still-running task alone, but does not wait on it forever: past the confirmation
    /// window the row rejoins the retry path, keeping its task id so the retry re-polls first.
    ///
    /// `incrementRetry` is true only for a genuine failure signal, never for a slow or unpollable task.
    func expireConfirmationIfStale(
        item: QueueItem, syncCfg: SyncRuntimeConfig, reason: String, incrementRetry: Bool,
        notify: NotificationTarget
    ) -> BatchResult {
        let waited = Date().timeIntervalSince1970 - item.updatedAt
        guard waited > UploadConfirmationPolicy.confirmationTimeout else {
            // Still parked: back off the next poll without touching `updated_at` (the timeout clock).
            let backoff = UploadConfirmationPolicy.confirmationPollBackoff(elapsedSinceParked: waited)
            try? syncRepo.setConfirmationPollAfter(id: item.id, date: Date().addingTimeInterval(backoff))
            return .empty
        }

        let failureReason = "Upload not confirmed (\(reason))"
        let isTerminal = requeueAfterConfirmationFailure(
            item: item, maxRetries: syncCfg.maxRetries, reason: failureReason, incrementRetry: incrementRetry
        )
        guard isTerminal else { return BatchResult(success: 0, failed: 0, skipped: 1) }
        notifier.notifyFailure(
            filename: notify.filename, error: failureReason, mode: notify.mode, enabled: notify.enabled
        )
        return BatchResult(success: 0, failed: 1, skipped: 0)
    }

    /// What happened when a confirmed upload's row was closed out.
    enum FinalizeOutcome: Sendable {
        case completed
        /// The on-disk file no longer matches what was uploaded (edited during the confirmation
        /// window); the row was re-queued instead of touched, and no post-upload action ran.
        case fileChangedSinceUpload
        /// The file cannot be stat'd, so nothing was touched and the row stays parked with its task id.
        case fileUnreadable
    }

    /// True when the file at `item.filePath` still matches the size (and, where recorded, mtime)
    /// that was stored when this row's content was last accepted for upload.
    ///
    /// A file edited during the confirmation window must never be moved or trashed on the strength
    /// of the OLD content's verdict. A missing stored mtime (older rows) compares size only.
    func fileMatchesUploadedIdentity(_ item: QueueItem) -> Bool {
        uploadedIdentityState(item) == .matches
    }

    /// True when the file is gone from a directory that still exists. A missing parent (an
    /// unmounted volume) is not a deletion, so the row keeps its normal handling.
    func confirmedFileIsGone(_ item: QueueItem) -> Bool {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: item.filePath) else { return false }
        let parent = (item.filePath as NSString).deletingLastPathComponent
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: parent, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Records a server-confirmed upload whose file was deleted or moved meanwhile: the row stays
    /// `done` (with its hash and document id) as dedup proof, and no post-upload action runs.
    func recordConfirmedWithoutFile(item: QueueItem, documentID: Int?, notify: NotificationTarget) throws {
        Logger.info("Confirmed upload's file is gone; recording done: \(Logger.maskPath(item.filePath))", log: .sync)
        try closeOutAsDone(item: item, notify: notify, context: nil, documentID: documentID, mode: .confirmedFileGone)
    }

    /// True only when this task was cancelled; a bare URLError(.cancelled) can be a pinning failure.
    static func isCancellationError(_ error: Error) -> Bool {
        error is CancellationError || Task.isCancelled
    }

    /// Re-queues a row whose file changed during the confirmation window instead of running the
    /// post-upload action against stale identity. Clears the task id so the row is re-uploaded
    /// rather than re-polled — the server never saw this newer content.
    func requeueForChangedFile(item: QueueItem) {
        Logger.warning(
            "File changed after upload; re-queuing instead of acting on stale content: "
                + "\(Logger.maskPath(item.filePath))",
            log: .sync
        )
        // Refresh the stored identity so the re-upload is not judged against stale size/mtime.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: item.filePath),
           let size = (attrs[.size] as? NSNumber)?.int64Value {
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970
            try? syncRepo.deferWithoutRetry(
                id: item.id, until: Date(), freshFileSize: size, freshFileMtime: mtime, clearFileIdentity: true
            )
            return
        }
        try? syncRepo.setTaskID(id: item.id, taskID: nil)
        setStatusLoggingFailure(id: item.id, status: .pending, error: "File changed after upload; re-queued")
    }

    /// Closes out a row now that the server has confirmed the document exists: records `done`
    /// FIRST, then runs the (possibly destructive) post-upload action, then records that action's
    /// own outcome with a second write. If the first write throws, the file is never touched.
    func finalizeConfirmedUpload(
        item: QueueItem,
        notify: NotificationTarget,
        syncCfg: SyncRuntimeConfig,
        documentID: Int? = nil
    ) throws -> FinalizeOutcome {
        if confirmedFileIsGone(item) || missingFileIsDeleted(item, watchPaths: syncCfg.watchPaths) {
            try recordConfirmedWithoutFile(item: item, documentID: documentID, notify: notify)
            return .completed
        }
        switch uploadedIdentityState(item) {
        case .changed:
            requeueForChangedFile(item: item)
            return .fileChangedSinceUpload
        case .unreadable:
            return .fileUnreadable
        case .matches:
            break
        }
        try closeOutAsDone(
            item: item, notify: notify,
            context: PostUploadContext(uploadCfg: syncCfg.uploadConfig, watchPaths: syncCfg.watchPaths),
            documentID: documentID, mode: .confirmedRow
        )
        return .completed
    }

    /// Re-poll before re-uploading. Returns nil when the stored task is genuinely gone or failed,
    /// which is the only case where sending the bytes again is the right move.
    func resumeConfirmation(
        item: QueueItem,
        notify: NotificationTarget,
        taskID: String,
        uploadCfg: UploadConfig,
        watchPaths: [String]
    ) async throws -> SyncItemResult? {
        let state: PaperlessTaskState
        do {
            state = try await client.taskState(taskID: taskID, uploadConfig: uploadCfg)
        } catch {
            // A dead token goes to the auth-failure path (no retry spent, no re-park).
            if Self.isCancellationError(error) { throw CancellationError() }
            if let netError = error as? NetworkError, netError.isAuthRejection { throw netError }
            // We could not tell whether the server has this document, so we must not send it again.
            Logger.info("Could not re-check task \(taskID): \(error.localizedDescription)", log: .sync)
            try syncRepo.setAwaitingConfirmation(id: item.id, taskID: taskID)
            return .skipped("Awaiting server confirmation")
        }

        switch state {
        case .success(let documentID):
            Logger.info("Retry found task \(taskID) already succeeded; skipping re-upload", log: .sync)
            let result = try recordRetrySuccess(
                item: item, notify: notify, documentID: documentID, uploadCfg: uploadCfg, watchPaths: watchPaths
            )
            await progressReporter.setUploadProgress(nil)
            return result
        case .failure where state.isDuplicateVerdict:
            if requeueIfEditedSinceUpload(item: item) { return .skipped("File changed after upload; re-queued") }
            try syncRepo.setTaskID(id: item.id, taskID: nil)
            return try markAsDuplicate(
                item: item, hash: item.fileHash,
                reason: "Duplicate (rejected by the server during processing)",
                notify: notify
            )
        case .incomplete:
            // Still running: park it again rather than uploading a second copy.
            try syncRepo.setAwaitingConfirmation(id: item.id, taskID: taskID)
            return .skipped("Awaiting server confirmation")
        case .failure, .unknown:
            return nil
        }
    }

    /// Closes out a retry whose stored task already succeeded, without re-uploading.
    private func recordRetrySuccess(
        item: QueueItem, notify: NotificationTarget, documentID: Int?, uploadCfg: UploadConfig, watchPaths: [String]
    ) throws -> SyncItemResult {
        if confirmedFileIsGone(item) || missingFileIsDeleted(item, watchPaths: watchPaths) {
            try recordConfirmedWithoutFile(item: item, documentID: documentID, notify: notify)
            return .success
        }
        switch uploadedIdentityState(item) {
        case .changed:
            requeueForChangedFile(item: item)
            return .skipped("File changed after upload; re-queued")
        case .unreadable:
            if let taskID = item.taskID { try syncRepo.setAwaitingConfirmation(id: item.id, taskID: taskID) }
            return .skipped("Awaiting server confirmation")
        case .matches:
            break
        }
        try closeOutAsDone(
            item: item, notify: notify, context: PostUploadContext(uploadCfg: uploadCfg, watchPaths: watchPaths),
            documentID: documentID, mode: .confirmedRow
        )
        return .success
    }

    /// Shared tail of every successful upload: records `done` FIRST (if that write throws the file is
    /// never touched), then the document id (any non-done write clears it), then the optional task-id
    /// clear and post-upload action, whose own failure is recorded with a second write, then notifies.
    func closeOutAsDone(
        item: QueueItem,
        notify: NotificationTarget,
        context: PostUploadContext?,
        documentID: Int?,
        mode: CloseOutMode
    ) throws {
        try syncRepo.setStatus(id: item.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        if let documentID {
            do { try syncRepo.setDocumentID(id: item.id, documentID: documentID) } catch {
                Logger.error("Failed to record document id: \(error.localizedDescription)", log: .database)
            }
        }
        if mode.clearsTaskID {
            do { try syncRepo.setTaskID(id: item.id, taskID: nil) } catch {
                Logger.error("Failed to clear task id: \(error.localizedDescription)", log: .database)
            }
        }

        // Judged after the `.done` write so a file removed in between is skipped, not acted on.
        let runAction = mode != .confirmedFileGone && !(mode == .directUpload && confirmedFileIsGone(item))
        if runAction, let context,
           let completionError = applyPostUploadAction(
               uploadCfg: context.uploadCfg, sourcePath: item.filePath, watchPaths: context.watchPaths) {
            setStatusLoggingFailure(id: item.id, status: .done, error: completionError)
        }
        notifier.notifySuccess(filename: notify.filename, mode: notify.mode, enabled: notify.enabled)
    }

    static let confirmationBatchLimit = 25

    func applyPostUploadAction(uploadCfg: UploadConfig, sourcePath: String, watchPaths: [String]) -> String? {
        do {
            if let issue = PostUploadPathValidator.validationError(
                actionRawValue: uploadCfg.postUploadAction,
                archiveFolderPath: uploadCfg.archiveFolderPath,
                watchPaths: watchPaths
            ) {
                throw NSError(domain: "PaperlessSync", code: 2, userInfo: [NSLocalizedDescriptionKey: issue])
            }
            try SyncRouting.applyPostUploadAction(
                rawValue: uploadCfg.postUploadAction,
                archiveFolderPath: uploadCfg.archiveFolderPath,
                sourcePath: sourcePath
            )
            return nil
        } catch {
            let msg = "Post-upload action failed: \(error.localizedDescription)"
            Logger.error(msg, log: .sync)
            return msg
        }
    }

    func handleUploadError(
        _ error: Error,
        item: QueueItem,
        notify: NotificationTarget,
        maxRetries: Int,
        uploadCfg: UploadConfig? = nil,
        unreachableProbe: ServerOutage.UnreachableProbe? = nil
    ) async -> SyncItemResult {
        if let netError = error as? NetworkError, netError.isAuthRejection {
            return await handleAuthFailure(netError, item: item, notify: notify)
        }

        Logger.error("Upload failed: \(error)", log: .network)
        await progressReporter.setUploadProgress(nil)

        let probe = unreachableProbe ?? uploadCfg.map { serverUnreachableProbe($0) }
        if await ServerOutage.isOutage(error, probe: probe) {
            let until = await circuitBreaker.recordOutage()
            requeueForServerOutage(item, until: until)
            return .skipped(ServerOutage.lastError)
        }

        do {
            if error.localizedDescription.contains("Unsupported file type") {
                try syncRepo.setSkipped(
                    id: item.id,
                    reason: "Unsupported file type: Paperless-ngx rejects 'application/octet-stream'. "
                        + "Please check the file extension."
                )
                // Terminal outcome: notify once, no retry will ever be attempted.
                notifier.notifyFailure(
                    filename: notify.filename, error: error.localizedDescription,
                    mode: notify.mode, enabled: notify.enabled
                )
                return .skipped("Unsupported file type")
            } else if let netError = error as? NetworkError, case .clientError(_, let message) = netError {
                // A 4xx the server rejected the bytes for will not succeed on an identical retry,
                // so the row is marked terminal at once instead of spending `maxRetries` attempts.
                try syncRepo.setTerminalFailure(id: item.id, error: message)
                notifier.notifyFailure(
                    filename: notify.filename, error: message, mode: notify.mode, enabled: notify.enabled
                )
                return .failed(message)
            } else if RetryPolicy(maxRetries: maxRetries).isTerminal(retries: item.retries) {
                // This failure follows the last allowed retry.
                let description = "Max retries exceeded: \(error.localizedDescription)"
                try syncRepo.setTerminalFailure(id: item.id, error: description)
                // Terminal outcome: this is the one notification for the whole retry sequence.
                notifier.notifyFailure(
                    filename: notify.filename, error: description, mode: notify.mode, enabled: notify.enabled
                )
                return .failed("Max retries exceeded")
            } else {
                let backoff = CycleScheduler.calculateBackoff(retries: item.retries)
                try syncRepo.setStatus(
                    id: item.id, status: .pending, error: error.localizedDescription,
                    nextRetry: Date().timeIntervalSince1970 + backoff, incrementRetry: true
                )
                // Not terminal: no notification until the retries are spent.
                Logger.info("Scheduled retry for \(Logger.maskPath(item.filePath)) in \(backoff)s", log: .sync)
                return .failed(error.localizedDescription)
            }
        } catch {
            Logger.error("Failed to update item status: \(error)", log: .database)
            return .failed("Database error")
        }
    }

    func handleAuthFailure(
        _ netError: NetworkError,
        item: QueueItem,
        notify: NotificationTarget
    ) async -> SyncItemResult {
        await recordAuthRejection(netError, notify: notify)
        setStatusLoggingFailure(
            id: item.id, status: .failed, error: "\(RetryPolicy.authFailureErrorPrefix): \(netError.localizedDescription)"
        )
        await progressReporter.setUploadProgress(nil)
        return .authFailed
    }

    // periphery:ignore:parameters netError
    /// Feeds one 401/403 to the auth breaker and raises the once-per-outage notification; touches no row.
    func recordAuthRejection(_ netError: NetworkError, notify: NotificationTarget) async {
        let result = await circuitBreaker.recordAuthFailure()
        if result.tripped {
            await progressReporter.setAuthPauseActive(true)
            Logger.logSyncEvent(.circuitBreakerTripped(reason: "Auth failed 5x", lockoutSeconds: result.lockoutSeconds))
        }
        // One notification per auth outage (see `CircuitBreaker.shouldNotifyAuthFailure`).
        if await circuitBreaker.shouldNotifyAuthFailure() {
            notifier.notifyFailure(
                filename: notify.filename, error: "Auth failed. Sync paused.",
                mode: notify.mode, enabled: notify.enabled
            )
        }
    }
}

extension NetworkError {
    /// True for a 401/403, the two responses that mean the credentials were refused.
    var isAuthRejection: Bool {
        switch self {
        case .unauthorized, .forbidden: return true
        default: return false
        }
    }
}
