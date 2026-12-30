// SPDX-License-Identifier: GPL-3.0-only
import Combine
import Foundation
import OSLog
import SQLite3

enum QueueStatus: String, CaseIterable, Sendable {
    case pending
    case processing
    case done
    case failed
    case skipped
    /// The server accepted the bytes and handed back a consume-task identifier, but nothing has
    /// been done with the user's original yet. A later sync cycle polls the task and decides.
    /// Rows in this state hold no upload slot.
    case awaitingConfirmation = "awaiting_confirmation"
    case unknown
}

struct QueueItem: Identifiable, Sendable {
    let id: Int64
    let filePath: String
    let status: QueueStatus
    let retries: Int
    let lastError: String?
    // periphery:ignore - data-model field: part of QueueItem's row snapshot, read by tests and by
    // History/diagnostics call sites that decode the whole struct rather than these fields alone
    let nextRetryAt: Double?
    // periphery:ignore - data-model field: see nextRetryAt above
    let createdAt: Double
    let updatedAt: Double
    let fileSize: Int64
    let skippedReason: String?
    let fileHash: String?
    /// The Paperless consume-task identifier for the most recent upload of this row, when the
    /// server returned one. Retained across a retry so the retry can re-poll instead of
    /// resubmitting bytes the server already holds.
    let taskID: String?
    /// The file's on-disk modification time, in epoch seconds, as observed when the row's content
    /// fields were last written. Used to re-check identity before a destructive post-upload action:
    /// a file edited during the confirmation window must not be silently moved or trashed.
    let fileMtime: Double?
    /// The Paperless document id this row's upload became, once the server confirmed it. Cleared
    /// whenever the row is re-queued or its content changes; kept by Clear History.
    let documentID: Int?
    /// True once this row's bytes were POSTed (or parked); only then is a checksum match on the
    /// server evidence that the row's own upload landed. Cleared when the content changes.
    let uploadAttempted: Bool
    /// Device and inode of the file when its upload was first attempted; nil for rows from older versions.
    let uploadedDevice: Int64?
    let uploadedInode: Int64?
    /// True once the user excluded this file in History. The row then stays `skipped` through edits, scans and
    /// restarts until the user allows uploads again.
    let isExcluded: Bool

    init(
        id: Int64,
        filePath: String,
        status: QueueStatus,
        retries: Int,
        lastError: String?,
        nextRetryAt: Double?,
        createdAt: Double,
        updatedAt: Double,
        fileSize: Int64,
        skippedReason: String?,
        fileHash: String?,
        taskID: String? = nil,
        fileMtime: Double? = nil,
        documentID: Int? = nil,
        uploadAttempted: Bool = false,
        uploadedDevice: Int64? = nil,
        uploadedInode: Int64? = nil,
        isExcluded: Bool = false
    ) {
        self.id = id
        self.filePath = filePath
        self.status = status
        self.retries = retries
        self.lastError = lastError
        self.nextRetryAt = nextRetryAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.fileSize = fileSize
        self.skippedReason = skippedReason
        self.fileHash = fileHash
        self.taskID = taskID
        self.fileMtime = fileMtime
        self.documentID = documentID
        self.uploadAttempted = uploadAttempted
        self.uploadedDevice = uploadedDevice
        self.uploadedInode = uploadedInode
        self.isExcluded = isExcluded
    }
}

/// Whether the queue is refusing new paths at `QueueRepository.maxQueueSize`.
final class QueueCapacityState: @unchecked Sendable {
    private let lock = NSLock()
    private var full = false
    private var refused = false

    /// True while the queue is refusing new paths.
    var isFull: Bool { lock.withLock { full } }
    /// True once any path was refused this session, even if room has since appeared.
    var everRefused: Bool { lock.withLock { refused } }

    /// Records a refusal; returns true only for the first of a burst, so the caller warns once.
    func noteRefusal() -> Bool {
        lock.withLock {
            refused = true
            defer { full = true }
            return !full
        }
    }

    /// Records that a write found room, ending the burst.
    func noteRoom() { lock.withLock { full = false } }

    /// Paths refused this session and not recorded since; scans let them past the only-new-files cutoff.
    private var refusedPaths: Set<String> = []

