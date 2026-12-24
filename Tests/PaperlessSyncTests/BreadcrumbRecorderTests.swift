// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// Coverage for the always-on breadcrumb recorder that backs `DiagnosticsExporter`'s "Export
/// Diagnostics" breadcrumbs section (`Logger.warning`/`.error`/`.fault`, and `.info` for the
/// `.sync`/`.upload` categories only).
///
/// Every test redirects the shared `Logger` breadcrumb recorder to its own temporary file via
/// `Logger.configureBreadcrumbRecorderForTesting(url:)` before writing anything, mirroring how
/// `LoggerRotationTests` gives `FileLogger` its own temp directory rather than touching the
/// installed app's real log.
final class BreadcrumbRecorderTests: XCTestCase {

    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("breadcrumbs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        Logger.configureBreadcrumbRecorderForTesting(url: tempDirectory.appendingPathComponent("paperlesssync_crash_trace.log"))
    }

    override func tearDownWithError() throws {
        // `Logger`'s breadcrumb recorder is a process-wide singleton (mirroring `fileLogger`), so
        // leaving it pointed at this test's temp file would starve every later test — in this
        // class and any other, since XCTest runs the whole target in one process — of breadcrumbs
        // written against the real `Application Support` location `DiagnosticsExporter` expects.
        Logger.configureBreadcrumbRecorderForTesting(url: Logger.breadcrumbLogURL())
        if let tempDirectory { try? FileManager.default.removeItem(at: tempDirectory) }
        tempDirectory = nil
    }

    // MARK: - Helpers

    private func readBreadcrumbLines() -> [String] {
        Logger.flushBreadcrumbsForTesting()
        let path = Logger.breadcrumbLogFilePathForTesting()
        guard let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else {
            return []
        }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    // MARK: - Tests

    func testWarningIsRecordedWithLevelAndCategory() {
        let sentinel = "warning-sentinel-\(UUID().uuidString)"
        Logger.warning("Disk almost full \(sentinel)", log: .database)

        let lines = readBreadcrumbLines()
        let match = lines.first { $0.contains(sentinel) }
        XCTAssertNotNil(match, "Expected the warning to be recorded as a breadcrumb")
        XCTAssertTrue(match?.contains("WARNING") == true, "Expected the WARNING level in the line: \(match ?? "")")
        XCTAssertTrue(match?.contains("[Database]") == true, "Expected the Database category in the line: \(match ?? "")")
    }

    func testDebugIsNotRecorded() {
        let sentinel = "debug-sentinel-\(UUID().uuidString)"
        Logger.debug("Verbose trace \(sentinel)", log: .general)

        let lines = readBreadcrumbLines()
        XCTAssertFalse(lines.contains { $0.contains(sentinel) }, "Logger.debug must never reach the breadcrumb trail")
    }

    func testAuthorizationTokenIsRedactedInBreadcrumbFile() {
        let sentinel = "auth-sentinel-\(UUID().uuidString)"
        let secret = "SuperSecretAuthValue123"
        Logger.error("Upload failed \(sentinel) — Authorization: Token \(secret)", log: .network)

        let lines = readBreadcrumbLines()
        let match = lines.first { $0.contains(sentinel) }
        XCTAssertNotNil(match)
        XCTAssertFalse(match?.contains(secret) == true, "The raw secret must never reach disk: \(match ?? "")")
        XCTAssertTrue(match?.contains("[REDACTED]") == true, "Expected a [REDACTED] marker in: \(match ?? "")")
    }

    func testDocumentPathIsMaskedInBreadcrumbFile() {
        let sentinel = "path-sentinel-\(UUID().uuidString)"
        Logger.error("Failed to move file \(sentinel) /Users/Test_User/Documents/secret.pdf to archive", log: .sync)

        let lines = readBreadcrumbLines()
        let match = lines.first { $0.contains(sentinel) }
        XCTAssertNotNil(match)
        XCTAssertFalse(match?.contains("/Users/Test_User/Documents/secret.pdf") == true, "The full path must be masked: \(match ?? "")")
        XCTAssertTrue(match?.contains(".../secret.pdf") == true, "Expected only the filename to survive: \(match ?? "")")
    }

    func testFileIsBoundedToWithinRewriteThresholdAfterSevenHundredWrites() {
        for index in 0..<700 {
            Logger.error("bounded-probe-\(index)", log: .general)
        }

        let lines = readBreadcrumbLines()
        XCTAssertLessThanOrEqual(lines.count, 400, "Expected the file to be trimmed to about 300 lines plus the writes since")
        XCTAssertGreaterThanOrEqual(lines.count, 280, "Expected the file to retain at least the trimmed 300 lines")
        XCTAssertTrue(
            lines.last?.contains("bounded-probe-699") == true,
            "Expected the most recent line to survive trimming, got: \(lines.last ?? "<none>")"
        )
    }

    func testRecentBreadcrumbsReturnsLastTenLinesFromRedirectedFile() {
        for index in 0..<15 {
            Logger.warning("crumb-\(index)", log: .general)
        }
        Logger.flushBreadcrumbsForTesting()

        let recent = DiagnosticsExporter.recentBreadcrumbs(maxLines: 10)
        XCTAssertEqual(recent.count, 10)
        XCTAssertTrue(recent.last?.contains("crumb-14") == true, "Expected the newest line last, got: \(recent.last ?? "<none>")")
        XCTAssertTrue(recent.first?.contains("crumb-5") == true, "Expected the oldest of the last 10, got: \(recent.first ?? "<none>")")
    }

    /// An oversized log containing invalid UTF-8 must open (trimmed) instead of recursing forever.
    func testOversizedLogWithInvalidUTF8OpensAndTrims() throws {
        let url = tempDirectory.appendingPathComponent("bad_utf8.log")
        var data = Data()
        let line = Data("2026-01-01T00:00:00Z INFO [sync] entry\n".utf8)
        while data.count < Int(BreadcrumbRecorder.truncateOnOpenSizeThreshold) + 4096 {
            data.append(line)
            data.append(contentsOf: [0xFF, 0xFE, 0xC0, 0x0A])
        }
        try data.write(to: url)

        let recorder = BreadcrumbRecorder(url: url)
        recorder.record(level: "INFO", category: "sync", message: "after-open")
        recorder.flush()

        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? .max
        XCTAssertLessThan(size, BreadcrumbRecorder.truncateOnOpenSizeThreshold, "log must be trimmed on open")
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self) // swiftlint:disable:this optional_data_string_conversion
        XCTAssertTrue(text.contains("after-open"), "recorder must remain usable")
    }

    /// An oversized log that cannot be read leaves the recorder disabled rather than recursing.
    func testUnreadableOversizedLogDisablesRecorder() throws {
        let url = tempDirectory.appendingPathComponent("unreadable.log")
        try Data(repeating: 0x41, count: Int(BreadcrumbRecorder.truncateOnOpenSizeThreshold) + 10).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }

        let recorder = BreadcrumbRecorder(url: url)
        recorder.record(level: "INFO", category: "sync", message: "ignored")
        recorder.flush()
    }
}
