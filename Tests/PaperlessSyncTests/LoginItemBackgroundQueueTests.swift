// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore

/// Records the thread each launchctl runner call ran on; the lock guards every access.
private final class RunnerProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(args: [String], onMain: Bool)] = []
    let done = DispatchSemaphore(value: 0)

    func record(_ args: [String]) {
        lock.lock()
        calls.append((args, Thread.isMainThread))
        lock.unlock()
        done.signal()
    }

    var snapshot: [(args: [String], onMain: Bool)] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

@MainActor
final class LoginItemBackgroundQueueTests: XCTestCase {
    private var tempDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUp() async throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LoginItemBackgroundQueueTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDirectory)
    }

    func testLaunchctlRunnerExecutesOnBackgroundQueueAndPlistIsWritten() {
        let probe = RunnerProbe()
        let queue = DispatchQueue(label: "com.paperlesssync.test.launchctl")
        let settings = GeneralSettings(
            defaults: IsolatedRuntime.defaults,
            launchAgentsDirectory: tempDirectory,
            launchctlRunner: { args in probe.record(args) },
            appBundleURL: nil,
            launchctlQueue: queue
        )

        settings.autoStartAtLogin = true

        XCTAssertEqual(probe.done.wait(timeout: .now() + 5), .success)
        let calls = probe.snapshot
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.args.first, "enable")
        XCTAssertEqual(calls.first?.onMain, false, "runner must run on the background queue")
        let plist = tempDirectory.appendingPathComponent("com.paperlesssync.macos.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plist.path))
    }

    func testRunnerFailureOnBackgroundQueueDoesNotCrash() {
        let probe = RunnerProbe()
        let queue = DispatchQueue(label: "com.paperlesssync.test.launchctl.fail")
        let settings = GeneralSettings(
            defaults: IsolatedRuntime.defaults,
            launchAgentsDirectory: tempDirectory,
            launchctlRunner: { args in
                probe.record(args)
                throw NSError(domain: "test", code: 1)
            },
            appBundleURL: nil,
            launchctlQueue: queue
        )

        settings.autoStartAtLogin = true

        XCTAssertEqual(probe.done.wait(timeout: .now() + 5), .success)
    }
}
