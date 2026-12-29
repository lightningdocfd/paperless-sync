// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// A pause between two consecutive samples, placed relative to the start of the measurement.
struct StallGap {
    let offsetSeconds: TimeInterval
    let durationSeconds: TimeInterval

    static func over(_ threshold: TimeInterval, in stamps: [Date], since start: Date) -> [StallGap] {
        zip(stamps, stamps.dropFirst()).compactMap { earlier, later in
            let duration = later.timeIntervalSince(earlier)
            guard duration > threshold else { return nil }
            return StallGap(offsetSeconds: earlier.timeIntervalSince(start), durationSeconds: duration)
        }
    }

    static func describe(_ gaps: [StallGap]) -> String {
        if gaps.isEmpty { return "none" }
        return gaps.map { "+\(Int($0.offsetSeconds * 1000))ms for \(Int($0.durationSeconds * 1000))ms" }
            .joined(separator: ", ")
    }
}

/// What `MainThreadStallProbe` saw during one measurement.
struct StallProbeReport {
    let threadGaps: [StallGap]
    let mainQueueGaps: [StallGap]
    let mainThreadSample: String?
    let sampleOffsetSeconds: TimeInterval?

    func log(taskPingGaps: [StallGap]) {
        print("  (c) gaps over 20ms, main-actor task ping: \(StallGap.describe(taskPingGaps))")
        print("  (c) gaps over 20ms, main-queue ping:      \(StallGap.describe(mainQueueGaps))")
        print("  (c) gaps over 20ms, plain thread:         \(StallGap.describe(threadGaps))")
        if let sampleOffsetSeconds {
            print("  (c) `sample` started at +\(Int(sampleOffsetSeconds * 1000))ms and suspends the process; later gaps may be its own")
        }
        if let mainThreadSample {
            print("  (c) main thread sample, begun while unresponsive (it may run on past the stall):\n\(mainThreadSample)")
        }
    }
}

// SAFETY: every mutable property is read and written only while `lock` is held.

