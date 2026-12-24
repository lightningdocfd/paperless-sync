// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import SQLite3
import XCTest

/// Stress: persistence at scale and under abuse.
///
/// This file covers query performance at 200k rows (a) and the schema-migration chain (b).
/// Concurrency, backup/restore, disk-full, and read-only-directory abuse live in
/// `DatabaseScaleAbuseStressTests.swift` to stay under SwiftLint's type-body-length budget.
final class DatabaseScaleStressTests: XCTestCase {
    var db: DatabaseManager!
    var syncRepo: CompositeSyncRepository!
    var testDBPath: String!

    /// Every timed query in scenario (a) must complete under this. It is generous for a
    /// single-user desktop app querying a 200k-row local SQLite file — a genuinely missing index
    /// blows past it by 10-100x, not by a hair, so this threshold does not need to be tight to be
    /// meaningful.
    /// Scaled by `PAPERLESSSYNC_PERF_BUDGET_MULTIPLIER` for hosted CI hardware, which is markedly
    /// slower and noisier than a dev Mac; see `IsolatedRuntime.perfBudgetMultiplier`.
    static var scaleBudgetSeconds: Double { 0.5 * IsolatedRuntime.perfBudgetMultiplier }

    override func setUp() {
        super.setUp()
        let randomName = "scale_\(UUID().uuidString).db"
        testDBPath = (NSTemporaryDirectory() as NSString).appendingPathComponent(randomName)
        db = DatabaseManager(path: testDBPath)
        try? db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDown() {
        db.close()
        try? FileManager.default.removeItem(atPath: testDBPath)
        super.tearDown()
    }

    // MARK: - (a) Query performance at 200,000 rows

    /// Bulk-inserts `count` synthetic rows entirely inside SQLite via a recursive CTE, mixing all
    /// six statuses and spreading `created_at`/`updated_at` across roughly two years. Doing the
    /// generation in SQL rather than 200k individual Swift-side bound inserts keeps setUp itself
    /// fast and is still "inserted in a transaction" — a single `INSERT ... SELECT` is one
    /// implicit transaction.
    private func bulkInsertSyntheticRows(count: Int) throws {
        let twoYears: Double = 2 * 365 * 86_400
        let base = Date().timeIntervalSince1970 - twoYears
        let step = twoYears / Double(count)
        let statuses = ["pending", "processing", "done", "failed", "skipped", "awaiting_confirmation"]
        let statusCase = statuses.enumerated()
            .map { "WHEN \($0.offset) THEN '\($0.element)'" }
            .joined(separator: " ")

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
            '/watch/synthetic/' || n || '.pdf',
            CASE n % 6 \(statusCase) END,
            n % 4,
            NULL,
            NULL,
            \(base) + (n * \(step)),
            \(base) + (n * \(step)),
            CASE WHEN n % 6 = 2 THEN \(base) + (n * \(step)) ELSE NULL END,
            (n % 5000000),
            NULL,
            lower(hex(randomblob(32))),
            NULL,
            \(base) + (n * \(step)),
            NULL,
            CASE WHEN n % 6 IN (2, 4) AND n % 3 = 0 THEN 1 ELSE 0 END
        FROM seq;
        """

        try db.sync { _ in try db.execute(sql: sql, operation: "bulk insert synthetic rows") }
    }

    /// Runs `body` and returns the elapsed wall time in seconds.
    private func time(_ body: () throws -> Void) rethrows -> Double {
        let start = Date()
        try body()
        return Date().timeIntervalSince(start)
    }

    /// Prints `EXPLAIN QUERY PLAN` for a query, for diagnosing a slow result. Never asserts —
    /// purely a diagnostic aid surfaced in test output.
    private func explainQueryPlan(_ sql: String) throws {
        try db.sync { rawDB in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(rawDB, "EXPLAIN QUERY PLAN \(sql)", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            var lines: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let detail = sqlite3_column_text(stmt, 3) {
                    lines.append(String(cString: detail))
                }
            }
            print("EXPLAIN QUERY PLAN for [\(sql)]:\n  " + lines.joined(separator: "\n  "))
        }
    }

    func testQueryPerformanceAt200kRows() throws {
        let rowCount = 200_000
        try bulkInsertSyntheticRows(count: rowCount)
        XCTAssertEqual(try syncRepo.count(status: nil), rowCount)

        var timings: [(String, Double)] = []

        // 1. claimNextPendingBatch — the hot path SyncEngine calls every cycle.
        let claimElapsed = try time {
            _ = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 5, limit: 50)
        }
        timings.append(("claimNextPendingBatch", claimElapsed))

        // 2. fileHashExists — a hash known to exist, and one known not to.
        // `fileHashExists` only treats a 'done' row as proof of upload (see StatsRepository), so
        // the sampled hash must come from a 'done' row or the lookup would correctly return false.
        let knownHash: String = try db.sync { rawDB in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(rawDB, "SELECT file_hash FROM queue WHERE status = 'done' LIMIT 1", -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0)
            else { return "" }
            return String(cString: text)
        }
        XCTAssertFalse(knownHash.isEmpty)
        let hashElapsed = try time {
            XCTAssertTrue(try syncRepo.fileHashExists(knownHash))
            XCTAssertFalse(try syncRepo.fileHashExists("0000000000000000000000000000000000000000000000000000000000000000"))
        }
        timings.append(("fileHashExists (hit + miss)", hashElapsed))

        // 3. getHistory — the query HistoryView / StatsRepository uses for the UI list.
        let historyElapsed = try time {
            let history = try syncRepo.getHistory(limit: 50)
            XCTAssertEqual(history.count, 50)
            let updatedAts = history.map(\.updatedAt)
            XCTAssertEqual(updatedAts, updatedAts.sorted(by: >), "History must be newest-first")
        }
        timings.append(("getHistory(limit: 50)", historyElapsed))

        // 4. Stats summary.
        let statsElapsed = try time {
            let stats = try syncRepo.getStats()
            XCTAssertGreaterThan(stats.totalUploaded + stats.totalFailed + stats.totalSkipped + stats.totalPending, 0)
        }
        timings.append(("getStats", statsElapsed))

        // 5. hideHistory (Clear History).
        let hideElapsed = try time { try syncRepo.clearUploadHistory() }
        timings.append(("clearUploadHistory (hide)", hideElapsed))

        // 6. pruneHistory, age-based — deletes done/skipped rows older than ~1 year.
        let pruneAgeElapsed = try time { try syncRepo.pruneHistory(olderThanDays: 365) }
        timings.append(("pruneHistory(olderThanDays:)", pruneAgeElapsed))

        // 7. pruneHistory, count-based — caps remaining prunable rows at 1000.
        let pruneCountElapsed = try time { try syncRepo.pruneHistory(limit: 1_000) }
        timings.append(("pruneHistory(limit:)", pruneCountElapsed))

        print("--- DatabaseScaleStressTests timings at \(rowCount) rows ---")
        for (name, seconds) in timings {
            let ms = String(format: "%6.1f", seconds * 1000)
            print("  \(name.padding(toLength: 32, withPad: " ", startingAt: 0)) \(ms) ms")
        }

        for (name, seconds) in timings where seconds >= Self.scaleBudgetSeconds {
            try? explainQueryPlan("SELECT * FROM queue WHERE hidden = 0 ORDER BY updated_at DESC LIMIT 50")
            XCTFail("\(name) took \(Int(seconds * 1000))ms, exceeding the \(Int(Self.scaleBudgetSeconds * 1000))ms budget")
        }
    }

    // MARK: - (b) Schema migration chain

    /// Builds a queue table shaped exactly like the earliest reconstructable schema: no
    /// `claimed_at`, `file_mtime`, `task_id`, or `hidden` columns, and `user_version` unset
    /// (defaults to 0). `file_size`/`skipped_reason`/`file_hash` predate versioned migrations
    /// entirely (`ColumnAddition(minVersion: 0, ...)` in `DatabaseManager.addMissingQueueColumns`
    /// checks every open regardless of recorded version), so they are omitted here too.
    private func writeV1ShapedDatabase(at path: String, rowCount: Int) throws {
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &rawDB), SQLITE_OK)
        defer { sqlite3_close_v2(rawDB) }

        let create = """
        CREATE TABLE queue (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            file_path TEXT NOT NULL UNIQUE,
            status TEXT NOT NULL DEFAULT 'pending',
            retries INTEGER DEFAULT 0,
            last_error TEXT,
            next_retry_at REAL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            processed_at REAL
        );
        """
        XCTAssertEqual(sqlite3_exec(rawDB, create, nil, nil, nil), SQLITE_OK)

        for index in 0..<rowCount {
            let status = index % 3 == 0 ? "done" : (index % 3 == 1 ? "pending" : "failed")
            let insert = """
            INSERT INTO queue (file_path, status, retries, created_at, updated_at)
            VALUES ('/legacy/v1/\(index).pdf', '\(status)', \(index % 5), \(1_000.0 + Double(index)), \(1_000.0 + Double(index)));
            """
            XCTAssertEqual(sqlite3_exec(rawDB, insert, nil, nil, nil), SQLITE_OK)
        }
    }

    func testMigrationFromV1ShapedDatabasePreservesRowsAndAddsSaneDefaults() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("v1-migrate-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        let rowCount = 500
        try writeV1ShapedDatabase(at: path, rowCount: rowCount)

        let manager = DatabaseManager(path: path)
        try manager.open()
        defer { manager.close() }

        let version = try manager.sync { rawDB -> Int in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(rawDB, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else { return -1 }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : -1
        }
        XCTAssertEqual(
            version, DatabaseManager.currentSchemaVersion,
            "A v1-shaped database must migrate all the way to the current schema version")

        let repository = CompositeSyncRepository(dbManager: manager)
        XCTAssertEqual(try repository.count(status: nil), rowCount, "Every row from the v1-shaped table must survive")

        // Added columns must default sanely for pre-existing rows.
        struct MigratedColumnDefaults {
            let nullTaskIDs: Int
            let hiddenZero: Int
            let nullMtime: Int
        }
        let defaults = try manager.sync { rawDB -> MigratedColumnDefaults in
            func scalarInt(_ sql: String) -> Int {
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                guard sqlite3_prepare_v2(rawDB, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
                return Int(sqlite3_column_int(stmt, 0))
            }
            return MigratedColumnDefaults(
                nullTaskIDs: scalarInt("SELECT COUNT(*) FROM queue WHERE task_id IS NULL"),
                hiddenZero: scalarInt("SELECT COUNT(*) FROM queue WHERE hidden = 0"),
                nullMtime: scalarInt("SELECT COUNT(*) FROM queue WHERE file_mtime IS NULL")
            )
        }
        XCTAssertEqual(defaults.nullTaskIDs, rowCount, "Migrated rows must have a NULL task_id, not an empty string or 0")
        XCTAssertEqual(defaults.hiddenZero, rowCount, "Migrated rows must default hidden = 0, never pre-hidden")
        XCTAssertEqual(defaults.nullMtime, rowCount, "Migrated rows must have a NULL file_mtime, not 0")

        // A sample of original data must be intact and readable through the real query path.
        let claimed = try repository.claimNextPendingBatch(debounce: 0, maxRetries: 10, limit: rowCount)
        XCTAssertFalse(claimed.isEmpty)
        XCTAssertTrue(claimed.allSatisfy { $0.filePath.hasPrefix("/legacy/v1/") })
    }

    /// A database claiming a schema newer than this build supports must fail closed — refusing to
    /// open rather than risking silent corruption — and must not touch the file at all.
    func testOpeningFutureSchemaVersionFailsClosedAndLeavesFileUntouched() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("future-schema-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        try writeV1ShapedDatabase(at: path, rowCount: 10)
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &rawDB), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(rawDB, "PRAGMA user_version = 99;", nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(rawDB)

        let beforeBytes = try Data(contentsOf: URL(fileURLWithPath: path))

        let manager = DatabaseManager(path: path)
        XCTAssertThrowsError(try manager.open()) { error in
            guard case DatabaseError.migrationFailed(let version, _) = error else {
                return XCTFail("Expected migrationFailed, got \(error)")
            }
            XCTAssertEqual(version, 99)
        }
        XCTAssertFalse(manager.isOpen, "A refused open must not leave the manager reporting itself open")

        let afterBytes = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertEqual(beforeBytes, afterBytes, "Refusing to open a future-schema database must not modify the file")
    }
}
