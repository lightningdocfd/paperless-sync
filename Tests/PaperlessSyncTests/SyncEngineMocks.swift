// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import os
@testable import PaperlessSyncCore

// The doubles SyncEngine tests inject. Shared by SyncEngineTests and SyncEnginePreviewTests, and
// kept out of the test class so its body reads as tests rather than fixtures.

/// A recorded call to `deferWithoutRetry`, shared by the `SyncRepositoryProtocol` test doubles.
struct DeferralRecord {
    let id: Int64
    let until: Date
    let freshFileSize: Int64
    let freshFileMtime: Double?
    let clearFileIdentity: Bool
}

/// A recorded call to `addFile`.
struct AddFileCall {
    let path: String
    let fileSize: Int64
    let status: QueueStatus
}

final class MockQueueRepository: @unchecked Sendable, SyncRepositoryProtocol, CacheRepositoryProtocol {
    /// Every mutable field lives behind this lock: tests read them while the engine or intake writes.
    private struct State {
        var isOpen = true
        var items: [QueueItem] = []
        var statusUpdates: [(Int64, String)] = []
        var existingHashes = Set<String>()
        var addFileCalls: [AddFileCall] = []
        var addFileHook: (@Sendable () -> Void)?
        var deferrals: [DeferralRecord] = []
        var resetExpiredLeasesCalls: [Double] = []
        var neverSentDeletesOnMainThread: [Bool] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var neverSentDeletesOnMainThread: [Bool] { state.withLock { $0.neverSentDeletesOnMainThread } }
    func deleteNeverSent(where matches: (String) -> Bool) throws {
        let onMain = pthread_main_np() != 0
        state.withLock { $0.neverSentDeletesOnMainThread.append(onMain) }
    }

    var isOpen: Bool {
        get { state.withLock { $0.isOpen } }
        set { state.withLock { $0.isOpen = newValue } }
    }
    var items: [QueueItem] {
        get { state.withLock { $0.items } }
        set { state.withLock { $0.items = newValue } }
    }
    var statusUpdates: [(Int64, String)] {
        get { state.withLock { $0.statusUpdates } }
        set { state.withLock { $0.statusUpdates = newValue } }
    }
    var existingHashes: Set<String> {
        get { state.withLock { $0.existingHashes } }
        set { state.withLock { $0.existingHashes = newValue } }
    }
    let notifications = DatabaseNotification()

    func addFilesWithStatus(_ files: [ScannedFile], bypassDebounce: Bool) throws -> Int {
        return 0
    }

    var addFileCalls: [AddFileCall] { state.withLock { $0.addFileCalls } }
    /// Runs at the start of every `addFile`, so a test can hold the caller (e.g. an actor) mid-call.
    var addFileHook: (@Sendable () -> Void)? {
        get { state.withLock { $0.addFileHook } }
        set { state.withLock { $0.addFileHook = newValue } }
    }
    func addFile(_ path: String, fileSize: Int64, initialStatus: QueueStatus, skippedReason: String?) throws -> Bool {
        addFileHook?()
        state.withLock { $0.addFileCalls.append(AddFileCall(path: path, fileSize: fileSize, status: initialStatus)) }
        return true
    }

    func claimNextPendingBatch(debounce: Double, maxRetries: Int, limit: Int) throws -> [QueueItem] {
        state.withLock { Array($0.items.prefix(limit)) }
    }

    func setStatus(id: Int64, status: QueueStatus, error: String?, nextRetry: Double?, incrementRetry: Bool) throws {
        state.withLock { $0.statusUpdates.append((id, status.rawValue)) }
    }

    var deferrals: [DeferralRecord] { state.withLock { $0.deferrals } }
    func deferWithoutRetry(
        id: Int64, until: Date, freshFileSize: Int64, freshFileMtime: Double?, clearFileIdentity: Bool
    ) throws {
        state.withLock {
            $0.deferrals.append(
                DeferralRecord(
                    id: id, until: until, freshFileSize: freshFileSize, freshFileMtime: freshFileMtime,
                    clearFileIdentity: clearFileIdentity
                )
            )
            $0.statusUpdates.append((id, QueueStatus.pending.rawValue))
        }
    }

    func setSkipped(id: Int64, reason: String) throws {
        state.withLock { $0.statusUpdates.append((id, QueueStatus.skipped.rawValue)) }
    }

    func setTerminalFailure(id: Int64, error: String) throws {
        state.withLock { $0.statusUpdates.append((id, QueueStatus.failed.rawValue)) }
    }

    func releaseClaims(ids: [Int64], settledFor: Double) throws {}

    func resetAllFailures() throws {
        // Mock implementation
    }

    func deleteItem(id: Int64) throws {}
    func deletePendingOrFailed(path: String) throws {}
    func deletePendingOrFailed(underDirectory directory: String) throws {}
    func count(status: QueueStatus?) throws -> Int { return 0 }
    func resetAllProcessingItems() {}
    var resetExpiredLeasesCalls: [Double] { state.withLock { $0.resetExpiredLeasesCalls } }
    func resetExpiredLeases(leaseTimeout: Double) {
        state.withLock { $0.resetExpiredLeasesCalls.append(leaseTimeout) }
    }
    func retryItem(id: Int64) throws {}
    func fetchAwaitingConfirmation(limit: Int) throws -> [QueueItem] { [] }
    func setAwaitingConfirmation(id: Int64, taskID: String) throws {}
    func setAwaitingConfirmationByChecksum(id: Int64) throws {}
    func setTaskID(id: Int64, taskID: String?) throws {}
    func setDocumentID(id: Int64, documentID: Int?) throws {}
    func setConfirmationPollAfter(id: Int64, date: Date) throws {}

