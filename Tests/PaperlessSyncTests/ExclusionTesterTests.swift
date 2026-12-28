// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

@Suite struct ExclusionTesterTests {
    private let root = "/Users/Test_User/Watch"

    @Test func compareBucketsFilesByRuleSetChange() {
        let current = ExclusionRules(categories: [.wordProcessing])
        let proposed = ExclusionRules(categories: [.images])
        let files = ["\(root)/a.docx", "\(root)/b.png", "\(root)/c.pdf", "\(root)/e.docx"]
        let result = ExclusionTester.compare(current: current, proposed: proposed, files: files, roots: [root])
        #expect(result.newlyExcluded.map(\.path) == ["\(root)/b.png"])
        #expect(result.newlyIncluded.map(\.path) == ["\(root)/a.docx", "\(root)/e.docx"])
        #expect(result.newlyExcluded.first?.reason == .category(.images))
        #expect(result.newlyIncluded.first?.reason == .category(.wordProcessing))
        #expect(result.stillExcluded.isEmpty)
        #expect(result.includedCount == 3)
    }

    @Test func compareReportsStillExcludedWithProposedReason() {
        let rule = CustomExclusionRule(kind: .fileExtension, value: "zip")
        let current = ExclusionRules(categories: [.archives])
        let proposed = ExclusionRules(customRules: [rule])
        let result = ExclusionTester.compare(
            current: current, proposed: proposed, files: ["\(root)/a.zip"], roots: [root])
        #expect(result.stillExcluded == [.init(path: "\(root)/a.zip", reason: .custom(rule))])
        #expect(result.includedCount == 0)
    }

    @Test func verdictNamesTheExcludingCategory() {
        let rules = ExclusionRules(categories: [.archives])
        #expect(ExclusionTester.verdict(for: "\(root)/a.zip", rules: rules, roots: [root]) == .category(.archives))
        #expect(ExclusionTester.verdict(for: "\(root)/a.pdf", rules: rules, roots: [root]) == nil)
    }

    private func makeTree() throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("ExclTester-\(UUID().uuidString)")
        try fm.createDirectory(at: dir.appendingPathComponent("sub/deep"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent(".hiddenDir"), withIntermediateDirectories: true)
        for name in ["a.txt", "b.zip", ".hidden", "sub/c.txt", "sub/deep/d.txt", ".hiddenDir/e.txt"] {
            try Data("x".utf8).write(to: dir.appendingPathComponent(name))
        }
        try fm.createSymbolicLink(
            at: dir.appendingPathComponent("link.txt"), withDestinationURL: dir.appendingPathComponent("a.txt"))
        return dir
    }

    @Test func enumerationSkipsHiddenItemsAndSymlinksAndIgnoresExclusions() async throws {
        let dir = try makeTree()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await ExclusionTester.candidateFiles(roots: [dir.path], limit: 100)
        let names = Set(result.files.map { URL(fileURLWithPath: $0).lastPathComponent })
        #expect(names == ["a.txt", "b.zip", "c.txt", "d.txt"])
        #expect(!result.truncated)
    }

    @Test func enumerationTruncatesAtLimit() async throws {
        let dir = try makeTree()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await ExclusionTester.candidateFiles(roots: [dir.path], limit: 2)
        #expect(result.files.count == 2)
        #expect(result.truncated)
        let exact = await ExclusionTester.candidateFiles(roots: [dir.path], limit: 4)
        #expect(exact.files.count == 4)
        #expect(!exact.truncated)
    }

    @Test func enumerationStopsWhenCancelled() async throws {
        let dir = try makeTree()
        defer { try? FileManager.default.removeItem(at: dir) }
        let task = Task { () -> Int in
            while !Task.isCancelled { await Task.yield() }
            return await ExclusionTester.candidateFiles(roots: [dir.path], limit: 100).files.count
        }
        task.cancel()
        #expect(await task.value == 0)
    }
}

struct ExclusionPathDisplayTests {
    @Test(arguments: [
        ("/Users/Test_User/Scans/a/b.pdf", ["/Users/Test_User/Scans"], "Scans/a/b.pdf"),
        ("/Users/Test_User/Scans/a/b.pdf", ["/Users/Test_User/Scans/", "/Users/Test_User/Scans/a"], "a/b.pdf"),
        ("/Users/Test_User/ScansX/b.pdf", ["/Users/Test_User/Scans"], "/Users/Test_User/ScansX/b.pdf")
    ])
    func pathIsShownRelativeToItsWatchFolder(path: String, roots: [String], expected: String) {
        #expect(ExclusionPathList.displayPath(path, roots: roots) == expected)
    }
}
