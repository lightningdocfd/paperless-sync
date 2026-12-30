// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import OSLog
import PaperlessSyncShared

/// Recursive file system monitor using FSEvents (kernel-level, low power).
/// Replaces DispatchSource which only monitors shallow changes.
@MainActor
@Observable
class FileMonitor {
    var isRunning = false
    var hasPermissionError = false
    /// True when `FSEventStreamCreate` itself failed (the paths were readable but the OS gave no
    /// stream). Distinct from `hasPermissionError`; surfaces as a pause reason.
    var streamCreationFailed = false

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    /// "Upload existing files" scans by folder path.
    @ObservationIgnored var uploadScans: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var resyncTask: Task<Void, Never>?
    /// Identifies the current `resyncTask`, so a finished older task never clears a newer one.
    @ObservationIgnored private var resyncGeneration = 0
    /// Told whether the latest startup scan of every configured root finished cleanly (false while it runs or after a failure).
    @ObservationIgnored var onScanCompletionChanged: (@MainActor (Bool) -> Void)?
    /// Delay before a dropped-events rescan starts, letting the burst finish.
    @ObservationIgnored var resyncDelay: Duration = .seconds(2)
    /// Set once a stop discarded events that were never recorded; stays set for the session.
    @ObservationIgnored private var discardedUncommittedEvents = false
    /// Starts a created stream and reports whether it began delivering events; replaced in tests to force a failure.
    @ObservationIgnored var streamStarter: (FSEventStreamRef) -> Bool = { FSEventStreamStart($0) }
    /// Set when a dropped-events signal arrives while a resync scan is already running.
    @ObservationIgnored private var resyncPending = false
    @ObservationIgnored private var subtreeTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSubtrees: Set<String> = []

    let syncSettings: SyncSettings
    let syncRepo: any SyncRepositoryProtocol
    let permissionManager: PermissionManager
    let fileScanner: any FileScannerProtocol

    init(dependencies: FileMonitorDependencies) {
        self.syncSettings = dependencies.syncSettings
        self.syncRepo = dependencies.syncRepo
        self.permissionManager = dependencies.permissionManager
        self.fileScanner = dependencies.fileScanner
    }

    /// Tears down the FSEvents stream and the intake if the monitor is released without
    /// `stopMonitoring()`. Only touches the nonisolated session box, so no hop is required.
    deinit {
        session.teardown()
    }

    // SAFETY: all stored properties are `let`s of `Sendable` types, so the FSEvents callback can
    // read them from the FSEvents dispatch queue without synchronisation.
    private final class StreamContext: Sendable {
        let exclusions: ExclusionEvaluator
        /// Watch roots as configured and symlink-resolved; hidden components are judged below them.
        let watchRoots: [String]
        let intake: FileEventIntake
        /// Invoked when FSEvents reports that it could not deliver individual events. See
        /// `requestResyncAfterDroppedEvents()`.
        let requestResync: @Sendable () -> Void
        /// Invoked when FSEvents reports a file was removed, so a queue row that never started
        /// uploading (or already failed) does not sit there claiming a file that is gone.
        let removeStalePath: @Sendable (String) -> Void
        /// Invoked when a directory was renamed or removed away, to drop queue rows beneath it.
        let removeStalePrefix: @Sendable (String) -> Void
        /// Invoked when a directory is created or renamed into a watch root, to scan its contents.
        let scanSubtree: @Sendable (String) -> Void

        init(
            exclusions: ExclusionEvaluator,
            watchRoots: [String],
            intake: FileEventIntake,
            requestResync: @escaping @Sendable () -> Void,
            removeStalePath: @escaping @Sendable (String) -> Void,
            removeStalePrefix: @escaping @Sendable (String) -> Void,
            scanSubtree: @escaping @Sendable (String) -> Void
        ) {
            self.exclusions = exclusions
            self.watchRoots = watchRoots
            self.intake = intake
            self.requestResync = requestResync
            self.removeStalePath = removeStalePath
            self.removeStalePrefix = removeStalePrefix
            self.scanSubtree = scanSubtree
        }
    }
    // Context is now managed by FSEvents retain/release callbacks