    func remember(refused paths: [String]) { lock.withLock { refusedPaths.formUnion(paths) } }

    func forget(recorded paths: [String]) {
        lock.withLock {
            guard !refusedPaths.isEmpty else { return }
            refusedPaths.subtract(paths)
        }
    }

    func wasRefused(_ path: String) -> Bool { lock.withLock { refusedPaths.contains(path) } }

    /// Forgets refused paths that no watch root covers any more.
    func forgetRefused(outside roots: [String]) {
        lock.withLock { refusedPaths = refusedPaths.filter { path in roots.contains { path.hasPrefix($0 + "/") } } }
    }

    /// Called once when freed rows end a full state, so the owner can rescan the files that were refused.
    var onRoomFreed: (@Sendable () -> Void)? {
        get { lock.withLock { roomFreedHandler } }
        set { lock.withLock { roomFreedHandler = newValue } }
    }
    private var roomFreedHandler: (@Sendable () -> Void)?

    /// Ends the full state; returns the rescan handler only when the state was actually full.
    func endFullState() -> (@Sendable () -> Void)? {
        lock.withLock {
            guard full else { return nil }
            full = false
            return roomFreedHandler
        }
    }
}

// SAFETY: all stored properties are `let` (immutable after init). `PassthroughSubject` is
// internally thread-safe for concurrent `send()` calls, so cross-thread use of `send()` is safe.
struct DatabaseNotification: @unchecked Sendable {
    let publisher: AnyPublisher<Void, Never>
    fileprivate let subject: PassthroughSubject<Void, Never>
    /// Shared by every repository built on this notification, so the UI and lifecycle read it from `syncRepo.notifications`.
    let capacity = QueueCapacityState()

    init() {
        let subject = PassthroughSubject<Void, Never>()
        self.subject = subject
        self.publisher = subject.eraseToAnyPublisher()
    }

    func send() {
        subject.send()
    }

    /// After rows were deleted: counts the queue and, if it was full and now has room, clears the state, refreshes the UI and asks for a rescan.
    func reconcileCapacity(db: OpaquePointer?) {
        guard capacity.isFull else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, QueueRepository.capacityCountSQL, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW,
              Int(sqlite3_column_int64(stmt, 0)) < QueueRepository.maxQueueSize else { return }
        let handler = capacity.endFullState()
        send()
        handler?()
    }
}

struct UploadStats: Sendable {
    let totalUploaded: Int
    let totalFailed: Int
    let totalSkipped: Int
    /// Rows in `pending` or `processing`, plus `awaiting_confirmation` — every item that still owes
    /// the user an outcome.
    let totalPending: Int
    /// The subset of `totalPending` parked in `awaiting_confirmation`: uploaded, but the Paperless
    /// consume task has not settled yet. Reported separately so the UI can name the state instead
    /// of implying the file is still queued locally.
    let totalAwaitingConfirmation: Int
    let totalBytes: Int64
    let avgRetries: Double
    let retryBacklog: Int
    let oldestPendingAgeSeconds: Double?
    let lastSuccessfulUploadAt: Date?
    var totalItems: Int { totalUploaded + totalFailed + totalSkipped + totalPending }
    /// Share of finished attempts (uploaded vs. failed) that succeeded. Excludes skipped, pending
    /// and awaiting-confirmation rows, which are not failures. `nil` when there are no finished
    /// attempts yet, so the UI can show "—" instead of a misleading "0%".
    var successRate: Double? {
        let finished = totalUploaded + totalFailed
        guard finished > 0 else { return nil }
        return Double(totalUploaded) / Double(finished) * 100
    }

    init(
        totalUploaded: Int,
        totalFailed: Int,
        totalSkipped: Int,
        totalPending: Int,
        totalAwaitingConfirmation: Int = 0,
        totalBytes: Int64,
        avgRetries: Double,
        retryBacklog: Int,
        oldestPendingAgeSeconds: Double?,
        lastSuccessfulUploadAt: Date?
    ) {
        self.totalUploaded = totalUploaded
        self.totalFailed = totalFailed
        self.totalSkipped = totalSkipped
        self.totalPending = totalPending
        self.totalAwaitingConfirmation = totalAwaitingConfirmation
        self.totalBytes = totalBytes
        self.avgRetries = avgRetries
        self.retryBacklog = retryBacklog
        self.oldestPendingAgeSeconds = oldestPendingAgeSeconds
        self.lastSuccessfulUploadAt = lastSuccessfulUploadAt
    }
}

