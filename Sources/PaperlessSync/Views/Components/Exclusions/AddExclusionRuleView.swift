// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Form that appends a new custom rule through the editor.
struct AddExclusionRuleView: View {
    let editor: any ExclusionRulesEditing
    @State private var kind = CustomExclusionKind.fileExtension
    @State private var value = ""

    private var canAdd: Bool { kind.validationError(for: value) == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Add a rule").font(.subheadline.weight(.medium))
            ExclusionRuleForm(kind: $kind, value: $value)
            HStack {
                Spacer()
                Button("Add Rule", action: add).disabled(!canAdd)
            }
        }
    }

    private func add() {
        let rule = CustomExclusionRule(kind: kind, value: kind.normalized(value))
        if editor.addCustomRule(rule) { value = "" }
    }
}

#Preview {
    AddExclusionRuleView(editor: ExclusionDraft(.defaultRules)).padding().frame(width: 560)
}
