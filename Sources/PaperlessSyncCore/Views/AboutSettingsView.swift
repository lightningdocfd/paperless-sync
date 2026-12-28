// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

struct AboutSettingsView: View {
    private let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    private let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    private let checker = UpdateChecker()

    @State private var status: UpdateStatus?
    @State private var isChecking = false
    @State private var showLicense = false

    var body: some View {
        SettingsPage {
            SettingsCard {
                identity.frame(maxWidth: .infinity, alignment: .leading)
            }

            SettingsCard {
                Label("Updates", systemImage: "arrow.triangle.2.circlepath")
            } content: {
                updates
            } footer: {
                Text("Asks GitHub only when you press the button. Nothing is downloaded or installed.")
            }

            SettingsCard {
                Label("Legal", systemImage: "doc.text")
            } content: {
                Text("Copyright © Paperless Sync contributors.")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(Self.licenseNotice)
                Button("View License") { showLicense = true }
                Link("Source Code", destination: ProjectLinks.source(version: version))
                Text(Self.affiliationNotice)
            }

            SettingsCard {
                Label("Privacy", systemImage: "hand.raised")
            } content: {
                Text(Self.privacyStatement)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            SettingsCard {
                Label("Help", systemImage: "questionmark.circle")
            } content: {
                Link("Report an Issue", destination: ProjectLinks.newIssue)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Link("Report a Security Problem", destination: ProjectLinks.securityReport)
            }
        }
        .sheet(isPresented: $showLicense) { LicenseSheet() }
    }

    private var identity: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Paperless Sync").font(.title2.weight(.semibold))
                Text("Version \(version ?? "unknown") (build \(build ?? "unknown"))")
                    .textSelection(.enabled)
                Text("Requires macOS 15 or later")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private var updates: some View {
        HStack(spacing: 10) {
            Button("Check for Updates") {
                isChecking = true
                Task {
                    status = await checker.check(installedVersion: version)
                    isChecking = false
                }
            }
            .disabled(isChecking)
            if isChecking { ProgressView().controlSize(.small) }
            Spacer()
        }
        if let status, !isChecking {
            switch status {
            case .upToDate:
                Label("Paperless Sync is up to date.", systemImage: "checkmark.circle")
            case .updateAvailable(let latest, let page):
                Label("Version \(latest) is available.", systemImage: "arrow.down.circle")
                Link("Open Release Page", destination: page)
            case .failed(let failure):
                Label("Could not check for updates. \(failure.message)", systemImage: "exclamationmark.triangle")
            }
        }
    }

    private static let licenseNotice =
        "Paperless Sync is free software under the GNU General Public License, version 3 only (GPL-3.0-only). "
        + "You may redistribute and modify it under that license. It comes with ABSOLUTELY NO WARRANTY, to the "
        + "extent permitted by law."

    private static let affiliationNotice =
        "Paperless Sync is an independent project. It is not affiliated with, endorsed by, or sponsored by the "
        + "Paperless-ngx project."

    private static let privacyStatement =
        "Your files and their details are sent only to the Paperless-ngx server addresses you configure. There is "
        + "no analytics or telemetry. GitHub is contacted only when you check for updates; it sees your IP address, "
        + "but no account, file or settings data. The queue, history and logs stay on this Mac, and sign-in "
        + "credentials are kept in the Keychain. The Wi-Fi network name, if you use it to pause uploads, is never sent."
}

private struct LicenseSheet: View {
    @Environment(\.dismiss) private var dismiss

    /// Copied into the bundle by `scripts/build-app.sh`; absent under `swift run`.
    private let text = Bundle.main.url(forResource: "LICENSE", withExtension: nil)
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    var body: some View {
        VStack(spacing: 12) {
            if let text {
                ScrollView {
                    Text(text)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding()
                }
            } else {
                Spacer()
                Link("Read the license on GitHub", destination: ProjectLinks.license)
                Spacer()
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding()
        .frame(width: 560, height: 440)
    }
}