    func setFileHash(id: Int64, hash: String) throws {}
    
    func fileHashExists(_ hash: String) throws -> Bool {
        state.withLock { $0.existingHashes.contains(hash) }
    }

    func isChecksumRemote(_ hash: String) -> Bool {
        return false
    }
    
    func replaceRemoteManifest(checksums: [String: Int]) throws {}

    func upsertTagCache(tags: [String: Int]) throws {}

    func getDoneFilesLookup() throws -> [String: DoneFileIdentity] { return [:] }
    func getHistory(limit: Int) throws -> [QueueItem] { return [] }
    func getStats() throws -> UploadStats {
        // swiftlint:disable:next line_length
        return UploadStats(totalUploaded: 0, totalFailed: 0, totalSkipped: 0, totalPending: 0, totalBytes: 0, avgRetries: 0, retryBacklog: 0, oldestPendingAgeSeconds: nil, lastSuccessfulUploadAt: nil)
    }
    func getDailyUploads(days: Int) throws -> [DailyUploadCount] { return [] }
    func clearUploadHistory() throws {}
    func deleteUploads(status: QueueStatus) throws {}
    func deleteUploads(ids: [Int64]) throws {}
    func clearAllHashes() throws {}
    func pruneHistory(olderThanDays days: Int) throws {}
    func pruneHistory(limit: Int) throws {}
}

actor MockUploadClient: PaperlessUploading {
    var uploadedPaths: [String] = []
    var uploadError: Error?
    var liveHashChecks: [(String, URL)] = []
    var hashExistsRemotely = false
    private var onHashCheck: (@MainActor @Sendable () async -> Void)?
    func setOnHashCheck(_ action: @escaping @MainActor @Sendable () async -> Void) { onHashCheck = action }

    func setUploadError(_ error: Error?) {
        uploadError = error
    }

    func setHashExistsRemotely(_ exists: Bool) {
        hashExistsRemotely = exists
    }

    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {}
    
    private(set) var fetchRemoteManifestCalls: [URL] = []
    var manifestError: Error?
    func setManifestError(_ error: Error?) { manifestError = error }
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] {
        fetchRemoteManifestCalls.append(baseURL)
        if let manifestError { throw manifestError }
        return [:]
    }
    
    func fetchRemoteTags(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws -> [String: Int] {
        return [:]
    }
    
    nonisolated func computeSHA256(url: URL) throws -> String {
        return try ChecksumUtility.computeSHA256(url: url)
    }

    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool {
        liveHashChecks.append((hash, baseURL))
        await onHashCheck?()
        return hashExistsRemotely
    }

    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState { .unknown }

    func upload(
        filePath: String,
        routing: SyncRoutingDecision,
        uploadConfig: UploadConfig,
        timeout: TimeInterval?,
        progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt {
        if let uploadError {
            throw uploadError
        }
        uploadedPaths.append(filePath)
        progressHandler?(UploadProgress(filename: URL(fileURLWithPath: filePath).lastPathComponent, bytesSent: 1, totalBytes: 1))
        return receipt
    }

    /// What the fake server reports back about storage. Defaults to a confirmed upload so the
    /// existing tests describe a server that stored the document.
    var receipt = UploadReceipt(taskID: "mock-task", confirmation: .confirmed(documentID: 1))

    func setReceipt(_ newReceipt: UploadReceipt) {
        receipt = newReceipt
    }

    func recordedLiveHashChecks() -> [(String, URL)] {
        liveHashChecks
    }
}

extension SyncRepositoryProtocol {
    /// Default for doubles that have no rows to delete.
    func deleteNeverSent(where matches: (String) -> Bool) throws {}
}

struct MockNotifier: NotificationSending {
    func notifySuccess(filename: String, mode: NotificationMode, enabled: Bool) {}
    func notifyFailure(filename: String, error: String, mode: NotificationMode, enabled: Bool) {}
    func notifyDuplicate(filename: String, mode: NotificationMode, enabled: Bool) {}
}

struct MockRuntimeConfigProvider: SyncRuntimeConfigProviding {
    let config: SyncRuntimeConfig

    func currentSyncRuntimeConfig() async -> SyncRuntimeConfig {
        config
    }
}

actor MockProgressReporter: SyncProgressReporting {
    private(set) var syncingTransitions: [Bool] = []
    private(set) var progressEvents = 0
    private(set) var authPauseTransitions: [Bool] = []
    private(set) var engineStalledTransitions: [Bool] = []

    func setSyncing(_ isSyncing: Bool) async {
        syncingTransitions.append(isSyncing)
    }

    func setUploadProgress(_ progress: UploadProgress?) async {
        if progress != nil {
            progressEvents += 1
        }
    }

    func setAuthPauseActive(_ isActive: Bool) async {
        authPauseTransitions.append(isActive)
    }

    func setEngineStalled(_ isStalled: Bool) async {
        engineStalledTransitions.append(isStalled)
    }

    func recordedTransitions() -> [Bool] {
        syncingTransitions
    }

    func recordedProgressEvents() -> Int {
        progressEvents
    }

    func recordedAuthPauseTransitions() -> [Bool] {
        authPauseTransitions
    }

    func recordedEngineStalledTransitions() -> [Bool] {
        engineStalledTransitions
    }
}
