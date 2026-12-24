// SPDX-License-Identifier: GPL-3.0-only
//
//  RetryPolicy.swift
//  The single rule for how many times a failing upload is retried and when a failure is permanent.
//

import Foundation
import PaperlessSyncShared
import Synchronization

/// `maxRetries = N` allows N retries after the first attempt (N + 1 attempts; 0 means one attempt).
/// A failure is terminal once `retries >= maxRetries`. Permanence is persisted in `queue.terminal`,
/// so changing `maxRetries` later never revives or strands a row. SQL that mirrors this rule
/// binds values from here rather than restating it.
struct RetryPolicy: Sendable, Equatable {
    /// `last_error` prefix of an authentication failure, which is retried by design.
    static let authFailureErrorPrefix = "Auth failed"

    let maxRetries: Int

    init(maxRetries: Int) {
        self.maxRetries = max(0, maxRetries)
    }

    /// Whether a failure on an attempt that already used `retries` retries is final.
    func isTerminal(retries: Int) -> Bool {
        retries >= maxRetries
    }
}

/// Which failures mean the server could not be reached, as opposed to the server judging this file.
/// An outage says nothing about the file, so it never spends a retry and never makes a row terminal.
enum ServerOutage {
    /// `last_error` shown on a row held back by an outage.
    static let lastError = "Server unreachable, will retry"

    /// URL error codes meaning no usable connection was ever established (refused, DNS, link down).
    private static let definiteURLErrorCodes: Set<Int> = [
        NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
        NSURLErrorNotConnectedToInternet, NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed
    ]

    /// Codes that can also strike mid-body after a connection worked, so they prove nothing alone.
    private static let ambiguousURLErrorCodes: Set<Int> = [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost]

    /// Gateway statuses (plus Cloudflare 520-524 and 530) meaning the origin could not be reached.
    private static let outageStatusCodes: Set<Int> = [502, 503, 504, 520, 521, 522, 523, 524, 530]

    /// Whether a post-failure check finds the server unreachable; true means it did not answer.
    typealias UnreachableProbe = @Sendable () async -> Bool

    /// True when the error alone proves no connection was made: refused, DNS, offline, or 502/503/504 and kin.
    static func isDefiniteOutage(_ error: Error) -> Bool {
        if let net = error as? NetworkError {
            switch net {
            case .serverError(let code): return outageStatusCodes.contains(code)
            case .connectionFailed(let inner): return isDefiniteOutage(inner)
            default: return false
            }
        }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && definiteURLErrorCodes.contains(ns.code)
    }

    /// True for a timeout or lost connection, which may have happened partway through a request body.
    static func isAmbiguousOutage(_ error: Error) -> Bool {
        if let net = error as? NetworkError, case .connectionFailed(let inner) = net {
            return isAmbiguousOutage(inner)
        }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ambiguousURLErrorCodes.contains(ns.code)
    }

    /// An outage is a definite error, or an ambiguous one while the probe finds the server unreachable.
    static func isOutage(_ error: Error, probe: UnreachableProbe? = nil) async -> Bool {
        if isDefiniteOutage(error) { return true }
        guard isAmbiguousOutage(error), let probe else { return false }
        return await probe()
    }
}

extension SyncEngine {
    /// Probe that asks the engine's own client whether the server answers right now; any reply, even a rejection, counts as up.
    func serverUnreachableProbe(
        _ cfg: UploadConfig, watchdogTimeout: Duration = .seconds(5)
    ) -> ServerOutage.UnreachableProbe {
        let client = self.client
        return {
            guard let base = URL(string: cfg.paperlessURL) else { return false }
            let verify = Task {
                try await client.verifyServerIdentity(
                    baseURL: base, credentials: cfg.credentials, extraHeaders: cfg.extraHeaders)
            }
            let timedOut = Mutex(false)
            let watchdog = Task {
                try await Task.sleep(for: watchdogTimeout)
                timedOut.withLock { $0 = true }
                verify.cancel()
            }
            defer { watchdog.cancel() }
            do {
                try await verify.value
                return false
            } catch {
                let ns = error as NSError
                let wasCancelled = error is CancellationError
                    || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
                if wasCancelled && timedOut.withLock({ $0 }) { return true }
                return ServerOutage.isDefiniteOutage(error) || ServerOutage.isAmbiguousOutage(error)
                    || error is CancellationError
            }
        }
    }
}
