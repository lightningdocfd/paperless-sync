// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import PaperlessSyncShared

@MainActor
@Observable
class PowerSettings: SettingsBase, PowerSettingsProtocol {
    private enum Keys {
        static let pauseOnLowPowerMode = "pauseOnLowPowerMode"
        static let pauseOnBattery = "pauseOnBattery"
    }

    var pauseOnLowPowerMode: Bool {
        didSet { persist(pauseOnLowPowerMode, forKey: Keys.pauseOnLowPowerMode) }
    }

    var pauseOnBattery: Bool {
        didSet { persist(pauseOnBattery, forKey: Keys.pauseOnBattery) }
    }

    override init(defaults: UserDefaults = SettingsStore.defaults) {
        self.pauseOnLowPowerMode = defaults.object(forKey: Keys.pauseOnLowPowerMode) as? Bool ?? true
        self.pauseOnBattery = defaults.object(forKey: Keys.pauseOnBattery) as? Bool ?? false
        super.init(defaults: defaults)
    }
}
