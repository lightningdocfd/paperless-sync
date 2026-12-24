// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

/// Kind picker plus value entry with per-kind help and inline validation; shared by add and edit.
struct ExclusionRuleForm: View {
    @Binding var kind: CustomExclusionKind
    @Binding var value: String

    private var error: String? { value.isEmpty ? nil : kind.validationError(for: value) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("Rule type", selection: $kind) {
                    ForEach(CustomExclusionKind.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                .accessibilityLabel(Text("Rule type"))
                .frame(width: 150)
                valueEntry
            }
            Text(error ?? kind.helpText)
                .font(.caption)
                .foregroundStyle(error == nil ? Color.secondary : Color.red)
        }
        .onChange(of: kind) { old, new in
            // The folder picker and the text field hold different kinds of value, so only that switch clears it.
            if old == .specificFolder || new == .specificFolder { value = "" }
        }
    }

    @ViewBuilder private var valueEntry: some View {
        if kind == .specificFolder {
            Text(value.isEmpty ? kind.placeholder : value)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(value.isEmpty ? .secondary : .primary)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Choose…", action: chooseFolder)
        } else {
            TextField("", text: $value, prompt: Text(kind.placeholder))
                .labelsHidden()
                .accessibilityLabel(Text("Exclusion value"))
                .font(.system(.body, design: .monospaced))
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { value = url.path }
    }
}

#Preview {
    @Previewable @State var kind = CustomExclusionKind.filenamePattern
    @Previewable @State var value = "drafts/*.pdf"
    ExclusionRuleForm(kind: $kind, value: $value).padding().frame(width: 560)
}
