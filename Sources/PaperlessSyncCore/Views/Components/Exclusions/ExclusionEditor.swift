// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// The complete rule editor: the file-type switches, what is always skipped, custom rules and the add form.
struct ExclusionEditor: View {
    let editor: any ExclusionRulesEditing

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionTitle("Upload these file types")
                Spacer()
                presetPicker
            }
            ExclusionCategoryList(editor: editor, group: .upload)
            Divider()
            sectionTitle("Not supported yet")
            note("Your choice is saved. These files are skipped until Paperless Sync can upload them.")
            ExclusionCategoryList(editor: editor, group: .notSupportedYet)
            Divider()
            sectionTitle("Always skip")
            ExclusionCategoryList(editor: editor, group: .alwaysSkip)
            note("Hidden files and folders, .DS_Store and ._ files are always skipped.")
            Divider()
            ExclusionCustomRuleList(editor: editor)
            Divider()
            AddExclusionRuleView(editor: editor)
        }
    }

    /// Shows "Custom" only while the switches match no preset; choosing it changes nothing.
    private var presetPicker: some View {
        let current = UploadPreset.matching(editor.exclusionRules)
        return Picker("", selection: Binding(get: { current }, set: { $0?.apply(to: editor) })) {
            ForEach(UploadPreset.allCases) { Text($0.displayName).tag(UploadPreset?.some($0)) }
            if current == nil { Text("Custom").tag(UploadPreset?.none) }
        }
        .labelsHidden()
        .accessibilityLabel(Text("File type preset"))
        .fixedSize()
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.medium))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}

#Preview {
    ExclusionEditor(editor: ExclusionDraft(.defaultRules)).padding().frame(width: 560)
}
