// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import OSLog
import PaperlessSyncShared
import Synchronization

/// Protocol defining directory scanning capabilities.
protocol FileScannerProtocol: Sendable {
    // swiftlint:disable:next function_parameter_count
    func scanDirectory(
        path: URL,
        exclusions: ExclusionEvaluator,
        initialStatus: QueueStatus,
        threshold: Date?,
        repository: any SyncRepositoryProtocol,
        bypassDebounce: Bool,
        enableLocalHashDedup: Bool
    ) async

    // Like `scanDirectory`, returning false when the walk was cancelled, could not start, or failed to record a batch.
    // swiftlint:disable:next function_parameter_count
    func scanDirectoryReportingSuccess(
        path: URL,
        exclusions: ExclusionEvaluator,
        initialStatus: QueueStatus,
        threshold: Date?,
        repository: any SyncRepositoryProtocol,
        bypassDebounce: Bool,
        enableLocalHashDedup: Bool
    ) async -> Bool
}

extension FileScannerProtocol {
    // swiftlint:disable:next function_parameter_count
    func scanDirectoryReportingSuccess(
        path: URL,
        exclusions: ExclusionEvaluator,
        initialStatus: QueueStatus,
        threshold: Date?,
        repository: any SyncRepositoryProtocol,
        bypassDebounce: Bool,
        enableLocalHashDedup: Bool
    ) async -> Bool {
        await scanDirectory(
            path: path, exclusions: exclusions, initialStatus: initialStatus, threshold: threshold,
            repository: repository, bypassDebounce: bypassDebounce, enableLocalHashDedup: enableLocalHashDedup
        )
        return true
    }
}

/// Responsible for crawling the file system and identifying files for synchronization.
struct FileScanner: FileScannerProtocol {
    private let placeholders: CloudPlaceholderGate
    private let enrolledAt: @Sendable (String) -> Date

    init(
        placeholders: CloudPlaceholderGate = CloudPlaceholderGate(),
        enrolledAt: @escaping @Sendable (String) -> Date = { WatchRootEnrollment.date(for: $0) }
    ) {
        self.placeholders = placeholders
        self.enrolledAt = enrolledAt
    }

    /// Everything about a scan that does not change from one file to the next.
    ///
    /// Threaded through as one value rather than seven parallel arguments: they are established
    /// once when the scan starts, and passing them individually made it possible to get the order
    /// wrong between two same-typed arguments with no compiler complaint.
    private struct ScanContext {
        let doneLookup: [String: DoneFileIdentity]
        let exclusions: ExclusionEvaluator
        let repository: any SyncRepositoryProtocol
        let initialStatus: QueueStatus
        let threshold: Date?
        /// When the scan began, paired with `maxHashTime` to cap total time spent hashing.
        let startTime: Date
        let maxHashTime: TimeInterval
        /// Hash files and skip those whose content already has a local `done` row.
        let enableLocalHashDedup: Bool
        /// The deferral seen for each former placeholder in this scan, cleared only once its file is queued.
        let deferrals = DeferralLog()
    }

    /// Observations shared by the scan's batches; a class because `Mutex` cannot live in a copied struct.
    private final class DeferralLog: Sendable {
        let seen = Mutex<[String: CloudPlaceholderGate.Observation]>([:])
    }

