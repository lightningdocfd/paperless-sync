// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// The user's custom rules, one row each, with edit, review and delete controls.
struct ExclusionCustomRuleList: View {
    let editor: any ExclusionRulesEditing

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Custom rules").font(.subheadline.weight(.medium))
            if editor.exclusionRules.customRules.isEmpty {
                Text("No custom rules.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(editor.exclusionRules.customRules) { rule in
                ExclusionCustomRuleRow(rule: rule, editor: editor)
            }
        }
    }
}

struct ExclusionCustomRuleRow: View {
    let rule: CustomExclusionRule
    let editor: any ExclusionRulesEditing
    @State private var showEdit = false
    @State private var showReviewHelp = false

    var body: some View {
        HStack(spacing: 8) {
            Text(rule.kind.displayName)
                .font(.caption)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.quaternary, in: Capsule())
            Text(rule.value)
                .font(.system(.body, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if rule.needsReview { reviewControls }
            Button { showEdit.toggle() } label: { Image(systemName: "pencil") }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Edit rule"))
                .popover(isPresented: $showEdit) {
                    ExclusionRuleEditPopover(rule: rule, editor: editor, isPresented: $showEdit)
                }
            Button { editor.removeCustomRule(id: rule.id) } label: {
                Image(systemName: "trash").foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Delete rule"))
        }
    }

    private var reviewControls: some View {
        HStack(spacing: 6) {
            Button { showReviewHelp.toggle() } label: {
                Text("Review").font(.caption.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.orange, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Review needed"))
            .popover(isPresented: $showReviewHelp) {
                Text("This rule was converted from an older pattern whose meaning was ambiguous. "
                    + "Check that it excludes what you intend, edit it if not, then choose Keep.")
                    .font(.callout).padding(12).frame(width: 300, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Keep") { editor.confirmReview(id: rule.id) }
                .controlSize(.small)
        }
    }
}

#Preview {
    ExclusionCustomRuleList(editor: ExclusionDraft(ExclusionRules(customRules: [
        CustomExclusionRule(kind: .fileExtension, value: "bak"),
        CustomExclusionRule(kind: .filenamePattern, value: "drafts/*.pdf", needsReview: true)
    ]))).padding().frame(width: 560)
}
