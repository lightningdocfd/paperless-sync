// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// Upload failure logs carry a status code, a classified reason and a salted file label; never a response body or a filename.
@MainActor
final class UploadLogNoFilenameTests: XCTestCase {
    func testRejectedUploadLeavesNoFilenameFromTheResponseBodyInTheLog() async throws {
        let transport = PaperlessTransport(tokenStore: ConnectionSettings(syncRepo: MockQueueRepository()))
        let url = try XCTUnwrap(URL(string: "https://paperless.example.com/api/documents/post_document/"))
        let response = try XCTUnwrap(
            HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: ["Content-Type": "application/json"]))
        Logger.flushBreadcrumbsForTesting()
        let before = (try? String(contentsOf: Logger.currentBreadcrumbLogURL(), encoding: .utf8)) ?? ""
        let body = Data(#"{"document":["Alice Oncology.pdf: file type not supported"]}"#.utf8)

        do {
            _ = try await transport.validateUploadResponse(data: body, response: response, filename: "Alice Oncology.pdf")
            XCTFail("expected a rejection")
        } catch let error as NetworkError {
            guard case .clientError(400, _) = error else { return XCTFail("got \(error)") }
            XCTAssertFalse(error.logSafeDescription.contains("Alice"))
            XCTAssertTrue(error.logSafeDescription.contains("400"))
        }
        Logger.flushBreadcrumbsForTesting()

        let after = (try? String(contentsOf: Logger.currentBreadcrumbLogURL(), encoding: .utf8)) ?? ""
        let text = after.hasPrefix(before) ? String(after.dropFirst(before.count)) : after
        XCTAssertTrue(text.contains("Status 400"), "the status must still be logged: \(text)")
        XCTAssertFalse(text.contains("Alice"))
        XCTAssertFalse(text.contains("Oncology"))
        XCTAssertFalse(text.contains("not supported"), "the response body must not be logged")
    }

    func testFileLabelIsSaltedAndStable() {
        let label = Logger.fileLabel("Alice Oncology.pdf")
        XCTAssertEqual(label, Logger.fileLabel("Alice Oncology.pdf"))
        XCTAssertNotEqual(label, Logger.fileLabel("Bob.pdf"))
        XCTAssertFalse(label.contains("Alice"))
        let unsalted = "file-" + SHA256.hash(data: Data("Alice Oncology.pdf".utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        XCTAssertNotEqual(label, unsalted, "an unsalted digest of a known name can be matched by anyone")
    }
}
