// SPDX-License-Identifier: GPL-3.0-only
//
//  SyncEngine+UploadParking.swift
//  Resuming and parking uploads on the consume task or checksum instead of holding an upload slot.
//  Extensions on the same actor as SyncEngine+Upload.swift, so isolation is unchanged.

import Foundation

extension SyncEngine {
    /// A stored task id means a previous attempt's bytes already reached the server. Ask about
    /// that task before sending the same document again — a retry that blindly re-uploads leans on
    /// Paperless's duplicate detection to undo work this app should never have started.
    ///
    /// Returns nil when there is nothing to resume, or when the stored task is genuinely gone, in
    /// which case those bytes produced no document and re-uploading is correct.
    func resumeStoredTaskIfAny(
        item: QueueItem,
        notify: NotificationTarget,
        uploadCfg: UploadConfig,
        watchPaths: [String]
    ) async throws -> SyncItemResult? {
        guard let existingTaskID = item.taskID, !existingTaskID.isEmpty else { return nil }

        if let resumed = try await resumeConfirmation(
            item: item, notify: notify, taskID: existingTaskID,
            uploadCfg: uploadCfg, watchPaths: watchPaths
        ) {
            return resumed
        }
        try? syncRepo.setTaskID(id: item.id, taskID: nil)
        return nil
    }

    /// Parks a row on its consume task so a later cycle can settle it, rather than blocking an
    /// upload slot on the server's OCR pipeline.
    ///
    /// When the server gave back no task id at all — very old servers, or a proxy that rewrites
    /// the response body — confirmation falls back to checksum: the row parks with a NULL task id
    /// and a later cycle asks the server whether it holds a document with this SHA-256 instead of
    /// polling `/api/tasks/`. Only when there is neither a task id nor a hash to fall back on does
    /// this throw, sending the row back through the ordinary retry path.
    func parkForConfirmation(
        item: QueueItem,
        receipt: UploadReceipt,
        reason: String
    ) async throws -> SyncItemResult {
        guard let taskID = receipt.taskID, !taskID.isEmpty else {
            return try await parkForChecksumConfirmation(item: item, reason: reason)
        }

        try syncRepo.setAwaitingConfirmation(id: item.id, taskID: taskID)
        Logger.info(
            "Upload of \(Logger.maskPath(item.filePath)) accepted; awaiting consume task on a later cycle",
            log: .sync
        )
        await progressReporter.setUploadProgress(nil)
        return .skipped("Awaiting server confirmation")
    }

    /// Falls back to checksum-based confirmation when the server gave back no task id at all.
    /// Throws `UploadNotConfirmedError`, rejoining the ordinary retry path, only when there is also
    /// no hash to fall back on.
    private func parkForChecksumConfirmation(item: QueueItem, reason: String) async throws -> SyncItemResult {
        guard let hash = try? await resolvedFileHash(for: item), !hash.isEmpty else {
            Logger.warning(
                "Upload of \(Logger.maskPath(item.filePath)) unconfirmed (\(reason)); "
                    + "no task id or hash available, keeping the file and retrying",
                log: .sync
            )
            throw UploadNotConfirmedError(reason: reason)
        }

        try syncRepo.setFileHash(id: item.id, hash: hash)
        try syncRepo.setAwaitingConfirmationByChecksum(id: item.id)
        Logger.info(
            "Upload of \(Logger.maskPath(item.filePath)) accepted with no task id (\(reason)); "
                + "will confirm by checksum on a later cycle",
            log: .sync
        )
        await progressReporter.setUploadProgress(nil)
        return .skipped("Awaiting server confirmation")
    }

    /// The row's stored hash when it has one, otherwise a freshly computed SHA-256 of the file on
    /// disk — the same helper `checkDeduplicate` uses, so a row that reaches this point with hash
    /// dedup disabled (and so never had its hash computed) can still be confirmed by checksum.
    private func resolvedFileHash(for item: QueueItem) async throws -> String {
        if let hash = item.fileHash, !hash.isEmpty { return hash }
        let path = item.filePath
        return try await Task.detached(priority: .utility) {
            try self.client.computeSHA256(url: URL(fileURLWithPath: path))
        }.value
    }

