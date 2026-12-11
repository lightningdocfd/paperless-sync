// SPDX-License-Identifier: GPL-3.0-only
//
//  DatabaseManager+IntegrityCheck.swift
//  The startup quick_check, its verdict type and BUSY/LOCKED retry.
//  Extension on DatabaseManager (see DatabaseManager.swift for the type and its stored state).

import Foundation
import OSLog
import SQLite3

extension DatabaseManager {
    /// Fast structural check used only on the startup `open()` path (see the call site in
    /// `openLocked()`). `PRAGMA quick_check` skips the exhaustive UNIQUE/foreign-key cross-index
    /// verification `integrity_check` does and stops at the first structural problem, but still
    /// walks every b-tree page and catches the corruption this guard exists for. The full check
    /// remains available via `checkIntegrityInternal()`/`checkIntegrity()` for the user-triggered
    /// Advanced-settings check, and independently in `DatabaseManager+Backup.swift` for restore
    /// validation — neither of those is on the launch path.
    enum QuickCheckResult: Equatable {
        case ok
        case corrupt
        case unavailable(Int32)
    }

    /// Corrupt only on a non-"ok" result row or SQLITE_CORRUPT/SQLITE_NOTADB; any other failure
    /// (BUSY, IOERR, CANTOPEN, FULL) is `unavailable` and must not trigger a rename.
    func quickCheckInternal() -> QuickCheckResult {
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "PRAGMA quick_check;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard prepared == SQLITE_OK else { return Self.classify(prepared) }
        let stepped = sqlite3_step(stmt)
        guard stepped == SQLITE_ROW else { return Self.classify(stepped) }
        guard let result = sqlite3_column_text(stmt, 0) else { return .corrupt }
        return String(cString: result) == "ok" ? .ok : .corrupt
    }

    private static func classify(_ code: Int32) -> QuickCheckResult {
        let primary = code & 0xFF
        return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB ? .corrupt : .unavailable(code)
    }

    /// Pauses between startup quick-check retries, spent only while the file is busy or locked.
    static let quickCheckRetryDelays: [TimeInterval] = [0.1, 0.2, 0.3]

    /// Busy timeout per quick-check attempt; with the delays above the worst case is about 1.6 s.
    static let quickCheckBusyTimeoutMs: Int32 = 250

    /// `quickCheckInternal()`, re-run after a short wait only while the file is BUSY or LOCKED.
    /// Corrupt, ok and other unavailable verdicts (IOERR, FULL, CANTOPEN) are returned at once.
    /// Must be called on `queue`.
    func quickCheckRetryingWhenUnavailable() -> QuickCheckResult {
        let check = quickCheckOverride ?? { self.quickCheckInternal() }
        var result = check()
        for delay in Self.quickCheckRetryDelays {
            guard case .unavailable(let code) = result,
                code & 0xFF == SQLITE_BUSY || code & 0xFF == SQLITE_LOCKED
            else { return result }
            Thread.sleep(forTimeInterval: delay)
            result = check()
        }
        return result
    }
}
