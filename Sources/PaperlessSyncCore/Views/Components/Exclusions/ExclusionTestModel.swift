// SPDX-License-Identifier: GPL-3.0-only
import Observation

/// Holds a scan of the watch folders and re-compares it against the draft without re-enumerating.
@MainActor
@Observable
final class ExclusionTestModel {
    enum Phase: Equatable { case idle, scanning, done }

    struct Summaries: Sendable {
        var starting = ""
        var stopping = ""
        var skipped = ""
        var blocked = ""
    }

    let roots: [String]
    let current: ExclusionRules
    @ObservationIgnored private let gatherFacts: @Sendable (ExclusionCandidates) -> ExclusionScanFacts
    private(set) var phase = Phase.idle
    private(set) var comparison: ExclusionComparison?
    private(set) var truncated = false
    private(set) var lookupFailed = false
    private(set) var scannedCount = 0
    /// The reasons in each list with their counts, worked out with the comparison so drawing stays cheap.
    private(set) var summaries = Summaries()

    @ObservationIgnored private var files: [String] = []
    @ObservationIgnored private var facts = ExclusionScanFacts()
    @ObservationIgnored private var latestDraft: ExclusionRules?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var compareTask: Task<Void, Never>?

    init(
        roots: [String], current: ExclusionRules,
        gatherFacts: @escaping @Sendable (ExclusionCandidates) -> ExclusionScanFacts = { _ in ExclusionScanFacts() }
    ) {
        self.roots = roots
        self.current = current
        self.gatherFacts = gatherFacts
    }

    func scan(draft: ExclusionRules) {
        scanTask?.cancel()
        compareTask?.cancel()
        latestDraft = draft
        phase = .scanning
        let (roots, gatherFacts) = (FileMonitor.canonicalRoots(roots), gatherFacts)
        scanTask = Task {
            let found = await ExclusionTester.candidateFiles(roots: roots)
            let gathering = Task.detached { gatherFacts(found) }
            let facts = await withTaskCancellationHandler { await gathering.value } onCancel: { gathering.cancel() }
            guard !Task.isCancelled else { return }
            files = found.files
            self.facts = facts
            truncated = found.truncated
            lookupFailed = facts.lookupFailed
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
        let (current, files, roots, facts) = (current, files, roots, facts)
        let work = Task.detached {
            let result = ExclusionTester.compare(current: current, proposed: draft, files: files, roots: roots, facts: facts)
            return (result, Summaries(
                starting: ExclusionComparison.summary(result.newlyIncluded),
                stopping: ExclusionComparison.summary(result.newlyExcluded),
                skipped: ExclusionComparison.summary(result.stillExcluded),
                blocked: ExclusionComparison.summary(result.blocked)))
        }
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        if !Task.isCancelled { (comparison, summaries) = result }
    }
}
