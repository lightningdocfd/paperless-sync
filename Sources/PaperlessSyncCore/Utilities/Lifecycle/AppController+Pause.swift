// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// Pause/resume coordination, split out of AppController.swift to keep that file's class body
/// within the project's type-body-length lint limit. The state these methods touch
/// (`manualPauseRequested`, `authPauseActive`, `engineStalledActive`, `pauseStateEvaluator`,
/// `pauseCoordinationTask`) is declared on `AppController` itself, since Swift extensions cannot
/// add stored properties.
@MainActor
extension AppController {
    /// Whether the user explicitly asked to pause, as opposed to an automatic pause (offline,
    /// low power, auth lockout, ...). `uiOrchestrator.pauseReason != nil` is true for both, so a
    /// menu item deriving its title from that alone showed "Resume Monitoring" while
    /// auto-paused; clicking it then called `togglePause()`, which branches on this flag and so
    /// paused further instead of resuming anything.
    var isManuallyPaused: Bool { manualPauseRequested }

    func togglePause() {
        Logger.trace("AppController.togglePause: Triggered (Current: \(uiOrchestrator.isPaused))")
        Logger.info("Toggle pause requested. Current state: \(uiOrchestrator.isPaused)", log: .general)
        if manualPauseRequested {
            resume()
        } else {
            pause()
        }
    }

    private func enqueuePauseStateChange(paused: Bool) {
        let previousTask = pauseCoordinationTask
        let syncEngine = self.syncEngine
        pauseCoordinationTask = Task {
            _ = await previousTask?.value
            await syncEngine.setPaused(paused)
        }
    }

    func pause() {
        manualPauseRequested = true
        refreshPauseState()
        enqueuePauseStateChange(paused: true)
    }

    func resume() {
        manualPauseRequested = false
        refreshPauseState()
        enqueuePauseStateChange(paused: false)
    }

    // periphery:ignore - test hook: deterministic wait for queued pause/resume calls to settle
    /// Waits for every pause()/resume() call made so far to finish applying to the sync engine.
    /// Exists for deterministic test assertions on ordering; production code never needs to
    /// await this, since the UI already reflects `manualPauseRequested` synchronously via
    /// `refreshPauseState()`.
    func waitForPendingPauseStateChanges() async {
        _ = await pauseCoordinationTask?.value
    }

    // periphery:ignore - test hook: drives the auth-pause state directly, bypassing CircuitBreaker
    func setAuthPauseActive(_ isActive: Bool) {
        authPauseActive = isActive
        refreshPauseState()
    }

    /// Called by `LivenessWatchdog` when it notices (or stops noticing) a stalled background
    /// loop. See the `watchdogStalledActive` doc comment on `AppController`.
    func setWatchdogStalled(_ isStalled: Bool) {
        watchdogStalledActive = isStalled
        refreshPauseState()
    }

    /// Builds the `LivenessWatchdog` assigned to `self.livenessWatchdog` during `init`. Pulled
    /// out into its own method (rather than inlined there) purely to keep `AppController`'s class
    /// body within the project's type-body-length lint limit — see `LivenessWatchdog.swift` for
    /// what this actually does and why, and the `livenessWatchdog` property's doc comment for why
    /// this can safely capture `self` even though it runs mid-`init`.
    func makeLivenessWatchdog() -> LivenessWatchdog {
        // Local, immutable captures rather than `self.syncEngine`/`self.db` inside the closures
        // below: those closures run on `LivenessWatchdog`'s own actor, not on `self`'s main
        // actor, and capturing `self.syncEngine` directly would still work (both are `let`s) but
        // reads less clearly than naming what is actually being captured.
        let watchdogSyncEngine = self.syncEngine
        let watchdogDB = self.db
        return LivenessWatchdog(
            staleThreshold: Self.livenessStaleThreshold,
            lastCycleStart: { await watchdogSyncEngine.lastCycleStartedAt },
            isSupposedToRun: { [weak self] in
                guard let self else { return false }
                return await MainActor.run {
                    self.isSyncLoopExpected() && watchdogDB.isOpen
                }
            },
            setStalled: { [weak self] stalled in
                await MainActor.run {
                    self?.setWatchdogStalled(stalled)
                }
            },
            attemptRestart: { [weak self] in
                guard let self else { return }
                // The engine owns the restarted loop task, so this closure returns at once and the watchdog keeps ticking.
                let engine = self.syncEngine
                if await engine.restartFromWatchdog() == false {
                    let reason = await engine.restartBlockedReason() ?? "unknown"
                    Logger.error("Liveness watchdog: automatic restart not possible: \(reason)", log: .sync)
                }
            }
        )
    }

    /// The pause reason with the watchdog's own stall left out, so its stall never counts as an explanation for silence.
    func pauseReasonIgnoringWatchdog() -> AppPauseReason? {
        pauseStateEvaluator.pauseReason(for: pauseContext(watchdogStalled: false))
    }

    /// Whether the engine should be cycling. Folder permission and monitor errors are shown as
    /// pauses, but the engine keeps cycling under them.
    func isSyncLoopExpected() -> Bool {
        switch pauseReasonIgnoringWatchdog() {
        case nil, .permissionDenied, .monitoringUnavailable: return true
        default: return false
        }
    }

    private func pauseContext(watchdogStalled: Bool) -> AppPauseStateContext {
        AppPauseStateContext(
            startBackgroundWork: startBackgroundWork,
            manualPauseRequested: manualPauseRequested,
            authPauseActive: authPauseActive,
            engineStalledActive: engineStalledActive,
            networkPauseReason: networkMonitor.pauseReason,
            pauseOnLowPowerMode: powerSettings.pauseOnLowPowerMode,
            isLowPowerMode: powerMonitor.isLowPowerMode,
            pauseOnBattery: powerSettings.pauseOnBattery,
            isOnBattery: powerMonitor.isOnBattery,
            hasPermissionError: monitor.hasPermissionError,
            monitoringUnavailable: monitor.streamCreationFailed,
            watchdogStalled: watchdogStalled
        )
    }

    func refreshPauseState() {
        let nextReason = pauseStateEvaluator.pauseReason(for: pauseContext(watchdogStalled: watchdogStalledActive))

        uiOrchestrator.pauseReason = nextReason
        uiOrchestrator.isPaused = (nextReason != nil)
    }
}
