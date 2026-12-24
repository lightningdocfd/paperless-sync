// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared
@preconcurrency import UserNotifications

/// Notification mode: when to show macOS notifications.
enum NotificationMode: String, CaseIterable, Sendable {
    case success
    case failure
    case both

    // periphery:ignore - data-model field: human-readable label for this mode, read by tests and
    // intended for the Settings UI's notification-mode picker
    var label: String {
        switch self {
        case .success: return "Success Only"
        case .failure: return "Failure Only"
        case .both: return "Both"
        }
    }
}

/// Shows notification banners even while Paperless Sync is the frontmost app.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = NotificationPresenter()

    static let presentationOptions: UNNotificationPresentationOptions = [.banner]

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        Self.presentationOptions
    }
}

/// Manages macOS system notifications for upload events.
/// Uses an internal actor to batch rapid-fire notifications into summaries.
/// UNUserNotificationCenter is accessed lazily to avoid crashes when the
/// app bundle isn't yet configured (SPM executables, early SwiftUI init).
final class NotificationManager: Sendable {
    /// Lazily resolved notification center. Returns nil if the bundle isn't ready.
    private var center: UNUserNotificationCenter? {
        guard centerEnabled, Bundle.main.bundleIdentifier != nil else { return nil }
        let center = UNUserNotificationCenter.current()
        center.delegate = NotificationPresenter.shared
        return center
    }

    /// False when no real notification center may be used (tests); set at construction.
    private let centerEnabled: Bool

    /// Internal actor that accumulates notifications and flushes after a debounce (or the hard
    /// cap, whichever comes first). Not `private` so tests can observe batching decisions
    /// directly — `center` resolves to nil under XCTest, so real delivery can't be intercepted.
    let batcher: NotificationBatcher

    /// - Parameters:
    ///   - debounce: Quiet period after the most recent item before a batch auto-flushes.
    ///   - cap: Hard ceiling on how long a batch may stay open regardless of new arrivals —
    ///     without this, a steady trickle of items (one every 1-2s) restarts the debounce timer
    ///     forever and the batch never flushes.
    init(
        debounce: Duration = .seconds(3), cap: Duration = .seconds(15),
        centerEnabled: Bool = !SettingsStore.isRunningTests
    ) {
        self.centerEnabled = centerEnabled
        self.batcher = NotificationBatcher(debounce: debounce, cap: cap)
    }

