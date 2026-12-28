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
            count("Will start uploading", result.newlyIncluded.count - result.newlyIncludedOlder, .green)
            count("Will stop uploading", result.newlyExcluded.count - result.newlyExcludedOlder, .red)
            count("Still skipped", result.stillExcluded.count, .secondary)
            count("Match your choices", result.includedCount, .primary)
            count("Already uploaded", result.uploadedCount, .secondary)
        }
        notes(result)
        list("Will start uploading, older files included", result.newlyIncluded, model.summaries.starting)
        list("Will stop uploading, older files included", result.newlyExcluded, model.summaries.stopping)
        list("Still skipped", result.stillExcluded, model.summaries.skipped)
    }

    /// What the counts leave out.
    @ViewBuilder private func notes(_ result: ExclusionComparison) -> some View {
        if result.newlyIncludedOlder > 0 {
            caption("\(result.newlyIncludedOlder) more are allowed but older than the last time Paperless Sync ran. "
                + "To upload them after Apply, use the Scan watched folders now button.")
        }
        if result.newlyExcludedOlder > 0 {
            caption("\(result.newlyExcludedOlder) older files will be left out of later scans of the watched folders too.")
        }
        if result.newlyExcludedInQueue > 0 {
            caption("\(result.newlyExcludedInQueue) of the files that will stop uploading are in the queue now and will be "
                + "skipped. The originals stay where they are.")
        }
        if !result.newlyIncluded.isEmpty { caption("A copy of a file that is already uploaded is still skipped.") }
        if !result.blocked.isEmpty { caption("Allowed, but will not upload: \(model.summaries.blocked)") }
        if model.lookupFailed {
            caption("The upload history could not be read, so files already uploaded are counted as new.", .orange)
        }
        if model.truncated {
            caption("Only the first \(model.scannedCount) files were scanned; results are partial.", .orange)
        }
    }

    private func caption(_ text: String, _ color: Color = .secondary) -> some View {
        Text(text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    /// A path list under a line that says how many files each reason covers.
    private func list(_ title: String, _ entries: [ExclusionVerdictEntry], _ summary: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ExclusionPathList(title: title, entries: entries, roots: model.roots)
            if !entries.isEmpty { caption(summary) }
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
