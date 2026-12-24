// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

extension DiagnosticsRedactionTests {
    // MARK: - Names of hidden history rows

    func testMultiWordFilenameOfHiddenRowIsAbsentFromBundle() throws {
        let harness = try makeHarness()
        let path = "/Users/someone/Docs/Alice Oncology.pdf"
        _ = try harness.repository.addFile(path, fileSize: 10, initialStatus: .done)
        try harness.repository.clearUploadHistory()
        XCTAssertTrue(try harness.repository.getHistory(limit: 50).isEmpty, "the row must be hidden")
        let breadcrumbs = Logger.currentBreadcrumbLogURL()
        try Data("2026-01-01 ERROR Network Upload failed for Alice Oncology.pdf: Status 500\n".utf8).write(to: breadcrumbs)

        let result = try encodedBundle(harness, snapshot: makeSnapshot())

        XCTAssertFalse(result.json.contains("Alice"), "a hidden row's name must still be masked")
        XCTAssertFalse(result.json.contains("Oncology"))
    }

    /// Upload failure lines identify the file by a short hash, never its name.
    func testUploadFailureBreadcrumbCarriesNoFilename() async throws {
        _ = try makeHarness()
        let transport = PaperlessTransport(tokenStore: ConnectionSettings(syncRepo: MockQueueRepository()))
        let url = try XCTUnwrap(URL(string: "https://paperless.example.com/api/documents/post_document/"))
        let response = try XCTUnwrap(
            HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"]))

        _ = try? await transport.validateUploadResponse(data: Data("{}".utf8), response: response, filename: "Alice Oncology.pdf")
        Logger.flushBreadcrumbsForTesting()

        let text = (try? String(contentsOf: Logger.currentBreadcrumbLogURL(), encoding: .utf8)) ?? ""
        XCTAssertTrue(text.contains("Upload failed"), "the failure must reach the breadcrumb trail: \(text)")
        XCTAssertFalse(text.contains("Alice"))
        XCTAssertFalse(text.contains("Oncology"))
    }
}