    /// Owns the resources that must survive outside actor isolation: the FSEvents stream (whose
    /// dispatch queue and context are released with it) and the intake that receives its events.
    ///
    /// SAFETY: mutated only from the MainActor (`startMonitoring`/`stopMonitoring`) and read once
    /// from `deinit`, which runs after the final reference is gone, so no concurrent access exists.
    private final class MonitorSession: @unchecked Sendable {
        var stream: FSEventStreamRef?
        var intake: FileEventIntake?

        func teardown() {
            // Closing the intake stops queued events from reaching the database.
            intake?.shutdown()
            intake = nil

            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    private let session = MonitorSession()

    @ObservationIgnored private var capturedRules = ExclusionRules()
    @ObservationIgnored private var capturedWatchPaths: [String] = []

    /// The cutoff of the scan that starting, or restarting after a rule change, runs.
    private(set) var lastScanThreshold: Date?

    func startMonitoring(scanThreshold: Date? = nil) {
        stopMonitoring()
        // Cleared before the early returns, so a later rescan never walks a removed folder.
        capturedWatchPaths = []
        if let scanThreshold { lastScanThreshold = scanThreshold }

        syncSettings.recordResolvedSpellings(of: syncSettings.watchPaths)
        let paths = Self.canonicalRoots(syncSettings.watchPaths)
        // An unavailable folder is still watched, so its refused files are kept for its return.
        syncRepo.notifications.capacity.forgetRefused(outside: paths + Self.canonicalRoots(syncSettings.unavailableWatchPaths))
        guard !paths.isEmpty else {
            Logger.info("No watch paths configured", log: .fileMonitor)
            onScanCompletionChanged?(true)
            return
        }

        // Capture config values for use in nonisolated callbacks
        capturedRules = syncSettings.exclusionRules

        Logger.info("Starting FSEvents monitor for \(paths.count) paths", log: .fileMonitor)

        let validPaths = validatePaths(paths)
        onScanCompletionChanged?(false)
        guard !validPaths.isEmpty else { return }

        capturedWatchPaths = validPaths
        setupEventStream(validPaths: validPaths)

        // Trigger scan
        Logger.info("Triggering scan of watched folders (Threshold: \(String(describing: scanThreshold)))...", log: .fileMonitor)

        // Capture values into local variables for the Task closure to capture
        let currentExclusions = ExclusionEvaluator(rules: capturedRules, watchRoots: validPaths)

        // Cancel previous scan if any
        scanTask?.cancel()

        let scanner = fileScanner
        let repo = syncRepo
        let hashDedup = effectiveHashDedup
        let allRootsValid = validPaths.count == paths.count
        scanTask = Task {
            let allSucceeded = await withTaskGroup(of: Bool.self) { group in
                for path in validPaths {
                    group.addTask {
                        if Task.isCancelled { return false }
                        let url = URL(fileURLWithPath: path)
                        // Bounded here, not in the scanner: a rescan the user asks for keeps its own cutoff.
                        return await scanner.scanDirectoryReportingSuccess(
                            path: url,
                            exclusions: currentExclusions,
                            initialStatus: .pending,
                            threshold: WatchRootEnrollment.bounded(scanThreshold, root: path),
                            repository: repo,
                            bypassDebounce: true,
                            enableLocalHashDedup: hashDedup
                        )
                    }
                }
                var all = true
                for await ok in group where !ok { all = false }
                return all
            }
            // A folder removed during the scan was still queued by it.
            await self.syncSettings.dropRemovedUploads(from: repo)
            // A dead stream leaves later events unseen, so only a running stream lets the scan certify coverage.
            if allSucceeded, allRootsValid, !Task.isCancelled, self.isRunning { self.onScanCompletionChanged?(true) }
        }
    }

    private func validatePaths(_ paths: [String]) -> [String] {
        var foundPermissionError = false
        let validPaths = paths.filter { path in
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            if !exists {
                Logger.error("Path does not exist: \(Logger.maskPath(path))", log: .fileMonitor)
                return false
            }
            if !FileManager.default.isReadableFile(atPath: path) {
                Logger.error(
                    "No read permission for path: \(Logger.maskPath(path)) (Check App Sandbox / Full Disk Access)",
                    log: .fileMonitor
                )
                foundPermissionError = true
                return false
            }
            return true
        }

        self.hasPermissionError = foundPermissionError
        return validPaths
    }

    private func setupEventStream(validPaths: [String]) {
        let cfPaths = validPaths as CFArray
        let intake = FileEventIntake(syncRepo: syncRepo, resync: { [weak self] in
            Task { @MainActor in self?.requestResyncAfterDroppedEvents() }
        })

        // Create context that is retained by FSEvents
        let repo = syncRepo
        let context1 = StreamContext(
            exclusions: ExclusionEvaluator(rules: capturedRules, watchRoots: validPaths),
            watchRoots: validPaths,
            intake: intake,
            requestResync: { [weak self] in
                Task { @MainActor in self?.requestResyncAfterDroppedEvents() }
            },
            removeStalePath: Self.staleRowRemover(repo, directory: false),
            removeStalePrefix: Self.staleRowRemover(repo, directory: true),
            scanSubtree: { [weak self] path in
                Task { @MainActor in self?.requestSubtreeScan(path) }
            }
        )
        let info = Unmanaged.passRetained(context1).toOpaque()

        var context = FSEventStreamContext(
            version: 0,
            info: info,
            retain: nil, // Already retained above
            release: Self.releaseCallback,
            copyDescription: nil
        )

        guard let stream = FSEventStreamCreate(
            nil,
            Self.streamCallback,
            &context,
            cfPaths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0, // Latency: 1 second coalescing (low power)
            Self.streamCreateFlags // FileEvents, CF types, NoDefer (latency handled by Create)
        ) else {
            // FSEvents never took ownership, so its release callback will never run — balance the
            // `passRetained` above by hand, otherwise the context leaks for the process lifetime.
            Unmanaged<StreamContext>.fromOpaque(info).release()
            intake.shutdown()
            isRunning = false
            streamCreationFailed = true
            Logger.error("Failed to create FSEvents stream for \(validPaths.count) paths — monitoring is inactive", log: .fileMonitor)
            return
        }

        session.stream = stream
        session.intake = intake
        let dispatchQueue = DispatchQueue(label: "com.paperlesssync.fsevents", qos: .utility)
        FSEventStreamSetDispatchQueue(stream, dispatchQueue)
        guard streamStarter(stream) else {
            session.teardown()
            (isRunning, streamCreationFailed) = (false, true)
            Logger.error("FSEvents stream failed to start for \(validPaths.count) paths — monitoring is inactive", log: .fileMonitor)
            return
        }
        isRunning = true
        streamCreationFailed = false
        Logger.info("FSEvents monitor started — Watching NEW/MOVED files only (ignoring modifications)", log: .fileMonitor)
    }

    /// C callback invoked on the FSEvents dispatch queue. Captures nothing; all state arrives
    /// through the stream context.
    /// `nonisolated`: FSEvents invokes this on its own dispatch queue while tearing the stream
    /// down, inside `FSEventStreamRelease`. Written inline in the `@MainActor` `setupEventStream`
    /// it inherited main-actor isolation, so under the Swift 6 language mode the compiler emitted
    /// a runtime executor check that trapped in `_dispatch_assert_queue_fail` on teardown.
    private nonisolated static let releaseCallback: @convention(c) (UnsafeRawPointer?) -> Void = { info in
        guard let info else { return }
        Unmanaged<StreamContext>.fromOpaque(info).release()
    }

    private nonisolated static let streamCallback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
        guard let info else { return }
        // Get unretained reference (retained by stream)
        let context = Unmanaged<StreamContext>.fromOpaque(info).takeUnretainedValue()

        let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()

        for idx in 0..<numEvents {
            let flags = eventFlags[idx]
            guard let cfPath = CFArrayGetValueAtIndex(paths, idx) else { continue }
            // Safely cast void* to String (bridged from CFString)
            let path = Unmanaged<CFString>.fromOpaque(cfPath).takeUnretainedValue() as String

            // FSEvents is allowed to give up on per-file granularity. When its user-space or
            // kernel buffer overflows — a large copy into a watch folder, a slow consumer, a
            // volume remount — it coalesces the burst into a single directory-level event and
            // asks the client to walk the tree itself. These events carry ItemIsDir, so the
            // per-file filter below discards them: without this branch every file in that burst
            // would be silently skipped until the next launch or a manual scan.
            if FileMonitor.watchRootWentAway(flags: flags, exists: FileManager.default.fileExists(atPath: path)) {
                context.removeStalePrefix(path)
            }
            if FileMonitor.signalsLostEvents(flags) {
                Logger.warning(
                    "FSEvents reported dropped events under \(Logger.maskPath(path)); rescanning watch paths",
                    log: .fileMonitor
                )
                context.requestResync()
                continue
            }

            let isFile = (flags & UInt32(kFSEventStreamEventFlagItemIsFile)) != 0
            let isCreated = (flags & UInt32(kFSEventStreamEventFlagItemCreated)) != 0
            let isRenamed = (flags & UInt32(kFSEventStreamEventFlagItemRenamed)) != 0
            let isModified = (flags & UInt32(kFSEventStreamEventFlagItemModified)) != 0
            let isRemoved = (flags & UInt32(kFSEventStreamEventFlagItemRemoved)) != 0

            // An atomic "safe save" (write to a temp file, then rename over the original) can
            // coalesce into a single event for the final path carrying Removed together with
            // Renamed and neither Created nor Modified — FSEvents reporting that the old inode at
            // this path is gone AND new content arrived via rename, in the same latency window.
            // Only treat this as a deletion when Renamed is not also claiming the path as the
            // file's new home; otherwise a safe-saved file would be dropped from the queue instead
            // of being picked up with its new content.
            if isFile && isRemoved && !isCreated && !isModified && !isRenamed {
                context.removeStalePath(path)
                continue
            }

            // A directory renamed or created into a watch root arrives as one directory event with
            // no per-file events beneath it, so its contents are scanned explicitly.
            let isDir = (flags & UInt32(kFSEventStreamEventFlagItemIsDir)) != 0
            if FileMonitor.directoryGone(
                isDirectory: isDir, flags: flags, exists: FileManager.default.fileExists(atPath: path)) {
                context.removeStalePrefix(path)
                continue
            }
            if FileMonitor.directoryEventNeedsScan(isDirectory: isDir, flags: flags) {
                if !FileMonitor.pathHasHiddenComponent(path, watchRoots: context.watchRoots),
                    !FileMonitor.pathIsSymbolicLink(path), !context.exclusions.shouldExcludeDirectory(path: path) {
                    context.scanSubtree(path)
                }
                continue
            }

            // A renamed-away file reports Renamed at its old path; drop its queue row once gone.
            if FileMonitor.renamedAwayFile(isFile: isFile, flags: flags, exists: FileManager.default.fileExists(atPath: path)) {
                context.removeStalePath(path)
                continue
            }

            // Allow Created, Renamed, OR Modified.
            if isFile && (isCreated || isRenamed || isModified || FileMonitor.isPlaceholderMetadataChange(flags: flags, path: path)) {
                // Read the configuration from the context, which is Sendable.
                FileMonitor.handleFileEventStatic(
                    path: path, exclusions: context.exclusions, watchRoots: context.watchRoots, intake: context.intake
                )
            }
        }
    }

