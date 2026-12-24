// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct NotificationSettingsView: View {
    @Bindable var settings: NotificationSettings

    var body: some View {
        SettingsPage {
            SettingsCard {
                Label("Upload Notifications", systemImage: "bell.badge")
            } content: {
                SettingsRow("Enable Notifications") {
                    Toggle("Enable Notifications", isOn: $settings.notificationsEnabled)
                }

                if settings.notificationsEnabled {
                    SettingsRow("Notify On") {
                        Picker("Notify On", selection: $settings.notificationMode) {
                            Text("Success Only").tag("success")
                            Text("Failure Only").tag("failure")
                            Text("Both").tag("both")
                        }
                        .pickerStyle(.segmented)
                    }

                    Text("Duplicate file detections are batched into a single summary notification, not one pop-up per file.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }
}
