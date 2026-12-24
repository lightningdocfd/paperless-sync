// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

/// Paperless-ngx's current `/api/tasks/` row shape nests everything under `result_data` and adds
/// `related_document_ids`; the legacy `result`/`related_document` fields are absent entirely. This
/// covers `parseTaskState` against the exact live rows verified against a running 3.1.3 instance
/// (see the parent task's notes), alongside the pre-existing legacy-shape coverage in
/// UploadConfirmationTests.swift.
struct UploadConfirmationLiveShapeTests {

    private let taskID = "3f2a9c1e-4b5d-4a6f-8c7b-0d1e2f3a4b5c"

    @Test func parseTaskStateReadsSuccessFromLiveShape() throws {
        let json = """
            {"id":11583,"task_id":"\(taskID)","task_type":"consume_file","status":"success",
             "result_data":{"document_id":5398},"related_document_ids":[5398],"owner":3}
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID) == .success(documentID: 5398))
    }

    /// `related_document_ids` alone (no `result_data.document_id`) must still resolve the id.
    @Test func parseTaskStateFallsBackToRelatedDocumentIDsWhenResultDataHasNoDocumentID() throws {
        let json = """
            {"id":1,"task_id":"\(taskID)","status":"success",
             "result_data":{},"related_document_ids":[777]}
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID) == .success(documentID: 777))
    }

    /// Some servers serialise the ids as strings; both locations must parse.
    @Test func parseTaskStateReadsStringRelatedDocumentIDs() throws {
        let top = """
            {"task_id":"\(taskID)","status":"SUCCESS","result_data":{},"related_document_ids":["31"]}
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(top.utf8), taskID: taskID) == .success(documentID: 31))
        let nested = """
            {"task_id":"\(taskID)","status":"SUCCESS","result_data":{"related_document_ids":["32"]}}
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(nested.utf8), taskID: taskID) == .success(documentID: 32))
    }

    @Test func parseTaskStateReadsFailureFromLiveShape() throws {
        let json = """
            {"id":2,"task_id":"\(taskID)","status":"failure",
             "result_data":{"error_message":"invoice.pdf: Not consumable"}}
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID)
            == .failure(message: "invoice.pdf: Not consumable"))
    }

    @Test func parseTaskStateReadsFailureReasonFromLiveShape() throws {
        let json = """
            {"id":3,"task_id":"\(taskID)","status":"failure",
             "result_data":{"reason":"Unsupported file type"}}
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID) == .failure(message: "Unsupported file type"))
    }

    /// A non-null `duplicate_of` must produce a failure message containing "duplicate" (with the
    /// id named), regardless of any other message field also present.
    @Test func parseTaskStateReadsDuplicateOfFromLiveShape() throws {
        let json = """
            {"id":4,"task_id":"\(taskID)","status":"failure",
             "result_data":{"duplicate_of":5398,"error_message":"It is a duplicate"}}
            """
        let state = PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID)
        guard case .failure(let message) = state else {
            Issue.record("Expected .failure, got \(state)")
            return
        }
        #expect(message.lowercased().contains("duplicate"))
        #expect(message.contains("5398"), "the duplicate's document id must be named in the message")
    }

    /// A null `duplicate_of` (the common case: not a duplicate) must not be mistaken for one.
    @Test func parseTaskStateNullDuplicateOfIsNotTreatedAsADuplicate() throws {
        let json = """
            {"id":5,"task_id":"\(taskID)","status":"failure",
             "result_data":{"duplicate_of":null,"error_message":"Corrupt file"}}
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID) == .failure(message: "Corrupt file"))
    }

    @Test func parseTaskStateReadsNonEmptyDuplicateDocumentsList() throws {
        let json = """
            {"id":6,"task_id":"\(taskID)","status":"failure",
             "duplicate_documents":[5398,5399]}
            """
        let state = PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID)
        guard case .failure(let message) = state else {
            Issue.record("Expected .failure, got \(state)")
            return
        }
        #expect(message.lowercased().contains("duplicate"))
        #expect(message.contains("5398"))
    }

    @Test func parseTaskStateLowercaseStatusIsRecognised() throws {
        let json = """
            {"id":7,"task_id":"\(taskID)","status":"pending"}
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID) == .incomplete)
    }
}