    /// Requests notification permission. Idempotent — safe to call multiple times.
    /// Call this after the app has fully launched (e.g. from onAppear).
    func requestPermission() {
        guard let center else {
            Logger.info("Notification center unavailable (no bundle ID)", log: .general)
            return
        }
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error {
                Logger.error("Notification permission error: \(error)", log: .general)
            } else if granted {
                Logger.info("Notification permission granted", log: .general)
            }
        }
    }

    /// Flushes any notifications still waiting out their debounce window (success, duplicate,
    /// and coalesced failure batches) immediately. Call this on app shutdown — otherwise a batch
    /// that hadn't hit its debounce or cap yet is simply lost when the process exits.
    func flushPendingBatches() async {
        await batcher.flushAll(manager: self)
    }

    /// Keep notification titles short and avoid exposing long filenames verbatim.
    private static func safeFilename(_ filename: String) -> String {
        if filename.count > 50 {
            return String(filename.prefix(47)) + "..."
        }
        return filename
    }

    /// Flattens an error message to one line and caps it at `limit` characters for a notification body.
    static func sanitizedErrorText(_ error: String, limit: Int = 120) -> String {
        let flat = error.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return flat.count > limit ? String(flat.prefix(limit - 3)) + "..." : flat
    }

    /// Joins filenames for a coalesced summary, truncating each name and capping the list length
    /// so a large failure burst doesn't produce an unreadable notification body.
    private static func joinedFilenames(_ filenames: [String], maxListed: Int = 5) -> String {
        let shown = filenames.prefix(maxListed).map(safeFilename)
        var result = shown.joined(separator: ", ")
        if filenames.count > maxListed {
            result += ", and \(filenames.count - maxListed) more"
        }
        return result
    }

    /// Helper to send a notification immediately.
    private func send(title: String, body: String, sound: UNNotificationSound? = .default, identifierPrefix: String) {
        guard let center else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = sound
        content.threadIdentifier = "paperlesssync-uploads"

        let request = UNNotificationRequest(
            identifier: "\(identifierPrefix)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        center.add(request)
    }

    /// Sends a success notification if the current mode allows it.
    /// Batches multiple rapid successes into a single summary notification.
    func notifySuccess(filename: String, mode: NotificationMode, enabled: Bool) {
        guard enabled else {
            Logger.debug("Notification suppressed (disabled): success for '\(Logger.maskPath(filename))'", log: .general)
            return
        }
        guard mode == .success || mode == .both else {
            Logger.debug("Notification suppressed (mode=\(mode)): success for '\(Logger.maskPath(filename))'", log: .general)
            return
        }

        Task {
            await batcher.enqueueSuccess(filename: filename, manager: self)
        }
    }

    /// Sends a failure notification if the current mode allows it.
    /// The first failure of a batch is delivered immediately (so an outage is surfaced at once);
    /// further failures within the same debounce window are coalesced into one summary.
    func notifyFailure(filename: String, error: String, mode: NotificationMode, enabled: Bool) {
        guard enabled else {
            Logger.debug("Notification suppressed (disabled): failure for '\(Logger.maskPath(filename))'", log: .general)
            return
        }
        guard mode == .failure || mode == .both else {
            Logger.debug("Notification suppressed (mode=\(mode)): failure for '\(Logger.maskPath(filename))'", log: .general)
            return
        }

        Task {
            await batcher.enqueueFailure(filename: filename, error: error, manager: self)
        }
    }

    /// Sends a duplicate-skipped notification, batched into a single summary like successes, so
    /// duplicates stay quiet per Notification Settings.
    func notifyDuplicate(filename: String, mode: NotificationMode, enabled: Bool) {
        guard enabled else {
            Logger.debug("Notification suppressed (disabled): duplicate for '\(Logger.maskPath(filename))'", log: .general)
            return
        }
        guard mode == .success || mode == .both else {
            Logger.debug("Notification suppressed (mode=\(mode)): duplicate for '\(Logger.maskPath(filename))'", log: .general)
            return
        }

        Task {
            await batcher.enqueueDuplicate(filename: filename, manager: self)
        }
    }

    // MARK: - Internal: Called by batcher to deliver

    fileprivate func deliverBatchedSuccess(filenames: [String]) {
        if filenames.count == 1 {
            send(
                title: "Upload Complete",
                body: "✅ \(NotificationManager.safeFilename(filenames[0])) uploaded successfully.",
                identifierPrefix: "success"
            )
        } else {
            send(title: "Uploads Complete", body: "✅ \(filenames.count) files uploaded successfully.", identifierPrefix: "success-batch")
        }
    }

    fileprivate func deliverBatchedDuplicates(filenames: [String]) {
        if filenames.count == 1 {
            send(
                title: "Duplicate Skipped",
                body: "🔁 \(NotificationManager.safeFilename(filenames[0])) — already uploaded (hash match)",
                sound: nil,
                identifierPrefix: "dup"
            )
        } else {
            send(
                title: "Duplicates Skipped",
                body: "🔁 \(filenames.count) files already uploaded (hash match).",
                sound: nil,
                identifierPrefix: "dup-batch"
            )
        }
    }

    fileprivate func deliverImmediateFailure(filename: String, error: String) {
        let body = "❌ \(NotificationManager.safeFilename(filename)): \(NotificationManager.sanitizedErrorText(error))"
        send(title: "Upload Failed", body: body, identifierPrefix: "failure")
    }

    fileprivate func deliverBatchedFailures(filenames: [String]) {
        let list = NotificationManager.joinedFilenames(filenames)
        send(
            title: "More Uploads Failed",
            body: "❌ \(filenames.count) more upload\(filenames.count == 1 ? "" : "s") failed: \(list)",
            identifierPrefix: "failure-batch"
        )
    }
}

// MARK: - Notification Batcher (Actor)

