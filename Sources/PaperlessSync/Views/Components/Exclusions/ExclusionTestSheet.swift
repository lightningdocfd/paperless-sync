// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Edits a draft copy of the rules, previews its effect on real files, and applies it on confirmation.
struct ExclusionTestSheet: View {
    let settings: SyncSettings
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ExclusionDraft
    @State private var model: ExclusionTestModel

    init(settings: SyncSettings) {
        self.settings = settings
        _draft = State(initialValue: ExclusionDraft(settings.exclusionRules))
        _model = State(initialValue: ExclusionTestModel(roots: settings.watchPaths, current: settings.exclusionRules))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Test Exclusions").font(.headline)
                    Text("Changes here are a draft. Nothing is applied until you choose Apply.")
                        .font(.caption).foregroundStyle(.secondary)
                    ExclusionEditor(editor: draft)
                    Divider()
                    ExclusionPathCheckView(rules: draft.exclusionRules, roots: model.roots)
                    Divider()
                    ExclusionScanView(model: model, draft: draft.exclusionRules)
                }
                .padding(16)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { model.cancelScan(); dismiss() }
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
        .onDisappear { model.cancelScan() }
        .onChange(of: draft.exclusionRules) { _, rules in model.draftChanged(rules) }
    }
}
