// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// The What to Upload pane. Every switch and rule edits a draft; nothing takes effect until Apply, so a
/// half-made choice cannot skip files that are already queued.
struct ExclusionSettingsView: View {
    let settings: SyncSettings
    let repository: any SyncRepositoryProtocol
    @State private var draft: ExclusionDraft
    @State private var showPreview = false

    init(settings: SyncSettings, repository: any SyncRepositoryProtocol) {
        self.settings = settings
        self.repository = repository
        _draft = State(initialValue: ExclusionDraft(settings.exclusionRules))
    }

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
        .onChange(of: settings.exclusionRules) { _, saved in draft.exclusionRules = saved }
        .sheet(isPresented: $showPreview) {
            ExclusionTestSheet(settings: settings, repository: repository, draft: draft)
        }
    }
}
