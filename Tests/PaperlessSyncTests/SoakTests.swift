// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import SQLite3
import XCTest

/// Long randomized soak: a real `AppController` (real FSEvents watching, real SQLite
/// queue, real cycle scheduler) driven by a seeded PRNG for an extended, continuous run, with
/// invariants checked every 5s against the database and a fake Paperless server's own record of
/// what it actually received.
///
/// Opt-in only, via `PAPERLESSSYNC_SOAK_SECONDS` — this must never slow down `swift test` by default.
/// Set it to a number of seconds, or to "1" for the 900s default:
///
///     PAPERLESSSYNC_SOAK_SECONDS=900 swift test --filter SoakTests
///
/// `PAPERLESSSYNC_SOAK_SEED` optionally pins the PRNG seed for reproducing a failure at a shorter
/// duration; otherwise a seed is generated and logged so any failure can be reproduced exactly.
@MainActor
final class SoakTests: XCTestCase {

    // MARK: - Tuning

    /// A content hash must have been continuously "settled" (unchanged, undeleted) for this long,
    /// with no pause/offline/fault disruption active or recently cleared, before it is required to
    /// be on the server. See `lastDisruptionEndedAt` below for how the grace period is measured.
    private static let settleWindow: TimeInterval = 30
    /// Extra grace after a disruption clears before the settle window is trusted again.
    private static let disruptionGrace: TimeInterval = 15
    private static let invariantCheckInterval: TimeInterval = 5
    private static let maxRSSGrowthBytes: UInt64 = 150 * 1024 * 1024

    // MARK: - State

    private var rng = SeededGenerator(seed: 1)
    var seed: UInt64 = 1
    private var deadline = Date()

    private var controller: AppController!
    var soakServer: SoakPaperlessServer!
    private var watchRootA: URL!
    private var watchRootB: URL!
    private var archiveDirectory: URL!

    var tracked: [String: SoakTrackedFile] = [:]
    private var lastDisruptionEndedAt = Date()
    private var currentFault: SoakFault = .none
    private var everObservedFailedPaths: Set<String> = []
    /// Every content hash any tracked file has ever held, including superseded versions from a
    /// rewrite. A rewrite can race a real in-flight upload of the *previous* content — the engine
    /// reads and hashes whatever was on disk at that moment, which may no longer be a tracked
    /// entry's *current* hash by the time an invariant check runs — so "no content on the server
    /// that no file ever had" (invariant ii) must be checked against this full history, not just
    /// current hashes.
    private var everSeenHashes: Set<String> = []
    /// Eligible-but-missing hashes from the previous invariant check — see
    /// `checkServerContentInvariants`'s two-consecutive-samples rule for invariant (i).
    private var previouslyMissingHashes: Set<String> = []
    var recentActions: [String] = []
    private var actionCounts: [String: Int] = [:]
    private var startRSS: UInt64?

    // MARK: - Test entry point

    func testLongRandomizedSoak() async throws {
        guard let rawSeconds = ProcessInfo.processInfo.environment["PAPERLESSSYNC_SOAK_SECONDS"] else {
            throw XCTSkip("Set PAPERLESSSYNC_SOAK_SECONDS (seconds, or \"1\" for the 900s default) to run the soak test")
        }
        let seconds = Self.resolveDuration(rawSeconds)
        seed = Self.resolveSeed(rawSeed: ProcessInfo.processInfo.environment["PAPERLESSSYNC_SOAK_SEED"])
        rng = SeededGenerator(seed: seed)
        Logger.info("SoakTests: seed=\(seed) duration=\(seconds)s", log: .general)
        print("SoakTests: seed=\(seed) duration=\(seconds)s")

        try setUpFixtures()
        defer { tearDownFixtures() }

        startRSS = residentMemoryBytes()
        deadline = Date().addingTimeInterval(seconds)
        lastDisruptionEndedAt = Date()

        var violations = await runDriverLoop()
        if violations.isEmpty {
            violations = await drainAndRecheckInvariants()
        }

        reportOutcome(violations: violations)
    }

    private static func resolveDuration(_ rawSeconds: String) -> Double {
        rawSeconds == "1" ? 900 : (Double(rawSeconds) ?? 900)
    }