    /// True when FSEvents is telling us it could not deliver individual events for this path and
    /// the client is responsible for reconciling the directory itself.
    /// `nonisolated`: a pure predicate over the flag word, called from the FSEvents dispatch queue.
    nonisolated static func signalsLostEvents(_ flags: FSEventStreamEventFlags) -> Bool {
        let resyncFlags = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
            | UInt32(kFSEventStreamEventFlagUserDropped)
            | UInt32(kFSEventStreamEventFlagKernelDropped)
            | UInt32(kFSEventStreamEventFlagRootChanged)
            | UInt32(kFSEventStreamEventFlagMount)
        return (flags & resyncFlags) != 0
    }

    /// Scans a directory that appeared inside a watch root. Coalesced: events within the settle
    /// window share one task, and the debounce is honoured so a half-copied tree is not claimed.
    private func requestSubtreeScan(_ path: String) {
        pendingSubtrees.insert(path)
        guard subtreeTask == nil else { return }
        subtreeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            let paths = self.pendingSubtrees
            self.pendingSubtrees.removeAll()
            self.subtreeTask = nil
            let exclusions = ExclusionEvaluator(rules: self.capturedRules, watchRoots: self.capturedWatchPaths)
            let scanner = self.fileScanner
            let repo = self.syncRepo
            await Self.scanSubtrees(
                paths, scanner: scanner, exclusions: exclusions, repository: repo,
                enableLocalHashDedup: self.effectiveHashDedup, watchRoots: self.capturedWatchPaths
            )
        }
    }

