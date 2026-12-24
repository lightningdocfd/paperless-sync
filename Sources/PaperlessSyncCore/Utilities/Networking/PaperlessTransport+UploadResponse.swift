// SPDX-License-Identifier: GPL-3.0-only
//
//  PaperlessTransport+UploadResponse.swift
//  Judging an upload response: error-status mapping and consume-task extraction.
//  An extension on the same actor, so isolation is unchanged.

import Foundation
import OSLog
import PaperlessSyncShared

extension PaperlessTransport {
    /// Decides whether an upload response is proof that the server accepted the document, and
    /// returns the consume-task identifier when it supplied one.
    ///
    /// Every rejection here has to throw. The caller treats a clean return as permission to run the
    /// post-upload action, which moves or trashes the user's original.
    /// Maps a non-2xx upload response onto a typed `NetworkError`, mirroring
    /// `PaperlessTransport.throwForErrorStatus` but carrying the (redacted) response body for the
    /// `clientError` case, since a caller deciding whether a 400/413/415/422 is worth surfacing to
    /// the user needs more than a bare status code.
    private static func throwForUploadErrorStatus(_ statusCode: Int, redactedMessage: String) throws -> Never {
        switch statusCode {
        case 403:
            throw NetworkError.forbidden
        case 404:
            throw NetworkError.badRequest("Resource not found (404)")
        case 408:
            throw NetworkError.badRequest("Request timeout (408)")
        case 409:
            throw NetworkError.badRequest("Conflict (409) — possible duplicate")
        case 429:
            throw NetworkError.badRequest("Rate limited (429) — too many requests")
        case 500...599:
            throw NetworkError.serverError(statusCode)
        default:
            // 400, 413, 415, 422, and any other 4xx not specially handled above: the request
            // itself is the problem (bad data, unsupported type), so retrying it unchanged can
            // never succeed. `clientError` is treated as terminal rather than retried.
            throw NetworkError.clientError(statusCode, redactedMessage)
        }
    }

    /// A body-free reason for an upload error status, safe to log.
    private static func uploadFailureReason(_ statusCode: Int) -> String {
        switch statusCode {
        case 403: return "forbidden"
        case 408, 429: return "transient client error"
        case 409: return "conflict"
        case 500...599: return "server error"
        default: return "rejected by server"
        }
    }

    func validateUploadResponse(data: Data, response: URLResponse, filename: String) throws -> String? {
        guard let httpResp = response as? HTTPURLResponse else {
            throw NetworkError.badRequest("Invalid response type")
        }

        try Self.throwIfInterceptedPage(httpResp, requestURL: response.url, body: data)

        if httpResp.statusCode == 401 {
            throw NetworkError.unauthorized
        }

        // Proactive redirect detection: check for redirect status codes
        if (300...399).contains(httpResp.statusCode) {
            let location = httpResp.value(forHTTPHeaderField: "Location") ?? "unknown"
            Logger.warning(
                "Upload endpoint returned redirect (HTTP \(httpResp.statusCode)) to \(location). "
                    + "Possible proxy or misconfiguration.",
                log: .network
            )
            throw NetworkError.badRequest("Upload endpoint redirect detected (HTTP \(httpResp.statusCode)); possible proxy")
        }

        guard (200...299).contains(httpResp.statusCode) else {
            let rawBody = String(data: data, encoding: .utf8) ?? "Unknown server error"
            let truncated = rawBody.count > 200 ? String(rawBody.prefix(200)) + "…" : rawBody
            // Redact token-like strings (32+ hex chars or base64-looking tokens) from the message stored on the row.
            let tokenPattern = try? NSRegularExpression(
                pattern: #"(?:[A-Za-z0-9+/]{32,}={0,2}|[0-9a-fA-F]{32,})"#
            )
            let safeBody = tokenPattern?.stringByReplacingMatches(
                in: truncated,
                range: NSRange(truncated.startIndex..., in: truncated),
                withTemplate: "[redacted]"
            ) ?? truncated
            // The body may echo the filename, so the log carries only the status and a coarse reason.
            Logger.error(
                "Upload failed for \(Logger.fileLabel(filename)): Status \(httpResp.statusCode) "
                    + "(\(Self.uploadFailureReason(httpResp.statusCode)))",
                log: .network
            )
            try Self.throwForUploadErrorStatus(httpResp.statusCode, redactedMessage: safeBody)
        }

        // Response-type validation. A 2xx carrying HTML is almost always an SSO/proxy login
        // interstitial rather than a stored document. This MUST throw rather than warn.
        // Mirrors `sendAuthenticatedRequest`.
        let contentType = httpResp.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard contentType.contains("application/json") else {
            Logger.error(
                "Upload for \(Logger.fileLabel(filename)) returned HTTP \(httpResp.statusCode) with non-JSON content type "
                    + "'\(contentType)'. Treating as failure — likely a login page or proxy redirect.",
                log: .network
            )
            throw NetworkError.badRequest("Server returned non-JSON response (likely a login page or proxy redirect)")
        }

        // "Accepted", not "stored" — the document only exists once the consume task succeeds.
        let taskID = Self.parseTaskID(from: data)
        if let taskID {
            Logger.info("Server accepted \(Logger.fileLabel(filename)) for processing (task \(taskID.prefix(8))…)", log: .network)
        } else {
            Logger.info(
                "Server accepted \(Logger.fileLabel(filename)), but returned no consume-task identifier — "
                    + "storage cannot be confirmed.",
                log: .network
            )
        }
        return taskID
    }
}