    private static func resolveSeed(rawSeed: String?) -> UInt64 {
        rawSeed.flatMap(UInt64.init) ?? UInt64.random(in: 1...UInt64.max)
    }

    /// Runs the driver loop until `deadline`, checking invariants every
    /// `invariantCheckInterval`. Returns the first non-empty violation list, or an empty list if
    /// the whole run stayed clean.
    private func runDriverLoop() async -> [String] {
        var lastInvariantCheck = Date()
        while Date() < deadline {
            performOneDriverAction()

            if Date().timeIntervalSince(lastInvariantCheck) >= Self.invariantCheckInterval {
                lastInvariantCheck = Date()
                let violations = await checkInvariants()
                if !violations.isEmpty { return violations }
            }

            let sleepMillis = UInt64.random(in: 50...500, using: &rng)
            try? await Task.sleep(nanoseconds: sleepMillis * 1_000_000)
        }
        return []
    }

    /// Let any in-flight work actually drain before the final, authoritative check — a fixed
    /// sleep proportional only to the settle/grace window under-counts the real drain time once
    /// the driver has built up a backlog (confirmation polling once per ~2-3s cycle, and a heavy
    /// churn rate can easily leave dozens of rows still in flight when the clock runs out). Poll
    /// the actual queue depth instead, up to a generous cap, so the final check reflects "backlog
    /// genuinely cleared" rather than "a fixed amount of time passed."
    private func drainAndRecheckInvariants() async -> [String] {
        soakServer.clearFault()
        currentFault = .none
        if controller.networkMonitor.isConnected == false {
            controller.networkMonitor.isConnected = true
            controller.networkMonitor.evaluatePauseState()
        }
        controller.resume()
        // The chaos phase deliberately injects enough server failures to trip
        // `CircuitBreaker`'s global-failure stall (by design — see `AppController`'s
        // `.engineStalled` pause reason), which requires an explicit reset in the real app
        // (Settings -> Advanced) rather than clearing on its own. Reset it here the same way a
        // user recovering from an outage would, so the drain below reflects "does the queue clear
        // once conditions are sane again", not "is the circuit breaker still open."
        await controller.syncEngine.resetCircuitBreaker()
        lastDisruptionEndedAt = Date()

        let drainDeadline = Date().addingTimeInterval(240)
        while Date() < drainDeadline {
            if await inFlightQueueCount() == 0 { break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        // Still honor the settle/grace window so freshly-drained hashes clear the (i) check.
        try? await Task.sleep(nanoseconds: UInt64(Self.settleWindow + Self.disruptionGrace + 5) * 1_000_000_000)
        return await checkInvariants()
    }

    private func inFlightQueueCount() async -> Int {
        (try? controller.db.sync { handle -> Int in
            var stmt: OpaquePointer?
            let sql = "SELECT COUNT(*) FROM queue WHERE status IN ('pending','processing','awaiting_confirmation')"
            sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int(stmt, 0))
        }) ?? 0
    }

    private func reportOutcome(violations: [String]) {
        let endRSS = residentMemoryBytes()
        let delta = (endRSS ?? 0) > (startRSS ?? 0) ? (endRSS ?? 0) - (startRSS ?? 0) : 0
        Logger.info(
            "SoakTests: finished. seed=\(seed) actions=\(actionCounts) rss_start=\(startRSS ?? 0) "
                + "rss_end=\(endRSS ?? 0) rss_delta=\(delta)",
            log: .general
        )
        print("SoakTests: seed=\(seed) actionCounts=\(actionCounts) rssStart=\(startRSS ?? 0) rssEnd=\(endRSS ?? 0) rssDelta=\(delta)")

        if let startRSS, let endRSS {
            XCTAssertLessThan(
                endRSS > startRSS ? endRSS - startRSS : 0, Self.maxRSSGrowthBytes,
                "RSS grew by more than \(Self.maxRSSGrowthBytes) bytes over the run (start=\(startRSS), end=\(endRSS))"
            )
        } else {
            Logger.info("SoakTests: mach_task_basic_info unavailable; skipping RSS assertion", log: .general)
        }

        if !violations.isEmpty {
            XCTFail(diagnosticsDump(violations: violations))
        }
    }
}

// MARK: - Fixtures & driver

/// Split into an extension purely for SwiftLint's `type_body_length` budget — `private` members
/// declared on the primary type stay visible to extensions in the same file (SE-0169).
@MainActor
extension SoakTests {

