// SPDX-License-Identifier: GPL-3.0-only
import PaperlessSyncShared
import SwiftUI

/// Excluding files from uploads in History, one or several at once, and allowing them again.
extension HistoryView {
    // MARK: - Bar under the table

    /// Always shown, so selecting a row never moves the table. The toolbar has no room left at the 700pt minimum.
    @ViewBuilder
    var exclusionBar: some View {
        let selected = uploads(in: selectedIds)
        HStack(spacing: 8) {
            Text(Self.exclusionBarText(for: selected, showsExcluded: showsExcluded))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer()

            exclusionButtons(for: selected)

            Button(Self.excludedToggleTitle(count: controller.uiOrchestrator.excludedUploads.count, showsExcluded: showsExcluded)) {
                selectedIds = []
                searchText = ""
                showsExcluded.toggle()
            }
            .help(showsExcluded ? "Show recent uploads" : "List every file you excluded in History")
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.05))
        .alert("Some Files Were Not Changed", isPresented: $showsExclusionProblem) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(exclusionProblem)
        }
    }

    /// The rows on screen with these ids; a selected row that a filter or refresh removed is left out.
    func uploads(in ids: Set<QueueItem.ID>) -> [QueueItem] {
        ids.isEmpty ? [] : filteredUploads.filter { ids.contains($0.id) }
    }

    nonisolated static func exclusionBarText(for selected: [QueueItem], showsExcluded: Bool) -> String {
        if selected.isEmpty {
            return showsExcluded
                ? "Select files to allow their uploads again."
                : "Select failed or skipped files to exclude them from uploads."
        }
        let hasAction = selected.contains(where: \.isExcluded) || !excludableIDs(in: selected).isEmpty
        return hasAction ? "\(selected.count) selected" : "\(selected.count) selected. Only failed or skipped files can be excluded."
    }

    /// "By You" sets this list apart from files that an exclusion rule in Settings skipped.
    nonisolated static func excludedToggleTitle(count: Int, showsExcluded: Bool) -> String {
        showsExcluded ? "Back to History" : "Excluded by You (\(count))"
    }

    // MARK: - Actions

    /// The exclude and allow buttons for the selected rows, shared by the bar and the context menu. Each count covers
    /// only the rows that button changes, so a mixed selection says how many files it applies to.
    @ViewBuilder
    func exclusionButtons(for selected: [QueueItem]) -> some View {
        let excludable = Self.excludableIDs(in: selected)
        let excluded = selected.filter(\.isExcluded).map(\.id)
        if !excludable.isEmpty {
            Button(Self.countedTitle("Exclude from Uploads", count: excludable.count)) {
                excludeFromUploads(excludable)
            }
            .help(
                "Never upload these files, even if they change or a new file takes the same name. "
                    + "The files themselves are not touched.")
        }
        if !excluded.isEmpty {
            Button(Self.countedTitle("Allow Uploads Again", count: excluded.count)) {
                allowUploads(excluded)
            }
            .help("Put these files back in the queue. Exclusion rules in Settings still apply.")
        }
    }

    nonisolated static func countedTitle(_ title: String, count: Int) -> String {
        count > 1 ? "\(title) (\(count))" : title
    }

    /// Rows that failed or were skipped, including one waiting for its next retry. Uploaded, uploading and not yet
    /// tried rows are left out; `QueueRepository.excludeFromUploads` applies the same rule.
    nonisolated static func excludableIDs(in items: [QueueItem]) -> [QueueItem.ID] {
        items.filter { item in
            guard !item.isExcluded else { return false }
            switch item.status {
            case .failed, .skipped: return true
            case .pending: return item.lastError != nil
            default: return false
            }
        }.map(\.id)
    }

    /// Both drop the ids from the selection first, so a second click can neither repeat nor undo the action, and
    /// then run off the main thread. The explicit refresh covers rows the engine claimed: a claim does not notify.
    private func excludeFromUploads(_ ids: [QueueItem.ID]) {
        selectedIds.subtract(ids)
        Task {
            do {
                let changed = try await controller.monitoringService.excludeFromUploads(ids: ids)
                Logger.info("Excluded \(changed) of \(ids.count) file(s) from uploads", log: .database)
                if let message = Self.notExcludedMessage(count: ids.count - changed) { report(message) }
            } catch {
                Logger.error("Failed to exclude files from uploads: \(error)", log: .database)
                report("The files could not be excluded: \(error.localizedDescription)")
            }
            controller.refreshState()
        }
    }

    private func report(_ problem: String) {
        exclusionProblem = problem
        showsExclusionProblem = true
    }

    /// Why some rows stayed as they were, or nil when every row changed.
    nonisolated static func notExcludedMessage(count: Int) -> String? {
        switch count {
        case ...0: return nil
        case 1: return "1 file was not excluded because its upload had already started or it was queued again. If that fails, exclude it."
        default:
            return "\(count) files were not excluded because their uploads had already started or they were queued again. "
                + "If those fail, exclude them."
        }
    }

    /// Why some rows stayed excluded, or nil when none did.
    nonisolated static func notAllowedMessage(count: Int) -> String? {
        switch count {
        case ...0: return nil
        case 1: return "1 file is in a watch folder you removed and stays excluded. Add the folder again to allow it."
        default:
            return "\(count) files are in watch folders you removed and stay excluded. Add the folders again to allow them."
        }
    }

    private func allowUploads(_ ids: [QueueItem.ID]) {
        selectedIds.subtract(ids)
        Task {
            do {
                let result = try await controller.monitoringService.allowUploads(ids: ids)
                Logger.info("Allowed uploads again for \(result.changed) of \(ids.count) file(s)", log: .database)
                if let message = Self.notAllowedMessage(count: result.inRemovedFolder) { report(message) }
            } catch {
                Logger.error("Failed to allow uploads again: \(error)", log: .database)
                report("Uploads could not be allowed again: \(error.localizedDescription)")
            }
            controller.refreshState()
        }
    }

    // MARK: - Status Presentation

    /// An excluded row is stored as `skipped`, but History names the user's own choice.
    nonisolated static func labelForStatus(_ item: QueueItem) -> String {
        item.isExcluded ? "Excluded" : labelForStatus(item.status)
    }

    static func iconForStatus(_ item: QueueItem) -> String {
        item.isExcluded ? "nosign" : iconForStatus(item.status)
    }

    static func colorForStatus(_ item: QueueItem) -> Color {
        item.isExcluded ? .secondary : colorForStatus(item.status)
    }
}
