// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// The File Types card: which types to upload. Applied on demand, never per click: a half-made
/// choice would skip files already waiting in the queue, and they stay skipped.
struct FileTypesSection: View {
    let rules: ExclusionRules
    let onApply: ([String]) -> Void
    @State private var selection: FileTypeSelection

    init(rules: ExclusionRules, onApply: @escaping ([String]) -> Void) {
        self.rules = rules
        self.onApply = onApply
        _selection = State(initialValue: FileTypeSelection(extensions: rules.allowedExtensions))
    }

    private var chosen: [String] { selection.extensions }
    private var hasChanges: Bool { Set(chosen) != Set(rules.allowedExtensions) }
    private var blocked: [String] {
        let evaluator = ExclusionEvaluator(rules: rules, watchRoots: [])
        return chosen.filter(evaluator.excludesExtension)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose one or more types to upload. With nothing chosen, all types are uploaded.")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), alignment: .topLeading)], alignment: .leading, spacing: 10) {
                ForEach(FileTypeGroup.allCases) { group in
                    Toggle(isOn: isOn(group)) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(group.displayName)
                            Text(group.extensions.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            HStack {
                Text("Other")
                TextField("", text: $selection.other, prompt: Text("Extensions separated by commas"))
                    .labelsHidden()
                    .accessibilityLabel(Text("Other file types to upload"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(apply)
            }
            if !blocked.isEmpty {
                Label(
                    "\(Self.list(blocked)) will not be uploaded: the exclusions below skip them.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
            HStack {
                Text(status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Apply", action: apply).disabled(!hasChanges)
            }
        }
        .onChange(of: rules.allowedExtensions) { _, saved in selection = FileTypeSelection(extensions: saved) }
    }

    private var status: String {
        if hasChanges {
            return chosen.isEmpty
                ? "Not applied yet. Files skipped earlier stay skipped."
                : "Not applied yet. Queued files of other types will be skipped, and stay skipped."
        }
        if chosen.isEmpty { return "Uploading all file types that no exclusion skips." }
        let uploaded = chosen.filter { !blocked.contains($0) }
        return uploaded.isEmpty ? "Uploading nothing." : "Uploading only \(Self.list(uploaded))."
    }

    private static func list(_ extensions: [String]) -> String {
        extensions.map { "." + $0 }.joined(separator: ", ")
    }

    private func isOn(_ group: FileTypeGroup) -> Binding<Bool> {
        Binding(
            get: { selection.groups.contains(group) },
            set: { if $0 { selection.groups.insert(group) } else { selection.groups.remove(group) } }
        )
    }

    private func apply() {
        if hasChanges { onApply(chosen) }
        // Also when nothing changed: a group typed out in "Other" moves to its checkbox.
        selection = FileTypeSelection(extensions: chosen)
    }
}

#Preview {
    FileTypesSection(
        rules: ExclusionRules(categories: [.images], allowedExtensions: ["pdf", "jpg"]), onApply: { _ in }
    )
    .padding()
    .frame(width: 560)
}