struct DailyUploadCount: Identifiable, Sendable {
    let id = UUID()
    let date: String
    let count: Int

    init(date: String, count: Int) {
        self.date = date
        self.count = count
    }
}

/// The size (and, when known, mtime) of a `done`/cleared-history row, keyed by path in
/// `getDoneFilesLookup()`. A same-size edit is only a no-op if the mtime also matches — a `nil`
/// stored mtime (legacy rows written before the column existed) or a `nil` file mtime must NOT be
/// treated as "changed" on its own, mirroring the NULL semantics documented above
/// `QueueRepository.addFilesWithStatusSQL`.
struct DoneFileIdentity: Sendable, Equatable {
    let size: Int64
    let mtime: Double?
}

/// What the queue holds for one file, as the preview of the upload rules needs it.
struct QueuedFileState: Sendable, Equatable {
    let status: QueueStatus
    let identity: DoneFileIdentity
    var skippedReason: String?
    /// True once automatic retries have ended.
    var isTerminal = false
    /// True when the file was sent at least once, so the server may hold it.
    var wasSent = false
    /// Excluded in History, so no rule change uploads it.
    var isUserExcluded = false

    var isWaiting: Bool { isClaimable && !wasSent }

    /// True when the engine still picks the row up.
    var isClaimable: Bool { status == .pending || (status == .failed && !isTerminal) }

    var isUploaded: Bool {
        status == .done || status == .awaitingConfirmation || (status == .skipped && skippedReason == "History Cleared")
    }

    /// Why an unchanged file stays where it is whatever the rules say; nil when a scan can queue it.
    var closedReason: String? {
        switch status {
        case .failed: return isTerminal ? "Failed before, see History" : nil
        case .skipped: return ExclusionReason.isReopened(skippedReason: skippedReason) ? nil : "Skipped before, see History"
        default: return nil
        }
    }

    /// The scanner's test for an unchanged file: the same size, and the same time when both are known.
    func matches(size: Int64, mtime: Double) -> Bool {
        identity.size == size && identity.mtime.map { abs($0 - mtime) < 0.001 } ?? true
    }
}

protocol SyncRepositoryProtocol: Sendable {
    var notifications: DatabaseNotification { get }

    // Queue Management
    func addFilesWithStatus(_ files: [ScannedFile], bypassDebounce: Bool) throws -> Int
    /// `skippedReason` is only persisted when `initialStatus == .skipped` (e.g. "Empty file" for a
    /// zero-byte file); it is ignored otherwise. `nil` leaves any existing `skipped_reason` alone
    /// on an unchanged row and clears it on a changed one, matching `addFilesWithStatus`.
    /// False means the row was already current; a full queue refusing a new path throws `queueFull`.
    func addFile(_ path: String, fileSize: Int64, initialStatus: QueueStatus, skippedReason: String?) throws -> Bool
    func claimNextPendingBatch(debounce: Double, maxRetries: Int, limit: Int) throws -> [QueueItem]
    func setStatus(id: Int64, status: QueueStatus, error: String?, nextRetry: Double?, incrementRetry: Bool) throws
    /// See `QueueRepository.deferWithoutRetry` — releases a claimed row back to `pending` without
    /// spending a retry, refreshing its stored file identity and clearing `file_hash`/`task_id`/`document_id`
    /// when the fresh stat disagrees with what was stored.
    func deferWithoutRetry(id: Int64, until: Date, freshFileSize: Int64, freshFileMtime: Double?, clearFileIdentity: Bool) throws
    func setSkipped(id: Int64, reason: String) throws
    /// Returns claimed rows that were never started to `pending`, spending no retry.
    func releaseClaims(ids: [Int64], settledFor: Double) throws
    func resetAllFailures() throws
    func deleteItem(id: Int64) throws
    func deletePendingOrFailed(path: String) throws
    /// Removes `pending`/`failed` rows for files beneath `directory`; in-flight and finished rows stay.
    func deletePendingOrFailed(underDirectory directory: String) throws
    /// Removes `pending`/`failed` rows that were never sent and whose path matches, except excluded files.
    func deleteNeverSent(where matches: (String) -> Bool) throws
    func count(status: QueueStatus?) throws -> Int
    func resetAllProcessingItems()
    func resetExpiredLeases(leaseTimeout: Double)
    func retryItem(id: Int64) throws
    /// Marks a row `.failed` and `terminal` for an outcome known to be final (a 4xx the server
    /// rejected the bytes for, or the last allowed attempt failing). The claim never takes a
    /// terminal row whatever `maxRetries` later becomes, and `retries` keeps its true count.
    /// The row stays `.failed` so History's "Retry" still offers it; `retryItem` clears `terminal`.
    func setTerminalFailure(id: Int64, error: String) throws

