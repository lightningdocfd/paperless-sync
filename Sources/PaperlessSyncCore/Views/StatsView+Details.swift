// SPDX-License-Identifier: GPL-3.0-only
import Charts
import SwiftUI

/// Status-breakdown pie chart and recent-activity log for `StatsView`, split out to keep the
/// main file/type under SwiftLint's length limits.
extension StatsView {
    // MARK: - Status Breakdown

    @ViewBuilder
    func statusBreakdown(_ stats: UploadStats) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Status Breakdown")
                .font(.headline)

            let segments = statusSegments(stats)

            Chart(segments, id: \.label) { segment in
                SectorMark(
                    angle: .value("Count", segment.count),
                    innerRadius: .ratio(0.6),
                    angularInset: 1.5
                )
                .foregroundStyle(segment.color)
                .annotation(position: .overlay) {
                    if segment.count > 0 {
                        Text("\(segment.count)")
                            .font(.caption2)
                            .fontWeight(.bold)
                            .foregroundColor(.white)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 200)
            .accessibilityLabel("Status breakdown")
            .accessibilityValue(segments.map { "\($0.label) \($0.count)" }.joined(separator: ", "))

            // Legend
            HStack(spacing: 16) {
                ForEach(segments, id: \.label) { segment in
                    HStack(spacing: 4) {
                        Circle()
                            .fill(segment.color)
                            .frame(width: 8, height: 8)
                        Text("\(segment.label) (\(segment.count))")
                            .font(.caption)
                    }
                }
            }
        }
        .padding()
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(12)
    }

    // MARK: - Recent Activity Log

    var recentActivityLog: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent Activity")
                .font(.headline)

            if recentItems.isEmpty {
                ContentUnavailableView(
                    "No Activity Yet",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Recently processed files will be listed here.")
                )
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ForEach(recentItems.prefix(20)) { item in
                    HStack {
                        Image(systemName: iconForStatus(item.status.rawValue))
                            .foregroundColor(colorForStatus(item.status.rawValue))
                            .frame(width: 16)

                        Text(item.filePath.isEmpty ? "(unknown)" : (item.filePath as NSString).lastPathComponent)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer()

                        if item.fileSize > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }

                        StatusBadge(status: item.status.rawValue)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    // MARK: - Status Segments

    struct StatusSegment {
        let label: String
        let count: Int
        let color: Color
    }

    func iconForStatus(_ status: String) -> String {
        switch status {
        case "done": return "checkmark.circle.fill"
        case "failed": return "xmark.circle.fill"
        case "skipped": return "forward.circle.fill"
        case "pending": return "clock.circle.fill"
        case QueueStatus.awaitingConfirmation.rawValue: return "hourglass.circle.fill"
        default: return "questionmark.circle.fill"
        }
    }

    func colorForStatus(_ status: String) -> Color {
        switch status {
        case "done": return .green
        case "failed": return .red
        case "skipped": return .purple
        case "pending": return .orange
        case QueueStatus.awaitingConfirmation.rawValue: return .teal
        default: return .secondary
        }
    }

    func statusSegments(_ stats: UploadStats) -> [StatusSegment] {
        [
            StatusSegment(label: "Done", count: stats.totalUploaded, color: .green),
            StatusSegment(label: "Failed", count: stats.totalFailed, color: .red),
            StatusSegment(label: "Skipped", count: stats.totalSkipped, color: .purple),
            // `totalPending` already contains the awaiting-confirmation rows, so the pending
            // wedge shows the remainder to keep the pie summing to `totalItems`.
            StatusSegment(
                label: "Pending",
                count: max(0, stats.totalPending - stats.totalAwaitingConfirmation),
                color: .orange
            ),
            StatusSegment(label: "Awaiting", count: stats.totalAwaitingConfirmation, color: .teal)
        ].filter { $0.count > 0 }
    }
}
