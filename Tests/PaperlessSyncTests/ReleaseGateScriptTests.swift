// SPDX-License-Identifier: GPL-3.0-only
import XCTest

/// Runs `scripts/require-ci.sh` in a throwaway repository with a stubbed `gh`.
final class ReleaseGateScriptTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let passedJobs = #"{"jobs":[{"conclusion":"success"},{"conclusion":"success"}]}"#

    private var directory = URL(fileURLWithPath: "/")
    private var mainSHA = ""

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("require-ci-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // `run list` for ci.yml at the sha in `sha` answers runs.1, runs.2, ... repeating the last;
        // `run view ID` answers jobs.ID. Any other call, or a missing file, is an error.
        let stub = """
        #!/bin/sh
        if [ "$1 $2" = "run view" ]; then exec cat "jobs.$3"; fi
        case "$*" in "run list --workflow ci.yml --commit $(cat sha) "*) ;; *) exit 1 ;; esac
        n=$(($(cat calls 2>/dev/null || echo 0) + 1)); echo $n > calls
        while [ $n -gt 1 ] && [ ! -f runs.$n ]; do n=$((n - 1)); done
        exec cat runs.$n
        """
        try write(stub, to: "gh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: directory.appendingPathComponent("gh").path)
        _ = try run("/usr/bin/git", ["init", "-q"])
        mainSHA = try commit("on main")
        _ = try run("/usr/bin/git", ["update-ref", "refs/remotes/origin/main", mainSHA])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func write(_ text: String, to name: String) throws {
        try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func run(_ tool: String, _ arguments: [String],
                     environment: [String: String] = [:]) throws -> (status: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "\(directory.path):/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null",
                               "GIT_CONFIG_NOSYSTEM": "1"].merging(environment) { $1 }
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(bytes: data, encoding: .utf8) ?? "")
    }

    private func commit(_ message: String) throws -> String {
        _ = try run("/usr/bin/git", ["-c", "user.name=t", "-c", "user.email=t@example.invalid",
                                     "commit", "-q", "--allow-empty", "-m", message])
        return try run("/usr/bin/git", ["rev-parse", "HEAD"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func ciRun(_ id: Int, _ status: String, _ conclusion: String = "",
                       event: String = "push", branch: String = "main") -> String {
        #"{"databaseId":\#(id),"status":"\#(status)","conclusion":"\#(conclusion)","#
            + #""event":"\#(event)","headBranch":"\#(branch)"}"#
    }

    private func gate(_ responses: [String], jobs: String = passedJobs, sha: String? = nil,
                      jobsOf id: Int = 1, wait: Int = 30, appear: Int = 30) throws -> (status: Int32, output: String) {
        for (index, response) in responses.enumerated() {
            try write(response, to: "runs.\(index + 1)")
        }
        try write(jobs, to: "jobs.\(id)")
        try write(sha ?? mainSHA, to: "sha")
        let script = Self.root.appendingPathComponent("scripts/require-ci.sh").path
        return try run("/bin/bash", [script, sha ?? mainSHA],
                       environment: ["CI_WAIT_SECONDS": "\(wait)", "CI_APPEAR_SECONDS": "\(appear)",
                                     "CI_POLL_SECONDS": "0"])
    }

    private func assertRefused(_ result: (status: Int32, output: String), _ reason: String,
                               line: UInt = #line) {
        XCTAssertNotEqual(result.status, 0, result.output, line: line)
        XCTAssertTrue(result.output.contains(reason), result.output, line: line)
    }

    func testPassesAfterWaitingForTheRunToAppearAndFinish() throws {
        let result = try gate(["[]", "[\(ciRun(1, "queued"))]", "[\(ciRun(1, "in_progress"))]",
                               "[\(ciRun(1, "completed", "success"))]"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("(in_progress)"), result.output)
    }

    func testRefusesFailedAndCancelledRuns() throws {
        for conclusion in ["failure", "cancelled", "timed_out", "skipped"] {
            assertRefused(try gate(["[\(ciRun(1, "completed", conclusion))]"]), "concluded '\(conclusion)'")
        }
    }

    func testTheNewestRunDecides() throws {
        // Only run 2 has jobs, so passing means the gate viewed that run.
        let fixed = "[\(ciRun(1, "completed", "failure")),\(ciRun(2, "completed", "success"))]"
        let result = try gate([fixed], jobsOf: 2)
        XCTAssertEqual(result.status, 0, result.output)
        let broken = "[\(ciRun(1, "completed", "success")),\(ciRun(2, "completed", "failure"))]"
        assertRefused(try gate([broken]), "CI run 2")
    }

    func testRefusesWhenNoRunOnMainExists() throws {
        assertRefused(try gate(["[]"], appear: 0), "No CI run")
        let other = "[\(ciRun(1, "completed", "success", event: "pull_request")),"
            + "\(ciRun(2, "completed", "success", branch: "topic"))]"
        assertRefused(try gate([other], appear: 0), "No CI run")
    }

    func testRefusesARunThatNeverFinishesOrCannotBeRead() throws {
        assertRefused(try gate(["[\(ciRun(1, "in_progress"))]"], wait: 0), "last state: in_progress")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("runs.1"))
        assertRefused(try gate([], wait: 0), "last state: unreadable")
    }

    func testRefusesSkippedOrAbsentJobs() throws {
        let passed = ["[\(ciRun(1, "completed", "success"))]"]
        let skipped = #"{"jobs":[{"conclusion":"success"},{"conclusion":"skipped"}]}"#
        assertRefused(try gate(passed, jobs: skipped), "every job")
        assertRefused(try gate(passed, jobs: #"{"jobs":[]}"#), "every job")
    }

    func testRefusesACommitThatIsNotOnMain() throws {
        let sha = try commit("not on main")
        assertRefused(try gate(["[\(ciRun(1, "completed", "success"))]"], sha: sha), "not on origin/main")
    }

    func testReleaseWorkflowDependsOnTheGate() throws {
        let workflow = try String(contentsOf: Self.root.appendingPathComponent(".github/workflows/release.yml"),
                                  encoding: .utf8)
        XCTAssertTrue(workflow.contains("needs: gate"))
        XCTAssertTrue(workflow.contains(#"run: ./scripts/require-ci.sh "$GITHUB_SHA""#))
    }
}
