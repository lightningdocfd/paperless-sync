// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

@Suite struct LogMaskingTests {
    @Test func maskPathsInTextHidesSpacedFolderAndFileNames() {
        let out = Logger.maskPathsInText("Upload failed /Users/Test_User/My Docs/tax return.pdf: timeout")
        #expect(!out.contains("My Docs"))
        #expect(!out.contains("/Users"))
        #expect(out == "Upload failed .../tax return.pdf: timeout")
    }

    @Test func maskPathsInTextKeepsSecondPathSeparate() {
        let out = Logger.maskPathsInText("Moved /Users/Test_User/Mobile Documents/in box/a.pdf to /Users/Test_User/Archive Dir/a.pdf")
        #expect(!out.contains("Mobile"))
        #expect(!out.contains("Archive"))
        #expect(out == "Moved .../a.pdf to .../a.pdf")
    }

    @Test(arguments: [
        ("Failed /Users/Test_User/Scans [2024]/private/x.pdf", ".../x.pdf", "Scans"),
        ("open file:///Users/Test_User/Secret/x.pdf failed", "file://.../x.pdf failed", "Secret"),
        ("Error: \u{201C}/Users/Test_User/My Docs/x.pdf\u{201D} couldn\u{2019}t be moved to \u{201C}/Users/Test_User/Archive/2024\u{201D}.",
         "Error: \u{201C}.../x.pdf\u{201D} couldn\u{2019}t be moved to \u{201C}.../2024\u{201D}.", "Docs"),
        ("see ~/Documents/Secret/x.pdf now", "see .../x.pdf now", "Secret")
    ])
    func maskPathsInTextCoversBracketsFileURLsCurlyQuotesAndTilde(_ input: String, _ expected: String, _ leak: String) {
        let out = Logger.maskPathsInText(input)
        #expect(!out.contains(leak))
        #expect(out.hasSuffix(expected) || out == expected)
    }

    @Test func maskPathsInTextIsLinearOnLongWhitespaceRuns() {
        let spaces = String(repeating: " ", count: 100_000)
        let inputs = [
            "/Users/Test_User/b" + spaces + "end",
            spaces + "/Users/Test_User/b/c.pdf" + spaces,
            "/Users/Test_User/b" + String(repeating: " x", count: 50_000)
        ]
        let start = Date()
        for input in inputs { _ = Logger.maskPathsInText(input) }
        #expect(Date().timeIntervalSince(start) < 2.0)
    }

    @Test(arguments: [
        ("Failed /Users/Test_User/Test Files/secret/tax.pdf", "Failed .../tax.pdf", "secret"),
        ("Failed /Users/Test_User/Scans (2024)/private/x.pdf", "Failed .../x.pdf", "Scans"),
        ("Failed /Users/Test_User/My  Docs/secret/x.pdf", "Failed .../x.pdf", "Docs"),
        ("Failed /Users/Test_User/Notes: 2024/secret/x.pdf", "Failed .../x.pdf", "Notes"),
        ("Rejected /Users/Test_User/x.pdf with HTTP 400 at https://host/api/documents/post_document/",
         "Rejected .../x.pdf with HTTP 400 at https://host/api/documents/post_document/", "/Users")
    ])
    func maskPathsInTextHandlesAwkwardNames(_ input: String, _ expected: String, _ leak: String) {
        let out = Logger.maskPathsInText(input)
        #expect(!out.contains(leak))
        #expect(out == expected)
    }

    @Test(arguments: [
        "X-Api-Token: abcdef123456",
        "x-api-token:abcdef123456",
        "X-Api-Key: abcdef123456",
        "Proxy-Authorization: Basic dXNlcjpwYXNz"
    ])
    func redactStripsApiHeaders(_ header: String) {
        let out = Logger.redact("request headers \(header) end")
        #expect(!out.contains("abcdef123456"))
        #expect(!out.contains("dXNlcjpwYXNz"))
    }
}

final class LogFileResilienceTests: XCTestCase {
    private func makeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("logresilience-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A rotation whose move fails leaves the active log intact.
    func testFailedRotationDoesNotTruncateActiveLog() throws {
        let dir = try makeDir()
        let rotated = dir.appendingPathComponent("paperlesssync.1.log")
        try Data("old".utf8).write(to: rotated)
        defer {
            _ = chflags(rotated.path, 0)
            try? FileManager.default.removeItem(at: dir)
        }
        XCTAssertEqual(chflags(rotated.path, UInt32(UF_IMMUTABLE)), 0)

        let logger = FileLogger(directory: dir, maxLogSize: 100)
        for index in 0..<10 {
            logger.log("INFO", message: "early-line-\(index) padding padding padding")
        }
        logger.flush()
        let text = try String(contentsOf: dir.appendingPathComponent("paperlesssync.log"), encoding: .utf8)
        XCTAssertTrue(text.contains("early-line-0"), "failed rotation truncated the active log")
    }

    /// A descriptor closed under the recorder does not raise an Objective-C exception on flush.
    func testFlushWithInvalidDescriptorDoesNotCrash() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = BreadcrumbRecorder(url: dir.appendingPathComponent("crumbs.log"))
        recorder.record(level: "INFO", category: "t", message: "hello")
        recorder.invalidateDescriptorForTesting()
        recorder.flush()
    }

    /// A rewrite that keeps failing backs off instead of re-reading the file on every write.
    func testFailedRewriteBacksOff() throws {
        let dir = try makeDir()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let file = dir.appendingPathComponent("crumbs.log")
        let recorder = BreadcrumbRecorder(url: file)
        recorder.record(level: "INFO", category: "t", message: "seed")
        recorder.flush()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        for index in 0..<1000 {
            recorder.record(level: "INFO", category: "t", message: "line \(index)")
        }
        recorder.flush()
        XCTAssertLessThanOrEqual(recorder.rewriteAttemptsForTesting, 4)
    }

    /// A transient open failure does not disable the recorder for good.
    func testRecorderRecoversAfterTransientFailure() throws {
        let dir = try makeDir()
        let sub = dir.appendingPathComponent("ro", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sub.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let file = sub.appendingPathComponent("crumbs.log")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sub.path)

        let recorder = BreadcrumbRecorder(url: dir.appendingPathComponent("other.log"))
        recorder.reconfigureForTesting(url: file)
        recorder.record(level: "INFO", category: "t", message: "first-lost")
        recorder.flush()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sub.path)
        recorder.record(level: "INFO", category: "t", message: "second-kept")
        recorder.flush()

        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("second-kept"))
    }
}
