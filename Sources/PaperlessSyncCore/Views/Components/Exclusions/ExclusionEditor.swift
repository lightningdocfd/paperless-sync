// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// The complete rule editor: categories, the always-skipped note, custom rules and the add form.
struct ExclusionEditor: View {
    let editor: any ExclusionRulesEditing

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ExclusionCategoryList(editor: editor)
            Text("Hidden files and folders, .DS_Store and ._ files are always skipped.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            ExclusionCustomRuleList(editor: editor)
            Divider()
            AddExclusionRuleView(editor: editor)
        }
    }
}

#Preview {
    ExclusionEditor(editor: ExclusionDraft(.defaultRules)).padding().frame(width: 560)
}
