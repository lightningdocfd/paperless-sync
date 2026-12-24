// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore

/// Filenames, quoted names, dotted folders and per-export salting across every file of an exported bundle.
@MainActor
extension DiagnosticsRedactionTests {
    // MARK: - Filenames in free text, dotted folders, per-export salt

    func exportedFiles(_ harness: Harness, directory: URL) throws -> String {
        let url = directory.appendingPathComponent("bundle.json")
        try DiagnosticsExporter.export(
            to: url,
            settings: DiagnosticsSettingsSources(
                connection: harness.connectionSettings, sync: harness.syncSettings, notification: harness.notificationSettings,
                power: harness.powerSettings),
            db: harness.repository, appSnapshot: makeSnapshot(), breadcrumbLines: 20)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return try names.map { try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8) }
            .joined(separator: "\n")
    }

    func seedNamedFiles(_ harness: Harness) throws {
        let folder = "/Users/Test_User/St.Mary's Notes"
        harness.syncSettings.watchPaths = [folder]
        _ = try harness.repository.addFile("\(folder)/Tax Return 2025.pdf", fileSize: 9, initialStatus: .pending)
        _ = try harness.repository.addFile("\(folder)/ward round.docx", fileSize: 9, initialStatus: .pending)
        let items = try harness.repository.getHistory(limit: 10)
        let tax = try XCTUnwrap(items.first { $0.filePath.hasSuffix("Tax Return 2025.pdf") })
        let ward = try XCTUnwrap(items.first { $0.filePath.hasSuffix("ward round.docx") })
        try harness.repository.setStatus(
            id: tax.id, status: .failed,
            error: "Post-upload action failed: \"Tax Return 2025.pdf\" could not be moved to 'ward round.docx'",
            nextRetry: nil, incrementRetry: false)
        try harness.repository.setStatus(
            id: ward.id, status: .failed,
            error: "Not consuming ward round.docx: Tax Return 2025.pdf is corrupt", nextRetry: nil, incrementRetry: false)
    }

    func testBundleFilesHideQuotedAndBareFilenamesAndDottedFolders() throws {
        let harness = try makeHarness()
        let breadcrumbURL = redirectBreadcrumbLog()
        try seedNamedFiles(harness)
        try Data("[1] Failed to open 'Tax Return 2025.pdf' in St.Mary's Notes\n".utf8).write(to: breadcrumbURL)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let everything = try exportedFiles(harness, directory: directory)

        for leak in ["Tax Return", "2025.pdf", "ward round", "ward", "St.Mary", "Mary's", "Notes", "someone"] {
            XCTAssertFalse(everything.localizedCaseInsensitiveContains(leak), "\(leak) leaked into the bundle")
        }
    }

    func testTwoExportsOfTheSameDataUseDifferentTokens() throws {
        let harness = try makeHarness()
        try seedNamedFiles(harness)

        let first = try encodedBundle(harness, snapshot: makeSnapshot()).bundle
        let second = try encodedBundle(harness, snapshot: makeSnapshot()).bundle

        XCTAssertEqual(first.recentItems.count, second.recentItems.count)
        for (one, two) in zip(first.recentItems, second.recentItems) {
            XCTAssertNotEqual(one.filePath, two.filePath, "Tokens must not be comparable across bundles")
        }
        XCTAssertNotEqual(first.config.watchPaths, second.config.watchPaths)
    }
}
