// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct PowerSettingsView: View {
    @Bindable var settings: PowerSettings
    var power: PowerMonitor

    var body: some View {
        SettingsPage {
            SettingsCard {
                Label("Current State", systemImage: "bolt.heart")
            } content: {
                HStack(spacing: 8) {
                    Image(systemName: power.isOnBattery ? "battery.75" : "powerplug")
                        .foregroundColor(power.isOnBattery ? .orange : .green)
                    Text(power.isOnBattery ? "Running on Battery" : "Plugged In")
                        .fontWeight(.medium)
                }

                if power.isLowPowerMode {
                    HStack(spacing: 8) {
                        Image(systemName: "leaf.fill")
                            .foregroundColor(.green)
                        Text("Low Power Mode Enabled")
                            .font(.caption)
                    }
                }
            }

            SettingsCard {
                Label("Configuration", systemImage: "slider.horizontal.3")
            } content: {
                SettingsRow("Pause when Low Power Mode is enabled") {
                    Toggle("Pause when Low Power Mode is enabled", isOn: $settings.pauseOnLowPowerMode)
                }
                Text("Recommended. Pauses sync to save battery when macOS Low Power Mode is active.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                SettingsRow("Pause when on Battery") {
                    Toggle("Pause when on Battery", isOn: $settings.pauseOnBattery)
                }
                Text("Aggressive. Pauses sync whenever the power adapter is disconnected.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}