/// Watches from a plain thread, outside Swift concurrency, to tell three causes of a stall apart:
/// gaps in `threadGaps` mean the whole process was not scheduled; gaps in `mainQueueGaps` alone mean the
/// main thread was blocked; gaps in neither mean only the `Task.sleep` ping was starved.
/// The main thread is sampled once if it stays unresponsive for `sampleAfter` seconds.
final class MainThreadStallProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private let samplerExited = DispatchSemaphore(value: 0)
    private let sampleFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("stall-sample-\(UUID().uuidString).txt")
    private let sampleCommand: [String]?
    private let sampleTimeout: TimeInterval
    private var stopRequested = false
    private var threadStamps: [Date] = []
    private var mainStamps: [Date] = []
    private var pingSentAt: Date?
    private var sampler: Process?
    private var sampledAt: Date?

    /// `sampleCommand` (executable, then arguments) replaces `sample` in tests.
    init(sampleCommand: [String]? = nil, sampleTimeout: TimeInterval = 15) {
        self.sampleCommand = sampleCommand
        self.sampleTimeout = sampleTimeout
    }

    var hasStartedSampling: Bool {
        lock.lock(); defer { lock.unlock() }
        return sampler != nil
    }

    func start(sampleAfter: TimeInterval) {
        append(main: true)
        let thread = Thread { [self] in
            while !isStopRequested {
                append(main: false)
                if let waiting = pingIfIdle(), waiting > sampleAfter { sampleOnce() }
                Thread.sleep(forTimeInterval: 0.003)
            }
            finished.signal()
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Stops the thread and returns the gaps it saw, plus the main-thread sample if one was taken.
    func stop(since start: Date, threshold: TimeInterval) -> StallProbeReport {
        lock.lock(); stopRequested = true; lock.unlock()
        finished.wait()
        append(main: true)
        lock.lock()
        let running = sampler
        lock.unlock()
        var sample: String?
        if let running {
            if awaitExit(of: running) {
                sample = (try? String(contentsOf: sampleFile, encoding: .utf8)).map { Self.mainThreadSection(of: $0) }
            } else {
                sample = "sample abandoned: still running after \(sampleTimeout)s, so there is no main-thread stack"
            }
            try? FileManager.default.removeItem(at: sampleFile)
        }
        lock.lock(); defer { lock.unlock() }
        return StallProbeReport(
            threadGaps: StallGap.over(threshold, in: threadStamps, since: start),
            mainQueueGaps: StallGap.over(threshold, in: mainStamps, since: start),
            mainThreadSample: sample,
            sampleOffsetSeconds: sampledAt?.timeIntervalSince(start)
        )
    }

    /// Main-thread stamps so far: one from `start`, then one per ping the main queue has run.
    var mainStampCount: Int {
        lock.lock(); defer { lock.unlock() }
        return mainStamps.count
    }

    /// False when the sampler outlived `sampleTimeout` and was terminated (killed if it ignored that).
    private func awaitExit(of process: Process) -> Bool {
        if samplerExited.wait(timeout: .now() + sampleTimeout) == .success { return true }
        process.terminate()
        if samplerExited.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
        return false
    }

    private var isStopRequested: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopRequested
    }

    private func append(main: Bool) {
        lock.lock(); defer { lock.unlock() }
        if main {
            mainStamps.append(Date())
            pingSentAt = nil
        } else {
            threadStamps.append(Date())
        }
    }

    /// Posts a main-queue ping when none is outstanding, else returns how long the last one has waited.
    private func pingIfIdle() -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        if let pingSentAt { return Date().timeIntervalSince(pingSentAt) }
        pingSentAt = Date()
        DispatchQueue.main.async { [self] in append(main: true) }
        return nil
    }

    private func sampleOnce() {
        lock.lock(); defer { lock.unlock() }
        guard sampler == nil else { return }
        let process = Process()
        let command = sampleCommand
            ?? ["/usr/bin/sample", "\(ProcessInfo.processInfo.processIdentifier)", "1", "-file", sampleFile.path]
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        process.terminationHandler = { [samplerExited] _ in samplerExited.signal() }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if (try? process.run()) != nil { (sampler, sampledAt) = (process, Date()) }
    }

    /// The first thread of `sample`'s call graph (the main thread). The test-runner frames above any app code
    /// and the load addresses are dropped, and the tree indentation becomes a depth number. Samples taken inside
    /// `stop` landed after the stall, so those frames are replaced by a count of them.
    static func mainThreadSection(of report: String, maxLines: Int = 600) -> String {
        let lines = report.components(separatedBy: "\n").drop { !$0.hasPrefix("Call graph:") }.dropFirst()
        let main = lines.prefix(1) + lines.dropFirst().prefix { !$0.contains(" Thread_") }
        let runnerImages = ["(in XCTest)", "(in XCTestCore)", "(in xctest)", "(in libXCTestSwiftSupport.dylib)", "(in dyld)"]
        let frames = main.filter { line in !runnerImages.contains { line.contains($0) } }.map { line in
            let branch = line.prefix { " +!:|".contains($0) }
            let frame = line.dropFirst(branch.count)
                .replacingOccurrences(of: #"\s+\[0x[^\]]*\]"#, with: "", options: .regularExpression)
            return "\(max(0, branch.count - 4) / 2) \(frame)"
        }
        let (kept, late) = removingProbeWait(from: frames)
        let total = frames.first.flatMap(sampleCount) ?? 0
        let note = late > 0
            ? ["\(late) of \(total) samples landed after the stall, in the probe's own wait; they say nothing about the cause"]
            : []
        let omitted = kept.count - maxLines
        return (note + kept.prefix(maxLines) + (omitted > 0 ? ["(\(omitted) more lines omitted)"] : []))
            .joined(separator: "\n")
    }

    /// The sample count of a "depth count symbol" line (the thread line has the same shape).
    private static func sampleCount(_ frame: String) -> Int? {
        let fields = frame.split(separator: " ")
        return fields.count > 1 ? Int(fields[1]) : nil
    }

    /// Drops every `MainThreadStallProbe.stop` frame with its callees, and totals the samples they held.
    private static func removingProbeWait(from frames: [String]) -> (kept: [String], samples: Int) {
        var kept: [String] = []
        var samples = 0
        var droppingBelow: Int?
        for frame in frames {
            let depth = Int(frame.prefix { $0 != " " }) ?? 0
            if let limit = droppingBelow, depth > limit { continue }
            droppingBelow = nil
            if frame.contains("MainThreadStallProbe.stop(") {
                droppingBelow = depth
                samples += sampleCount(frame) ?? 0
            } else {
                kept.append(frame)
            }
        }
        return (kept, samples)
    }
}