    // A hash-only row (no stored task id) that expired back to `pending` keeps its hash. Before
    // re-uploading, ask once whether the server already holds this checksum — mirroring
    // `resumeStoredTaskIfAny`'s re-poll for a stored task id, so a retry never resubmits bytes the
    // server already has just because there was no task id to re-poll.
    //
    // Gated only on the row having a stored hash, never on the *current* post-upload-action
    // setting: the row may have parked for checksum confirmation while the action required it,
    // then had the user switch to an action that does not (e.g. `keep`) while it sat awaiting
    // confirmation. `needsConfirmation` is recomputed from the live setting on every call, so
    // gating on it here would silently stop checking the server and re-upload a duplicate the
    // moment the setting changed underneath a parked row.
    //
    // Also deliberately not additionally gated on `retries > 0` / `last_error != nil`: a manual
    // "Retry" from the History view (`QueueRepository.retryItem`) resets both of those to zero/nil
    // on ANY non-`processing` row, including one parked `awaiting_confirmation` by checksum — so a
    // gate keyed off retry count would go right back to skipping this check for exactly the row it
    // exists to protect. A brand-new row's in-memory `item.fileHash` is always nil on its first
    // attempt regardless — `checkDeduplicate` only persists the computed hash to the database, not
    // back onto this struct — so hash-presence alone already cannot fire before the row has been
    // through at least one prior cycle.
    // periphery:ignore:parameters enableHashDedup
    func resumeByChecksumIfAny(
        item: QueueItem,
        notify: NotificationTarget,
        uploadCfg: UploadConfig,
        watchPaths: [String],
        enableHashDedup: Bool,
        rethrowLookupFailure: Bool = false
    ) async throws -> SyncItemResult? {
        guard let hash = item.fileHash, !hash.isEmpty else { return nil }
        guard let baseURL = try checksumLookupURL(uploadCfg, rethrowFailure: rethrowLookupFailure) else { return nil }

        let found: (exists: Bool, documentID: Int?)
        do {
            found = try await client.findDocumentByHash(
                hash: hash, baseURL: baseURL, credentials: uploadCfg.credentials, extraHeaders: uploadCfg.extraHeaders
            )
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            if rethrowLookupFailure { throw error }
            Logger.info(
                "Checksum re-check for \(Logger.maskPath(item.filePath)) told us nothing: "
                    + "\(error.localizedDescription)",
                log: .sync
            )
            return nil
        }
        guard found.exists else { return nil }

        // Same rule as the confirmed-task path (`finalizeConfirmedUpload`): a destructive action
        // must never run against a file the user edited since it was last queued, even though the
        // server does hold the earlier content under this checksum.
        if confirmedFileIsGone(item) || missingFileIsDeleted(item, watchPaths: watchPaths) {
            try recordConfirmedWithoutFile(item: item, documentID: found.documentID, notify: notify)
            await progressReporter.setUploadProgress(nil)
            return .success
        }
        guard fileMatchesUploadedIdentity(item) else {
            requeueForChangedFile(item: item)
            await progressReporter.setUploadProgress(nil)
            return .skipped("File changed after upload; re-queued")
        }

        Logger.info(
            "Retry found \(Logger.maskPath(item.filePath)) already on the server by checksum; skipping re-upload",
            log: .sync
        )
        return try await recordCompletedUpload(
            item: item, notify: notify, uploadCfg: uploadCfg, watchPaths: watchPaths,
            documentID: found.documentID
        )
    }

    /// The validated server URL for a checksum lookup, or nil (or a throw when asked to) when it is unusable.
    private func checksumLookupURL(_ uploadCfg: UploadConfig, rethrowFailure: Bool) throws -> URL? {
        do {
            guard let baseURL = URL(string: uploadCfg.paperlessURL) else { throw NetworkError.invalidURL }
            try validateURLScheme(baseURL)
            return baseURL
        } catch {
            if rethrowFailure { throw error }
            return nil
        }
    }
}
