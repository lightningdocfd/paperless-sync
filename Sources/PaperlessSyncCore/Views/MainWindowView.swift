// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct MainWindowView: View {
    private let controller: AppController

    init(controller: AppController) {
        self.controller = controller
    }

    enum Tab: String, CaseIterable, Identifiable {
        case settings = "Settings"
        case history = "History"
        case stats = "Stats"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .settings: return "gear"
            case .history: return "clock"
            case .stats: return "chart.bar"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if controller.uiOrchestrator.dbOpenFailed {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Database Unavailable")
                            .font(.headline)
                        Text(controller.dbOpenFailureMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color.red.opacity(0.08))
                Divider()
            }
            if controller.uiOrchestrator.queueFull {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Queue Full")
                            .font(.headline)
                        Text(
                            "The queue is at its row limit, so new files are not recorded. Clear History only hides rows: "
                                + "delete failed uploads, or lower Keep History / Keep Items in Advanced settings and restart."
                        )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color.orange.opacity(0.08))
                Divider()
            }
            if controller.uiOrchestrator.wasDbReset {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Database Reset")
                            .font(.headline)
                        Text(
                            "Corruption was detected. Your history was reset to ensure reliability. Folders will be re-scanned, "
                                + "and files you had excluded in History can upload again."
                        )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Dismiss") {
                        controller.uiOrchestrator.wasDbReset = false
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.blue)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color.red.opacity(0.08))
                Divider()
            }

            if let pauseReason = controller.uiOrchestrator.pauseReason {
                HStack(spacing: 10) {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pauseReason.statusTitle)
                            .font(.headline)
                        Text(controller.detailText(for: pauseReason))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color.orange.opacity(0.08))
            }

            TabView(selection: Bindable(controller.uiOrchestrator).selectedTab) {
                SettingsView(
                    dependencies: SettingsDependencies(
                        connectionSettings: controller.connectionSettings,
                        syncSettings: controller.syncSettings,
                        notificationSettings: controller.notificationSettings,
                        powerSettings: controller.powerSettings,
                        generalSettings: controller.generalSettings,
                        power: controller.powerMonitor,
                        fileMonitor: controller.monitor,
                        db: controller.db,
                        controller: controller
                    )
                )
                    .tabItem {
                        Label(Tab.settings.rawValue, systemImage: Tab.settings.icon)
                    }
                    .tag(Tab.settings)

                HistoryView(controller: controller)
                    .tabItem {
                        Label(Tab.history.rawValue, systemImage: Tab.history.icon)
                    }
                    .tag(Tab.history)

                StatsView(controller: controller)
                    .tabItem {
                        Label(Tab.stats.rawValue, systemImage: Tab.stats.icon)
                    }
                    .tag(Tab.stats)
            }
        }
        .frame(minWidth: 700, minHeight: 550)
    }
}
