// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

/// The numbers Preview Changes shows, and the draft it previews.
struct UploadRulesPreviewTests {
    private static let root = "/Users/Test_User/Scans"

    private static func makeFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rules-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Comparison

    @Test func uploadedQueuedOlderAndBlockedFilesAreCountedApart() {
        let names = ["done.jpg", "queued.jpg", "loose.jpg", "old.jpg", "empty.jpg", "app.js", "scan",
                     "new.docx", "old.docx", "cloud.docx", "keep.pdf"]
        let path = { (name: String) in "\(Self.root)/\(name)" }
        let facts = ExclusionScanFacts(
            probes: [path("app.js"): .unsupported, path("scan"): .type(.pdf)],
            uploaded: [path("done.jpg")], queued: [path("queued.jpg")],
            blocked: [path("empty.jpg"): "Empty", path("cloud.docx"): "Not downloaded from the cloud yet"],
            older: [path("old.docx"), path("old.jpg")])
        let result = ExclusionTester.compare(
            current: ExclusionRules(categories: [.wordProcessing]), proposed: ExclusionRules(categories: [.images]),
            files: names.map(path), roots: [Self.root], facts: facts)
        #expect(result.uploadedCount == 1)
        #expect(result.newlyExcluded.map(\.path) == [path("queued.jpg"), path("loose.jpg"), path("old.jpg")])
        #expect(result.newlyExcludedOlder == 1)
        #expect(result.newlyExcludedInQueue == 1)
        #expect(result.newlyIncluded.map(\.path) == [path("new.docx"), path("old.docx")])
        #expect(result.newlyIncludedOlder == 1)
        #expect(result.stillExcluded.map(\.path) == [path("empty.jpg"), path("app.js")])
        #expect(result.blocked == ["Not downloaded from the cloud yet": 1])
        #expect(result.includedCount == 4)
    }

    @Test func reasonsAreSummarizedMostCommonFirst() {
        let entries: [ExclusionVerdictEntry] = [
            .init(path: "a", reason: .unsupportedType), .init(path: "b", reason: .category(.images)),
            .init(path: "c", reason: .category(.images))
        ]
        #expect(ExclusionComparison.summary(entries) == "Images turned off: 2 · Unsupported file type: 1")
    }

    // MARK: - Facts

