// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// The What to Upload pane. Every switch and rule edits a draft; nothing takes effect until Apply, so a
/// half-made choice cannot skip files that are already queued. The draft is kept until the app quits.
struct ExclusionSettingsView: View {
    let settings: SyncSettings
    let fileMonitor: FileMonitor
    @State private var showPreview = false

    private var draft: ExclusionDraft { settings.exclusionDraft }
    private var hasChanges: Bool { draft.exclusionRules != settings.exclusionRules }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ExclusionEditor(editor: draft)
            Divider()
            if draft.exclusionRules.skipsEveryFileType {
                Label("No supported file type is on, so nothing will be uploaded.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            HStack {
                if hasChanges {
                    Label("Changes not applied yet", systemImage: "pencil.circle").foregroundStyle(.orange)
                }
                Spacer()
                if hasChanges {
                    Button("Revert") { draft.exclusionRules = settings.exclusionRules }
                }
                Button("Preview Changes…") { showPreview = true }
                Button("Apply") { settings.replaceExclusionRules(draft.exclusionRules) }
                    .disabled(!hasChanges)
            }
        }
        .sheet(isPresented: $showPreview) {
            ExclusionTestSheet(settings: settings, fileMonitor: fileMonitor)
        }
    }
}
