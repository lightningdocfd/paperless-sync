// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Scan button, progress with Cancel, the four counts and the three path lists.
struct ExclusionScanView: View {
    let model: ExclusionTestModel
    let draft: ExclusionRules

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Compare against your files").font(.subheadline.weight(.medium))
                Spacer()
                if model.phase == .scanning {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { model.cancelScan() }
                } else {
                    Button(model.comparison == nil ? "Scan Watch Folders" : "Rescan") {
                        model.scan(draft: draft)
                    }
                    .disabled(model.roots.isEmpty)
                }
            }
            if model.roots.isEmpty {
                Text("No watch folders are available to scan.").font(.caption).foregroundStyle(.secondary)
            }
            if let result = model.comparison { results(result) }
        }
    }

    @ViewBuilder private func results(_ result: ExclusionComparison) -> some View {
        HStack(spacing: 16) {
            count("Newly excluded", result.newlyExcluded.count, .red)
            count("Newly included", result.newlyIncluded.count, .green)
            count("Still excluded", result.stillExcluded.count, .secondary)
            count("Will upload", result.includedCount, .primary)
        }
        if model.truncated {
            Text("Only the first \(model.scannedCount) files were scanned; results are partial.")
                .font(.caption).foregroundStyle(.orange)
        }
        ExclusionPathList(title: "Newly excluded", entries: result.newlyExcluded, roots: model.roots)
        ExclusionPathList(title: "Newly included", entries: result.newlyIncluded, roots: model.roots)
        ExclusionPathList(title: "Still excluded", entries: result.stillExcluded, roots: model.roots)
    }

    private func count(_ label: String, _ value: Int, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(value)").font(.title3.monospacedDigit()).foregroundStyle(color)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

#Preview {
    ExclusionScanView(model: ExclusionTestModel(roots: ["/Users/Test_User"], current: .defaultRules), draft: .defaultRules)
        .padding().frame(width: 560)
}
