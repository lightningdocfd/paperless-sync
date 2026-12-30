// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// The settings captured into the FSEvents stream when the monitor starts.
struct WatchConfig: Equatable {
    // periphery:ignore - compared by the synthesized Equatable
    let paths: [String]
    // periphery:ignore - compared by the synthesized Equatable
    let excludes: [String]
    // Removing an unavailable folder leaves `paths` unchanged.
    // periphery:ignore - compared by the synthesized Equatable
    var unavailable: [String] = []
}

extension AppController {
    /// Restarts the file monitor 500 ms after the last watch-path or exclude-pattern change, skipping a repeat of the config it last started with.
    func scheduleMonitorRestart(for config: WatchConfig) {
        guard !hasShutDown else { return }
        monitorRestartTask?.cancel()
        monitorRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, !self.hasShutDown, self.lastRestartedConfig != config else { return }
            self.lastRestartedConfig = config
            Logger.info(
                "Watch paths/exclude patterns changed, (re)starting monitor (Threshold: \(self.sessionThreshold))...",
                log: .general)
            self.monitor.startMonitoring(scanThreshold: self.sessionThreshold)
        }
    }
}

extension AppController {
    /// Rows freed after the queue refused files trigger a rescan, so those files are picked up without a restart.
    func wireRescanWhenQueueRoomFrees() {
        syncRepo.notifications.capacity.onRoomFreed = { [weak monitor] in
            Task { @MainActor in monitor?.requestResyncAfterDroppedEvents() }
        }
    }
}
