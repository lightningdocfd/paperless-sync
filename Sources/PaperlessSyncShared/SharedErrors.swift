// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Standardized Network Errors
package enum NetworkError: Error, LocalizedError {
    case invalidURL
    case invalidURLScheme(String)
    case authenticationFailed
    case serverError(Int)
    case badRequest(String)
    case unauthorized
    case forbidden
    case connectionFailed(Error)
    case fileTooLarge(Int64, Int64)
    case notPaperlessServer
    /// A 4xx the server will answer the same way every time (400 validation, 413 too large,
    /// 415 unsupported type, 422). Retrying resends the same bytes for the same verdict, so the
    /// sync engine treats this as terminal rather than scheduling backoff. 401/403/408/429 are
    /// deliberately *not* mapped here — they have their own handling or are transient.
    case clientError(Int, String)
    case unknown

    package var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid URL configuration"
        case .invalidURLScheme(let scheme): return "Invalid URL scheme '\(scheme)': only http:// and https:// are supported"
        case .authenticationFailed: return "Authentication failed"
        case .serverError(let code): return "Server error (Code: \(code))"
        case .badRequest(let msg): return "Bad request: \(msg)"
        case .unauthorized: return "Unauthorized (Check API Token)"
        case .forbidden: return "Forbidden (Check Permissions)"
        case .connectionFailed(let err): return "Connection failed: \(err.localizedDescription)"
        case .fileTooLarge(let size, let max): return "File too large: \(size / 1_048_576)MB exceeds \(max / 1_048_576)MB limit"
        case .notPaperlessServer: return "URL does not point to a Paperless-ngx server (unexpected response body)"
        case .clientError(let code, let msg): return "Rejected by server (HTTP \(code)): \(msg)"
        case .unknown: return "Unknown error"
        }
    }

    /// A description for logs: the case and status only, never a server-supplied message that may echo a filename.
    package var logSafeDescription: String {
        if case .clientError(let code, _) = self { return "clientError(HTTP \(code))" }
        return "\(self)"
    }
}

/// Validates that a URL uses only http or https schemes.
/// - Parameter url: The URL to validate
/// - Throws: `NetworkError.invalidURLScheme` if the scheme is not http or https
package func validateURLScheme(_ url: URL) throws {
    guard let scheme = url.scheme else {
        throw NetworkError.invalidURL
    }
    let lowerScheme = scheme.lowercased()
    guard lowerScheme == "http" || lowerScheme == "https" else {
        throw NetworkError.invalidURLScheme(scheme)
    }
}

/// Standardized Database Errors
package enum DatabaseError: Error, LocalizedError {
    case openFailed
    case createTableFailed
    case prepareFailed
    case bindFailed
    case executionFailed
    case stepFailed(Int32)
    case migrationFailed(Int, String)
    case queryFailed(String)
    case restoreSourceIsLiveDatabase
    case restoreSourceIsSymlink
    case restoreSourceInvalid(String)
    /// `refusedPaths` are the paths that were not recorded; every other path in the batch was.
    case queueFull(refused: Int, refusedPaths: [String])

    package var errorDescription: String? {
        switch self {
        case .openFailed: return "Failed to open database"
        case .createTableFailed: return "Failed to create tables"
        case .prepareFailed: return "Failed to prepare SQL statement"
        case .bindFailed: return "Failed to bind SQL parameter"
        case .executionFailed: return "SQL execution failed"
        case .stepFailed(let code): return "SQL step failed with code \(code)"
        case .migrationFailed(let version, let msg): return "Migration to v\(version) failed: \(msg)"
        case .queryFailed(let msg): return "Database query failed: \(msg)"
        case .restoreSourceIsLiveDatabase:
            return "Cannot restore the database from itself; choose a backup file"
        case .restoreSourceIsSymlink:
            return "Cannot restore from a symlink; choose the actual backup file"
        case .queueFull(let refused, _):
            return "The queue is full; \(refused) new file(s) were not recorded"
        case .restoreSourceInvalid(let reason):
            return "Backup file is not a valid database and cannot be restored: \(reason)"
        }
    }
}
