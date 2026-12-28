// SPDX-License-Identifier: GPL-3.0-only
import PaperlessSyncShared
import SwiftUI

/// Toolbar, table, and supporting actions for `HistoryView`, split out to keep the file/type
/// length under SwiftLint's limits. State lives on the primary declaration in `HistoryView.swift`.
extension HistoryView {
    // MARK: - Toolbar

    var toolbar: some View {
        VStack(spacing: 6) {
            HStack {
                Label("\(controller.uiOrchestrator.pendingCount)", systemImage: "clock")
                    .foregroundColor(.orange)
                    .help("Pending uploads")
                    .accessibilityLabel("\(controller.uiOrchestrator.pendingCount) pending uploads")

                if controller.uiOrchestrator.awaitingConfirmationCount > 0 {
                    Label("\(controller.uiOrchestrator.awaitingConfirmationCount)", systemImage: "hourglass")
                        .foregroundColor(.teal)
                        .help("Uploaded — waiting for the server to confirm the document was consumed")
                        .accessibilityLabel("\(controller.uiOrchestrator.awaitingConfirmationCount) uploads awaiting confirmation")
                }

                Label("\(controller.uiOrchestrator.failedCount)", systemImage: "exclamationmark.triangle")
                    .foregroundColor(.red)
                    .help("Failed uploads")
                    .accessibilityLabel("\(controller.uiOrchestrator.failedCount) failed uploads")

                Spacer()

                Picker("Status", selection: $statusFilter) {
                    ForEach(StatusFilter.allCases) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)
                .disabled(showsExcluded)

                Spacer()

                TextField("Search files or status...", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)

                clearMenu

                Button {
                    controller.refreshState()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .help("Refresh List")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Refresh List")

                Button {
                    controller.syncNow()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundColor(.blue)
                }
                .buttonStyle(.plain)
                .disabled(isForceSyncDisabled)
                .help(forceSyncHelpText)
                .accessibilityLabel("Sync Now")

                Button {
                    openPreview()
                } label: {
                    Image(systemName: "eye")
                        .foregroundColor(.accentColor)
                        .help("Preview Upload Decision")
                }
                .buttonStyle(.plain)
                .disabled(previewCandidate == nil || isLoadingPreview)
                .accessibilityLabel("Preview Upload Decision")
            }
        }
        .font(.caption)
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.05))
    }

    private var clearMenu: some View {
        Menu {
            Button("Clear All History...") {
                confirmClear(.all)
            }
            Divider()
            Button("Clear Completed") {
                confirmClear(.completed)
            }
            Button("Clear Pending") {
                confirmClear(.pending)
            }
            Button("Clear Failed") {
                confirmClear(.failed)
            }
            Button("Clear Skipped") {
                confirmClear(.skipped)
            }
            Divider()
            Button("Clear Dedup Hashes") {
                confirmClear(.hashes)
            }
        } label: {
            Image(systemName: "trash")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Clear History")
    }

    // MARK: - Table

    var historyTable: some View {
        Table(
            filteredUploads, selection: Bindable(controller.uiOrchestrator).historySelection,
            sortOrder: $sortOrder, columnCustomization: $columnCustomization
        ) {
            TableColumn("File", value: \.filePath) { item in
                HStack(spacing: 4) {
                    Text((item.filePath as NSString).lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.filePath)
                    if let documentID = item.documentID {
                        Spacer(minLength: 4)
                        Button {
                            controller.openDocumentInPaperless(documentID: documentID)
                        } label: {
                            Image(systemName: "arrow.up.right.square")
                                .foregroundColor(.accentColor)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open document \(documentID) in Paperless")
                        .help("Open document #\(documentID) in Paperless")
                    }
                }
            }
            // No max: File and Error/Reason are the two columns worth reading in full, so they
            // absorb any extra width once the window grows past the 700pt minimum. SwiftUI's
            // Table renders columns at their IDEAL width (not min) whenever the window is wide
            // enough to hold it — it does not shrink toward each column's min just because the
            // window is narrower than the sum of ideals, it just lets the table's content
            // outgrow the viewport and scroll horizontally. So it's the *ideal* widths that must
            // fit at 700pt, not just the mins: every column's ideal must sum to comfortably under
            // 700, with room for AppKit's own intercolumn spacing (17pt between each pair of
            // columns — 4 gaps for 5 visible columns) and the Table's other chrome, so Error/
            // Reason — the only place a user sees *why* something failed — never needs a
            // horizontal scroll to read at the smallest supported window size. Verified against a
            // live NSHostingView-hosted HistoryTable/NSTableView at exactly 700pt, not just by
            // summing declared widths.
            .width(min: 140, ideal: 170)
            .customizationID("file")

            TableColumn("Status", value: \.status.rawValue) { item in
                HStack(spacing: 6) {
                    Image(systemName: HistoryView.iconForStatus(item))
                        .foregroundColor(HistoryView.colorForStatus(item))
                    Text(HistoryView.labelForStatus(item))
                        .foregroundColor(HistoryView.colorForStatus(item))
                }
            }
            .width(min: 90, ideal: 90, max: 160)
            .customizationID("status")

            TableColumn("Size", value: \.fileSize) { item in
                Text(item.fileSize > 0 ? ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file) : "—")
                    .foregroundColor(.secondary)
            }
            .width(min: 60, ideal: 60, max: 90)
            .customizationID("size")

            TableColumn("Updated", value: \.updatedAt) { item in
                Text(Date(timeIntervalSince1970: item.updatedAt), format: .relative(presentation: .named))
                    .foregroundColor(.secondary)
            }
            .width(min: 90, ideal: 90, max: 140)
            .customizationID("updated")

            // Hidden by default so the table's layout does not widen; reachable from the header's
            // right-click "Customize Columns..." menu (the `columnCustomization` binding on `Table`).
            TableColumn("Retries", value: \.retries) { item in
                Text("\(item.retries)")
                    .foregroundColor(.secondary)
            }
            .width(min: 50, ideal: 70)
            .customizationID("retries")
            .defaultVisibility(.hidden)

            TableColumn("Error / Reason", value: \.errorOrReason) { item in
                let display = HistoryView.errorReasonDisplayText(for: item)
                Text(display)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundColor(item.lastError != nil && !item.isExcluded ? .red : .secondary)
                    .help(display)
            }
            // No max — see the File column's comment above. File and Error/Reason share whatever
            // width remains once Status/Size/Updated hit their caps.
            .width(min: 140, ideal: 150)
            .customizationID("errorReason")
        }
        .contextMenu(forSelectionType: QueueItem.ID.self) { ids in
            contextMenuContent(for: ids)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if filteredUploads.isEmpty {
                emptyState
            }
        }
    }

    @ViewBuilder
    func contextMenuContent(for ids: Set<QueueItem.ID>) -> some View {
        if ids.count == 1, let id = ids.first, let item = filteredUploads.first(where: { $0.id == id }) {
            if let documentID = item.documentID {
                Button("Preview Document") {
                    openDocumentPreview(documentID: documentID, item: item)
                }
                Button("Open in Paperless") {
                    controller.openDocumentInPaperless(documentID: documentID)
                }
                Divider()
            }
            if item.status == .failed {
                Button("Retry") {
                    controller.retry(id: item.id)
                }
            }
            Button("Preview Upload") {
                openPreview(for: item)
            }
            exclusionButtons(for: uploads(in: ids))
            if !Self.deletableIDs(in: [item], selected: ids).isEmpty {
                Button("Delete") {
                    deleteItems([item.id])
                }
            }
        } else if ids.count > 1 {
            exclusionButtons(for: uploads(in: ids))
            let deletableCount = Self.deletableIDs(in: filteredUploads, selected: ids).count
            if deletableCount > 0 {
                Button("Delete Selected (\(deletableCount))") {
                    selectedIds = ids
                    confirmClear(.selected)
                }
            }
        }
    }

    @ViewBuilder
    var emptyState: some View {
        if showsExcluded && searchText.isEmpty {
            ContentUnavailableView(
                "No Files Excluded by You", systemImage: "nosign",
                description: Text("Files you exclude from uploads are listed here.")
            )
        } else {
            ContentUnavailableView(
                searchText.isEmpty && statusFilter == .all ? "No History Yet" : "No Matching Uploads",
                systemImage: searchText.isEmpty && statusFilter == .all ? "tray" : "magnifyingglass",
                description: Text(
                    searchText.isEmpty && statusFilter == .all
                        ? "Uploaded files will show up here."
                        : (showsExcluded ? "Try a different search term." : "Try a different search term or status filter.")
                )
            )
        }
    }

    // MARK: - Status Presentation

    static func iconForStatus(_ status: QueueStatus) -> String {
        switch status {
        case .done: return "checkmark.circle.fill"
        case .processing: return "arrow.triangle.2.circlepath"
        case .failed: return "xmark.circle.fill"
        case .skipped: return "forward.circle.fill"
        case .awaitingConfirmation: return "hourglass.circle.fill"
        case .pending, .unknown: return "clock.fill"
        }
    }

    static func colorForStatus(_ status: QueueStatus) -> Color {
        switch status {
        case .done: return .green
        case .processing: return .blue
        case .failed: return .red
        case .skipped: return .purple
        case .awaitingConfirmation: return .teal
        case .pending, .unknown: return .orange
        }
    }

    /// Raw status values are snake_case; `capitalized` alone renders
    /// `awaiting_confirmation` as "Awaiting_confirmation".
    nonisolated static func labelForStatus(_ status: QueueStatus) -> String {
        switch status {
        case .awaitingConfirmation: return "Awaiting Confirmation"
        default: return status.rawValue.capitalized
        }
    }

    /// Text for the "Error / Reason" column. An `awaiting_confirmation` row has no `lastError` or
    /// `skippedReason`, so it shows the consume-task id, or "by checksum" when parked for checksum
    /// confirmation (`UploadConfirmation.swift`).
    nonisolated static func errorReasonDisplayText(for item: QueueItem) -> String {
        if item.isExcluded {
            return item.errorOrReason.isEmpty ? "Excluded by you" : "Excluded by you. Before that: \(item.errorOrReason)"
        }
        guard item.status == .awaitingConfirmation else {
            return item.errorOrReason.isEmpty ? "—" : item.errorOrReason
        }
        if let taskID = item.taskID, !taskID.isEmpty {
            return "Awaiting confirmation (task \(taskID))"
        }
        return "Awaiting confirmation (by checksum)"
    }

    var confirmMessage: String {
        Self.confirmMessage(
            for: clearMode, selectedCount: Self.deletableIDs(in: filteredUploads, selected: selectedIds).count)
    }

    /// Confirmation text that states what each clear action does to the stored rows.
    nonisolated static func confirmMessage(for mode: ClearMode, selectedCount: Int) -> String {
        switch mode {
        case .all:
            return "Clear all history? Finished and skipped items are hidden from this list (their "
                + "dedup records are kept) and permanently failed items are deleted. Pending and in-flight items stay, "
                + "and files you excluded stay excluded."
        case .completed: return "Hide all completed uploads from History? Their dedup records are kept."
        case .pending:
            return "Cancel all pending uploads? They are marked skipped and are not retried unless the file changes."
        case .failed: return "Delete all permanently failed uploads?"
        case .skipped: return "Hide all skipped uploads from History? Files you excluded stay excluded."
        case .selected: return "Delete \(selectedCount) selected items?"
        case .hashes:
            return "Clear Dedup Hashes permanently deletes every completed and skipped item (History, document "
                + "links and lifetime Stats totals), except files you excluded, and forgets all file hashes. Other files "
                + "in your watch folders may be uploaded again on the next scan. This cannot be undone."
        }
    }

    /// Selected row ids that can be deleted: not in-flight rows (processing, awaiting confirmation), and not files
    /// the user excluded, since deleting one only hides it and would read as lifting the exclusion.
    nonisolated static func deletableIDs(in items: [QueueItem], selected: Set<QueueItem.ID>) -> [QueueItem.ID] {
        items.filter {
            selected.contains($0.id) && $0.status != .processing && $0.status != .awaitingConfirmation && !$0.isExcluded
        }.map(\.id)
    }

    func confirmClear(_ mode: ClearMode) {
        clearMode = mode
        showClearConfirm = true
    }

    /// All DB operations run off the main thread. No `controller.refreshState()` call: the
    /// `queueDidChange` publisher triggers the refresh.
    func performClear() {
        let mode = clearMode
        let idsToDelete = Self.deletableIDs(in: filteredUploads, selected: selectedIds)

        Task {
            do {
                let serviceMode: HistoryClearMode
                switch mode {
                case .all: serviceMode = .all
                case .completed: serviceMode = .completed
                case .pending: serviceMode = .pending
                case .failed: serviceMode = .failed
                case .skipped: serviceMode = .skipped
                case .selected: serviceMode = .selected
                case .hashes: serviceMode = .hashes
                }
                try await controller.monitoringService.clearHistory(mode: serviceMode, selectedIds: idsToDelete)
                if mode == .selected {
                    await MainActor.run { selectedIds.subtract(idsToDelete) }
                }
            } catch {
                Logger.error("Failed to clear history: \(error)", log: .database)
            }
        }
    }

    /// Delete history items using the monitoring service.
    func deleteItems(_ ids: [Int64]) {
        Task {
            do {
                try await controller.monitoringService.deleteItems(ids: ids)
            } catch {
                Logger.error("Failed to delete items: \(error)", log: .database)
            }
        }
    }

    func openPreview() {
        guard let previewCandidate else { return }
        openPreview(for: previewCandidate)
    }

    func openDocumentPreview(documentID: Int, item: QueueItem) {
        documentPreview = DocumentPreviewRequest(
            documentID: documentID,
            title: (item.filePath as NSString).lastPathComponent
        )
    }

    func openPreview(for item: QueueItem) {
        previewItem = item
        previewResult = nil
        previewError = nil
        isLoadingPreview = true

        let itemID = item.id
        Task {
            do {
                let preview = try await controller.preview(for: item)
                await MainActor.run {
                    guard self.previewItem == nil || self.previewItem?.id == itemID else { return }
                    self.previewResult = preview
                    self.isLoadingPreview = false
                }
            } catch {
                await MainActor.run {
                    guard self.previewItem == nil || self.previewItem?.id == itemID else { return }
                    self.previewError = error.localizedDescription
                    self.isLoadingPreview = false
                }
            }
        }
    }
}
