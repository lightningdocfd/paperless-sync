// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

/// Unfinished browser downloads are skipped; ordinary folders that merely end in a similar suffix are not.
struct UnfinishedDownloadTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("unfinished-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func evaluator(_ root: URL) -> ExclusionEvaluator {
        ExclusionEvaluator(rules: ExclusionRules(categories: []), watchRoots: [root.path])
    }

    @Test(arguments: ["a.pdf.crdownload", "a.pdf.opdownload", "A.PDF.CRDOWNLOAD"])
    func browserMarkerFilesAreSkipped(_ name: String) throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(name)
        try Data("x".utf8).write(to: file)
        #expect(evaluator(root).reason(forPath: file.path) == .systemJunk)
    }

    @Test func safariDownloadBundleAndItsContentsAreSkipped() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("a.pdf.download", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let inner = bundle.appendingPathComponent("a.pdf")
        try Data("x".utf8).write(to: inner)
        #expect(evaluator(root).shouldExclude(path: bundle.path))
        #expect(evaluator(root).shouldExclude(path: inner.path))
    }

    @Test func watchRootAtOrInsideADownloadBundleIsSkipped() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("a.pdf.download", isDirectory: true)
        let nested = bundle.appendingPathComponent("parts", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for folder in [bundle, nested] {
            let inner = folder.appendingPathComponent("a.pdf")
            try Data("x".utf8).write(to: inner)
            #expect(evaluator(folder).shouldExclude(path: inner.path))
        }
    }

    @Test func ordinaryFolderWithABrowserSuffixStillScans() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("reports.crdownload", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let inner = folder.appendingPathComponent("q1.pdf")
        try Data("x".utf8).write(to: inner)
        #expect(!evaluator(root).shouldExclude(path: folder.path))
        #expect(!evaluator(root).shouldExclude(path: inner.path))
    }
}
