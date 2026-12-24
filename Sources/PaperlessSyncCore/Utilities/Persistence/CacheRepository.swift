// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import PaperlessSyncShared
import SQLite3

protocol CacheRepositoryProtocol: Sendable {
    func replaceRemoteManifest(checksums: [String: Int]) throws
    /// Replaces the manifest and records the source marker (`ManifestSource.identifier`) of the server it came from.
    func replaceRemoteManifest(checksums: [String: Int], sourceURL: String?) throws
    /// The source marker of the server the stored manifest came from, or nil when none is recorded.
    func remoteManifestSourceURL() -> String?
    func isChecksumRemote(_ checksum: String) -> Bool
    func upsertTagCache(tags: [String: Int]) throws
}

extension CacheRepositoryProtocol {
    func replaceRemoteManifest(checksums: [String: Int], sourceURL: String?) throws {
        try replaceRemoteManifest(checksums: checksums)
    }

    func remoteManifestSourceURL() -> String? { nil }
}

final class CacheRepository: CacheRepositoryProtocol {
    /// Sentinel key for the manifest's source URL; never collides with a 64-hex checksum.
    private static let sourceURLKey = "source_url:"

    private let dbManager: DatabaseManager

    init(dbManager: DatabaseManager) {
        self.dbManager = dbManager
    }

    func replaceRemoteManifest(checksums: [String: Int]) throws {
        try replaceRemoteManifest(checksums: checksums, sourceURL: nil)
    }

    func remoteManifestSourceURL() -> String? {
        (try? dbManager.sync { db in
            var stmt: OpaquePointer?
            let sql = "SELECT checksum FROM remote_manifest WHERE checksum LIKE 'source_url:%' LIMIT 1"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW, let cString = sqlite3_column_text(stmt, 0) else { return nil }
            let key = String(cString: cString)
            return key.hasPrefix(Self.sourceURLKey) ? String(key.dropFirst(Self.sourceURLKey.count)) : nil
        }) ?? nil
    }

    func replaceRemoteManifest(checksums: [String: Int], sourceURL: String?) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "replace remote manifest") {
                // Delete all existing entries
                if sqlite3_exec(db, "DELETE FROM remote_manifest", nil, nil, nil) != SQLITE_OK {
                    throw DatabaseError.executionFailed
                }
                // Re-insert fresh set
                let sql = "INSERT INTO remote_manifest (checksum, server_id, updated_at) VALUES (?, ?, ?)"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
                    throw DatabaseError.prepareFailed
                }
                defer { sqlite3_finalize(stmt) }
                let now = Date().timeIntervalSince1970
                var rows = checksums
                if let sourceURL { rows[Self.sourceURLKey + sourceURL] = 0 }
                for (checksum, id) in rows {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_text(stmt, 1, checksum, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                    sqlite3_bind_int64(stmt, 2, Int64(id))
                    sqlite3_bind_double(stmt, 3, now)
                    if sqlite3_step(stmt) != SQLITE_DONE {
                        throw DatabaseError.executionFailed
                    }
                }
            }
        }
    }

    func isChecksumRemote(_ checksum: String) -> Bool {
        (try? dbManager.sync { db in
            let sql = "SELECT 1 FROM remote_manifest WHERE checksum = ? LIMIT 1"
            if let stmt = try? SQLiteStatement(db: db, sql: sql) {
                stmt.bind(1, text: checksum)
                return (try? stmt.step()) == true
            }
            return false
        }) ?? false
    }

    func upsertTagCache(tags: [String: Int]) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "upsert tag cache") {
                let sql = """
                INSERT INTO tag_cache (name, server_id, updated_at) VALUES (?, ?, ?)
                ON CONFLICT(name) DO UPDATE SET
                    server_id = excluded.server_id, updated_at = excluded.updated_at
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
                    throw DatabaseError.prepareFailed
                }
                defer { sqlite3_finalize(stmt) }
                
                let now = Date().timeIntervalSince1970
                for (name, id) in tags {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_text(stmt, 1, name, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                    sqlite3_bind_int64(stmt, 2, Int64(id))
                    sqlite3_bind_double(stmt, 3, now)
                    if sqlite3_step(stmt) != SQLITE_DONE {
                        throw DatabaseError.executionFailed
                    }
                }
            }
        }
    }
}

/// The credential-free marker stored for the server a cached manifest came from.
enum ManifestSource {
    /// SHA-256 hex of the lowercased scheme and host, the port and the path exactly as written; userinfo, query and fragment are left out.
    static func identifier(for rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var canonical = trimmed.lowercased()
        if let components = URLComponents(string: trimmed), let host = components.host {
            var path = components.percentEncodedPath
            while path.hasSuffix("/") { path.removeLast() }
            let port = components.port.map { ":\($0)" } ?? ""
            canonical = "\((components.scheme ?? "").lowercased())://\(host.lowercased())\(port)\(path)"
        }
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// True for a value `identifier(for:)` produced; anything else is an older raw URL marker.
    static func isIdentifier(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }
    }
}
