// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import XCTest

final class NuclearStressTests: XCTestCase {
    var db: DatabaseManager!
    var syncRepo: CompositeSyncRepository!
    var testDBPath: String!

    override func setUp() {
        super.setUp()
        let randomName = "stress_\(UUID().uuidString).db"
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

    /// Hammers the database with concurrent writes and reads to find locks/deadlocks/crashes.
    func testMassiveConcurrentDatabaseHammer() async throws {
        let iterations = 100
        let workers = 50
        // Capture the Sendable repository, not `self`: an XCTestCase is not Sendable, so sending the
        // test object into 50 concurrent child tasks is what Swift 6 rejects. The hammering is unchanged.
        let repo = try XCTUnwrap(syncRepo)

        await withTaskGroup(of: Void.self) { group in
            for w in 0..<workers {
                group.addTask {
                    for i in 0..<iterations {
                        let path = "/test/path/\(w)/\(i).pdf"
                        do {
                            _ = try repo.addFile(path, fileSize: 1024, initialStatus: .pending)
                            if i % 10 == 0 {
                                _ = try repo.getHistory(limit: 10)
                                _ = try repo.count(status: .pending)
                            }
                        } catch {
                            // Errors are expected if we push it too hard, but crashes (SIGTRAP/EXC_BAD_ACCESS) are NOT.
                        }
                    }
                }
            }
        }
        
        XCTAssertTrue(db.isOpen)
    }

    /// Simulates rapid UI refreshes during heavy activity.
    func testUIRefreshInterleaving() async throws {
        let iterations = 500
        let repo = try XCTUnwrap(syncRepo)
        for i in 0..<5 { _ = try repo.addFile("/refresh/\(i).pdf", fileSize: 1, initialStatus: .pending) }

        // Simulating the refreshState logic
        for _ in 0..<iterations {
            let task = Task.detached { () -> (Int, Int)? in
                guard let history = try? repo.getHistory(limit: 50), let pending = try? repo.count(status: .pending) else { return nil }
                return (history.count, pending)
            }
            let snapshot = await task.value
            XCTAssertEqual(snapshot?.0, 5, "every interleaved refresh must read all seeded rows")
            XCTAssertEqual(snapshot?.1, 5)
        }
    }

    /// Simulates rapid shutdown while DB operations are in flight.
    func testRapidShutdown() async throws {
        let iterations = 50
        let repo = try XCTUnwrap(syncRepo)
        let database = try XCTUnwrap(db)

        var spawned: [Task<Void, Never>] = []
        for _ in 0..<10 {
            try? database.open()

            // Spawn background work
            spawned.append(Task.detached {
                for i in 0..<iterations {
                    _ = try? repo.addFile("/shutdown/test/\(i).txt", fileSize: 0, initialStatus: .pending)
                }
            })

            // Rapidly close
            database.close()
            try? await Task.sleep(nanoseconds: 10_000_000) // 10ms
        }
        for task in spawned { await task.value }

        try database.open()
        XCTAssertGreaterThanOrEqual(try repo.count(status: nil), 0, "the database must reopen and answer after the shutdown race")
    }
}
