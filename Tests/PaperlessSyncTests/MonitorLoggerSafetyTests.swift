// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

final class MonitorLoggerSafetyTests: XCTestCase {
    /// A symlink planted at the log path is never written through.
    func testSymlinkedLogFileIsNotFollowed() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("r3-logger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("victim.txt")
        try Data("original".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(
            at: dir.appendingPathComponent("paperlesssync.log"), withDestinationURL: target
        )

        let logger = FileLogger(directory: dir)
        logger.log("INFO", message: "should not land in the victim")
        logger.flush()

        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "original")
        XCTAssertEqual(logger.readRecentLogs(limit: 10), ["<Failed to read log file>"])
    }

    /// Reading while lines are being written and rotated returns without deadlock or crash.
    func testReadDuringWritesDoesNotDeadlock() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("r3-logger-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let logger = FileLogger(directory: dir, maxLogSize: 2048)
        for index in 0..<200 {
            logger.log("INFO", message: "line \(index) padding padding padding")
            if index.isMultiple(of: 20) { _ = logger.readRecentLogs(limit: 5) }
        }
        logger.flush()
        XCTAssertFalse(logger.readRecentLogs(limit: 5).isEmpty)
    }
}
