// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

final class DuplicateFilenameVerdictTests: XCTestCase {
    private func state(name: String, result: String, withFileName: Bool = true) -> PaperlessTaskState {
        let id = "11111111-2222-3333-4444-555555555555"
        let fileField = withFileName ? "\"task_file_name\":\"\(name)\"," : ""
        let json = "[{\"task_id\":\"\(id)\",\(fileField)\"status\":\"FAILURE\",\"result\":\"Not consuming \(name): \(result)\"}]"
        return PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: id)
    }

    func testDuplicateWordInFilenameWithRealFailureIsNotDuplicate() {
        for name in ["Duplicate receipt.pdf", "invoice_duplicate.pdf"] {
            for withName in [true, false] {
                let result = state(name: name, result: "Unsupported mime type application/octet-stream", withFileName: withName)
                XCTAssertFalse(result.isDuplicateVerdict, "\(name) withName=\(withName)")
                if case .failure = result {} else { XCTFail("expected failure") }
            }
        }
    }

    func testRealDuplicateStillDetectedForDuplicateNamedFile() {
        XCTAssertTrue(state(name: "Duplicate receipt.pdf", result: "It is a duplicate of x (#12)").isDuplicateVerdict)
        XCTAssertTrue(state(name: "a.pdf", result: "It is a duplicate of x (#12)").isDuplicateVerdict)
    }

    func testDatabaseDuplicateKeyStillRetries() {
        XCTAssertFalse(state(name: "a.pdf", result: "duplicate key value violates unique constraint").isDuplicateVerdict)
    }
}
