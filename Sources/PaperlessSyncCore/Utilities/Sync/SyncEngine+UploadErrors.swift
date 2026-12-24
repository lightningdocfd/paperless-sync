// SPDX-License-Identifier: GPL-3.0-only
//
//  SyncEngine+UploadErrors.swift
//  The post-upload action and the error/retry policy shared by the upload and confirmation paths.
//  Split out of SyncEngine+Confirmation.swift to keep that file under the length limit.

import Foundation
import PaperlessSyncShared

extension SyncEngine {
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

        Logger.error("Upload failed: \((error as? NetworkError)?.logSafeDescription ?? "\(error)")", log: .network)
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