    private func decideFile(url: URL, folderArrival: Date, context: ScanContext) -> ScannedFile? {
        guard let res = try? url.resourceValues(forKeys: [
                .isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey, .creationDateKey,
                .contentModificationDateKey, .addedToDirectoryDateKey
              ]),
              res.isSymbolicLink != true,
              res.isRegularFile == true else { return nil }

        let pathStr = url.path
        let fileSize = Int64(res.fileSize ?? 0)
        let fileMtime = res.contentModificationDate?.timeIntervalSince1970

        // A file is unchanged only when both size AND mtime match the last-known-done identity.
        // A `nil` stored mtime (legacy row) or `nil` file mtime alone must NOT count as "changed" —
        // it mirrors the NULL semantics in `QueueRepository.addFilesWithStatusSQL`. Compare mtimes
        // with a small tolerance since the DB stores `timeIntervalSince1970` doubles that can lose
        // float precision on round-trip.
        if Self.isUnchangedSinceLastDone(pathStr: pathStr, fileSize: fileSize, fileMtime: fileMtime, context: context) {
            return nil
        }
        guard !context.exclusions.shouldExclude(path: pathStr) else { return nil }
        guard FileManager.default.isReadableFile(atPath: pathStr) else { return nil }
        // Finder/`mv` preserve mtime, so a file dropped into the watch folder while the app was
        // closed can carry a modification date that predates the last run. Use whichever date is most
        // recent among the file's three and its folders' arrival, so the drop itself is never missed.
        let candidateDates = [res.contentModificationDate, res.creationDate, res.addedToDirectoryDate, folderArrival].compactMap { $0 }
        // The cutoff applies first, so a placeholder the user chose to skip is never remembered.
        // A file the full queue refused was already chosen for upload, so it passes like a deferred placeholder.
        let isOwed = placeholders.deferred.contains(pathStr) || context.repository.notifications.capacity.wasRefused(pathStr)
        guard Self.passesCutoff(candidateDates.max() ?? .distantPast, isOwed, context.threshold) else { return nil }
        guard isLocalAndUploadable(pathStr, context: context) else { return nil }

        // Paperless-ngx rejects an empty upload (4xx), which would otherwise become a terminal
        // `failed` row and a failure notification on every scan that rediscovers it. Skip it at
        // intake instead — the upsert above re-evaluates on every scan/event, so a file that later
        // grows past zero bytes is picked back up as a genuine content change (`changed` in
        // `QueueRepository.addFilesWithStatusSQL`) and un-skipped automatically.
        guard fileSize > 0 else {
            return ScannedFile(
                path: pathStr, size: fileSize, status: .skipped, hash: nil, mtime: fileMtime,
                skippedReason: "Empty file"
            )
        }

        var status = context.initialStatus
        var hash: String?
        var skippedReason: String?
        if context.enableLocalHashDedup, Date().timeIntervalSince(context.startTime) < context.maxHashTime,
           let computed = try? ChecksumUtility.computeSHA256(path: pathStr) {
            hash = computed
            if (try? context.repository.fileHashExists(computed)) == true {
                status = .skipped
                skippedReason = DuplicateReason.localHash
            }
        }
        return ScannedFile(
            path: pathStr, size: fileSize, status: status, hash: hash, mtime: fileMtime,
            skippedReason: skippedReason
        )
    }

    /// False for an undownloaded cloud placeholder and for a file whose type is switched off or not supported.
    private func isLocalAndUploadable(_ path: String, context: ScanContext) -> Bool {
        // Hashing or uploading a placeholder would download it; a later scan or event picks it up once it is local.
        let observation = placeholders.observe(path)
        guard observation.state != .placeholder else {
            Logger.debug("Skipping a cloud placeholder that is not downloaded: \(Logger.maskPath(path))", log: .fileMonitor)
            return false
        }
        if let reason = context.exclusions.typeReason(for: context.exclusions.probe(path: path)) {
            // A switched-off kind stays deferred, so turning it on picks the file up despite its old dates.
            if reason == .unsupportedType { placeholders.accountedFor(path, observation) }
            return false
        }
        if observation.state == .formerPlaceholder { context.deferrals.seen.withLock { $0[path] = observation } }
        return true
    }

    /// A file newer than the cutoff passes, and so does one already owed an upload, whatever its dates.
    private static func passesCutoff(_ referenceDate: Date, _ isOwed: Bool, _ threshold: Date?) -> Bool {
        guard let threshold else { return true }
        return isOwed || referenceDate >= threshold
    }

    /// True when `pathStr` already matches the last-known-`done` identity in `context.doneLookup`
    /// — split out of `decideFile` to keep that function's branching within the lint budget.
    private static func isUnchangedSinceLastDone(
        pathStr: String, fileSize: Int64, fileMtime: Double?, context: ScanContext
    ) -> Bool {
        guard let identity = context.doneLookup[pathStr], identity.size == fileSize else { return false }
        guard let storedMtime = identity.mtime, let fileMtime else { return true }
        return abs(storedMtime - fileMtime) < 0.001
    }

    /// Performs a recursive scan of the specified directory.
    func scanDirectory(
        path: URL,
        exclusions: ExclusionEvaluator,
        initialStatus: QueueStatus,
        threshold: Date?,
        repository: any SyncRepositoryProtocol,
        bypassDebounce: Bool = true,
        enableLocalHashDedup: Bool = false
    ) async {
        _ = await scanDirectoryReportingSuccess(
            path: path, exclusions: exclusions, initialStatus: initialStatus, threshold: threshold,
            repository: repository, bypassDebounce: bypassDebounce, enableLocalHashDedup: enableLocalHashDedup
        )
    }

