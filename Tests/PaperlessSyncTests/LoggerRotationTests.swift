// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Regression coverage for log rotation.
///
/// `FileLogger.log` used to bind the file handle to a local *before* calling `rotateIfNeeded()`.
/// Rotation closes that handle and installs a new one, so the subsequent write went to a closed
/// handle. `FileHandle.write(_:)` reports that by raising an Objective-C exception, which Swift
/// cannot catch — so the app hard-crashed the first time a support log crossed the rotation
/// threshold. That is a latent crash on the machines that log the most, which are exactly the
/// ones being debugged.
///
/// Every test here writes into its own temporary directory. Rotation is destructive, and the
/// shared production log is read by `LoggerSecurityTests` and `ReleaseHardeningTests`.
final class LoggerRotationTests: XCTestCase {

    private var logDirectory: URL!

    override func setUpWithError() throws {
        logDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("logrotation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let logDirectory { try? FileManager.default.removeItem(at: logDirectory) }
        logDirectory = nil
    }

    /// Drives a `FileLogger` past its rotation threshold. Before the fix this terminated the test
    /// process with `NSFileHandleOperationException` rather than failing an assertion.
    func testLoggingAcrossTheRotationThresholdDoesNotCrash() throws {
        let logger = FileLogger(directory: logDirectory, maxLogSize: 16 * 1024)
        let path = try XCTUnwrap(logger.currentLogFilePath)

        let payload = String(repeating: "x", count: 180)
        for index in 0..<400 {
            logger.log("INFO", message: "rotation-probe \(index) \(payload)")
        }
        logger.flush()

        let url = URL(fileURLWithPath: path)
        let rotatedURL = url.deletingPathExtension().appendingPathExtension("1.log")

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: path),
            "The active log must still exist after rotation"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: rotatedURL.path),
            "Crossing the size threshold must produce a rotated .1.log file"
        )

        // Writes after rotation must land in the newly opened file rather than vanish into the
        // closed handle — this is the assertion that actually pins the fix.
        let sentinel = "post-rotation-sentinel-\(UUID().uuidString)"
        logger.log("INFO", message: sentinel)
        logger.flush()

        let contents = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(
            contents.contains(sentinel),
            "A line logged after rotation must reach the newly opened file"
        )
    }

    /// Both the active and the rotated log must stay owner-only: they contain document filenames
    /// and whatever the redactor did not catch.
    func testActiveAndRotatedLogsAreOwnerReadableOnly() throws {
        let logger = FileLogger(directory: logDirectory, maxLogSize: 16 * 1024)
        let path = try XCTUnwrap(logger.currentLogFilePath)

        let payload = String(repeating: "y", count: 180)
        for index in 0..<400 {
            logger.log("INFO", message: "permission-probe \(index) \(payload)")
        }
        logger.flush()

        let url = URL(fileURLWithPath: path)
        let rotatedURL = url.deletingPathExtension().appendingPathExtension("1.log")

        for candidate in [url, rotatedURL] {
            let attrs = try FileManager.default.attributesOfItem(atPath: candidate.path)
            let mode = try XCTUnwrap(attrs[.posixPermissions] as? NSNumber).intValue
            XCTAssertEqual(
                mode & 0o777, 0o600,
                "\(candidate.lastPathComponent) mode was 0\(String(mode & 0o777, radix: 8)); expected 0600"
            )
        }
    }

    /// A logger below its threshold must not rotate — guards against a change that rotates on
    /// every write and silently discards history.
    func testLogBelowThresholdIsNotRotated() throws {
        let logger = FileLogger(directory: logDirectory, maxLogSize: 1024 * 1024)
        let path = try XCTUnwrap(logger.currentLogFilePath)

        logger.log("INFO", message: "small message")
        logger.flush()

        let rotatedURL = URL(fileURLWithPath: path)
            .deletingPathExtension()
            .appendingPathExtension("1.log")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: rotatedURL.path),
            "A log under the size threshold must not rotate"
        )
    }

    /// Item 5: the "Verbose Logging" toggle (`SyncSettings.enableSupportLogging`) and
    /// `FileLogger`'s live-read gate must agree on the same UserDefaults key. Before the fix,
    /// the toggle persisted under `enableInternalLogging` while `FileLogger` read
    /// `enableSupportLogging` — two different keys — so flipping the toggle never had any
    /// effect on what actually got logged.
    @MainActor
    func testVerboseLoggingToggleWritesTheKeyFileLoggerReads() throws {
        let suiteName = TestDefaults.suiteName("logger-key-alignment")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SyncSettings(permissionManager: PermissionManager(), defaults: defaults)
        settings.enableSupportLogging = true

        XCTAssertTrue(defaults.bool(forKey: FileLogger.enableSupportLoggingKey))
    }
}
