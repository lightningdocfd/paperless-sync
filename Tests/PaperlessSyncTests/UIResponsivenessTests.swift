// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import XCTest

/// Stress, part B: does the UI stall against a large, realistic queue?
///
/// Seeds an isolated database with 100,000 history rows, then measures how long each of the four
/// named surfaces actually occupies the main actor: `HistoryView`'s data source
/// (`AppController.recentUploads`, populated by `refreshState()`), `StatsView.loadData`'s
/// equivalent `MonitoringService` calls, the status menu refresh (`StatusMenuManager
/// .menuNeedsUpdate`), and `AppController.refreshState()` itself.
///
/// The measurement is a "main-actor stall": a lightweight ping `Task` records timestamps on the
/// main actor at a ~3ms cadence while the operation under test runs concurrently. If the main
/// actor is ever genuinely blocked — including by a *synchronous* call that blocks its calling
/// thread waiting on `DatabaseManager`'s own serial queue, which would not show up as "running on
/// a different thread" even though the SQL itself executes elsewhere — the gap between two
/// consecutive pings widens to match. This catches the exact class of bug that affected
/// `AppController.refreshState()` (a `DatabaseManager` call made directly from a `Task` that
/// inherited `@MainActor` isolation), without needing a thread-check hook inside `DatabaseManager`
/// itself (that file is out of scope for this change).
final class UIResponsivenessTests: XCTestCase {

    /// No single main-thread stall may exceed this while these surfaces run against 100k rows.
    /// Scaled by `PAPERLESSSYNC_PERF_BUDGET_MULTIPLIER` for hosted CI hardware, which is markedly
    /// slower and noisier than a dev Mac; see `IsolatedRuntime.perfBudgetMultiplier`.
    static var mainThreadStallBudget: TimeInterval { 0.1 * IsolatedRuntime.perfBudgetMultiplier }
    /// The ping task in `measureMainActorStall` asks for a ~3ms cadence; this is a generous
    /// ceiling on its *average* gap (well above scheduler jitter, well below the single-stall
    /// budget above) that catches a main actor chronically delayed by many small hops even when
    /// no single gap is large enough to trip `mainThreadStallBudget`.
    static var mainActorAverageGapBudget: TimeInterval { 0.02 * IsolatedRuntime.perfBudgetMultiplier }

    private var dbPath: String!

    override func setUp() {
        super.setUp()
        dbPath = IsolatedRuntime.temporaryDatabasePath()
        let db = DatabaseManager(path: dbPath)
        try? db.open()
        try? Self.bulkInsertHistoryRows(db: db, count: 100_000)
        db.close()
    }