/// Accumulates success, duplicate, and failure notifications separately, each summary delivered
/// after its own debounce, or immediately once a batch has been open for `cap` — whichever
/// comes first. Not `private` so tests can drive it directly and inspect `deliveries`, since
/// `NotificationManager.send` no-ops under XCTest (no real `UNUserNotificationCenter`).
actor NotificationBatcher {
    private let debounce: Duration
    private let cap: Duration

    private var pendingSuccesses: [String] = []
    private var successFlushTask: Task<Void, Never>?
    private var successBatchStartedAt: ContinuousClock.Instant?

    private var pendingDuplicates: [String] = []
    private var duplicateFlushTask: Task<Void, Never>?
    private var duplicateBatchStartedAt: ContinuousClock.Instant?

    /// Failures after the first one in the current window; the first is delivered immediately
    /// and never lands here.
    private var pendingFailures: [String] = []
    private var failureFlushTask: Task<Void, Never>?
    private var failureWindowStartedAt: ContinuousClock.Instant?

    /// Record of the most recent deliveries (capped at `maxRecordedDeliveries`), read by tests.
    private(set) var deliveries: [(kind: String, filenames: [String])] = []
    private static let maxRecordedDeliveries = 100

    // periphery:ignore - read by tests to wait for the failure window (first failure to flush) to close
    var failureWindowIsOpen: Bool { failureWindowStartedAt != nil }

    private var successGeneration = 0
    private var duplicateGeneration = 0
    private var failureGeneration = 0

    private func record(kind: String, filenames: [String]) {
        deliveries.append((kind: kind, filenames: filenames))
        if deliveries.count > Self.maxRecordedDeliveries {
            deliveries.removeFirst(deliveries.count - Self.maxRecordedDeliveries)
        }
    }

    init(debounce: Duration = .seconds(3), cap: Duration = .seconds(15)) {
        self.debounce = debounce
        self.cap = cap
    }

    // MARK: Success

    func enqueueSuccess(filename: String, manager: NotificationManager) {
        let now = ContinuousClock.now
        if pendingSuccesses.isEmpty {
            successBatchStartedAt = now
        }
        pendingSuccesses.append(filename)

        if let startedAt = successBatchStartedAt, now - startedAt >= cap {
            successFlushTask?.cancel()
            flushSuccesses(manager: manager)
            return
        }

        successFlushTask?.cancel()
        successGeneration += 1
        let generation = successGeneration
        successFlushTask = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await self?.flushSuccesses(manager: manager, ifGeneration: generation)
        }
    }

    func flushSuccesses(manager: NotificationManager, ifGeneration generation: Int? = nil) {
        if let generation, generation != successGeneration { return }
        successGeneration += 1
        successFlushTask = nil
        successBatchStartedAt = nil
        guard !pendingSuccesses.isEmpty else { return }
        let filenames = pendingSuccesses
        pendingSuccesses.removeAll()
        record(kind: "success", filenames: filenames)
        manager.deliverBatchedSuccess(filenames: filenames)
    }

    // MARK: Duplicates

    func enqueueDuplicate(filename: String, manager: NotificationManager) {
        let now = ContinuousClock.now
        if pendingDuplicates.isEmpty {
            duplicateBatchStartedAt = now
        }
        pendingDuplicates.append(filename)

        if let startedAt = duplicateBatchStartedAt, now - startedAt >= cap {
            duplicateFlushTask?.cancel()
            flushDuplicates(manager: manager)
            return
        }

        duplicateFlushTask?.cancel()
        duplicateGeneration += 1
        let generation = duplicateGeneration
        duplicateFlushTask = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await self?.flushDuplicates(manager: manager, ifGeneration: generation)
        }
    }

    func flushDuplicates(manager: NotificationManager, ifGeneration generation: Int? = nil) {
        if let generation, generation != duplicateGeneration { return }
        duplicateGeneration += 1
        duplicateFlushTask = nil
        duplicateBatchStartedAt = nil
        guard !pendingDuplicates.isEmpty else { return }
        let filenames = pendingDuplicates
        pendingDuplicates.removeAll()
        record(kind: "duplicate", filenames: filenames)
        manager.deliverBatchedDuplicates(filenames: filenames)
    }

    // MARK: Failures

    /// The first failure of a new window is delivered immediately; later failures within the
    /// same window are coalesced into one summary at the debounce (or the cap, if the window
    /// keeps getting extended by a steady trickle of new failures).
    func enqueueFailure(filename: String, error: String, manager: NotificationManager) {
        let now = ContinuousClock.now

        guard failureWindowStartedAt != nil else {
            failureWindowStartedAt = now
            record(kind: "failure-immediate", filenames: [filename])
            manager.deliverImmediateFailure(filename: filename, error: error)
            scheduleFailureFlush(manager: manager)
            return
        }

        pendingFailures.append(filename)

        if let startedAt = failureWindowStartedAt, now - startedAt >= cap {
            failureFlushTask?.cancel()
            flushFailures(manager: manager)
            return
        }

        scheduleFailureFlush(manager: manager)
    }

    private func scheduleFailureFlush(manager: NotificationManager) {
        failureFlushTask?.cancel()
        failureGeneration += 1
        let generation = failureGeneration
        failureFlushTask = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await self?.flushFailures(manager: manager, ifGeneration: generation)
        }
    }

    func flushFailures(manager: NotificationManager, ifGeneration generation: Int? = nil) {
        if let generation, generation != failureGeneration { return }
        failureGeneration += 1
        failureFlushTask = nil
        failureWindowStartedAt = nil
        guard !pendingFailures.isEmpty else { return }
        let filenames = pendingFailures
        pendingFailures.removeAll()
        record(kind: "failure-batch", filenames: filenames)
        manager.deliverBatchedFailures(filenames: filenames)
    }

    // MARK: Flush all

    /// Flushes every open batch immediately, regardless of debounce or cap state. Called on
    /// app shutdown so nothing still waiting out its debounce is silently dropped.
    func flushAll(manager: NotificationManager) {
        successFlushTask?.cancel()
        flushSuccesses(manager: manager)

        duplicateFlushTask?.cancel()
        flushDuplicates(manager: manager)

        failureFlushTask?.cancel()
        flushFailures(manager: manager)
    }
}