    @Test func overlappingWatchFoldersListAFileOnce() async throws {
        let dir = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inner = dir.appendingPathComponent("inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: inner.appendingPathComponent("a.pdf"))
        let found = await ExclusionTester.candidateFiles(roots: [dir.path, inner.path], enrolledAt: { _ in .distantFuture })
        #expect(found.files.count == 1)
        #expect(!found.truncated)
    }

    @Test func factsFollowWhatTheScanAndTheUploadStepCheck() async throws {
        let dir = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = { (name: String) in dir.appendingPathComponent(name).path }
        for (name, text) in ["Scan 15": "%PDF-1.7", "done.pdf": "1234", "edited.pdf": "1234", "dup.pdf": "1234",
                             "back.pdf": "1234", "big.pdf": "0123456789", "empty.pdf": ""] {
            try Data(text.utf8).write(to: URL(fileURLWithPath: path(name)))
        }
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let repo = CompositeSyncRepository(dbManager: db)
        for name in ["Scan 15", "done.pdf", "edited.pdf", "dup.pdf", "back.pdf"] {
            _ = try repo.addFile(path(name), fileSize: name == "Scan 15" ? 8 : 4)
        }
        let ids = Dictionary(uniqueKeysWithValues: try repo.getHistory(limit: 100).map { ($0.filePath, $0.id) })
        try repo.setStatus(id: #require(ids[path("done.pdf")]), status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        try repo.setStatus(id: #require(ids[path("edited.pdf")]), status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        try repo.setSkipped(id: #require(ids[path("dup.pdf")]), reason: "Duplicate")
        try repo.setSkipped(id: #require(ids[path("back.pdf")]), reason: ExclusionReason.skippedPrefix + "PDF turned off")
        try Data("changed since".utf8).write(to: URL(fileURLWithPath: path("edited.pdf")))

        let files = try repo.getHistory(limit: 100).map(\.filePath) + [path("big.pdf"), path("empty.pdf")]
        let candidates = ExclusionCandidates(files: files, newest: Dictionary(uniqueKeysWithValues: files.map { ($0, .distantPast) }))
        let facts = ExclusionScanFacts.gather(
            candidates, repository: repo, limits: ExclusionScanLimits(cutoff: Date(), maxFileSizeBytes: 9))

        #expect(facts.probe(path("Scan 15")) == .type(.pdf))
        #expect(facts.queued == [path("Scan 15")])
        #expect(facts.uploaded == [path("done.pdf")])
        #expect(facts.blocked == [
            path("dup.pdf"): "Skipped before, see History", path("big.pdf"): "Over the size limit",
            path("empty.pdf"): "Empty", path("edited.pdf"): "Over the size limit"
        ])
        #expect(facts.older.contains(path("back.pdf")))
        #expect(!facts.older.contains(path("Scan 15")), "a queued file needs no scan")
        #expect(!facts.lookupFailed)
    }

    @Test func filesWithADecidedOutcomeAreNotOpened() throws {
        let dir = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = ["done.pdf", "excluded.pdf", "new.pdf"].map { dir.appendingPathComponent($0).path }
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let repo = CompositeSyncRepository(dbManager: db)
        for path in paths {
            try Data("%PDF-1.7".utf8).write(to: URL(fileURLWithPath: path))
        }
        _ = try repo.addFile(paths[0], fileSize: 8)
        _ = try repo.addFile(paths[1], fileSize: 8, initialStatus: .skipped, skippedReason: "Duplicate")
        let ids = Dictionary(uniqueKeysWithValues: try repo.getHistory(limit: 10).map { ($0.filePath, $0.id) })
        try repo.setStatus(id: #require(ids[paths[0]]), status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        _ = try repo.excludeFromUploads(ids: [#require(ids[paths[1]])])

        let facts = ExclusionScanFacts.gather(
            ExclusionCandidates(files: paths), repository: repo, limits: ExclusionScanLimits())

        #expect(facts.uploaded == [paths[0]])
        #expect(facts.blocked == [paths[1]: "Excluded in History"])
        #expect(Set(facts.probes.keys) == [paths[2]], "only the undecided file is read")
    }

    @MainActor @Test func aSymlinkedWatchFolderListsPathsRelativeToIt() async throws {
        let dir = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: target.appendingPathComponent("sub/photo.jpg"))
        let link = dir.appendingPathComponent("Inbox")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let model = ExclusionTestModel(roots: [link.path], current: ExclusionRules())

        model.scan(draft: ExclusionRules(categories: [.images]))
        for _ in 0..<200 where model.phase != .done { try await Task.sleep(for: .milliseconds(25)) }

        let entry = try #require(model.comparison?.newlyExcluded.first)
        #expect(ExclusionPathList.displayPath(entry.path, roots: model.roots) == "Inbox/sub/photo.jpg")
    }

    // MARK: - Draft

    @MainActor @Test func unappliedEditsSurviveRulesSavedElsewhere() {
        let kept = CustomExclusionRule(kind: .folderName, value: "kept")
        let removed = CustomExclusionRule(kind: .folderName, value: "removed")
        let mine = CustomExclusionRule(kind: .fileExtension, value: "bak")
        let theirs = CustomExclusionRule(kind: .folderName, value: "theirs")
        let draft = ExclusionDraft(ExclusionRules(categories: [.images], customRules: [kept, removed]))
        draft.setCategory(.images, enabled: false)
        draft.setCategory(.pdf, enabled: true)
        draft.removeCustomRule(id: removed.id)
        draft.addCustomRule(mine)

        draft.rebase(onto: ExclusionRules(categories: [.images, .text], customRules: [kept, removed, theirs]))

        #expect(draft.exclusionRules == ExclusionRules(categories: [.pdf, .text], customRules: [kept, theirs, mine]))
    }

    @MainActor @Test func settingsKeepTheDraftAndApplyingItLeavesNothingPending() throws {
        let suite = TestDefaults.suiteName("rules-draft")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SyncSettings(permissionManager: PermissionManager(defaults: defaults), defaults: defaults)
        settings.exclusionDraft.setCategory(.images, enabled: true)
        #expect(!settings.exclusionRules.categories.contains(.images), "nothing applies before Apply")

        settings.replaceExclusionRules(settings.exclusionDraft.exclusionRules)

        #expect(settings.exclusionRules.categories.contains(.images))
        #expect(settings.exclusionDraft.exclusionRules == settings.exclusionRules)
    }
}
