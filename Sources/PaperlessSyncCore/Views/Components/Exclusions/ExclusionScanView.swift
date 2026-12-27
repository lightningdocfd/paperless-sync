// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Scan button, progress with Cancel, the counts and the three path lists.
struct ExclusionScanView: View {
    let model: ExclusionTestModel
    let draft: ExclusionRules

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Your files").font(.subheadline.weight(.medium))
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
            count("Will start uploading", result.newlyIncluded.count, .green)
            count("Will stop uploading", result.newlyExcluded.count, .red)
            count("Still skipped", result.stillExcluded.count, .secondary)
            count("Match your choices", result.includedCount, .primary)
            count("Already uploaded", result.uploadedCount, .secondary)
        }
        if result.newlyExcludedInQueue > 0 {
            Text("\(result.newlyExcludedInQueue) of the files that will stop uploading are in the queue now and will be skipped. "
                + "The originals stay where they are.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if !result.newlyIncluded.isEmpty {
            Text("After Apply, recent files are picked up by themselves. For older ones, choose Scan watched folders now.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if model.truncated {
            Text("Only the first \(model.scannedCount) files were scanned; results are partial.")
                .font(.caption).foregroundStyle(.orange)
        }
        list("Will start uploading", result.newlyIncluded)
        list("Will stop uploading", result.newlyExcluded)
        list("Still skipped", result.stillExcluded)
    }

    /// A path list under a line that says how many files each reason covers.
    private func list(_ title: String, _ entries: [ExclusionVerdictEntry]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ExclusionPathList(title: title, entries: entries, roots: model.roots)
            if !entries.isEmpty {
                Text(ExclusionComparison.reasonCounts(entries).map { "\($0.reason): \($0.count)" }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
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
