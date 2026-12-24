// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct WatchFolderRescanModelTests {
    @Test(arguments: [
        (["/a"], [String](), false, true),
        ([String](), ["/Volumes/X"], false, true),
        ([String](), [String](), false, false),
        (["/a"], ["/Volumes/X"], true, false)
    ])
    func rescanEnablement(watch: [String], unavailable: [String], scanning: Bool, expected: Bool) {
        #expect(
            RescanControlPolicy.isEnabled(watchPaths: watch, unavailableFolders: unavailable, isScanning: scanning)
                == expected)
    }

    @Test func thresholdFallsBackToNowOnFirstRun() {
        let now = Date()
        #expect(ExistingFilesPolicy.threshold(lastRunTime: .distantPast, now: now) == now)
        let last = now.addingTimeInterval(-100)
        #expect(ExistingFilesPolicy.threshold(lastRunTime: last, now: now) == last)
    }

    @Test func displayTextShowsCapPlus() {
        #expect(ExistingFileCount(count: 12, isCapped: false).displayText == "12")
        #expect(ExistingFileCount(count: 10_000, isCapped: true).displayText.hasSuffix("+"))
    }

    @Test func gatePromptsOncePerPathAndNeverForZero() {
        var gate = ExistingFilesPromptGate()
        let some = ExistingFileCount(count: 3, isCapped: false)
        let zero = gate.shouldPrompt(path: "/a", count: ExistingFileCount(count: 0, isCapped: false))
        let first = gate.shouldPrompt(path: "/a", count: some)
        let repeated = gate.shouldPrompt(path: "/a", count: some)
        let other = gate.shouldPrompt(path: "/b", count: some)
        #expect(!zero)
        #expect(first)
        #expect(!repeated)
        #expect(other)
    }

    @Test func promptTitleNamesFolder() {
        let prompt = ExistingFilesPrompt(path: "/x/Scans", count: ExistingFileCount(count: 5, isCapped: false))
        #expect(prompt.title == "Upload 5 existing files from Scans?")
    }

    @Test func countHonoursAgeExclusionsHiddenEmptyAndCap() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("existing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = Date().addingTimeInterval(-86_400 * 30)
        func make(_ name: String, _ body: String = "data", date: Date? = old) throws {
            let url = root.appendingPathComponent(name)
            try body.write(to: url, atomically: true, encoding: .utf8)
            if let date {
                try FileManager.default.setAttributes(
                    [.modificationDate: date, .creationDate: date], ofItemAtPath: url.path)
            }
        }
        try make("a.pdf")
        try make("b.pdf")
        try make("c.zip")
        try make(".hidden.pdf")
        try make("empty.pdf", "")
        let rules = ExclusionRules(categories: [.archives], customRules: [])
        let evaluator = ExclusionEvaluator(rules: rules, watchRoots: [root.path])
        let threshold = Date().addingTimeInterval(60)
        let result = ExistingFilesPolicy.countSkippedFiles(in: root.path, exclusions: evaluator, olderThan: threshold)
        #expect(result == ExistingFileCount(count: 2, isCapped: false))
        let notOld = ExistingFilesPolicy.countSkippedFiles(
            in: root.path, exclusions: evaluator, olderThan: Date().addingTimeInterval(-3_600))
        #expect(notOld.count == 0)
        let capped = ExistingFilesPolicy.countSkippedFiles(
            in: root.path, exclusions: evaluator, olderThan: threshold, cap: 1)
        #expect(capped == ExistingFileCount(count: 1, isCapped: true))
    }
}
