// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// What the server was actually able to tell us about a document after `post_document` returned 2xx.
///
/// Paperless-ngx's upload endpoint is asynchronous. A 2xx means the bytes were accepted onto a
/// Celery queue — not that a document exists. The consume task that runs afterwards can still
/// reject the file (duplicate, unsupported type, OCR failure) and nothing ever revisits that 2xx.
///
/// Treating "accepted" as "stored" is harmless while the original file is left alone, and is data
/// loss the moment it is not: the post-upload action moves or trashes what may be the user's only
/// copy. Everything here exists so that decision is made against the consume task's verdict.
enum UploadConfirmation: Sendable, Equatable {
    /// The consume task reported SUCCESS — the document is on the server.
    case confirmed(documentID: Int?)

    /// The consume task reported FAILURE because the server already holds this content.
    /// The bytes are safe, but this upload created nothing.
    case duplicate(message: String)

    /// Storage could not be established either way: no task identifier came back, the server has
    /// no `/api/tasks/` endpoint, polling errored, or the task was still running at the deadline.
    /// Never treat this as success for a destructive action — the reason is only for the user.
    case unverified(reason: String)
}

/// The outcome of one upload attempt, plus the task identifier it can be traced by.
struct UploadReceipt: Sendable, Equatable {
    let taskID: String?
    let confirmation: UploadConfirmation

    static func unverified(_ reason: String, taskID: String? = nil) -> UploadReceipt {
        UploadReceipt(taskID: taskID, confirmation: .unverified(reason: reason))
    }
}

/// Decides when an upload has to be confirmed before the app is allowed to touch the original file.
///
/// Confirmation costs a poll loop against `/api/tasks/`, which waits on the server's consume
/// pipeline (OCR included) and can take a while for a large scan. That cost only buys anything
/// when losing the upload would also lose the file, so it is spent exactly there: on the actions
/// that move or trash the original. `keep` uploads are unchanged and pay nothing.
enum UploadConfirmationPolicy {
    /// How long a row may sit in `awaiting_confirmation` before it rejoins the retry path.
    /// Confirmation is polled outside the upload task group (see `processAwaitingConfirmations`),
    /// so this no longer blocks an upload slot — it only bounds how long a document waits behind
    /// a slow consume queue (OCR, or another job ahead of it) before the app gives up on it and,
    /// per `expireConfirmationIfStale`, requeues without necessarily spending a retry.
    static let confirmationTimeout: TimeInterval = 3600

    /// How long to wait before polling a still-parked row again, given how long it has already
    /// sat in `awaiting_confirmation` (`elapsedSinceParked`, measured from `updated_at`).
    ///
    /// A consume task can sit pending for 20+ minutes behind other jobs, so polling every sync
    /// cycle (2-3s) is thousands of pointless requests. The ladder still polls quickly while a
    /// fast task is likely to settle, then backs off to once a minute for the steady state of a
    /// slow one. Pure and monotone non-decreasing in its input; capped at 60s.
    static func confirmationPollBackoff(elapsedSinceParked: TimeInterval) -> TimeInterval {
        if elapsedSinceParked < 30 { return 5 }
        if elapsedSinceParked < 120 { return 15 }
        return 60
    }

    static func requiresConfirmation(postUploadAction rawValue: String) -> Bool {
        // An unrecognised action falls back to `keep`, matching `SyncSettings.normalizedPostUploadAction`.
        // That fallback is non-destructive, so it needs no confirmation.
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch PostUploadAction(rawValue: trimmed) ?? .keep {
        case .keep:
            return false
        case .moveToArchive, .trash:
            return true
        }
    }
}

/// Thrown when a destructive post-upload action was requested but storage could not be confirmed.
///
/// This travels the ordinary upload-failure path, so the item is re-queued with the standard
/// exponential backoff and eventually gives up at `maxRetries` — the same treatment as a network
/// failure. Retrying can resubmit bytes the server did in fact receive; Paperless answers that with
/// its own duplicate detection, which this app now honours (`UploadConfirmation.duplicate`).
struct UploadNotConfirmedError: LocalizedError, Equatable {
    let reason: String

    var errorDescription: String? {
        "Upload not confirmed by the server (\(reason)); the original file was left in place."
    }
}

/// The state of a Paperless-ngx consume task, as reported by `/api/tasks/`.
enum PaperlessTaskState: Sendable, Equatable {
    /// Queued, running, or awaiting retry.
    case incomplete
    case success(documentID: Int?)
    case failure(message: String)
    /// The server returned no row for this task identifier, or a status this app does not know.
    case unknown
}

extension PaperlessTaskState {
    /// Leads every failure message the transport builds from a structured duplicate signal.
    static let duplicateMessagePrefix = "Document is a duplicate of existing document"

    /// True only for a FAILURE the transport classified as "the server already holds this content".
    var isDuplicateVerdict: Bool {
        if case .failure(let message) = self { return message.hasPrefix(Self.duplicateMessagePrefix) }
        return false
    }
}
