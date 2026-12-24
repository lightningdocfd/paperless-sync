// SPDX-License-Identifier: GPL-3.0-only
import Testing

@testable import PaperlessSyncCore

struct ForceSyncAvailabilityTests {
    @Test(arguments: [AppPauseReason.engineStalled, .lowPowerMode, .batteryPower])
    func forceSyncAllowedForReasonsItClears(reason: AppPauseReason) {
        #expect(
            HistoryView.canForceSync(pauseReason: reason, isSyncing: false, isSafeMode: false, dbOpenFailed: false))
    }

    @Test(arguments: [
        AppPauseReason.manual, .safeMode, .authLockout, .networkOffline, .restrictedNetwork,
        .locationPermissionNotDetermined, .permissionDenied, .monitoringUnavailable
    ])
    func forceSyncBlockedForReasonsItCannotClear(reason: AppPauseReason) {
        #expect(
            !HistoryView.canForceSync(pauseReason: reason, isSyncing: false, isSafeMode: false, dbOpenFailed: false))
    }

    @Test func forceSyncBlockedWhileSyncingInSafeModeOrWithoutDatabase() {
        #expect(!HistoryView.canForceSync(pauseReason: nil, isSyncing: true, isSafeMode: false, dbOpenFailed: false))
        #expect(!HistoryView.canForceSync(pauseReason: nil, isSyncing: false, isSafeMode: true, dbOpenFailed: false))
        #expect(!HistoryView.canForceSync(pauseReason: nil, isSyncing: false, isSafeMode: false, dbOpenFailed: true))
        #expect(HistoryView.canForceSync(pauseReason: nil, isSyncing: false, isSafeMode: false, dbOpenFailed: false))
    }

    @Test func helpTextExplainsEachBlock() {
        #expect(
            HistoryView.forceSyncHelpText(pauseReason: nil, isSyncing: false, isSafeMode: false, dbOpenFailed: true)
                == "Unavailable: the database is unavailable.")
        #expect(
            HistoryView.forceSyncHelpText(
                pauseReason: .manual, isSyncing: false, isSafeMode: false, dbOpenFailed: false)
                == "Unavailable while paused.")
        #expect(
            HistoryView.forceSyncHelpText(
                pauseReason: .batteryPower, isSyncing: false, isSafeMode: false, dbOpenFailed: false)
                == "Force Sync Now")
    }

    @Test func menuStatusShowsDatabaseUnavailable() {
        let failed = StatusMenuManager.statusPresentation(
            pauseReason: nil, failedCount: 0, isSyncing: false, dbOpenFailed: true)
        #expect(failed.title == "Database unavailable")
        #expect(failed.isError)
        let idle = StatusMenuManager.statusPresentation(
            pauseReason: nil, failedCount: 0, isSyncing: false, dbOpenFailed: false)
        #expect(idle.title == "Idle")
        #expect(!idle.isError)
    }
}