    /// Scans a directory; false when it was cancelled, could not be enumerated, or a batch failed to save.
    func scanDirectoryReportingSuccess(
        path: URL,
        exclusions: ExclusionEvaluator,
        initialStatus: QueueStatus,
        threshold: Date?,
        repository: any SyncRepositoryProtocol,
        bypassDebounce: Bool = true,
        enableLocalHashDedup: Bool = false
    ) async -> Bool {
        guard FileManager.default.isReadableFile(atPath: path.path) else {
            Logger.error("Cannot scan unreadable or missing path: \(Logger.maskPath(path.path))", log: .fileMonitor)
            return false
        }
        var succeeded = true
        let startTime = Date()
        let maxHashTime: TimeInterval = 10.0 // Don't spend more than 10s hashing during scan
        
        // Fast path: Load all 'done' files into memory once (Path -> Size)
        let context = ScanContext(
            doneLookup: (try? repository.getDoneFilesLookup()) ?? [:],
            exclusions: exclusions,
            repository: repository,
            initialStatus: initialStatus,
            threshold: threshold,
            startTime: startTime,
            maxHashTime: maxHashTime,
            enableLocalHashDedup: enableLocalHashDedup
        )
        
        guard let enumerator = FileManager.default.enumerator(
            at: path,
            includingPropertiesForKeys: [
                .isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey, .creationDateKey,
                .contentModificationDateKey, .addedToDirectoryDateKey
            ],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            Logger.error("Failed to create enumerator for path: \(Logger.maskPath(path.path))", log: .fileMonitor)
            return false
        }

        var fileBatch: [ScannedFile] = []
        // Only a scan with a cutoff needs folder arrivals, and those are always over a watch root.
        var folders = FolderArrivals(since: threshold == nil ? .distantPast : enrolledAt(path.path))
        let batchSize = 100

        while let fileURL = enumerator.nextObject() as? URL {
            // Check cancellation periodically
            if Task.isCancelled { return false }

            folders.visit(level: enumerator.level)
            let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .addedToDirectoryDateKey])
            if values?.isDirectory == true {
                if context.exclusions.shouldPruneDirectory(path: fileURL.path) {
                    enumerator.skipDescendants()
                    continue
                }
                folders.enter(level: enumerator.level, added: values?.addedToDirectoryDate)
            }

            let folderArrival = folders.arrival(above: enumerator.level)
            autoreleasepool {
                if let entry = decideFile(url: fileURL, folderArrival: folderArrival, context: context) {
                    fileBatch.append(entry)
                }
            }
            
            if fileBatch.count >= batchSize {
                succeeded = commit(fileBatch, to: repository, bypassDebounce: bypassDebounce, context: context) && succeeded
                fileBatch.removeAll()
                await Task.yield()
            }
        }

        if !fileBatch.isEmpty {
            succeeded = commit(fileBatch, to: repository, bypassDebounce: bypassDebounce, context: context) && succeeded
        }
        succeeded = placeholders.deferred.save() && succeeded
        return succeeded && !Task.isCancelled
    }

    /// Saves a batch, then forgets the deferral of every former placeholder the queue accepted. A full
    /// queue stores what fits and names the rest, which keep their deferral; false means the batch was incomplete.
    private func commit(
        _ batch: [ScannedFile], to repository: any SyncRepositoryProtocol, bypassDebounce: Bool, context: ScanContext
    ) -> Bool {
        var refused = Set<String>()
        var complete = true
        do {
            _ = try repository.addFilesWithStatus(batch, bypassDebounce: bypassDebounce)
        } catch DatabaseError.queueFull(_, let refusedPaths) {
            // The repository already warned for this burst.
            refused = Set(refusedPaths)
            complete = false
        } catch {
            Logger.error("Failed to track batch of files: \(error.localizedDescription)", log: .fileMonitor)
            return false
        }
        for file in batch where !refused.contains(file.path) {
            if let seen = context.deferrals.seen.withLock({ $0.removeValue(forKey: file.path) }) {
                placeholders.accountedFor(file.path, seen)
            }
        }
        return complete
    }
}