    private func setUpFixtures() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("soak-\(UUID().uuidString)", isDirectory: true)
        let rootA = base.appendingPathComponent("rootA", isDirectory: true)
        let rootB = base.appendingPathComponent("rootB", isDirectory: true)
        let archive = base.appendingPathComponent("archive", isDirectory: true)
        watchRootA = rootA
        watchRootB = rootB
        archiveDirectory = archive
        for dir in [rootA, rootB, archive] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        soakServer = try SoakPaperlessServer()
        soakServer.start()

        controller = IsolatedRuntime.makeController()
        controller.connectionSettings.paperlessURL = soakServer.baseURLString
        controller.connectionSettings.secondaryPaperlessURL = ""
        controller.connectionSettings.apiToken = "soak-test-token"
        // `LoopbackTestServer.start()` runs one thread that blocks in `accept()`, handles a
        // connection fully (`handleConnection` reads the request, computes the response, and
        // sends it before the loop calls `accept()` again), and only then accepts the next one —
        // so `SoakPaperlessServer.extractLastDocumentBytes`'s "last recorded request matching
        // this path" lookup is safe even under real client-side concurrency: a second connection
        // cannot be mid-`handleConnection` while the first is. A single-digit
        // `maxConcurrentUploads` keeps sustained upload throughput well under the `listen(fd, 8)`
        // backlog. (An earlier version of this test serialized uploads here out of an unfounded
        // worry about exactly this race — worth documenting since it once caused the same
        // "(i) settled >=30s but not on the server" symptom for an unrelated reason: throughput
        // too low relative to the driver's churn rate, not a correctness bug.)
        controller.syncSettings.maxConcurrentUploads = 8
        controller.syncSettings.debounceInterval = 0.5
        controller.syncSettings.maxRetries = 4
        controller.syncSettings.enableHashDedup = true
        controller.syncSettings.enableServerSideDedup = false
        controller.syncSettings.postUploadAction = PostUploadAction.keep.rawValue
        controller.syncSettings.archiveFolderPath = archiveDirectory.path
        controller.notificationSettings.notificationsEnabled = true
        controller.syncSettings.permissionManager.accessibleFolders = [watchRootA, watchRootB]
    }

