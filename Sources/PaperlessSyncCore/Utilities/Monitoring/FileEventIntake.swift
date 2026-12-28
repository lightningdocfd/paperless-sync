// SPDX-License-Identifier: GPL-3.0-only
//
//  FileEventIntake.swift
//  Backpressure-bounded, debounced ingestion of FSEvents file paths. Split out of
//  FileMonitor.swift to keep the main file within the file-length budget.
//

import Foundation
import PaperlessSyncShared
import Synchronization

/// Dedicated actor for ingesting file events with backpressure and stabilization.
///
/// FSEvents can deliver tens of thousands of events in a single burst. Events cross into the actor
/// through a fixed-capacity `AsyncStream` and are drained by a single worker that debounces a whole
/// batch at once, so a burst of N files costs a constant number of tasks and a bounded amount of
/// memory instead of one live task (and one debounce pair of `stat` calls) per file.
actor FileEventIntake {
    /// A file event waiting to be stabilized.
    private struct PendingEvent: Sendable {
        let path: String
        let exclusions: ExclusionEvaluator
    }

    /// Events buffered between the FSEvents queue and the intake worker. Beyond this the oldest
    /// events are dropped: those files are still picked up by the next folder scan.
    private static let bufferCapacity = 4096
    /// Distinct paths held for stabilization at once.
    private static let maxPendingPathsDefault = 4096
    /// Paths stabilized per debounce cycle.
    private static let batchSize = 512
    /// Default debounce window used to let a file finish being written.
    private static let defaultSettleDelay = Duration.milliseconds(500)
    /// Default second window used to confirm size/mtime stopped changing.
    private static let defaultConfirmDelay = Duration.milliseconds(200)
    /// Default delay before retrying files that were still growing.
    private static let defaultUnstableRetryDelay = Duration.seconds(5)
    /// Default minimum time a file's mtime must be in the past before it is trusted as finished
    /// writing, even if two `confirmDelay`-apart samples agreed. A writer that pauses briefly
    /// between bursts (a scanner, a network copy) can otherwise look stable for one confirm window
    /// while still being mid-write; requiring the mtime itself to be this old closes that gap.
    private static let defaultMinimumQuietPeriod: TimeInterval = 2.0

    private let syncRepo: any SyncRepositoryProtocol
    private let continuation: AsyncStream<PendingEvent>.Continuation
    private let settleDelay: Duration
    private let confirmDelay: Duration
    private let unstableRetryDelay: Duration
    private let minimumQuietPeriod: TimeInterval
    /// Cap on distinct paths held in `pending`.
    private let maxPendingPaths: Int
    /// Cap on distinct paths held in `unstable` for the next retry window.
    private let maxUnstablePaths: Int

    /// Paths awaiting stabilization, keyed by path so repeat events coalesce.
    private var pending: [String: ExclusionEvaluator] = [:]
    /// Insertion order of `pending`, so files are stabilized roughly first-in-first-out.
    private var pendingOrder: [String] = []
    /// Paths currently being stabilized — deduplicates events for in-flight files.
    private var inFlight = Set<String>()
    /// Events that arrived for an in-flight path, re-enqueued once that path finishes stabilizing.
    private var replay: [String: ExclusionEvaluator] = [:]
    /// Files that were still growing, retried as one coalesced group.
    private var unstable: [String: ExclusionEvaluator] = [:]
    private var drainTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var isShutDown = false
    /// Set synchronously by `shutdown()` so buffered events and in-flight work stop before the actor hops.
    private let stopped = Mutex(false)
    /// True once a dropped event has scheduled the resync for this burst; re-armed when the drain ends.
    private let overflowScheduled = Mutex(false)
    /// The stream consumer, kept so `shutdown()` can cancel it.
    private let consumerTask = Mutex<Task<Void, Never>?>(nil)
    private var isStopping: Bool { isShutDown || stopped.withLock { $0 } }
    private var droppedEventCount = 0
    /// Asks the owner for a full rescan; invoked once per burst of dropped events.
    private let resync: @Sendable () -> Void
    private let placeholders: CloudPlaceholderGate
    private var resyncRequested = false
    // periphery:ignore - test hook: reports the latched-resync state
    /// True while a resync request is latched awaiting the drain that re-arms it.
    var isResyncLatched: Bool { resyncRequested }

    // periphery:ignore - test hook: reports in-flight stabilization
    /// True while `path` is being stabilized.
    func isInFlight(_ path: String) -> Bool { inFlight.contains(path) }

    // periphery:ignore - test hook: reports held replay events
    /// True while an event for an in-flight `path` is held for replay.
    func hasPendingReplay(for path: String) -> Bool { replay[path] != nil }
    /// Paths accepted by `submit` and not yet recorded, vanished or excluded, with the time each was first seen.
    private let uncommitted = Mutex<[String: Date]>([:])
    /// True while an accepted event has not reached the queue, so discarding it would hide its file from the next launch's scan.
    nonisolated var hasUncommittedEvents: Bool { uncommitted.withLock { !$0.isEmpty } }
    /// Every dropped event in the current burst, from the stream buffer or the pending-set cap.
    private let dropCount = Mutex(0)
    /// `dropCount` when the last resync was requested; later drops mean that scan may have missed files.
    private var dropsAtResync = 0

    init(
        syncRepo: any SyncRepositoryProtocol,
        resync: @escaping @Sendable () -> Void = {},
        settleDelay: Duration = FileEventIntake.defaultSettleDelay,
        confirmDelay: Duration = FileEventIntake.defaultConfirmDelay,
        unstableRetryDelay: Duration = FileEventIntake.defaultUnstableRetryDelay,
        minimumQuietPeriod: TimeInterval = FileEventIntake.defaultMinimumQuietPeriod,
        maxPendingPaths: Int = FileEventIntake.maxPendingPathsDefault,
        maxUnstablePaths: Int? = nil,
        placeholders: CloudPlaceholderGate = CloudPlaceholderGate()
    ) {
        self.placeholders = placeholders
        self.syncRepo = syncRepo
        self.resync = resync
        self.settleDelay = settleDelay
        self.confirmDelay = confirmDelay
        self.unstableRetryDelay = unstableRetryDelay
        self.minimumQuietPeriod = minimumQuietPeriod
        self.maxPendingPaths = maxPendingPaths
        self.maxUnstablePaths = maxUnstablePaths ?? maxPendingPaths
        let (stream, continuation) = AsyncStream.makeStream(
            of: PendingEvent.self,
            bufferingPolicy: .bufferingNewest(Self.bufferCapacity)
        )
        self.continuation = continuation

        // Single long-lived consumer: moves buffered events into the pending set without sleeping,
        // so the FSEvents queue never blocks and the buffer keeps draining.
        let consumer = Task { [weak self] in
            for await event in stream {
                guard let self, !self.stopped.withLock({ $0 }), !Task.isCancelled else { break }
                await self.enqueue(path: event.path, exclusions: event.exclusions)
            }
            await self?.finishWork()
        }
        consumerTask.withLock { $0 = consumer }
    }

    deinit {
        // Ensures the consumer task cannot outlive the intake.
        stopped.withLock { $0 = true }
        continuation.finish()
    }

    /// Hands a file event to the intake from any thread without allocating a task.
    /// Events are dropped once the buffer is full — this is the backpressure bound.
    nonisolated func submit(path: String, exclusions: ExclusionEvaluator) {
        let result = continuation.yield(PendingEvent(path: path, exclusions: exclusions))
        if case .enqueued = result { uncommitted.withLock { $0[path] = $0[path] ?? Date() } }
        if case .dropped = result {
            dropCount.withLock { $0 += 1 }
            let first = overflowScheduled.withLock { scheduled in
                defer { scheduled = true }
                return !scheduled
            }
            if first { Task { await self.noteBufferOverflow() } }
        }
    }

    /// With no drain running nothing would re-arm the latch, so request the rescan without latching.
    func noteBufferOverflow() {
        if drainTask == nil {
            if !isStopping { resync() }
            dropCount.withLock { $0 = 0 }
            overflowScheduled.withLock { $0 = false }
        } else {
            requestResyncOnce()
        }
    }

    /// Stops accepting events and unwinds outstanding work. Safe to call from `deinit`.
    nonisolated func shutdown() {
        stopped.withLock { $0 = true }
        continuation.finish()
        consumerTask.withLock { $0?.cancel() }
    }

    /// Enqueues a file for ingestion.
    func enqueue(path: String, exclusions: ExclusionEvaluator) {
        guard !isStopping else { return }
        if inFlight.contains(path) {
            replay[path] = exclusions
            return
        }

        // Simple deduplication for rapidly recurring events on the same path
        if pending[path] != nil {
            pending[path] = exclusions
            return
        }

        guard pending.count < maxPendingPaths else {
            droppedEventCount += 1
            dropCount.withLock { $0 += 1 }
            requestResyncOnce()
            markResolved(path)
            if droppedEventCount == 1 || droppedEventCount.isMultiple(of: 1000) {
                Logger.warning(
                    "Intake backlog full (\(maxPendingPaths) paths) — dropped \(droppedEventCount) events; a scan will recover them",
                    log: .fileMonitor
                )
            }
            return
        }

        pending[path] = exclusions
        pendingOrder.append(path)
        startDrainIfNeeded()
    }

    /// Calls `resync` on the first drop of a burst; the drain re-arms it, asking once more if drops followed the scan.
    private func requestResyncOnce() {
        guard !resyncRequested, !isStopping else { return }
        resyncRequested = true
        dropsAtResync = dropCount.withLock { $0 }
        resync()
    }

    /// Starts the single drain worker if it is not already running.
    private func startDrainIfNeeded() {
        guard drainTask == nil, !isStopping else { return }
        drainTask = Task { [weak self] in
            await self?.drain()
        }
    }

    /// Drains the pending set batch by batch. Exactly one of these runs at a time; the final
    /// emptiness check and the hand-back below happen without suspension, so no wakeup is lost.
    private func drain() async {
        defer {
            drainTask = nil
            if resyncRequested, !isStopping, dropCount.withLock({ $0 }) > dropsAtResync { resync() }
            resyncRequested = false
            dropCount.withLock { $0 = 0 }
            dropsAtResync = 0
            overflowScheduled.withLock { $0 = false }
        }
        while !pendingOrder.isEmpty, !isStopping, !Task.isCancelled {
            await stabilize(takeBatch())
        }
    }

    private func takeBatch() -> [PendingEvent] {
        let count = min(Self.batchSize, pendingOrder.count)
        let paths = pendingOrder.prefix(count)
        pendingOrder.removeFirst(count)
        return paths.compactMap { path in
            guard let exclusions = pending.removeValue(forKey: path) else { return nil }
            inFlight.insert(path)
            return PendingEvent(path: path, exclusions: exclusions)
        }
    }

    /// Waits for a whole batch to stabilize with one pair of debounce windows, then records the
    /// files whose size and mtime stopped changing and whose mtime is old enough to trust.
    private func stabilize(_ batch: [PendingEvent]) async { // swiftlint:disable:this cyclomatic_complexity
        var pendingDeferrals: [PendingEvent] = []
        defer {
            // A placeholder event stays unresolved until its deferral is on disk, so a failed save is retried.
            let durable = placeholders.deferred.save()
            for event in pendingDeferrals { if durable { markResolved(event.path) } else { scheduleRetry(event) } }
            inFlight.subtract(batch.map(\.path))
            replayInFlightEvents(for: batch)
        }

        // Wait briefly for the files to stabilize (non-blocking)
        try? await Task.sleep(for: settleDelay)
        guard !isStopping, !Task.isCancelled else { return }

        var initialIdentities: [String: (size: Int64, mtime: TimeInterval?)] = [:]
        for event in batch {
            initialIdentities[event.path] = Self.fileIdentity(atPath: event.path)
        }

        // Re-verify after sleep
        try? await Task.sleep(for: confirmDelay)
        guard !isStopping, !Task.isCancelled else { return }

        let now = Date().timeIntervalSince1970
        for event in batch {
            guard !isStopping else { return }
            guard let current = Self.fileIdentity(atPath: event.path) else {
                Logger.debug("File vanished or unreadable during settle window: \(Logger.maskPath(event.path))", log: .fileMonitor)
                markResolved(event.path)
                continue
            }
            // Unreadable at the first sample but present now (renamed into place): still arriving, so retry.
            guard let initial = initialIdentities[event.path] else {
                scheduleRetry(event)
                continue
            }

            if Self.identityChanged(initial, current) {
                Logger.info("File is still changing (unstable), rescheduling: \(Logger.maskPath(event.path))", log: .fileMonitor)
                scheduleRetry(event)
                continue
            }

            // Two matching samples aren't enough on their own: a writer that pauses between bursts
            // for longer than confirmDelay but less than minimumQuietPeriod would otherwise pass.
            // Require the mtime itself to already be at least minimumQuietPeriod in the past; a future mtime counts as settled.
            if let mtime = current.mtime, now - mtime >= 0, now - mtime < minimumQuietPeriod {
                Logger.info(
                    "File was modified too recently to trust (\(String(format: "%.1f", now - mtime))s ago), " +
                        "rescheduling: \(Logger.maskPath(event.path))",
                    log: .fileMonitor
                )
                scheduleRetry(event)
                continue
            }

            // Final check against current rules; a cloud placeholder waits until it is downloaded.
            if event.exclusions.shouldExclude(path: event.path) { markResolved(event.path); continue }
            let observation = placeholders.observe(event.path)
            if isUndownloadedPlaceholder(observation, event.path) { pendingDeferrals.append(event); continue }
            if let reason = event.exclusions.typeReason(for: event.exclusions.probe(path: event.path)) {
                // A switched-off kind stays deferred, so turning it on picks the file up despite its old dates.
                if reason == .unsupportedType { placeholders.accountedFor(event.path, observation) }
                markResolved(event.path)
                continue
            }

            trackFile(event, size: current.size, observation: observation)
        }
    }

    /// Queues a stabilized file, forgetting its placeholder deferral and resolving the event once stored.
    private func trackFile(_ event: PendingEvent, size: Int64, observation: CloudPlaceholderGate.Observation) {
        do {
            // Paperless-ngx rejects an empty upload (4xx), which would otherwise become a terminal
            // `failed` row and a failure notification. Skip it here too, mirroring
            // `FileScanner.decideFile` — the upsert re-evaluates on every later event, so a
            // file that grows past zero bytes is picked back up as a genuine content change.
            let empty = size == 0
            _ = try syncRepo.addFile(
                event.path, fileSize: size, initialStatus: empty ? .skipped : .pending, skippedReason: empty ? "Empty file" : nil
            )
            placeholders.accountedFor(event.path, observation)
            markResolved(event.path)
        } catch DatabaseError.queueFull {
            // The file stays deferred for the rescan that follows once the queue has room.
            markResolved(event.path)
        } catch {
            Logger.error("Failed to track file after event: \(error.localizedDescription)", log: .fileMonitor)
        }
    }

    /// True for a cloud placeholder; a later event or scan queues the file once it is downloaded.
    private func isUndownloadedPlaceholder(_ observation: CloudPlaceholderGate.Observation, _ path: String) -> Bool {
        guard observation.state == .placeholder else { return false }
        Logger.debug("Skipping a cloud placeholder that is not downloaded: \(Logger.maskPath(path))", log: .fileMonitor)
        return true
    }

    /// Forgets a path whose event is fully handled, unless a newer event for it is waiting to replay.
    private func markResolved(_ path: String) {
        guard replay[path] == nil else { return }
        uncommitted.withLock { _ = $0.removeValue(forKey: path) }
    }

    /// Re-enqueues events that arrived while their path was being stabilized.
    private func replayInFlightEvents(for batch: [PendingEvent]) {
        for event in batch {
            guard let exclusions = replay.removeValue(forKey: event.path) else { continue }
            enqueue(path: event.path, exclusions: exclusions)
        }
    }

    /// Holds still-growing files for one shared retry window, so an unstable file cannot spawn an
    /// unbounded chain of tasks.
    private func scheduleRetry(_ event: PendingEvent) {
        guard !isStopping else { return }
        if unstable[event.path] == nil, unstable.count >= maxUnstablePaths {
            droppedEventCount += 1
            dropCount.withLock { $0 += 1 }
            requestResyncOnce()
            markResolved(event.path)
            Logger.warning("Unstable-file backlog full (\(maxUnstablePaths) paths) — a scan will recover the rest", log: .fileMonitor)
            return
        }
        unstable[event.path] = event.exclusions

        guard retryTask == nil else { return }
        let delay = unstableRetryDelay
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.flushUnstable()
        }
    }

    private func flushUnstable() {
        retryTask = nil
        let retries = unstable
        unstable.removeAll()
        guard !isStopping else { return }
        for (path, exclusions) in retries {
            enqueue(path: path, exclusions: exclusions)
        }
    }

    /// Invoked once the event stream finishes (monitoring stopped or intake released): drops queued
    /// work so no further events reach the database.
    private func finishWork() {
        isShutDown = true
        pending.removeAll()
        pendingOrder.removeAll()
        unstable.removeAll()
        replay.removeAll()
        drainTask?.cancel()
        retryTask?.cancel()
        drainTask = nil
        retryTask = nil
    }

    /// Size and, when available, modification time for a path. `nil` mtime means the attribute
    /// could not be read even though the file exists, not that it has no mtime.
    private nonisolated static func fileIdentity(atPath path: String) -> (size: Int64, mtime: TimeInterval?)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = attributes[.size] as? Int64 ?? 0
        let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970
        return (size, mtime)
    }
}

extension FileEventIntake {
    /// True when either the size or the mtime differ between two samples of the same file. A
    /// sample where only one side could read an mtime is treated as changed — this is the confirm
    /// window, so a `stat` that suddenly stops returning an mtime is itself a sign of an in-flight
    /// write, not something to wave through.
    fileprivate static func identityChanged(
        _ a: (size: Int64, mtime: TimeInterval?), _ b: (size: Int64, mtime: TimeInterval?)
    ) -> Bool {
        if a.size != b.size { return true }
        switch (a.mtime, b.mtime) {
        case (nil, nil): return false
        case let (lhs?, rhs?): return lhs != rhs
        default: return true
        }
    }
}
