// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Pure filter/sort logic for the History table, factored out of `HistoryView` so it can be
/// exercised directly in tests against a fixture of `QueueItem`s without needing a live
/// `AppController`. Operates only on already-loaded rows (the caller's query `limit` still
/// governs how many rows ever reach here) — no additional database work happens.
enum HistoryFilterSort {
    static func apply(
        items: [QueueItem],
        searchText: String,
        statusFilter: HistoryView.StatusFilter,
        sortOrder: [KeyPathComparator<QueueItem>]
    ) -> [QueueItem] {
        var result = items

        if !searchText.isEmpty {
            result = result.filter { item in
                item.filePath.localizedCaseInsensitiveContains(searchText) ||
                ((item.filePath as NSString).lastPathComponent).localizedCaseInsensitiveContains(searchText) ||
                HistoryView.labelForStatus(item).localizedCaseInsensitiveContains(searchText) ||
                item.status.rawValue.localizedCaseInsensitiveContains(searchText)
            }
        }

        switch statusFilter {
        case .all:
            break
        case .done:
            result = result.filter { $0.status == .done }
        case .failed:
            result = result.filter { $0.status == .failed }
        case .skipped:
            result = result.filter { $0.status == .skipped }
        case .awaiting:
            result = result.filter { $0.status == .awaitingConfirmation }
        }

        if !sortOrder.isEmpty {
            result.sort(using: sortOrder)
        }

        return result
    }
}

extension QueueItem {
    /// The single most relevant free-text explanation for a row: the last upload error when
    /// there is one, otherwise the skip reason. Used for the History table's "Error / Reason"
    /// column, which needs one sortable `String` rather than two optionals.
    var errorOrReason: String {
        lastError ?? skippedReason ?? ""
    }
}