    private func tearDownFixtures() {
        controller?.shutdown()
        soakServer?.stop()
        if let base = watchRootA?.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: base)
        }
        controller = nil
        soakServer = nil
    }

    // MARK: - Driver

    private func performOneDriverAction() {
        // Toggle the global post-upload action on a fixed 90s cadence (45s keep / 45s move) so
        // roughly half of everything uploaded over a long run is moved to the archive and half is
        // kept in place — see `SoakTestSupport.swift` for why this is global rather than
        // per-watch-root (`UploadConfig.postUploadAction` has no per-folder override).
        let elapsedSinceEpoch = Date().timeIntervalSinceReferenceDate
        let wantsMove = Int(elapsedSinceEpoch / 45) % 2 == 1
        let wantedAction = wantsMove ? PostUploadAction.moveToArchive.rawValue : PostUploadAction.keep.rawValue
        if controller.syncSettings.postUploadAction != wantedAction {
            controller.syncSettings.postUploadAction = wantedAction
        }

        let choice = Int.random(in: 0..<8, using: &rng)
        switch choice {
        case 0: actionCreateFile()
        case 1: actionByteCopy()
        case 2: actionRewrite()
        case 3: actionDelete()
        case 4: actionRename()
        case 5: actionTogglePause()
        case 6: actionFlipFault()
        default: actionFlipNetwork()
        }
    }

    private func record(_ description: String) {
        recentActions.append("[\(Date())] \(description)")
        if recentActions.count > 50 { recentActions.removeFirst(recentActions.count - 50) }
        let key = description.split(separator: " ").first.map(String.init) ?? description
        actionCounts[key, default: 0] += 1
    }

    private func randomDirectory() -> URL {
        Bool.random(using: &rng) ? watchRootA : watchRootB
    }

    private func newRandomContent() -> Data {
        var bytes = Data("%PDF-1.4\nsoak-\(UUID().uuidString)\n".utf8)
        let extra = Int.random(in: 16...2000, using: &rng)
        bytes.append(Data((0..<extra).map { _ in UInt8.random(in: 0...255, using: &rng) }))
        return bytes
    }

    /// Writes `content` to `directory/filename`, backdating mtime so `FileEventIntake`'s 2s
    /// quiet-period requirement is already satisfied by the time FSEvents delivers the write.
    private func writeSettled(_ content: Data, directory: URL, filename: String) {
        let url = directory.appendingPathComponent(filename)
        FileManager.default.createFile(atPath: url.path, contents: content)
        try? FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path
        )
    }

    func aliveTracked() -> [SoakTrackedFile] {
        tracked.values.filter { !$0.deleted && FileManager.default.fileExists(atPath: $0.path) }
    }

    private func actionCreateFile() {
        let trackID = UUID().uuidString
        let dir = randomDirectory()
        let filename = "soak-\(trackID).pdf"
        let content = newRandomContent()
        let hash = ChecksumUtility.sha256(of: content)
        writeSettled(content, directory: dir, filename: filename)
        tracked[trackID] = SoakTrackedFile(
            trackID: trackID, directory: dir, filename: filename, content: content, contentHash: hash, settledAt: Date()
        )
        everSeenHashes.insert(hash)
        record("create \(filename) hash=\(hash.prefix(8))")
    }

    private func actionByteCopy() {
        guard let source = aliveTracked().randomElement(using: &rng) else { return actionCreateFile() }
        let trackID = UUID().uuidString
        let dir = randomDirectory()
        let filename = "soak-\(trackID)-copyof-\(source.trackID.prefix(8)).pdf"
        writeSettled(source.content, directory: dir, filename: filename)
        tracked[trackID] = SoakTrackedFile(
            trackID: trackID, directory: dir, filename: filename, content: source.content,
            contentHash: source.contentHash, settledAt: Date()
        )
        record("byteCopy \(filename) of \(source.filename) hash=\(source.contentHash.prefix(8))")
    }

    private func actionRewrite() {
        guard let target = aliveTracked().randomElement(using: &rng) else { return }
        let content = newRandomContent()
        let hash = ChecksumUtility.sha256(of: content)
        writeSettled(content, directory: target.directory, filename: target.filename)
        target.content = content
        target.contentHash = hash
        target.settledAt = Date()
        everSeenHashes.insert(hash)
        record("rewrite \(target.filename) hash=\(hash.prefix(8))")
    }

    private func actionDelete() {
        guard let target = aliveTracked().randomElement(using: &rng) else { return }
        try? FileManager.default.removeItem(atPath: target.path)
        target.deleted = true
        record("delete \(target.filename)")
    }

    private func actionRename() {
        guard let target = aliveTracked().randomElement(using: &rng) else { return }
        let newFilename = "soak-\(target.trackID)-renamed-\(Int.random(in: 0...999_999, using: &rng)).pdf"
        let newURL = target.directory.appendingPathComponent(newFilename)
        do {
            try FileManager.default.moveItem(at: URL(fileURLWithPath: target.path), to: newURL)
            try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: newURL.path)
            let old = target.filename
            target.filename = newFilename
            record("rename \(old) -> \(newFilename)")
        } catch {
            record("rename-skip \(target.filename) (vanished: \(error.localizedDescription))")
        }
    }

    private func actionTogglePause() {
        if controller.isManuallyPaused {
            controller.resume()
            lastDisruptionEndedAt = Date()
            record("resume")
        } else {
            controller.pause()
            record("pause")
        }
    }

    private func actionFlipFault() {
        guard currentFault == .none else { return }
        let faults: [SoakFault] = [.serverError500, .timeout, .droppedBody, .unauthorizedOnce, .htmlBody]
        let fault = faults.randomElement(using: &rng) ?? .serverError500
        currentFault = fault
        soakServer.setFault(fault)
        if fault == .droppedBody {
            soakServer.server.armPartialBodyDrops(count: Int.random(in: 1...3, using: &rng), pathPrefix: "/api/documents/post_document/")
        }
        let duration = Double.random(in: 1...5, using: &rng)
        record("fault-start \(fault.rawValue) for \(duration)s")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard let self else { return }
            self.soakServer.clearFault()
            self.currentFault = .none
            self.lastDisruptionEndedAt = Date()
            self.record("fault-end \(fault.rawValue)")
        }
    }

    private func actionFlipNetwork() {
        let goingOffline = controller.networkMonitor.isConnected
        controller.networkMonitor.isConnected = !goingOffline
        controller.networkMonitor.evaluatePauseState()
        if goingOffline {
            record("network-offline")
        } else {
            lastDisruptionEndedAt = Date()
            record("network-online")
        }
    }
}

