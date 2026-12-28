// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

/// Files excluded in History stay out of the What to Upload preview and are not reopened by a rule change.
final class UploadExclusionPreviewTests: XCTestCase {
    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!
    private var dir: URL!
    private let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, 0x4A, 0x46, 0x49, 0x46, 0, 1]
    private let ruleReason = ExclusionReason.skippedPrefix + "Images turned off"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("excluded-preview-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = DatabaseManager(path: dir.appendingPathComponent("live.db").path)
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        try? FileManager.default.removeItem(at: dir)
    }

    private func excludedImage() throws -> String {
        let url = dir.appendingPathComponent("photo.jpg")
        try Data(jpeg).write(to: url)
        _ = try repo.addFile(url.path, fileSize: Int64(jpeg.count), initialStatus: .skipped, skippedReason: ruleReason)
        _ = try repo.excludeFromUploads(ids: [XCTUnwrap(repo.getHistory(limit: 1).first).id])
        return url.path
    }

    private func preview(_ path: String) -> ExclusionComparison {
        let facts = ExclusionScanFacts.gather(
            ExclusionCandidates(files: [path], newest: [path: Date()]), repository: repo,
            limits: ExclusionScanLimits(cutoff: nil, maxFileSizeBytes: 0))
        return ExclusionTester.compare(
            current: ExclusionRules(categories: [.images]), proposed: ExclusionRules(), files: [path], roots: [dir.path], facts: facts)
    }

    func testThePreviewLeavesOutAnExcludedFile() throws {
        XCTAssertTrue(preview(try excludedImage()).newlyIncluded.isEmpty)
    }

    func testThePreviewLeavesOutAnExcludedFileThatWasEdited() throws {
        let path = try excludedImage()
        try Data(jpeg + [1, 2, 3]).write(to: URL(fileURLWithPath: path))
        XCTAssertTrue(preview(path).newlyIncluded.isEmpty)
    }

    func testAScanDoesNotReopenAnExcludedRuleSkip() throws {
        let path = try excludedImage()
        let size = Int64(jpeg.count)
        _ = try repo.addFile(path, fileSize: size)
        _ = try repo.addFilesWithStatus(
            [ScannedFile(path: path, size: size + 3, status: .pending, hash: nil, mtime: 100, skippedReason: nil)],
            bypassDebounce: true)
        XCTAssertEqual(try repo.getExcludedUploads().first?.status, .skipped)
    }
}
