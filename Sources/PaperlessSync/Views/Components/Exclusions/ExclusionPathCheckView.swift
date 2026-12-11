// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Single-path box: shows whether the draft rules would exclude the typed path.
struct ExclusionPathCheckView: View {
    let rules: ExclusionRules
    let roots: [String]
    @State private var path = ""

    private var trimmed: String { (path.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Check a path").font(.subheadline.weight(.medium))
            TextField("", text: $path, prompt: Text("/Users/Test_User/Documents/file.zip"))
                .labelsHidden()
                .accessibilityLabel(Text("Path to check"))
                .font(.system(.body, design: .monospaced))
            if !path.isEmpty { verdictLine }
        }
    }

    @ViewBuilder private var verdictLine: some View {
        if let reason = ExclusionTester.verdict(for: trimmed, rules: rules, roots: roots) {
            Label("Excluded by \(reason.displayText)", systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
        } else {
            Label("Would upload", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }
}

#Preview {
    ExclusionPathCheckView(rules: .defaultRules, roots: ["/Users/Test_User"]).padding().frame(width: 560)
}
