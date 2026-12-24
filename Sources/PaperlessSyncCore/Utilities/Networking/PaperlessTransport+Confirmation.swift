// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// The half of `PaperlessTransport` that establishes whether an accepted upload actually became a
/// document.
///
/// Split out of `PaperlessTransport.swift` purely for size — it is the same actor, and the poll
/// loop needs `sendAuthenticatedRequest`'s token refresh and pinned session like any other call.
extension PaperlessTransport {

    // MARK: - Task identifier and state parsing

    /// Extracts the consume-task identifier from a `post_document` response body.
    ///
    /// Paperless-ngx answers with the Celery task UUID as a bare JSON string. Builds before that
    /// change answer with the string `"OK"`, and a proxy can answer with anything at all — so the
    /// value is accepted only when it actually looks like a task identifier. Returning nil means
    /// "this upload cannot be confirmed", which the caller must treat as unverified rather than
    /// as success.
    nonisolated static func parseTaskID(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        if let identifier = root as? String {
            return isTaskIdentifier(identifier) ? identifier : nil
        }
        if let object = root as? [String: Any] {
            for key in ["task_id", "taskId", "id"] {
                if let identifier = object[key] as? String, isTaskIdentifier(identifier) {
                    return identifier
                }
            }
        }
        return nil
    }

    /// Lowercase with dashes and whitespace removed, so the two spellings of one task id compare equal.
    private nonisolated static func normalizedTaskID(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "")
    }

    /// A Celery task id is a UUID; some deployments strip the dashes.
    private nonisolated static func isTaskIdentifier(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if UUID(uuidString: trimmed) != nil { return true }
        return trimmed.count == 32 && trimmed.allSatisfy { $0.isHexDigit }
    }

    /// Interprets an `/api/tasks/` response.
    ///
    /// Accepts both the bare array and the paginated `{"results": [...]}` shape, and matches the
    /// task id explicitly: a server that ignores the `task_id` query parameter returns the whole
    /// task list, and confirming against someone else's row would authorise deleting a file the
    /// server never stored.
    nonisolated static func parseTaskState(from data: Data, taskID: String) -> PaperlessTaskState {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return .unknown }

        let rows: [[String: Any]]
        if let array = root as? [[String: Any]] {
            rows = array
        } else if let object = root as? [String: Any], let results = object["results"] as? [[String: Any]] {
            rows = results
        } else if let object = root as? [String: Any] {
            rows = [object]
        } else {
            return .unknown
        }

        let wanted = normalizedTaskID(taskID)
        guard let row = rows.first(where: { ($0["task_id"] as? String).map(normalizedTaskID) == wanted }) else {
            return .unknown
        }

        let status = (row["status"] as? String)?.uppercased() ?? ""
        let resultData = row["result_data"] as? [String: Any]

        switch status {
        case "SUCCESS":
            return .success(documentID: documentID(from: row, resultData: resultData))
        case "FAILURE", "REVOKED":
            return .failure(message: failureMessage(from: row, resultData: resultData, status: status))
        case "PENDING", "RECEIVED", "STARTED", "RETRY":
            return .incomplete
        default:
            return .unknown
        }
    }

    /// Reads the document id from a task row: `result_data.document_id` first, then
    /// `related_document_ids` under `result_data`, then on the row itself.
    private nonisolated static func documentID(from row: [String: Any], resultData: [String: Any]?) -> Int? {
        if let value = resultData?["document_id"] as? Int { return value }
        if let value = resultData?["document_id"] as? String { return Int(value) }
        if let ids = resultData?["related_document_ids"] as? [Int], let first = ids.first { return first }
        if let ids = resultData?["related_document_ids"] as? [String], let first = ids.first, let parsed = Int(first) {
            return parsed
        }
        if let ids = row["related_document_ids"] as? [Int], let first = ids.first { return first }
        if let ids = row["related_document_ids"] as? [String], let first = ids.first, let parsed = Int(first) {
            return parsed
        }
        if let value = row["related_document"] as? Int { return value }
        if let value = row["related_document"] as? String { return Int(value) }
        return nil
    }

    /// Builds the failure message for a FAILURE/REVOKED task row.
    ///
    /// Duplicate detection takes priority over any other message field: a non-null
    /// `result_data.duplicate_of` or a non-empty `duplicate_documents` list means the file already
    /// exists on the server; the message then starts with `PaperlessTaskState.duplicateMessagePrefix`,
    /// which is what `isDuplicateVerdict` keys on to keep the file rather than retry.
    private nonisolated static func failureMessage(from row: [String: Any], resultData: [String: Any]?, status: String) -> String {
        if let duplicateOf = resultData?["duplicate_of"], !(duplicateOf is NSNull) {
            return "\(PaperlessTaskState.duplicateMessagePrefix) \(duplicateOf)"
        }
        if let duplicateDocuments = row["duplicate_documents"] as? [Any], !duplicateDocuments.isEmpty {
            let ids = duplicateDocuments.map { "\($0)" }.joined(separator: ", ")
            return "\(PaperlessTaskState.duplicateMessagePrefix)(s) \(ids)"
        }

        let candidates = [
            resultData?["error_message"] as? String, resultData?["reason"] as? String, row["result"] as? String
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let fileName = row["task_file_name"] as? String
        if let duplicate = candidates.first(where: { namesDuplicate($0, fileName: fileName) }) {
            return "\(PaperlessTaskState.duplicateMessagePrefix): \(duplicate)"
        }
        if let message = candidates.first { return message }

        return "Server rejected the document (task \(status))"
    }

    /// True when the server wording, minus the filename prefix, says the content already exists;
    /// a database error such as "duplicate key value" does not count.
    private nonisolated static func namesDuplicate(_ text: String, fileName: String?) -> Bool {
        var body = text
        if let name = fileName, !name.isEmpty {
            body = body.replacingOccurrences(of: name, with: "", options: .caseInsensitive)
        }
        if body.lowercased().hasPrefix("not consuming"), let colon = body.range(of: ": ") {
            body = String(body[colon.upperBound...])
        }
        let lowered = body.lowercased()
        return lowered.contains("duplicate") && !lowered.contains("duplicate key") && !lowered.contains("unique constraint")
    }

    /// One `/api/tasks/` lookup, with no waiting.
    ///
    /// This is what the deferred-confirmation path uses: the wait belongs to the sync cycle, not to
    /// an upload slot, so the caller polls once per cycle and gets on with other work.
    func fetchTaskState(taskID: String, config: UploadConfig) async throws -> PaperlessTaskState {
        guard let baseURL = URL(string: config.paperlessURL),
            var components = URLComponents(
                url: baseURL.appendingPathComponent("api/tasks/"),
                resolvingAgainstBaseURL: false
            )
        else { throw NetworkError.invalidURL }
        try validateURLScheme(baseURL)
        components.percentEncodedQuery = "task_id=" + percentEncodedQueryValue(taskID)
        guard let url = components.url else { throw NetworkError.invalidURL }

        let (data, _) = try await sendAuthenticatedRequest(url: url, config: config, timeout: 30)
        return Self.parseTaskState(from: data, taskID: taskID)
    }

}