    func stopMonitoring() {
        // Cancel background scanning
        scanTask?.cancel()
        scanTask = nil
        resyncTask?.cancel()
        resyncTask = nil
        resyncGeneration += 1
        resyncPending = false
        subtreeTask?.cancel()
        subtreeTask = nil
        pendingSubtrees.removeAll()

        // Stops the stream and discards any events still queued for ingestion
        if session.intake?.hasUncommittedEvents == true { discardedUncommittedEvents = true }
        session.teardown()
        isRunning = false
        hasPermissionError = false
        // `startMonitoring()` calls this first, then returns early — without ever reaching
        // `setupEventStream()` — when `watchPaths` is empty or every path fails validation
        // (missing, unreadable). Neither of those paths touches `streamCreationFailed`, so a flag
        // set true by a genuine (rare, OS-level) FSEventStreamCreate failure stayed true forever
        // once the user removed the offending folder or cleared all watch folders — the status
        // menu kept reading "Monitor Error" with no stream creation ever having been attempted
        // since, stuck until relaunch. There is no stream at all once we get here, so "stream
        // creation failed" cannot still apply; a later `setupEventStream()` call sets this
        // correctly for itself either way.
        streamCreationFailed = false
    }
}

extension FileMonitor {
    /// True when accepted file events have not reached the queue (live, or discarded by an earlier stop).
    var hasUncommittedEvents: Bool { discardedUncommittedEvents || session.intake?.hasUncommittedEvents == true }

