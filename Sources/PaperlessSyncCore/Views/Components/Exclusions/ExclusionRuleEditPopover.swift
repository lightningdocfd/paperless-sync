// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Edits one custom rule's kind and value; saving clears any pending review flag.
struct ExclusionRuleEditPopover: View {
    let rule: CustomExclusionRule
    let editor: any ExclusionRulesEditing
    @Binding var isPresented: Bool
    @State private var kind: CustomExclusionKind
    @State private var value: String

    init(rule: CustomExclusionRule, editor: any ExclusionRulesEditing, isPresented: Binding<Bool>) {
        self.rule = rule
        self.editor = editor
        _isPresented = isPresented
        _kind = State(initialValue: rule.kind)
        _value = State(initialValue: rule.value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ExclusionRuleForm(kind: $kind, value: $value)
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(kind.validationError(for: value) != nil)
            }
        }
        .padding(12)
        .frame(width: 480)
    }

    private func save() {
        var updated = rule
        updated.kind = kind
        updated.value = kind.normalized(value)
        updated.needsReview = false
        editor.updateCustomRule(updated)
        isPresented = false
    }
}

#Preview {
    ExclusionRuleEditPopover(
        rule: CustomExclusionRule(kind: .folderName, value: "build"),
        editor: ExclusionDraft(.defaultRules), isPresented: .constant(true))
}
