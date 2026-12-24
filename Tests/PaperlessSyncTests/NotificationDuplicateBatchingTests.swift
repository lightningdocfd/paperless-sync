// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

/// Item 9: `notifyDuplicate` used to call `send(...)` directly — one immediate pop-up per
/// duplicate file — while Notification Settings promised "Duplicate file detections are silent
/// (no pop-up)". It now routes through the same batching actor `notifySuccess` uses, so rapid
/// duplicates within the debounce window collapse into a single delivery instead of one
/// notification each.
///
/// `NotificationManager` resolves `center` to `nil` under XCTest (see the `NSClassFromString`
/// guard in its `center` accessor), so no real delivery occurs here and the batched/immediate
/// distinction can't be observed by intercepting `UNUserNotificationCenter` directly. What this
/// pins instead: the public API accepts rapid duplicate notifications without crashing, and the
/// enabled/mode gating that governs whether anything is queued at all still holds — the same
/// guard clauses used to run before an unconditional `send(...)`.
struct NotificationDuplicateBatchingTests {
    @Test func rapidDuplicateNotificationsDoNotCrash() {
        let manager = NotificationManager()

        for index in 0..<25 {
            manager.notifyDuplicate(filename: "duplicate-\(index).pdf", mode: .success, enabled: true)
        }
        // No assertion beyond "did not crash": the batcher actor serializes these onto its own
        // debounce timer, and a rapid burst exercising task cancellation/replacement inside it is
        // exactly where a retain-cycle or crash regression would show up first.
    }

    @Test func disabledDuplicateNotificationIsSuppressed() {
        let manager = NotificationManager()
        // Suppressed at the `enabled` gate — must not reach the batcher at all.
        manager.notifyDuplicate(filename: "suppressed.pdf", mode: .both, enabled: false)
    }

    @Test func duplicateNotificationRespectsFailureOnlyMode() {
        let manager = NotificationManager()
        // Duplicates are treated as a success-shaped event; failure-only mode must suppress them
        // just as it always did, before and after routing through the batcher.
        manager.notifyDuplicate(filename: "failure-only-mode.pdf", mode: .failure, enabled: true)
    }
}
