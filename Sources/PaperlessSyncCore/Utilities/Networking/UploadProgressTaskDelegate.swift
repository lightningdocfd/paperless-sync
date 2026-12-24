// SPDX-License-Identifier: GPL-3.0-only
//
//  UploadProgressTaskDelegate.swift
//  Byte-level progress for the multipart upload, delivered through a task-specific delegate.
//

import Foundation
import Synchronization

/// Decides which `didSendBodyData` callbacks are worth reporting.
///
/// URLSession can call back for every socket write, which for a large document is thousands of
/// main-actor hops. A report goes out only when at least 1% of the body has been sent since the
/// last one, plus exactly one final report when the whole body has gone, so an upload produces
/// at most ~101 updates however it is chunked.
struct UploadProgressCoalescer {
    private var lastReportedBytes: Int64 = 0
    private var finalReported = false

    /// Returns the progress to report for this callback, or nil to drop it.
    mutating func progress(bytesSent: Int64, totalBytes: Int64) -> (bytesSent: Int64, totalBytes: Int64)? {
        guard totalBytes > 0, !finalReported else { return nil }
        let sent = min(max(bytesSent, 0), totalBytes)
        if sent == totalBytes {
            finalReported = true
            lastReportedBytes = sent
            return (sent, totalBytes)
        }
        let step = max(totalBytes / 100, 1)
        guard sent - lastReportedBytes >= step else { return nil }
        lastReportedBytes = sent
        return (sent, totalBytes)
    }
}

/// Task-specific delegate that turns `didSendBodyData` into `UploadProgress` reports.
///
/// Passed to `URLSession.upload(for:fromFile:delegate:)`, it implements only the body-data
/// callback. URLSession asks a task delegate first and falls back to the session delegate for
/// anything it does not implement, so the redirect policy and server-trust handling in
/// `PinningSessionDelegate` still apply to the upload. Do not add redirect or challenge methods
/// here: they would silently replace pinning and the cross-origin redirect refusal.
final class UploadProgressTaskDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let filename: String
    /// The multipart body's size on disk, used when URLSession reports an unknown expected size.
    private let knownBodyBytes: Int64
    private let handler: @Sendable (UploadProgress) -> Void
    private let coalescer = Mutex(UploadProgressCoalescer())

    init(filename: String, knownBodyBytes: Int64, handler: @escaping @Sendable (UploadProgress) -> Void) {
        self.filename = filename
        self.knownBodyBytes = knownBodyBytes
        self.handler = handler
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let total = totalBytesExpectedToSend > 0 ? totalBytesExpectedToSend : knownBodyBytes
        let report = coalescer.withLock { $0.progress(bytesSent: totalBytesSent, totalBytes: total) }
        guard let report else { return }
        // Outside the lock: the handler is caller-supplied and may do arbitrary work.
        handler(UploadProgress(filename: filename, bytesSent: report.bytesSent, totalBytes: report.totalBytes))
    }
}