    /// Inserts `count` synthetic, already-terminal rows (mostly `done`, some `skipped`/`failed`)
    /// via one `INSERT ... SELECT` over a recursive CTE — generating the rows in SQL keeps `setUp`
    /// itself fast for 100k rows, and it's still one implicit transaction.
    private static func bulkInsertHistoryRows(db: DatabaseManager, count: Int) throws {
        let year: Double = 365 * 86_400
        let base = Date().timeIntervalSince1970 - year
        let step = year / Double(count)
        let statuses = ["done", "done", "done", "skipped", "failed"]
        let statusCase = statuses.enumerated().map { "WHEN \($0.offset) THEN '\($0.element)'" }.joined(separator: " ")

        let sql = """
        WITH RECURSIVE seq(n) AS (
            SELECT 0
            UNION ALL
            SELECT n + 1 FROM seq WHERE n < \(count - 1)
        )
        INSERT INTO queue (
            file_path, status, retries, last_error, next_retry_at, created_at, updated_at,
            processed_at, file_size, skipped_reason, file_hash, claimed_at, file_mtime, task_id, hidden
        )
        SELECT
            '/watch/history/' || n || '.pdf',
            CASE n % 5 \(statusCase) END,
            0, NULL, NULL,
            \(base) + (n * \(step)),
            \(base) + (n * \(step)),
            \(base) + (n * \(step)),
            (n % 5000000),
            NULL,
            lower(hex(randomblob(32))),
            NULL,
            \(base) + (n * \(step)),
            NULL,
            0
        FROM seq;
        """
        try db.sync { _ in try db.execute(sql: sql, operation: "bulk insert synthetic history rows") }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dbPath)
        super.tearDown()
    }

    @MainActor
    private func makeController() -> AppController {
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: dbPath)
        return AppController(dependencies: runtime.makeAppControllerDependencies())
    }

    // MARK: - Measurement harness
    //
    // `measureMainActorStall` / `MainActorStallResult` live in `MainActorStallSupport.swift`,
    // shared with `StartupCostStressTests`.

    // MARK: - (1) HistoryView's data source

    /// `HistoryView` has no load function of its own — it reads `controller.recentUploads`, which
    /// `AppController.refreshState()` populates via `syncRepo.getHistory(limit: 50)` off the main
    /// actor (`Task.detached`). This measures that exact path end-to-end.
    @MainActor
    func testHistoryViewDataSourceDoesNotStallMainActor() async throws {
        let controller = makeController()
        defer { controller.shutdown() }

        let result = try await measureMainActorStall {
            controller.refreshState()
            try await self.waitUntilRecentUploadsPopulated(controller)
        }

        XCTAssertLessThan(
            result.maxStallSeconds, Self.mainThreadStallBudget,
            "HistoryView's data source (AppController.recentUploads via refreshState) stalled the main actor "
                + "for \(result.maxStallSeconds)s"
        )
        XCTAssertLessThan(
            result.avgGapSeconds, Self.mainActorAverageGapBudget,
            "the main actor was chronically delayed (avg ping gap \(result.avgGapSeconds)s) even though no "
                + "single stall tripped the budget"
        )
        XCTAssertFalse(controller.recentUploads.isEmpty, "sanity: refreshState should have populated recentUploads")
    }

    @MainActor
    private func waitUntilRecentUploadsPopulated(_ controller: AppController) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if !controller.recentUploads.isEmpty { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // MARK: - (2) StatsView.loadData

    /// Reproduces `StatsView.loadData()`'s three `MonitoringService` calls directly (constructing
    /// the view itself needs a hosted window, which is `MainWindowLayoutTests`' concern, not
    /// this one's) — `MonitoringService` is a plain (non-`@MainActor`) actor, so every one of
    /// these calls already executes on that actor's own executor, off the main actor.
    @MainActor
    func testStatsViewLoadDataDoesNotStallMainActor() async throws {
        let controller = makeController()
        defer { controller.shutdown() }

        let result = try await measureMainActorStall {
            _ = try await controller.monitoringService.getStats()
            _ = try await controller.monitoringService.getDailyUploads(days: 7)
            _ = try await controller.monitoringService.getHistory(limit: 20)
        }

        XCTAssertLessThan(
            result.maxStallSeconds, Self.mainThreadStallBudget,
            "StatsView.loadData's equivalent calls stalled the main actor for \(result.maxStallSeconds)s"
        )
        XCTAssertLessThan(
            result.avgGapSeconds, Self.mainActorAverageGapBudget,
            "the main actor was chronically delayed (avg ping gap \(result.avgGapSeconds)s) even though no "
                + "single stall tripped the budget"
        )
    }

    // MARK: - (3) Status menu refresh

    /// `StatusMenuManager.menuNeedsUpdate` reads only in-memory observable state
    /// (`uiOrchestrator`, `generalSettings`) — never the database directly — so this should be
    /// independent of queue size by construction. Measured anyway, at 100k rows, rather than
    /// assumed.
    @MainActor
    func testStatusMenuRefreshDoesNotStallMainActor() async throws {
        try IsolatedRuntime.skipIfNoWindowServer()
        let controller = makeController()
        defer { controller.shutdown() }
        controller.refreshState()
        try await waitUntilRecentUploadsPopulated(controller)

        let manager = StatusMenuManager(controller: controller)
        let menu = manager.menu

        let start = Date()
        manager.menuNeedsUpdate(menu)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, Self.mainThreadStallBudget, "menuNeedsUpdate itself took \(elapsed)s against a 100k-row queue")
    }

    // MARK: - (4) AppController's published state refresh

    /// The synchronous `refreshState()` call must return almost immediately — the actual database
    /// reads happen inside a detached `Task` (see the
    /// doc comment on `AppController.RefreshSnapshot`) — and once the detached read completes, the
    /// final assignment back onto observable state is itself instant (an array/int copy), so
    /// that hop must not show up as a stall either.
    @MainActor
    func testAppControllerRefreshStateDoesNotStallMainActor() async throws {
        let controller = makeController()
        defer { controller.shutdown() }

        let callStart = Date()
        controller.refreshState()
        let callElapsed = Date().timeIntervalSince(callStart)
        XCTAssertLessThan(callElapsed, Self.mainThreadStallBudget, "the synchronous refreshState() call itself took \(callElapsed)s")

        let result = try await measureMainActorStall {
            try await self.waitUntilCountsSettled(controller)
        }
        XCTAssertLessThan(
            result.maxStallSeconds, Self.mainThreadStallBudget,
            "waiting for refreshState()'s detached read to land stalled the main actor for \(result.maxStallSeconds)s"
        )
        XCTAssertLessThan(
            result.avgGapSeconds, Self.mainActorAverageGapBudget,
            "the main actor was chronically delayed (avg ping gap \(result.avgGapSeconds)s) even though no "
                + "single stall tripped the budget"
        )
    }

    @MainActor
    private func waitUntilCountsSettled(_ controller: AppController) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if controller.uiOrchestrator.pendingCount > 0 || controller.uiOrchestrator.failedCount > 0 { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}
