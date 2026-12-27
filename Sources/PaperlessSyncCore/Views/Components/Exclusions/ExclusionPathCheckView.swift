// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Single-path box: shows whether the draft rules would skip the typed path.
struct ExclusionPathCheckView: View {
    let rules: ExclusionRules
    let roots: [String]
    @State private var path = ""
    @State private var verdict: Verdict?

    private struct Query: Equatable { let path: String, rules: ExclusionRules }
    private enum Verdict { case allowed, skipped(ExclusionReason) }

    private var trimmed: String { (path.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Check a path").font(.subheadline.weight(.medium))
            TextField("", text: $path, prompt: Text("/Users/Test_User/Documents/file.pdf"))
                .labelsHidden()
                .accessibilityLabel(Text("Path to check"))
                .font(.system(.body, design: .monospaced))
            if !path.isEmpty, let verdict { verdictLine(verdict) }
        }
        .task(id: Query(path: trimmed, rules: rules)) { await check() }
    }

    /// Looks at the file off the main thread, because it can be on a slow volume.
    private func check() async {
        verdict = nil
        let (path, rules, roots) = (trimmed, rules, roots)
        let reason = await Task.detached { ExclusionTester.verdict(for: path, rules: rules, roots: roots) }.value
        if !Task.isCancelled { verdict = reason.map(Verdict.skipped) ?? .allowed }
    }

    @ViewBuilder private func verdictLine(_ verdict: Verdict) -> some View {
        switch verdict {
        case .skipped(let reason):
            Label("Would skip: \(reason.displayText)", systemImage: "xmark.circle.fill").foregroundStyle(.red)
        case .allowed:
            Label("Allowed by these choices", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }
}

#Preview {
    ExclusionPathCheckView(rules: .defaultRules, roots: ["/Users/Test_User"]).padding().frame(width: 560)
}
