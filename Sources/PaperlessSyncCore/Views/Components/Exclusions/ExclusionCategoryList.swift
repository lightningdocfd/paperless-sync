// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// One toggle row per category in a group, each with an info popover listing its contents.
/// File-type groups show an Upload switch, which is on while the category is not skipped.
struct ExclusionCategoryList: View {
    let editor: any ExclusionRulesEditing
    let group: ExclusionCategory.Group

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(ExclusionCategory.inGroup(group)) { category in
                ExclusionCategoryRow(category: category, isOn: isOn(category))
            }
        }
    }

    private func isOn(_ category: ExclusionCategory) -> Binding<Bool> {
        let onMeansSkip = group == .alwaysSkip
        return Binding(
            get: { editor.exclusionRules.categories.contains(category) == onMeansSkip },
            set: { editor.setCategory(category, enabled: $0 == onMeansSkip) }
        )
    }
}

struct ExclusionCategoryRow: View {
    let category: ExclusionCategory
    @Binding var isOn: Bool
    @State private var showInfo = false

    private var switchLabel: String {
        (category.group == .alwaysSkip ? "Always skip " : "Upload ") + category.displayName
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: category.icon).frame(width: 20).foregroundStyle(.secondary)
            Text(category.displayName)
            Button { showInfo.toggle() } label: { Image(systemName: "info.circle") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("What \(category.displayName) includes"))
                .popover(isPresented: $showInfo) {
                    Text(category.summary)
                        .font(.callout)
                        .padding(12)
                        .frame(width: 320, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            Spacer()
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .accessibilityLabel(Text(switchLabel))
        }
    }
}

#Preview {
    ExclusionCategoryList(editor: ExclusionDraft(.defaultRules), group: .upload).padding().frame(width: 560)
}
