// SPDX-License-Identifier: GPL-3.0-only
import Combine
import Foundation
import IOKit.ps
import Observation
import PaperlessSyncShared

/// Tracks low-power and battery state for pause decisions.
@MainActor
@Observable
class PowerMonitor {

    var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    var isOnBattery: Bool = false

    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var timer: Timer?

    init() {
        updateBatteryState()
        
        // NSProcessInfoPowerStateDidChange is posted from a background dispatch queue.
        // The sink closure inherits this initializer's @MainActor isolation, so it must be
        // delivered on the main queue — otherwise Swift 6's executor check traps in
        // _dispatch_assert_queue_fail the first time the power state changes.
        NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateLowPowerMode()
            }
            .store(in: &cancellables)

        startTimer()
    }

    /// Start polling for battery-source changes.
    func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateBatteryState()
            }
        }
    }

    // periphery:ignore - test hook: lets tests stop the poll timer deterministically
    /// Stop polling when the app does not need power updates.
    func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func updateLowPowerMode() {
        self.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// Safe IOKit handling for battery state.
    nonisolated private func updateBatteryState() {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return }
        guard let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else { return }

        var onBattery = false
        
        for source in sources {
            if let info = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
               let type = info[kIOPSTypeKey] as? String,
               let state = info[kIOPSPowerSourceStateKey] as? String {
                
                if type == kIOPSInternalBatteryType && state == kIOPSBatteryPowerValue {
                    onBattery = true
                    break
                }
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.isOnBattery != onBattery {
                self.isOnBattery = onBattery
                Logger.info("Power Source Changed: \(onBattery ? "Battery" : "AC Power")", log: .general)
            }
        }
    }
}
