// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Composes QueueRepository and StatsRepository behind SyncRepositoryProtocol.
final class CompositeSyncRepository: SyncRepositoryProtocol {
    let notifications: DatabaseNotification
    private let queue: QueueRepository
    private let stats: StatsRepository

    init(dbManager: DatabaseManager) {
        let notif = DatabaseNotification()
        self.notifications = notif
        self.queue = QueueRepository(dbManager: dbManager, notifications: notif)
        self.stats = StatsRepository(dbManager: dbManager, notifications: notif)
    }

    // MARK: - Queue delegation
    func addFilesWithStatus(_ files: [ScannedFile], bypassDebounce: Bool = false) throws -> Int {
        try queue.addFilesWithStatus(files, bypassDebounce: bypassDebounce)
    }
    func addFile(
        _ path: String, fileSize: Int64 = 0, initialStatus: QueueStatus = .pending, skippedReason: String? = nil
    ) throws -> Bool {
        try queue.addFile(path, fileSize: fileSize, initialStatus: initialStatus, skippedReason: skippedReason)
    }
    func claimNextPendingBatch(debounce: Double, maxRetries: Int, limit: Int = 10) throws -> [QueueItem] {
        try queue.claimNextPendingBatch(debounce: debounce, maxRetries: maxRetries, limit: limit)
    }
    func releaseClaims(ids: [Int64], settledFor: Double) throws { try queue.releaseClaims(ids: ids, settledFor: settledFor) }
    func setStatus(
        id: Int64,
        status: QueueStatus,
        error: String? = nil,
        nextRetry: Double? = nil,
        incrementRetry: Bool = false
    ) throws {
        try queue.setStatus(id: id, status: status, error: error, nextRetry: nextRetry, incrementRetry: incrementRetry)
    }
    func deferWithoutRetry(
        id: Int64, until: Date, freshFileSize: Int64, freshFileMtime: Double?, clearFileIdentity: Bool
    ) throws {
        try queue.deferWithoutRetry(
            id: id, until: until, freshFileSize: freshFileSize, freshFileMtime: freshFileMtime,
            clearFileIdentity: clearFileIdentity
        )
    }
    func setSkipped(id: Int64, reason: String) throws {
        try queue.setSkipped(id: id, reason: reason)
    }
    func setTerminalFailure(id: Int64, error: String) throws {
        try queue.setTerminalFailure(id: id, error: error)
    }
    func resetAllFailures() throws {
        try queue.resetAllFailures()
    }
    func deleteItem(id: Int64) throws {
        try queue.deleteItem(id: id)
    }
    func deletePendingOrFailed(path: String) throws {
        try queue.deletePendingOrFailed(path: path)
    }
    func deletePendingOrFailed(underDirectory directory: String) throws {
        try queue.deletePendingOrFailed(underDirectory: directory)
    }
    func deleteNeverSent(underDirectory directory: String, keeping: [String]) throws {
        try queue.deleteNeverSent(underDirectory: directory, keeping: keeping)
    }
    func count(status: QueueStatus?) throws -> Int {
        try queue.count(status: status)
    }
    func resetAllProcessingItems() {
        queue.resetAllProcessingItems()
    }
    func resetExpiredLeases(leaseTimeout: Double = 600) {
        queue.resetExpiredLeases(leaseTimeout: leaseTimeout)
    }
    func retryItem(id: Int64) throws {
        try queue.retryItem(id: id)
    }
    func excludeFromUploads(ids: [Int64]) throws -> Int {
        try queue.excludeFromUploads(ids: ids)
    }
    func allowUploads(ids: [Int64]) throws -> Int {
        try queue.allowUploads(ids: ids)
    }
    func getExcludedUploads() throws -> [QueueItem] {
        try queue.getExcludedUploads()
    }
    func fetchAwaitingConfirmation(limit: Int) throws -> [QueueItem] {
        try queue.fetchAwaitingConfirmation(limit: limit)
    }
    func setAwaitingConfirmation(id: Int64, taskID: String) throws {
        try queue.setAwaitingConfirmation(id: id, taskID: taskID)
    }
    func setAwaitingConfirmationByChecksum(id: Int64) throws {
        try queue.setAwaitingConfirmationByChecksum(id: id)
    }
    func markUploadAttempted(id: Int64, device: Int64?, inode: Int64?) throws {
        try queue.markUploadAttempted(id: id, device: device, inode: inode)
    }

    func setTaskID(id: Int64, taskID: String?) throws {
        try queue.setTaskID(id: id, taskID: taskID)
    }
    func setDocumentID(id: Int64, documentID: Int?) throws {
        try queue.setDocumentID(id: id, documentID: documentID)
    }
    func setConfirmationPollAfter(id: Int64, date: Date) throws {
        try queue.setConfirmationPollAfter(id: id, date: date)
    }

    // MARK: - Stats delegation
    func getDoneFilesLookup() throws -> [String: DoneFileIdentity] {
        try stats.getDoneFilesLookup()
    }
    func getQueuedFileStates() throws -> [String: QueuedFileState] {
        try stats.getQueuedFileStates()
    }
    func getHistory(limit: Int = 50) throws -> [QueueItem] {
        try stats.getHistory(limit: limit)
    }
    func getHistoryIncludingHidden(limit: Int) throws -> [QueueItem] {
        try stats.getHistory(limit: limit, includeHidden: true)
    }
    func getStats() throws -> UploadStats {
        try stats.getStats()
    }
    func getDailyUploads(days: Int) throws -> [DailyUploadCount] {
        try stats.getDailyUploads(days: days)
    }
    func clearUploadHistory() throws {
        try stats.clearUploadHistory()
        notifications.send()
    }
    func deleteUploads(status: QueueStatus) throws {
        try stats.deleteUploads(status: status)
        notifications.send()
    }
    func deleteUploads(ids: [Int64]) throws {
        try stats.deleteUploads(ids: ids)
        notifications.send()
    }
    func clearAllHashes() throws {
        try stats.clearAllHashes()
        notifications.send()
    }
    func fileHashExists(_ hash: String) throws -> Bool {
        try stats.fileHashExists(hash)
    }
    func awaitingConfirmationTwin(hash: String, excludingID: Int64) throws -> (exists: Bool, nextPollAt: Double?) {
        try stats.awaitingConfirmationTwin(hash: hash, excludingID: excludingID)
    }
    func setFileHash(id: Int64, hash: String) throws {
        try stats.setFileHash(id: id, hash: hash)
    }
    func pruneHistory(olderThanDays days: Int) throws {
        try stats.pruneHistory(olderThanDays: days)
    }
    func pruneHistory(limit: Int) throws {
        try stats.pruneHistory(limit: limit)
    }
}