// MARK: - Invariants

@MainActor
extension SoakTests {

    private func checkInvariants() async -> [String] {
        let serverHashes = Set(soakServer.documentsByHash.keys)
        var violations: [String] = []
        violations += checkServerContentInvariants(serverHashes: serverHashes)
        violations += checkArchivePlacementInvariant()
        violations += (try? checkDatabaseInvariants(serverHashes: serverHashes)) ?? ["invariant DB query failed"]
        violations += await checkNotificationInvariant()
        if ProcessInfo.processInfo.environment["SOAK_DEBUG"] != nil { await printDebugSnapshot() }
        return violations
    }

    /// (i) every distinct content hash settled ≥30s (with disruption grace) is on the server; (ii)
    /// no content on the server that no file ever had. (ii) is checked against every hash any
    /// tracked file has ever held (see `everSeenHashes`), not just current per-entry hashes — an
    /// in-flight upload can legitimately land after the driver has already rewritten the file.
    private func checkServerContentInvariants(serverHashes: Set<String>) -> [String] {
        var violations: [String] = []

        for hash in serverHashes where !everSeenHashes.contains(hash) {
            violations.append("(ii) server holds unknown content hash \(hash.prefix(12)) that no tracked file ever had")
        }

        let disruptionActive = controller.isManuallyPaused || !controller.networkMonitor.isConnected || currentFault != .none
        let disruptionGraceCutoff = lastDisruptionEndedAt.addingTimeInterval(Self.disruptionGrace)
        guard !disruptionActive, Date() > disruptionGraceCutoff else { return violations }

        let settleCutoff = Date().addingTimeInterval(-Self.settleWindow)
        let eligibleHashes = Set(
            tracked.values.filter { !$0.deleted && $0.settledAt <= settleCutoff }.map { $0.contentHash }
        )
        let missingNow = eligibleHashes.subtracting(serverHashes)
        // Require a hash to still be missing on the *next* 5s check too before treating it as a
        // violation: a claim/upload/poll cycle is itself ~2-3s, so a hash that crossed the 30s +
        // 15s-grace threshold moments before this exact sample can legitimately clear on the very
        // next cycle without ever having been stuck. Persisting across two consecutive samples
        // (~5s apart) rules that out while still catching anything genuinely stuck.
        for hash in missingNow where previouslyMissingHashes.contains(hash) {
            violations.append("(i) content hash \(hash.prefix(12)) settled ≥30s but is not on the server")
        }
        previouslyMissingHashes = missingNow
        return violations
    }

    /// (iv) a moved file exists exactly once (root xor archive), and archived bytes match.
    private func checkArchivePlacementInvariant() -> [String] {
        var violations: [String] = []
        for entry in tracked.values where !entry.deleted {
            let inRoot = FileManager.default.fileExists(atPath: entry.path)
            let archivePath = archiveDirectory.appendingPathComponent(entry.filename).path
            let inArchive = FileManager.default.fileExists(atPath: archivePath)
            if inRoot && inArchive {
                violations.append("(iv) \(entry.filename) exists in both root and archive")
            } else if !inRoot && !inArchive {
                violations.append("(iv) \(entry.filename) exists in neither root nor archive")
            } else if inArchive, let archivedData = FileManager.default.contents(atPath: archivePath) {
                let archivedHash = ChecksumUtility.sha256(of: archivedData)
                if archivedHash != entry.contentHash {
                    violations.append(
                        "(iv) archived \(entry.filename) bytes (hash \(archivedHash.prefix(8))) "
                            + "don't match expected \(entry.contentHash.prefix(8))"
                    )
                }
            }
        }
        return violations
    }

