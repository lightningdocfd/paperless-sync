// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct AppPauseStateContext {
    let startBackgroundWork: Bool
    let manualPauseRequested: Bool
    let authPauseActive: Bool
    let engineStalledActive: Bool
    let networkPauseReason: NetworkPauseReason?
    let pauseOnLowPowerMode: Bool
    let isLowPowerMode: Bool
    let pauseOnBattery: Bool
    let isOnBattery: Bool
    let hasPermissionError: Bool
    // `var` (not `let`) with a default: Swift's synthesized memberwise init only exposes a
    // defaulted parameter for a property when it is mutable, so an immutable default here would
    // be silently unoverridable rather than merely optional. Defaulted so existing call sites
    // (including test fixtures built before these two silent-stall signals existed) do not have
    // to be touched just to keep compiling.
    var monitoringUnavailable: Bool = false
    var watchdogStalled: Bool = false
}

/// Evaluates pause-state conditions and derives the applicable pause reason.
/// Pure logic: no side effects. Used by AppController to determine pause state.
struct AppPauseStateEvaluator {
    /// Evaluates all pause conditions and returns the highest-priority pause reason, or nil if not paused.
    /// Priority order: safeMode > manual > authLockout > engineStalled > network > power > permission.
    func pauseReason(for context: AppPauseStateContext) -> AppPauseReason? {
        if !context.startBackgroundWork { return .safeMode }
        if context.manualPauseRequested { return .manual }
        if context.authPauseActive { return .authLockout }
        if context.engineStalledActive || context.watchdogStalled { return .engineStalled }

        if let networkReason = Self.appReason(for: context.networkPauseReason) {
            return networkReason
        }

        if context.pauseOnLowPowerMode && context.isLowPowerMode {
            return .lowPowerMode
        }

        if context.pauseOnBattery && context.isOnBattery {
            return .batteryPower
        }

        if context.hasPermissionError {
            return .permissionDenied
        }

        if context.monitoringUnavailable {
            return .monitoringUnavailable
        }

        return nil
    }

    /// Maps a `NetworkMonitor`-level reason onto the app-level pause reason it corresponds to.
    /// Split out of `pauseReason(for:)` to keep that function's branching within the project's
    /// cyclomatic-complexity limit.
    private static func appReason(for networkReason: NetworkPauseReason?) -> AppPauseReason? {
        switch networkReason {
        case .offline:
            return .networkOffline
        case .restrictedNetwork:
            return .restrictedNetwork
        case .locationPermissionNotDetermined:
            return .locationPermissionNotDetermined
        case nil:
            return nil
        }
    }
}
