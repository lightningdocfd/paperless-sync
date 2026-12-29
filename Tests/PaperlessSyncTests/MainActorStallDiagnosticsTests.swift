// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

final class MainActorStallDiagnosticsTests: XCTestCase {

    /// Pings must be seen before the block, and the block must show up as a gap that reaches past its end.
    @MainActor
    func testStallProbeSeesABlockedMainThread() async throws {
        let probe = MainThreadStallProbe()
        let start = Date()
        probe.start(sampleAfter: 60)
        let deadline = Date().addingTimeInterval(30)
        while probe.mainStampCount < 4, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertGreaterThanOrEqual(probe.mainStampCount, 4, "main-queue pings must run while the main actor is free")
        let blockStart = Date().timeIntervalSince(start)
        usleep(300_000)
        let seen = probe.stop(since: start, threshold: 0.2)
        XCTAssertTrue(seen.mainQueueGaps.contains { $0.offsetSeconds + $0.durationSeconds >= blockStart + 0.29 })
        // A hosted runner may leave the whole process unscheduled, which is one of the causes being diagnosed.
        if ProcessInfo.processInfo.environment["CI"] != "true" {
            XCTAssertTrue(seen.threadGaps.isEmpty, "the probe's own thread must keep running while main is blocked")
        }
    }

    /// A sampler that never exits, and ignores SIGTERM, must not hold up the measurement.
    @MainActor
    func testStopAbandonsASamplerThatNeverExits() {
        let probe = MainThreadStallProbe(
            sampleCommand: ["/bin/sh", "-c", "trap '' TERM; exec /bin/sleep 120"], sampleTimeout: 0.5
        )
        let start = Date()
        probe.start(sampleAfter: 0.01)
        let deadline = Date().addingTimeInterval(30)
        while !probe.hasStartedSampling, Date() < deadline { usleep(5_000) }
        XCTAssertTrue(probe.hasStartedSampling)

        let stopStart = Date()
        let seen = probe.stop(since: start, threshold: 0.02)

        XCTAssertLessThan(Date().timeIntervalSince(stopStart), 60)
        XCTAssertEqual(seen.mainThreadSample?.hasPrefix("sample abandoned"), true)
    }

    /// The app frames sit below dozens of test-runner frames and must survive the trimming.
    func testMainThreadSectionKeepsTheDeepestFrames() {
        let runner = (1...100).map { depth in
            "    +" + String(repeating: " ", count: depth * 2 - 1) + "157 -[XCTestCase run]  (in XCTestCore) + 1  [0x1]"
        }
        let report = (["Analysis of sampling", "Call graph:", "    157 Thread_1   DispatchQueue_1: com.apple.main-thread"]
            + runner
            + [
                "    +   ! : 12 blockingLeaf  (in PaperlessSyncPackageTests) + 4  [0x1a2b]  Leaf.swift:3",
                "    157 Thread_2", "    + 157 otherThreadFrame  (in libsystem_pthread.dylib) + 1  [0x2]"
            ]).joined(separator: "\n")

        let section = MainThreadStallProbe.mainThreadSection(of: report)

        XCTAssertEqual(section, """
        0 157 Thread_1   DispatchQueue_1: com.apple.main-thread
        4 12 blockingLeaf  (in PaperlessSyncPackageTests) + 4  Leaf.swift:3
        """)
        XCTAssertTrue(MainThreadStallProbe.mainThreadSection(of: report, maxLines: 1).hasSuffix("(1 more lines omitted)"))
    }

    /// Samples caught inside the probe's own `stop` are counted as late, not shown as a cause.
    func testMainThreadSectionSetsAsideTheProbesOwnWait() {
        let report = """
        Call graph:
            817 Thread_1   DispatchQueue_1: com.apple.main-thread
            + 817 testBody()  (in Tests) + 1  [0x1]
            +   500 MainThreadStallProbe.stop(since:threshold:)  (in Tests) + 2  [0x2]
            +   ! 500 semaphore_wait_trap  (in libsystem_kernel.dylib) + 3  [0x3]
            +   300 slowMaintenance()  (in Tests) + 4  [0x4]
            +   17 MainThreadStallProbe.stop(since:threshold:)  (in Tests) + 5  [0x5]
            +     17 mach_msg  (in libsystem_kernel.dylib) + 6  [0x6]
        """

        XCTAssertEqual(MainThreadStallProbe.mainThreadSection(of: report), """
        517 of 817 samples landed after the stall, in the probe's own wait; they say nothing about the cause
        0 817 Thread_1   DispatchQueue_1: com.apple.main-thread
        1 817 testBody()  (in Tests) + 1
        2 300 slowMaintenance()  (in Tests) + 4
        """)
    }
}
