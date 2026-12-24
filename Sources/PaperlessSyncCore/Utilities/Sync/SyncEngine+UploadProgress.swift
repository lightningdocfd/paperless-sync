// SPDX-License-Identifier: GPL-3.0-only
//
//  SyncEngine+UploadProgress.swift
//  Forwards transport progress to the UI in order, and drains it before the upload returns.
//

import Foundation

/// Delivers upload progress to a `SyncProgressReporting` one value at a time, in order.
///
/// Spawning a `Task` per callback lets updates reach the main actor out of order, and lets a late
/// one land after the engine has cleared progress to nil, leaving a stale bar on screen. A single
/// consumer keeps the order; `bufferingNewest(1)` drops values the UI has not caught up with,
/// since only the latest matters; `finish()` waits for the consumer so nothing arrives afterwards.
struct UploadProgressForwarder: Sendable {
    private let continuation: AsyncStream<UploadProgress>.Continuation
    private let consumer: Task<Void, Never>
    private let reporter: any SyncProgressReporting
    private let source = UUID()

    init(reporter: any SyncProgressReporting) {
        self.reporter = reporter
        let source = source
        let (stream, continuation) = AsyncStream.makeStream(
            of: UploadProgress.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        self.continuation = continuation
        consumer = Task {
            for await progress in stream {
                await reporter.setUploadProgress(progress, source: source)
            }
        }
    }

    var handler: @Sendable (UploadProgress) -> Void {
        let continuation = continuation
        return { continuation.yield($0) }
    }

    /// Stops accepting values and returns once the last accepted one has been delivered.
    func finish() async {
        continuation.finish()
        await consumer.value
        await reporter.setUploadProgress(nil, source: source)
    }
}

/// Combines the progress of concurrent uploads into the single value the UI shows: one upload
/// keeps its own filename; several report "N files" with byte-weighted completion.
struct UploadProgressAggregation {
    private var entries: [UUID: UploadProgress] = [:]

    mutating func set(_ progress: UploadProgress?, source: UUID) {
        entries[source] = progress
    }

    var combined: UploadProgress? {
        switch entries.count {
        case 0: return nil
        case 1: return entries.values.first
        default:
            return UploadProgress(
                filename: "\(entries.count) files",
                bytesSent: entries.values.reduce(0) { $0 + $1.bytesSent },
                totalBytes: entries.values.reduce(0) { $0 + $1.totalBytes })
        }
    }
}

/// Wraps the UI reporter so each upload's progress is tracked separately and the aggregate is
/// forwarded; an unsourced `setUploadProgress` re-publishes the aggregate of what is still running.
actor AggregatingProgressReporter: SyncProgressReporting {
    private let base: any SyncProgressReporting
    private var aggregation = UploadProgressAggregation()

    init(base: any SyncProgressReporting) { self.base = base }

    func setUploadProgress(_ progress: UploadProgress?, source: UUID) async {
        await publish { $0.set(progress, source: source) }
    }

    func setUploadProgress(_ progress: UploadProgress?) async {
        await publish { _ in }
    }

    /// Tail of the delivery chain: each delivery waits for the previous one, so base sees them in order.
    private var lastDelivery: Task<Void, Never>?

    private func publish(_ change: (inout UploadProgressAggregation) -> Void) async {
        change(&aggregation)
        let combined = aggregation.combined
        let previous = lastDelivery
        let base = base
        let delivery = Task {
            await previous?.value
            await base.setUploadProgress(combined)
        }
        lastDelivery = delivery
        await delivery.value
    }

    func setSyncing(_ isSyncing: Bool) async { await base.setSyncing(isSyncing) }
    func setAuthPauseActive(_ isActive: Bool) async { await base.setAuthPauseActive(isActive) }
    func setEngineStalled(_ isStalled: Bool) async { await base.setEngineStalled(isStalled) }
}

extension SyncEngine {
    /// Runs the client upload, forwarding progress when `showProgress` is on. Progress is fully
    /// drained before this returns or throws, so a caller's `setUploadProgress(nil)` is final.
    func uploadReportingProgress(
        item: QueueItem,
        routing: SyncRoutingDecision,
        uploadCfg: UploadConfig,
        showProgress: Bool
    ) async throws -> UploadReceipt {
        guard showProgress else {
            return try await client.upload(
                filePath: item.filePath, routing: routing, uploadConfig: uploadCfg,
                timeout: nil, progressHandler: nil
            )
        }
        let forwarder = UploadProgressForwarder(reporter: progressReporter)
        do {
            let receipt = try await client.upload(
                filePath: item.filePath, routing: routing, uploadConfig: uploadCfg,
                timeout: nil, progressHandler: forwarder.handler
            )
            await forwarder.finish()
            return receipt
        } catch {
            await forwarder.finish()
            throw error
        }
    }
}