    /// Walks the watch paths after FSEvents admitted it lost events. Coalesced: a dropped burst
    /// arrives as many events at once, and one full reconcile answers all of them. The short delay
    /// lets the burst finish so the scan sees the settled tree rather than a half-finished copy.
    func requestResyncAfterDroppedEvents() {
        guard resyncTask == nil else { return resyncPending = true }
        resyncGeneration += 1
        let generation = resyncGeneration
        let delay = resyncDelay
        resyncTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            // Unlike a manual "scan now" or the startup scan, this resync was not requested by the
            // user and has no reason to believe every file it finds is finished being written — a
            // dropped-events burst can include a file that is still mid-copy. Do not bypass the
            // debounce here, so a partial file gets the normal settle window before it is claimed.
            repeat {
                self.resyncPending = false
                // The startup cutoff applies, so skipped files stay out; files a full queue refused still pass it.
                await self.forceScan(
                    threshold: self.lastScanThreshold, bypassDebounce: false,
                    watchPaths: self.capturedWatchPaths, rules: self.capturedRules, boundedByRestore: true
                )
            } while self.resyncPending && !Task.isCancelled
            if self.resyncGeneration == generation { self.resyncTask = nil }
        }
    }
}

extension FileMonitor {
    // periphery:ignore - test hook: returns once the current startup scan has finished
    /// Awaits the running startup scan, if any.
    func waitForScanForTesting() async { await scanTask?.value }
}