    /// (iii) no `processing` row with a claim older than the lease timeout; (v) `retries` never
    /// exceeds `maxRetries`; (vi) no `failed` row whose hash is on the server.
    private func checkDatabaseInvariants(serverHashes: Set<String>) throws -> [String] {
        var violations: [String] = []

        let cutoff = Date().timeIntervalSince1970 - SyncEngine.processingLeaseTimeout
        let staleProcessing: Int = try controller.db.sync { handle -> Int in
            var stmt: OpaquePointer?
            let sql = "SELECT COUNT(*) FROM queue WHERE status='processing' AND claimed_at IS NOT NULL AND claimed_at < ?"
            sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, cutoff)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int(stmt, 0))
        }
        if staleProcessing > 0 {
            violations.append("(iii) \(staleProcessing) row(s) processing with a claim older than the lease timeout")
        }

        let maxRetries: Int = try controller.db.sync { handle -> Int in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT COALESCE(MAX(retries), 0) FROM queue", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int(stmt, 0))
        }
        if maxRetries > controller.syncSettings.maxRetries {
            violations.append("(v) a row has retries=\(maxRetries) exceeding maxRetries=\(controller.syncSettings.maxRetries)")
        }

        let failedRows: [(path: String, hash: String?)] = try controller.db.sync { handle -> [(String, String?)] in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT file_path, file_hash FROM queue WHERE status='failed'", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            var rows: [(String, String?)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let path = String(cString: sqlite3_column_text(stmt, 0))
                let hash = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                rows.append((path, hash))
            }
            return rows
        }
        for row in failedRows {
            everObservedFailedPaths.insert(row.path)
            if let hash = row.hash, serverHashes.contains(hash) {
                violations.append("(vi) failed row \(row.path) has hash \(hash.prefix(12)) that IS on the server")
            }
        }

        return violations
    }

    /// (vii) failure notification volume is bounded relative to distinct files ever observed
    /// failed. Not a strict 1:1 bound — a retried file can be notified more than once — but a
    /// runaway multiplier (far more notifications than failures × retry budget) indicates the
    /// batcher is not coalescing as designed.
    private func checkNotificationInvariant() async -> [String] {
        let deliveries = await controller.notificationManager.batcher.deliveries
        let failureNotificationCount = deliveries
            .filter { $0.kind.hasPrefix("failure") }
            .reduce(0) { $0 + $1.filenames.count }
        let bound = max(1, everObservedFailedPaths.count) * (controller.syncSettings.maxRetries + 2)
        guard failureNotificationCount > bound else { return [] }
        return [
            "(vii) \(failureNotificationCount) failure notifications delivered vs bound \(bound) "
                + "(distinct failed files=\(everObservedFailedPaths.count))"
        ]
    }

    /// Opt-in (`SOAK_DEBUG=1`) snapshot of queue/engine state, used while diagnosing a stuck
    /// backlog. Never runs in a normal soak invocation.
    private func printDebugSnapshot() async {
        let counts: [String: Int] = (try? controller.db.sync { handle -> [String: Int] in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT status, COUNT(*) FROM queue GROUP BY status", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            var result: [String: Int] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                result[String(cString: sqlite3_column_text(stmt, 0))] = Int(sqlite3_column_int(stmt, 1))
            }
            return result
        }) ?? [:]
        let sampleError: String? = try? controller.db.sync { handle -> String? in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT last_error FROM queue WHERE last_error IS NOT NULL LIMIT 1", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
        }
        let enginePaused = await controller.syncEngine.pauseManager.isPaused
        print(
            "SOAK_DEBUG statusCounts=\(counts) sampleError=\(sampleError ?? "nil") serverDocs=\(soakServer.documentCount) "
                + "paused=\(controller.isManuallyPaused) enginePaused=\(enginePaused) connected=\(controller.networkMonitor.isConnected) "
                + "shouldPause=\(controller.networkMonitor.shouldPause) fault=\(currentFault)"
        )
    }

}
