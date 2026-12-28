// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Sidebar Navigation Model

enum SettingsSection: String, CaseIterable, Identifiable {
    case connection = "Connection"
    case syncRules = "Sync Rules"
    case notifications = "Notifications"
    case correspondents = "Correspondents"
    case power = "Power Saving"
    case advanced = "Advanced"
    case about = "About"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .connection: return "server.rack"
        case .syncRules: return "folder.badge.plus"
        case .notifications: return "bell.badge"
        case .correspondents: return "person.text.rectangle"
        case .power: return "bolt.batteryblock"
        case .advanced: return "slider.horizontal.3"
        case .about: return "info.circle"
        }
    }
}

// MARK: - Root Settings View

struct SettingsView: View {
    private let dependencies: SettingsDependencies
    @State private var selectedSection: SettingsSection = .connection

    init(dependencies: SettingsDependencies) {
        self.dependencies = dependencies
    }

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $selectedSection) { section in
                Label(section.rawValue, systemImage: section.icon)
                    .tag(section)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 160, ideal: 170, max: 200)
        } detail: {
            detailView
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        // `.balanced` sizes the detail column from its own content's ideal width rather than
        // filling the space left over once the sidebar's 160-200pt column is subtracted — with a
        // detail page whose ideal width is a Form's intrinsic content size, that left the detail
        // column (and everything in it) stranded at a narrow, content-driven width no matter how
        // wide the window grew. `.prominentDetail` gives the detail column priority for any extra
        // space instead, which is what lets each page's own `.frame(maxWidth: 900)` cap (see
        // ConnectionSettingsView etc.) actually have room to grow into.
        .navigationSplitViewStyle(.prominentDetail)
        .frame(minWidth: 680, minHeight: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var detailView: some View {
        switch selectedSection {
        case .connection:
            ConnectionSettingsView(settings: dependencies.connectionSettings, general: dependencies.generalSettings)
        case .syncRules:
            SyncRulesView(settings: dependencies.syncSettings, fileMonitor: dependencies.fileMonitor)
        case .notifications:
            NotificationSettingsView(settings: dependencies.notificationSettings)
        case .correspondents:
            CorrespondentSettingsView(settings: dependencies.syncSettings)
        case .power:
            PowerSettingsView(settings: dependencies.powerSettings, power: dependencies.power)
        case .advanced:
            AdvancedSettingsView(settings: dependencies.syncSettings, db: dependencies.db, controller: dependencies.controller)
        case .about:
            AboutSettingsView()
        }
    }
}

extension NSAlert {
    convenience init(title: String, message: String) {
        self.init()
        self.messageText = title
        self.informativeText = message
        self.addButton(withTitle: "OK")
    }
}
