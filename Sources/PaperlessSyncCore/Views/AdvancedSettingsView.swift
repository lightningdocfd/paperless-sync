// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UniformTypeIdentifiers

struct AdvancedSettingsView: View {
    @Bindable var settings: SyncSettings
    let db: DatabaseManager
    let controller: AppController
    
    @State private var showingLogs = false
    @State private var showingBackupSyncWarning = false
    @State private var showingRestoreSyncWarning = false

    /// Number formatter for the debounce field: shows and accepts one or two decimal places.
    static var debounceFormatter: NumberFormatter {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 2
        return formatter
    }

    private var isSyncing: Bool { controller.uiOrchestrator.isSyncing }

    var body: some View {
        SettingsPage {
            processingSection
            uploadStrategySection
            databaseSection
            diagnosticsSection
        }
        .sheet(isPresented: $showingLogs) {
            LogsView(syncSettings: controller.syncSettings, service: controller.monitoringService)
        }
    }

    private var processingSection: some View {
        SettingsCard {
            Label("Processing", systemImage: "gearshape.2")
        } content: {
            HStack {
                Text("Extract Folder Tags")
                Spacer()
                Toggle("", isOn: $settings.applyFolderTags)
                    .labelsHidden()
                    .accessibilityLabel(Text("Extract Folder Tags"))
                HelpButton(text: "Extracts tags based on the watch root and any nested subfolder names.")
            }

            HStack {
                Text("Skip Duplicates (Check SHA256)")
                Spacer()
                Toggle("", isOn: $settings.skipDuplicates)
                    .labelsHidden()
                    .accessibilityLabel(Text("Skip Duplicates (Check SHA256)"))
                HelpButton(text: """
                Calculates SHA256 checksum of files before upload. If the server already \
                has a document with this checksum, the upload is skipped.
                """)
            }

            if settings.skipDuplicates {
                HStack {
                    // This toggle enables hash-based dedup against Paperless Sync's own
                    // local cache of already-uploaded checksums — it does not talk
                    // to the server. The child toggle below is the one that does.
                    Text("Enable Hash Deduplication (Local Cache)")
                        .font(.caption)
                    Spacer()
                    Toggle("", isOn: $settings.enableHashDedup)
                        .labelsHidden()
                        .accessibilityLabel(Text("Enable Hash Deduplication (Local Cache)"))
                    HelpButton(text: """
                    Skips a file whose SHA256 checksum matches one already uploaded, using \
                    Paperless Sync's own local cache. Enable "Require Server API Confirmation" \
                    below to also check the server, rather than trusting the local cache alone.
                    """)
                }
                .padding(.leading)

                if settings.enableHashDedup {
                    HStack {
                        Text("Require Server API Confirmation (Slow)")
                            .font(.caption)
                        Spacer()
                        Toggle("", isOn: $settings.enableServerSideDedup)
                            .labelsHidden()
                            .accessibilityLabel(Text("Require Server API Confirmation (Slow)"))
                        HelpButton(text: """
                        Double-checks the Paperless API for the hash before uploading, \
                        preventing re-uploads if the local database is lost.
                        """)
                    }
                    .padding(.leading, 32)
                }
            }
        }
    }

    private var uploadStrategySection: some View {
        // Every field below passes an empty title and `.labelsHidden()`: under `.formStyle(.grouped)`
        // on macOS, a TextField's title string is rendered a second time as a synthesized leading
        // row label — regardless of whether the field already shows its own bound value — so the
        // original `TextField("3", value: ...)` drew "3   3" (label + value) on one line, and
        // "Max File Size (MB)" wrapped "0 (Unlimited)" one letter per line trying to fit that label
        // text into the row's narrow label column. The manual `Text(...)` immediately to the
        // field's left is each row's only real label now.
        SettingsCard {
            Label("Upload Strategy", systemImage: "network")
        } content: {
            HStack {
                Text("Concurrent Uploads")
                Spacer()
                TextField("", value: $settings.maxConcurrentUploads, formatter: NumberFormatter())
                    .labelsHidden()
                    .accessibilityLabel(Text("Concurrent Uploads"))
                    .frame(width: 70)
                    .multilineTextAlignment(.trailing)
                HelpButton(text: "Number of files to upload simultaneously. Higher values use more bandwidth/CPU. Default: 3.")
            }

            HStack {
                Text("Debounce Interval (sec)")
                Spacer()
                TextField("", value: $settings.debounceInterval, formatter: Self.debounceFormatter)
                    .labelsHidden()
                    .accessibilityLabel(Text("Debounce Interval (sec)"))
                    .frame(width: 70)
                    .multilineTextAlignment(.trailing)
                HelpButton(text: """
                Time to wait after a file change before triggering sync. \
                Prevents uploading incomplete files. Default: 5s.
                """)
            }

            HStack {
                Text("Max Retries")
                Spacer()
                TextField("", value: $settings.maxRetries, formatter: NumberFormatter())
                    .labelsHidden()
                    .accessibilityLabel(Text("Max Retries"))
                    .frame(width: 70)
                    .multilineTextAlignment(.trailing)
                HelpButton(text: "Number of times to retry a failed upload before giving up. Default: 3.")
            }

            HStack {
                Text("Max File Size (MB)")
                Spacer()
                TextField("", value: $settings.maxFileSizeMB, formatter: NumberFormatter(), prompt: Text("0 (Unlimited)"))
                    .labelsHidden()
                    .accessibilityLabel(Text("Max File Size (MB)"))
                    .frame(width: 100)
                    .multilineTextAlignment(.trailing)
                HelpButton(text: "Skip files larger than this size. Set to 0 for unlimited.")
            }
        }
    }

