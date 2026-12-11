// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// A single file discovered by a scan, ready to be inserted into the upload queue.
/// Carried from `FileScanner` through `SyncRepositoryProtocol` into `QueueRepository`.
struct ScannedFile: Sendable, Equatable {
    /// Absolute filesystem path of the file.
    let path: String
    /// Size in bytes at the time of the scan; used for change detection.
    let size: Int64
    /// Status the row should take when inserted (`.pending`, or `.skipped` when the hash is a known duplicate).
    let status: QueueStatus
    /// SHA-256 of the contents, when the scan had budget to compute it.
    let hash: String?
    /// The file's on-disk modification time, in epoch seconds, at the time of the scan. Persisted
    /// so a later destructive post-upload action can re-stat the file and confirm it is still the
    /// same content that was uploaded before moving or trashing it.
    let mtime: Double?
    /// Why the row is `.skipped`, when `status == .skipped` (e.g. "Empty file"). `nil` for any
    /// other status, or for a skip that has no user-facing reason (the known-duplicate-hash skip
    /// predates this field and still leaves it `nil`).
    let skippedReason: String?

    init(
        path: String, size: Int64, status: QueueStatus, hash: String? = nil, mtime: Double? = nil,
        skippedReason: String? = nil
    ) {
        self.path = path
        self.size = size
        self.status = status
        self.hash = hash
        self.mtime = mtime
        self.skippedReason = skippedReason
    }
}
