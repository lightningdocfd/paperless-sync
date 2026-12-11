// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// One toggle row per built-in category, each with an info popover listing its contents.
struct ExclusionCategoryList: View {
    let editor: any ExclusionRulesEditing

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(ExclusionCategory.allCases) { category in
                ExclusionCategoryRow(
                    category: category,
                    isOn: Binding(
                        get: { editor.exclusionRules.categories.contains(category) },
                        set: { editor.setCategory(category, enabled: $0) }
                    )
                )
            }
        }
    }
}

struct ExclusionCategoryRow: View {
    let category: ExclusionCategory
    @Binding var isOn: Bool
    @State private var showInfo = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: category.icon).frame(width: 20).foregroundStyle(.secondary)
            Text(category.displayName)
            Button { showInfo.toggle() } label: { Image(systemName: "info.circle") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("What \(category.displayName) excludes"))
                .popover(isPresented: $showInfo) {
                    Text(category.summary)
                        .font(.callout)
                        .padding(12)
                        .frame(width: 320, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            Spacer()
            Toggle(category.displayName, isOn: $isOn).labelsHidden()
        }
    }
}

#Preview {
    ExclusionCategoryList(editor: ExclusionDraft(.defaultRules)).padding().frame(width: 560)
}
