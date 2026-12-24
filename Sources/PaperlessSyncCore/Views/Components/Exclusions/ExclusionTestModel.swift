// SPDX-License-Identifier: GPL-3.0-only
import Observation

/// Holds a scan of the watch folders and re-compares it against the draft without re-enumerating.
@MainActor
@Observable
final class ExclusionTestModel {
    enum Phase: Equatable { case idle, scanning, done }

    let roots: [String]
    let current: ExclusionRules
    private(set) var phase = Phase.idle
    private(set) var comparison: ExclusionComparison?
    private(set) var truncated = false
    private(set) var scannedCount = 0

    @ObservationIgnored private var files: [String] = []
    @ObservationIgnored private var latestDraft: ExclusionRules?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var compareTask: Task<Void, Never>?

    init(roots: [String], current: ExclusionRules) {
        self.roots = roots
        self.current = current
    }

    func scan(draft: ExclusionRules) {
        scanTask?.cancel()
        compareTask?.cancel()
        latestDraft = draft
        phase = .scanning
        let roots = roots
        scanTask = Task {
            let found = await ExclusionTester.candidateFiles(roots: roots)
            guard !Task.isCancelled else { return }
            files = found.files
            truncated = found.truncated
            scannedCount = found.files.count
            await recompareUntilCurrent(fallback: draft)
            guard !Task.isCancelled else { return }
            phase = .done
        }
    }

    func cancelScan() {
        scanTask?.cancel()
        compareTask?.cancel()
        phase = comparison == nil ? .idle : .done
    }

    /// Re-runs the comparison on the files already enumerated.
    func draftChanged(_ draft: ExclusionRules) {
        latestDraft = draft
        guard phase == .done else { return }
        compareTask?.cancel()
        compareTask = Task { await recompareUntilCurrent(fallback: draft) }
    }

    /// Compares, then repeats while the draft moved on during the comparison.
    private func recompareUntilCurrent(fallback: ExclusionRules) async {
        var compared = latestDraft ?? fallback
        await recompare(draft: compared)
        while !Task.isCancelled, let latest = latestDraft, latest != compared {
            compared = latest
            await recompare(draft: compared)
        }
    }

    private func recompare(draft: ExclusionRules) async {
        let (current, files, roots) = (current, files, roots)
        let work = Task.detached {
            ExclusionTester.compare(current: current, proposed: draft, files: files, roots: roots)
        }
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        if !Task.isCancelled { comparison = result }
    }
}