    // Files excluded in History (see QueueRepository+Exclusion.swift)
    /// Excludes the given rows from every later upload and returns how many changed; rows that are uploaded,
    /// uploading or waiting for their first attempt are left alone.
    func excludeFromUploads(ids: [Int64]) throws -> Int
    /// Lifts the exclusion and puts the files back in the queue; returns how many changed.
    func allowUploads(ids: [Int64]) throws -> Int
    /// Every excluded file, newest first, including rows hidden by Clear History.
    func getExcludedUploads() throws -> [QueueItem]

    // Deferred upload confirmation
    func fetchAwaitingConfirmation(limit: Int) throws -> [QueueItem]
    func setAwaitingConfirmation(id: Int64, taskID: String) throws
    /// Parks a row for confirmation by checksum instead of a consume task, for the case where the
    /// server accepted the bytes but returned no task id at all. Clears `task_id` so a later poll
    /// knows to confirm by checksum rather than by `/api/tasks/`.
    func setAwaitingConfirmationByChecksum(id: Int64) throws
    func setTaskID(id: Int64, taskID: String?) throws
    /// Records that the row's bytes are about to be uploaded and stores the file's device token and inode once (the first attempt wins); a checksum match counts as evidence only afterwards.
    func markUploadAttempted(id: Int64, device: Int64?, inode: Int64?) throws
    /// Records the Paperless document id for a confirmed upload. Call after the `.done` write.
    func setDocumentID(id: Int64, documentID: Int?) throws
    func setConfirmationPollAfter(id: Int64, date: Date) throws

    // History & Stats
    func getDoneFilesLookup() throws -> [String: DoneFileIdentity]
    /// Every row's state by path, hidden rows included.
    func getQueuedFileStates() throws -> [String: QueuedFileState]
    func getHistory(limit: Int) throws -> [QueueItem]
    /// Newest rows including hidden ones, used only to learn names to mask in diagnostics.
    func getHistoryIncludingHidden(limit: Int) throws -> [QueueItem]
    func getStats() throws -> UploadStats
    func getDailyUploads(days: Int) throws -> [DailyUploadCount]
    func clearUploadHistory() throws
    func deleteUploads(status: QueueStatus) throws
    func deleteUploads(ids: [Int64]) throws
    func clearAllHashes() throws
    func fileHashExists(_ hash: String) throws -> Bool
    /// Whether another row with this hash is awaiting confirmation (a reason to wait, never proof), and the earliest next poll of those rows.
    func awaitingConfirmationTwin(hash: String, excludingID: Int64) throws -> (exists: Bool, nextPollAt: Double?)
    func setFileHash(id: Int64, hash: String) throws
    func pruneHistory(olderThanDays days: Int) throws
    func pruneHistory(limit: Int) throws
}

extension SyncRepositoryProtocol {
    func getQueuedFileStates() throws -> [String: QueuedFileState] { [:] }
    func getHistoryIncludingHidden(limit: Int) throws -> [QueueItem] { try getHistory(limit: limit) }
    func markUploadAttempted(id: Int64, device: Int64?, inode: Int64?) throws {}
    func excludeFromUploads(ids: [Int64]) throws -> Int { 0 }
    func allowUploads(ids: [Int64]) throws -> Int { 0 }
    func getExcludedUploads() throws -> [QueueItem] { [] }
    func awaitingConfirmationTwin(hash: String, excludingID: Int64) throws -> (exists: Bool, nextPollAt: Double?) {
        (false, nil)
    }
}