    private var databaseSection: some View {
        SettingsCard {
            Label("Database & History", systemImage: "cylinder.split.1x2")
        } content: {
            HStack {
                Button("Backup Database...") {
                    if isSyncing {
                        showingBackupSyncWarning = true
                    } else {
                        backupDatabase()
                    }
                }
                .confirmationDialog(
                    "Sync Is Active",
                    isPresented: $showingBackupSyncWarning,
                    titleVisibility: .visible
                ) {
                    Button("Back Up Anyway") { backupDatabase() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This operation should only be done while sync is not active. Make sure to pause sync first.")
                }

                Button("Restore Database...") {
                    if isSyncing {
                        showingRestoreSyncWarning = true
                    } else {
                        restoreDatabase()
                    }
                }
                .confirmationDialog(
                    "Sync Is Active",
                    isPresented: $showingRestoreSyncWarning,
                    titleVisibility: .visible
                ) {
                    Button("Restore Anyway", role: .destructive) { restoreDatabase() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This operation should only be done while sync is not active. Make sure to pause sync first.")
                }
            }

            SettingsRow("Keep History: \(settings.autoClearDays > 0 ? "\(settings.autoClearDays) days" : "Forever")") {
                Stepper(
                    "Keep History: \(settings.autoClearDays > 0 ? "\(settings.autoClearDays) days" : "Forever")",
                    value: $settings.autoClearDays, in: 0...3_650, step: 1)
            }

            SettingsRow(
                "Keep Items: \(settings.autoClearCount > 0 ? "Last \(settings.autoClearCount)" : "Unlimited")"
            ) {
                Stepper(
                    "Keep Items: \(settings.autoClearCount > 0 ? "Last \(settings.autoClearCount)" : "Unlimited")",
                    value: $settings.autoClearCount, in: 0...100_000, step: 50)
            }

            Text("Applies to completed and skipped items only. Pending, in-progress, "
                 + "awaiting-confirmation, and failed uploads are always kept.")
                .font(.caption)
                .foregroundColor(.secondary)

            Text("Clear history and deduplication hashes from the History tab.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var diagnosticsSection: some View {
        SettingsCard {
            Label("Diagnostics", systemImage: "stethoscope")
        } content: {
            Text("View internal application logs to troubleshoot syncing issues.")
                .font(.caption)
                .foregroundColor(.secondary)

            Button("Open Diagnostic Viewer...") {
                showingLogs = true
            }

            Text("Export a limited-detail snapshot of configuration, queue health, and recent errors to share for support.")
                .font(.caption)
                .foregroundColor(.secondary)

            Button("Export Diagnostics...") {
                exportDiagnostics()
            }

            Text("Clears the crash-loop counter that engages Safe Mode after 3 crashes "
                 + "within 60 seconds. Restart Paperless Sync afterward to leave Safe Mode.")
                .font(.caption)
                .foregroundColor(.secondary)

            Button("Reset Safe Mode / Crash Counter") {
                PaperlessSyncApp.resetCrashLoopState()
                NSAlert(
                    title: "Safe Mode Reset",
                    message: "The crash counter has been cleared. Restart Paperless Sync to leave Safe Mode."
                ).runModal()
            }
        }
    }

    private func backupDatabase() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.database]
        panel.nameFieldStringValue = "paperlesssync_backup_\(Int(Date().timeIntervalSince1970)).db"
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let db = self.db
        Task {
            // `VACUUM INTO` copies the entire database while holding DatabaseManager's serial
            // queue. On a large queue that is seconds of blocking work, so it must not run on
            // the main thread. The panel and the result alert stay on the main actor.
            let failure = await Self.runOffMainThread { try db.backupDatabase(to: url) }
            if let failure {
                NSAlert(title: "Backup Failed", message: failure).runModal()
            } else {
                NSAlert(title: "Backup Successful", message: "Database saved to \(url.lastPathComponent)").runModal()
            }
        }
    }

    private func restoreDatabase() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.database, .data]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let alert = NSAlert()
        alert.messageText = "Confirm Restore"
        alert.informativeText = "This will overwrite your current database and history, including which files you excluded in "
            + "History since that backup. Files added to your watch folders since then are queued again, including ones you "
            + "excluded. The app will restart internal components. Continue?"
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task {
            do {
                try await controller.restoreDatabase(from: url)
                NSAlert(title: "Restore Successful", message: "Database restored.").runModal()
            } catch {
                NSAlert(title: "Restore Failed", message: error.localizedDescription).runModal()
            }
        }
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "paperlesssync_diagnostics_\(Int(Date().timeIntervalSince1970)).json"
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let snapshot = controller.diagnosticsSnapshot()
        let settingsSources = DiagnosticsSettingsSources(
            connection: controller.connectionSettings,
            sync: controller.syncSettings,
            notification: controller.notificationSettings,
            power: controller.powerSettings
        )
        let syncRepo = controller.syncRepo

        Task {
            do {
                try await DiagnosticsExporter.exportOffMain(
                    to: url, settings: settingsSources, db: syncRepo, appSnapshot: snapshot)
                NSAlert(title: "Export Successful", message: "Diagnostics saved to \(url.lastPathComponent)").runModal()
            } catch {
                NSAlert(title: "Export Failed", message: error.localizedDescription).runModal()
            }
        }
    }

    /// Runs blocking work off the main thread, returning a localized error message on failure and
    /// `nil` on success. A `String?` rather than a `Result` so nothing non-`Sendable` crosses back.
    private static func runOffMainThread(_ work: @escaping @Sendable () throws -> Void) async -> String? {
        await Task.detached(priority: .userInitiated) {
            do {
                try work()
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
    }
}
