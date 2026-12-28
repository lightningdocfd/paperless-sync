// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct HistoryView: View {
    let controller: AppController
    @State var showClearConfirm = false
    @State var clearMode: ClearMode = .all
    @State var searchText = ""
    @State var statusFilter: StatusFilter = .all
    /// Lists every excluded file instead of the recent uploads.
    @State var showsExcluded = false
    /// Why an exclude or allow action did not reach every file; shown as an alert.
    @State var exclusionProblem = ""
    @State var showsExclusionProblem = false
    @State var sortOrder: [KeyPathComparator<QueueItem>] = [KeyPathComparator(\.updatedAt, order: .reverse)]
    @State var previewItem: QueueItem?
    @State var previewResult: UploadPreview?
    @State var previewError: String?
    @State var isLoadingPreview = false
    @State var documentPreview: DocumentPreviewRequest?
    // periphery:ignore - read only through the $columnCustomization binding, which Swift 6.4's index does not record
    /// Per-column show/hide state for `historyTable`. "Retries" defaults to hidden (see its
    /// `.defaultVisibility(.hidden)`) but stays reachable from the table header's right-click
    /// "Customize Columns..." menu, which only appears when a `Table` is given this binding.
    @State var columnCustomization = TableColumnCustomization<QueueItem>()

    init(controller: AppController) {
        self.controller = controller
    }

    var selectedIds: Set<QueueItem.ID> {
        get { controller.uiOrchestrator.historySelection }
        nonmutating set { controller.uiOrchestrator.historySelection = newValue }
    }

    /// A document chosen for the server-side preview sheet.
    struct DocumentPreviewRequest: Identifiable {
        let documentID: Int
        let title: String
        var id: Int { documentID }
    }

    enum ClearMode {
        case all, completed, pending, failed, skipped, selected, hashes
    }

    enum StatusFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case done = "Done"
        case failed = "Failed"
        case skipped = "Skipped"
        case awaiting = "Awaiting"

        var id: String { rawValue }
    }

    /// Force sync clears a breaker stall and bypasses power checks, so only those pauses leave it enabled.
    nonisolated static func canForceSync(
        pauseReason: AppPauseReason?, isSyncing: Bool, isSafeMode: Bool, dbOpenFailed: Bool
    ) -> Bool {
        if isSyncing || isSafeMode || dbOpenFailed { return false }
        switch pauseReason {
        case nil, .engineStalled?, .lowPowerMode?, .batteryPower?: return true
        default: return false
        }
    }

    nonisolated static func forceSyncHelpText(
        pauseReason: AppPauseReason?, isSyncing: Bool, isSafeMode: Bool, dbOpenFailed: Bool
    ) -> String {
        if isSafeMode { return "Unavailable in Safe Mode." }
        if dbOpenFailed { return "Unavailable: the database is unavailable." }
        if canForceSync(pauseReason: pauseReason, isSyncing: isSyncing, isSafeMode: isSafeMode, dbOpenFailed: dbOpenFailed) {
            return isSyncing ? "A sync is already running." : "Force Sync Now"
        }
        if let pauseReason { return "Unavailable while \(pauseReason.statusTitle.lowercased())." }
        return "A sync is already running."
    }

    var isForceSyncDisabled: Bool {
        !Self.canForceSync(
            pauseReason: controller.uiOrchestrator.pauseReason, isSyncing: controller.uiOrchestrator.isSyncing,
            isSafeMode: controller.isSafeModeEnabled, dbOpenFailed: controller.uiOrchestrator.dbOpenFailed)
    }

    var forceSyncHelpText: String {
        Self.forceSyncHelpText(
            pauseReason: controller.uiOrchestrator.pauseReason, isSyncing: controller.uiOrchestrator.isSyncing,
            isSafeMode: controller.isSafeModeEnabled, dbOpenFailed: controller.uiOrchestrator.dbOpenFailed)
    }

    /// The rows actually shown: `controller.recentUploads` (already bounded by the repository's
    /// query limit — the `hidden` column filters cleared rows out at the database layer, see
    /// StatsRepository.getHistory) filtered and sorted entirely in memory on the main actor.
    /// The excluded list has its own query instead, with no limit and with cleared rows, so none is lost.
    var filteredUploads: [QueueItem] {
        HistoryFilterSort.apply(
            items: showsExcluded ? controller.uiOrchestrator.excludedUploads : controller.recentUploads,
            searchText: searchText,
            statusFilter: showsExcluded ? .all : statusFilter,
            sortOrder: sortOrder
        )
    }

    var previewCandidate: QueueItem? {
        if selectedIds.count == 1,
           let selectedID = selectedIds.first,
           let selectedItem = filteredUploads.first(where: { $0.id == selectedID }) {
            return selectedItem
        }

        if showsExcluded { return nil }
        return filteredUploads.first(where: { $0.status == .pending || $0.status == .failed })
    }

    var body: some View {
        VStack(spacing: 0) {
            if let progress = controller.uiOrchestrator.uploadProgress,
               controller.generalSettings.showUploadProgress {
                VStack(spacing: 4) {
                    HStack {
                        Image(systemName: "arrow.up.circle.fill")
                            .foregroundColor(.blue)
                        Text("Uploading: \(progress.filename)")
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text("\(Int(progress.fraction * 100))%")
                            .font(.caption)
                            .fontWeight(.medium)
                    }
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.blue.opacity(0.05))
            }

            toolbar

            Divider()

            historyTable

            Divider()

            exclusionBar
        }
        .frame(minWidth: 550, minHeight: 450)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert("Clear History?", isPresented: $showClearConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                performClear()
            }
        } message: {
            Text(confirmMessage)
        }
        .sheet(item: $previewItem) { _ in
            UploadPreviewSheet(
                preview: previewResult,
                errorMessage: previewError,
                isLoading: isLoadingPreview,
                onDismiss: { previewItem = nil }
            )
        }
        .sheet(item: $documentPreview) { request in
            DocumentPreviewSheet(
                documentID: request.documentID,
                title: request.title,
                controller: controller,
                onDismiss: { documentPreview = nil }
            )
        }
    }
}
