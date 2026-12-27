// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Shows what the pane's draft would do to the files in the watch folders, lets the user adjust it, and applies it.
struct ExclusionTestSheet: View {
    let settings: SyncSettings
    let draft: ExclusionDraft
    @Environment(\.dismiss) private var dismiss
    @State private var model: ExclusionTestModel

    init(settings: SyncSettings, fileMonitor: FileMonitor) {
        self.settings = settings
        draft = settings.exclusionDraft
        let repository = fileMonitor.syncRepo
        let limits = ExclusionScanLimits(
            cutoff: fileMonitor.lastScanThreshold ?? ExistingFilesPolicy.threshold(lastRunTime: settings.lastRunTime),
            maxFileSizeBytes: settings.maxFileSizeBytes)
        _model = State(initialValue: ExclusionTestModel(
            roots: settings.watchPaths, current: settings.exclusionRules,
            gatherFacts: { ExclusionScanFacts.gather($0, repository: repository, limits: limits) }))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Preview Changes").font(.headline)
                    Text("Nothing changes until you choose Apply.")
                        .font(.caption).foregroundStyle(.secondary)
                    ExclusionScanView(model: model, draft: draft.exclusionRules)
                    Divider()
                    ExclusionPathCheckView(rules: draft.exclusionRules, roots: model.roots)
                    Divider()
                    ExclusionEditor(editor: draft)
                }
                .padding(16)
            }
            Divider()
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                Button("Apply") {
                    settings.replaceExclusionRules(draft.exclusionRules)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.exclusionRules == settings.exclusionRules)
            }
            .padding(12)
        }
        .frame(width: 620, height: 640)
        .onAppear { if !model.roots.isEmpty { model.scan(draft: draft.exclusionRules) } }
        .onDisappear { model.cancelScan() }
        .onChange(of: draft.exclusionRules) { _, rules in model.draftChanged(rules) }
    }
}
