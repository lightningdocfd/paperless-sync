// SPDX-License-Identifier: GPL-3.0-only
//
//  SyncEngine+Dedup.swift
//  Pre-upload guards: the freshness quiet-period check and local/server deduplication.
//  Extensions on the same actor as SyncEngine+Upload.swift, so isolation is unchanged.

import Foundation
import PaperlessSyncShared

extension SyncEngine {
    /// The stored manifest's source marker, or nil after dropping a manifest whose source is missing or a raw URL.
    static func trustedManifestSource(_ cacheRepo: any CacheRepositoryProtocol) -> String? {
        if let source = cacheRepo.remoteManifestSourceURL(), ManifestSource.isIdentifier(source) { return source }
        try? cacheRepo.replaceRemoteManifest(checksums: [:])
        return nil
    }

    /// A file's mtime must be at least this old before its bytes are trusted for hashing or
    /// upload. `FileEventIntake` enforces the same quiet period at intake time, but a row can
    /// still reach here with fresher content than that: the file was edited again after being
    /// queued, or the row survived an app restart. One cheap `stat` here closes that gap without
    /// costing an upload slot or a retry.
    static let minimumUploadQuietPeriod: TimeInterval = 2.0

    /// Guards against hashing or uploading a file that was modified too recently to trust.
    /// Returns nil when the file is old enough to proceed; otherwise defers the row back to
    /// `pending` — without spending a retry — a few seconds past the point its mtime will clear
    /// the quiet period, refreshing the row's stored size/mtime and, when they disagree with what
    /// the fresh stat shows, clearing `file_hash`/`task_id` so nothing later confirms or uploads
    /// against content that no longer exists.
    func freshnessGuardDeferral(for item: QueueItem) throws -> SyncItemResult? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: item.filePath),
            let mtimeDate = attrs[.modificationDate] as? Date
        else { return nil }

        let mtime = mtimeDate.timeIntervalSince1970
        let age = Date().timeIntervalSince1970 - mtime
        // A future mtime (camera or scanner with a wrong clock, NTP skew) is not "still being
        // written": deferring by the skew would park the file for hours or years. Treat it as
        // settled and let the intake-side size comparison stand as the partial-write guard.
        guard age >= 0, age < Self.minimumUploadQuietPeriod else { return nil }

        let size = attrs[.size] as? Int64 ?? item.fileSize
        let identityChanged = size != item.fileSize || (item.fileMtime.map { $0 != mtime } ?? false)
        let until = Date().addingTimeInterval(Self.minimumUploadQuietPeriod - age)

        Logger.info(
            "\(Logger.maskPath(item.filePath)) was modified \(String(format: "%.1f", age))s ago; "
                + "deferring upload for a quiet period",
            log: .sync
        )
        try syncRepo.deferWithoutRetry(
            id: item.id, until: until, freshFileSize: size, freshFileMtime: mtime, clearFileIdentity: identityChanged
        )
        return .skipped("File recently modified; waiting for quiet period")
    }

    /// Defers the row without a retry when the file on disk no longer matches the size/mtime the row
    /// recorded, refreshing that identity and clearing the hash and task id. Nil when they agree.
    func deferIfIdentityDrifted(_ item: QueueItem) throws -> SyncItemResult? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: item.filePath),
            let size = (attrs[.size] as? NSNumber)?.int64Value
        else { return nil }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970
        // The recorded mtime decides; a row without one (older rows) has no identity to compare.
        guard let stored = item.fileMtime, let mtime, mtime != stored else { return nil }
        Logger.info("File changed since it was queued; re-evaluating: \(Logger.maskPath(item.filePath))", log: .sync)
        try syncRepo.deferWithoutRetry(
            id: item.id, until: Date(), freshFileSize: size, freshFileMtime: mtime, clearFileIdentity: true
        )
        return .skipped("File changed since it was queued")
    }

    /// An edit during hashing means the hash describes bytes no longer on disk, so it is not stored.
    private func recordHashUnlessDrifted(_ item: QueueItem, hash: String) throws -> SyncItemResult? {
        if let drifted = try deferIfIdentityDrifted(item) { return drifted }
        try syncRepo.setFileHash(id: item.id, hash: hash)
        return nil
    }

    func checkDeduplicate(
        item: QueueItem,
        notify: NotificationTarget,
        uploadCfg: UploadConfig,
        enableServerSideDedup: Bool
    ) async throws -> SyncItemResult? {
        // A row already deferred behind a parked twin re-checks by its stored hash, not a re-read of the file.
        if let stored = storedHashIfFileUnchanged(item),
            let deferred = try deferIfTwinAwaitingConfirmation(item: item, hash: stored) {
            return deferred
        }
        let pathForHash = item.filePath
        let hash = try await Task.detached(priority: .utility) {
            try self.client.computeSHA256(url: URL(fileURLWithPath: pathForHash))
        }.value

        if let drifted = try recordHashUnlessDrifted(item, hash: hash) { return drifted }

        // Skip only when we have positive evidence the content is already on the server:
        // either the cached remote manifest lists the checksum, or a previous queue row for
        // this hash reached 'done'. Absence of evidence must fall through to an upload.
        if cacheRepo.isChecksumRemote(hash) {
            return try markAsDuplicate(
                item: item, hash: hash,
                reason: "Duplicate (Server SHA256 match via cached manifest)", notify: notify
            )
        }
        if try syncRepo.fileHashExists(hash) {
            return try markAsDuplicate(
                item: item, hash: hash, reason: DuplicateReason.localHash, notify: notify
            )
        }

        // Two rows for identical content claimed into the same batch can both reach this point
        // before either has recorded a 'done' row for the hash above — see the doc comment on
        // `inFlightUploadHashesByItemID`. Whichever gets here first reserves the hash and this
        // row backs off — but it must NOT be `markAsDuplicate`d: that writes a persisted,
        // terminal 'skipped' row, and the reserving row is only in flight, not confirmed. If the
        // reserving row later fails (network error, hits `maxRetries`, or a parked confirmation
        // comes back FAILURE), this row would be left permanently marked "duplicate" for content
        // that was never actually stored anywhere — a false permanent skip, worse than the
        // double-upload this reservation exists to prevent. `fileHashExists`/`isChecksumRemote`
        // above are the only places allowed to make that call, and only 'done' rows satisfy them.
        // Instead, defer this row back to `pending` without spending a retry (mirrors
        // `freshnessGuardDeferral`'s deferWithoutRetry pattern) so it is re-evaluated on the very
        // next cycle: by then the reserving row has reached a terminal state, so this row either
        // sees the new 'done' row and is correctly, permanently deduped, or finds no such row and
        // uploads the content itself.
        if let deferred = try deferIfTwinAwaitingConfirmation(item: item, hash: hash) { return deferred }
        if inFlightUploadHashesByItemID.values.contains(hash) {
            Logger.info(
                "Deferring \(Logger.maskPath(item.filePath)): identical content already uploading in this batch",
                log: .sync
            )
            try syncRepo.deferWithoutRetry(
                id: item.id, until: Date(), freshFileSize: item.fileSize, freshFileMtime: item.fileMtime,
                clearFileIdentity: false
            )
            return .skipped("Deferred: identical content already uploading in this batch")
        }
        inFlightUploadHashesByItemID[item.id] = hash

        if enableServerSideDedup {
            Logger.debug("Secondary Defense: Performing live API hash check for \(Logger.fileLabel(notify.filename))...", log: .sync)
            guard let baseURL = URL(string: uploadCfg.paperlessURL) else {
                let safeURL = Self.safePaperlessURLForLogs(uploadCfg.paperlessURL)
                Logger.error("Skipping live dedup check due to invalid Paperless URL: '\(safeURL)'", log: .sync)
                snapshotRefreshNeeded = true
                return nil
            }

            do {
                try validateURLScheme(baseURL)
            } catch {
                Logger.error("Skipping live dedup check: \(error.localizedDescription)", log: .sync)
                snapshotRefreshNeeded = true
                return nil
            }
            if try await client.checkDocumentExistsByHash(
                hash: hash, baseURL: baseURL,
                credentials: uploadCfg.credentials, extraHeaders: uploadCfg.extraHeaders
            ) {
                snapshotRefreshNeeded = true
                return try markAsDuplicate(
                    item: item, hash: hash,
                    reason: "Duplicate (Server SHA256 match confirmed via API)", notify: notify
                )
            }
        }
        return nil
    }

    /// The row's stored hash when the file's size and mtime still match what the row recorded.
    private func storedHashIfFileUnchanged(_ item: QueueItem) -> String? {
        guard let hash = item.fileHash, !hash.isEmpty, let storedMtime = item.fileMtime,
            let attrs = try? FileManager.default.attributesOfItem(atPath: item.filePath),
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970,
            let size = (attrs[.size] as? NSNumber)?.int64Value,
            size == item.fileSize, mtime == storedMtime
        else { return nil }
        return hash
    }

    /// An identical row parked for confirmation is not proof of storage (it may still fail), so
    /// this row waits for its verdict instead of uploading a duplicate or being skipped. The wait
    /// follows the twin's own poll schedule and never spends a retry.
    private func deferIfTwinAwaitingConfirmation(item: QueueItem, hash: String) throws -> SyncItemResult? {
        let twin = try syncRepo.awaitingConfirmationTwin(hash: hash, excludingID: item.id)
        guard twin.exists else { return nil }
        Logger.info(
            "Deferring \(Logger.maskPath(item.filePath)): identical content awaiting server confirmation",
            log: .sync
        )
        let now = Date().timeIntervalSince1970
        let wake = min(max(twin.nextPollAt.map { $0 + 1 } ?? now + 5, now + 5), now + 60)
        try syncRepo.deferWithoutRetry(
            id: item.id, until: Date(timeIntervalSince1970: wake), freshFileSize: item.fileSize,
            freshFileMtime: item.fileMtime, clearFileIdentity: false
        )
        return .skipped("Deferred: identical content awaiting server confirmation")
    }

    func markAsDuplicate(
        item: QueueItem,
        hash: String?,
        reason: String,
        notify: NotificationTarget
    ) throws -> SyncItemResult {
        Logger.info(
            "Surgical Deduplication (\(reason)): \(Logger.maskPath(item.filePath)) (\(hash?.prefix(12) ?? "no hash")...)",
            log: .sync)
        try syncRepo.setSkipped(id: item.id, reason: reason)
        // Only when hash dedup is on is there a hash to record; an empty one would make
        // `fileHashExists("")` match unrelated rows.
        if let hash, !hash.isEmpty {
            try syncRepo.setFileHash(id: item.id, hash: hash)
        }
        notifier.notifyDuplicate(filename: notify.filename, mode: notify.mode, enabled: notify.enabled)
        return .skipped(reason)
    }

    enum UploadedIdentityState: Sendable, Equatable {
        case matches
        case changed
        /// The file could not be stat'd at all (unmounted volume, missing parent).
        case unreadable
    }

    func uploadedIdentityState(
        _ item: QueueItem, volumeUUID: @Sendable (String) -> String? = SyncEngine.volumeUUIDReader
    ) -> UploadedIdentityState {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: item.filePath) else { return .unreadable }
        guard let size = (attrs[.size] as? NSNumber)?.int64Value, size == item.fileSize else { return .changed }
        if let storedMtime = item.fileMtime {
            guard let currentMtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970,
                  currentMtime == storedMtime else { return .changed }
        }
        if let device = item.uploadedDevice, let inode = item.uploadedInode {
            let currentDevice = (attrs[.systemNumber] as? NSNumber)?.intValue ?? 0
            let currentInode = (attrs[.systemFileNumber] as? NSNumber).map { Int64(truncatingIfNeeded: $0.uint64Value) }
            let currentToken = Self.deviceToken(device: currentDevice, volumeUUID: volumeUUID(item.filePath))
            guard currentInode == inode, Self.deviceTokenMatches(stored: device, current: currentToken) else { return .changed }
        }
        return .matches
    }

    /// True (after re-queuing) when the file on disk was edited since the verdict's upload, so a
    /// duplicate verdict about the old bytes is never recorded against the new content.
    func requeueIfEditedSinceUpload(item: QueueItem) -> Bool {
        guard uploadedIdentityState(item) == .changed else { return false }
        requeueForChangedFile(item: item)
        return true
    }
}
