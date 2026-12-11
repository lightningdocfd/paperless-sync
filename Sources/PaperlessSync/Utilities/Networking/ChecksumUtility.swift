// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation

/// Shared utility for high-performance, memory-efficient file hashing.
/// Aligned with Paperless-ngx SHA-256 standards.
enum ChecksumUtility {
    /// Computes the SHA-256 hash of a file at the given URL.
    /// Uses chunked reading to keep memory footprint low even for multi-GB files.
    static func computeSHA256(url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        
        var hasher = SHA256()
        let chunkSize = 1_048_576 // 1 MB chunks
        
        while true {
            guard let validData = try handle.read(upToCount: chunkSize), !validData.isEmpty else { break }
            hasher.update(data: validData)
        }
        
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
    
    /// Overload for path-based access.
    static func computeSHA256(path: String) throws -> String {
        return try computeSHA256(url: URL(fileURLWithPath: path))
    }
}
