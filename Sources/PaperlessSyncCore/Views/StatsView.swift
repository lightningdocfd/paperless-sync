// SPDX-License-Identifier: GPL-3.0-only
import Charts
import PaperlessSyncShared
import SwiftUI

/// Upload statistics dashboard with charts showing daily uploads, status breakdown, and summary cards.
/// How many trailing days of daily-upload counts to chart. Backed 1:1 by
/// `MonitoringService.getDailyUploads(days:)`, which already accepts an arbitrary range.
enum DailyUploadsRange: Int, CaseIterable, Identifiable {
    case sevenDays = 7
    case thirtyDays = 30
    case ninetyDays = 90

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .sevenDays: return "7 Days"
        case .thirtyDays: return "30 Days"
        case .ninetyDays: return "90 Days"
        }
    }
}

/// Column count for a `LazyVGrid` that should reflow at narrow widths but never leave a
/// container's trailing columns empty when there are fewer items than would fit at `minimum`
/// width. `.adaptive(minimum:)` on its own picks the column count purely from the available
/// width — with e.g. 4 cards in a 1400pt-wide window that produces 7 columns, fills only the
/// first 4, and leaves the rest of the row blank instead of stretching those 4 cards to fill it.
/// Capping at `itemCount` fixes that while still shrinking the column count on a narrow window.
/// A pure function so it can be unit-tested without hosting a view.
enum StatsGridLayout {
    static func columnCount(itemCount: Int, minimum: CGFloat, availableWidth: CGFloat, spacing: CGFloat = 12) -> Int {
        guard availableWidth > 0, itemCount > 0, minimum > 0 else { return 1 }
        let maxThatFit = max(1, Int((availableWidth + spacing) / (minimum + spacing)))
        return min(itemCount, maxThatFit)
    }
}

struct StatsView: View {
    @State private var stats: UploadStats?
    @State private var dailyUploads: [ChartDailyUpload] = []
    @State var recentItems: [QueueItem] = []
    @State private var dailyUploadsRange: DailyUploadsRange = .sevenDays
    /// Measured widths of the two card grids, captured via a `GeometryReader` background on each
    /// `LazyVGrid` and fed into `StatsGridLayout.columnCount` so the cards fill the row instead of
    /// leaving unused trailing columns. The grid columns are plain `.flexible()` with no minimum:
    /// `columnCount` already keeps each column at or above its minimum, and a `minimum` on the
    /// `GridItem` too would hold the grid at `count × minimum` wide, so the measured width could
    /// never fall and the column count would never come back down after the window shrank. Start at 0, which `columnCount` treats as "use a single
    /// full-width flexible column" — that column's actual rendered width is what the first
    /// `GeometryReader` callback reports, so the real column count follows immediately after.
    @State private var summaryCardsWidth: CGFloat = 0
    @State private var healthGridWidth: CGFloat = 0
    /// Bumped on every `loadDailyUploads()` call and captured by that call's `Task`. Rapidly
    /// switching the 7/30/90-day picker fires overlapping requests with no ordering guarantee on
    /// which `await` resolves last; without this guard a slower, stale request can land after a
    /// newer one and overwrite the chart with the wrong range's data.
    @State private var dailyUploadsGeneration = 0

    private let controller: AppController

    init(controller: AppController) {
        self.controller = controller
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                // Summary Cards
                if let stats {
                    summaryCards(stats)
                }

                if let stats {
                    healthDashboard(stats)
                }

                // Daily Uploads Bar Chart
                dailyUploadsChart

                // Status Breakdown Pie Chart
                if let stats, stats.totalItems > 0 {
                    statusBreakdown(stats)
                } else if stats != nil {
                    ContentUnavailableView(
                        "No Activity Yet",
                        systemImage: "chart.pie",
                        description: Text("Once files start uploading, their status breakdown will appear here.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 160)
                }

                Divider()

                // Recent Activity Log
                recentActivityLog
            }
            .padding()
            .frame(maxWidth: .infinity)
        }
        // No minHeight: the ScrollView already scrolls, and a floor taller than the window's
        // minimum content area (~520pt) centres the overflow and clips the top of the page.
        .frame(minWidth: 600)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { loadData() }
        .onChange(of: dailyUploadsRange) { _, _ in loadDailyUploads() }
    }

    // MARK: - Summary Cards

    private static let summaryCardCount = 4
    private static let summaryCardMinimum: CGFloat = 160

    @ViewBuilder
    private func summaryCards(_ stats: UploadStats) -> some View {
        let count = StatsGridLayout.columnCount(
            itemCount: Self.summaryCardCount, minimum: Self.summaryCardMinimum, availableWidth: summaryCardsWidth)
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: count),
            spacing: 12
        ) {
            StatCard(
                title: "Uploaded",
                value: "\(stats.totalUploaded)",
                icon: "checkmark.circle.fill",
                color: .green
            )
            StatCard(
                title: "Failed",
                value: "\(stats.totalFailed)",
                icon: "xmark.circle.fill",
                color: .red
            )
            StatCard(
                title: "Success Rate",
                value: stats.successRate.map { String(format: "%.0f%%", $0) } ?? "—",
                icon: "chart.bar.fill",
                color: .blue
            )
            StatCard(
                title: "Total Data",
                value: ByteCountFormatter.string(fromByteCount: stats.totalBytes, countStyle: .file),
                icon: "arrow.up.circle.fill",
                color: .purple
            )
        }
        .background(widthReader($summaryCardsWidth))
    }

    // MARK: - Daily Uploads Chart

    private static let healthCardCount = 7
    private static let healthCardMinimum: CGFloat = 200

    @ViewBuilder
    private func healthDashboard(_ stats: UploadStats) -> some View {
        let count = StatsGridLayout.columnCount(
            itemCount: Self.healthCardCount, minimum: Self.healthCardMinimum, availableWidth: healthGridWidth)
        VStack(alignment: .leading, spacing: 10) {
            Text("System Health")
                .font(.headline)

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: count),
                spacing: 12
            ) {
                HealthMetricCard(
                    title: "Pause Reason",
                    value: controller.uiOrchestrator.pauseReason?.statusTitle ?? "Active",
                    detail: controller.uiOrchestrator.pauseReason?.detailText ?? "Sync is allowed to run."
                )
                HealthMetricCard(
                    title: "Last Success",
                    value: formattedDate(stats.lastSuccessfulUploadAt),
                    detail: stats.lastSuccessfulUploadAt == nil ? "No completed uploads yet." : nil
                )
                HealthMetricCard(
                    title: "Oldest Pending",
                    value: formattedAge(stats.oldestPendingAgeSeconds),
                    detail: stats.totalPending == 0 ? "Queue is clear." : "\(stats.totalPending) item(s) outstanding."
                )
                HealthMetricCard(
                    title: "Awaiting Confirmation",
                    value: "\(stats.totalAwaitingConfirmation)",
                    detail: stats.totalAwaitingConfirmation == 0
                        ? "No uploads waiting on the server."
                        : "Uploaded; waiting for Paperless to finish consuming."
                )
                HealthMetricCard(
                    title: "Retry Backlog",
                    value: "\(stats.retryBacklog)",
                    detail: stats.retryBacklog == 0 ? "No queued retries." : "Items waiting for another attempt."
                )
                HealthMetricCard(
                    title: "Secondary Server",
                    value: controller.connectionSettings.useSecondaryURL
                        ? (controller.networkMonitor.isSecondaryReachable ? "Reachable" : "Unavailable")
                        : "Disabled",
                    detail: controller.connectionSettings.useSecondaryURL
                        ? DiagnosticsExporter.redactedURL(controller.connectionSettings.secondaryPaperlessURL)
                        : "No secondary URL configured."
                )
                HealthMetricCard(
                    title: "Current Network",
                    value: controller.networkMonitor.currentNetworkID ?? "Unknown",
                    detail: controller.networkMonitor.isConnected ? "Connected" : "Offline"
                )
            }
            .background(widthReader($healthGridWidth))
        }
        .padding()
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(12)
    }

    /// Reports a view's rendered width into `binding` via a zero-size `GeometryReader` placed in
    /// its `.background`, so the measurement doesn't affect that view's own layout.
    private func widthReader(_ binding: Binding<CGFloat>) -> some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { binding.wrappedValue = proxy.size.width }
                .onChange(of: proxy.size.width) { _, newValue in binding.wrappedValue = newValue }
        }
    }

    private var dailyUploadsChart: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Daily Uploads")
                    .font(.headline)
                Spacer()
                Picker("Range", selection: $dailyUploadsRange) {
                    ForEach(DailyUploadsRange.allCases) { range in
                        Text(range.label).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 240)
            }

            // `DailyUploadsChartFill.fill` always returns one entry per day in the selected
            // range (zero-filled where there was no upload), so the chart is never truly empty —
            // it renders as a full-width row of zero-height bars instead, which correctly shows
            // "nothing happened on these days" rather than hiding the range entirely.
            Chart(dailyUploads) { item in
                BarMark(
                    x: .value("Date", item.date, unit: .day),
                    y: .value("Uploads", item.count)
                )
                .foregroundStyle(
                    .linearGradient(
                        colors: [.blue, .cyan],
                        startPoint: .bottom,
                        endPoint: .top
                    )
                )
                .cornerRadius(4)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
            .accessibilityLabel("Daily uploads")
            .accessibilityValue(
                "\(dailyUploads.reduce(0) { $0 + $1.count }) uploads over \(dailyUploads.count) days")
            .chartYAxis {
                AxisMarks(position: .leading)
            }
        }
        .padding()
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(12)
    }

    // MARK: - Helpers

    /// Load database-backed stats via the monitoring service.
    private func loadData() {
        let generation = dailyUploadsGeneration
        Task {
            do {
                let loadedStats = try await controller.monitoringService.getStats()
                let range = dailyUploadsRange.rawValue
                let loadedDaily = try await controller.monitoringService.getDailyUploads(days: range)
                let loadedRecent = try await controller.monitoringService.getHistory(limit: 20)

                self.stats = loadedStats
                // Only apply the daily-uploads portion if the range picker hasn't moved on to a
                // newer request while this initial load was in flight.
                if generation == dailyUploadsGeneration {
                    self.dailyUploads = DailyUploadsChartFill.fill(raw: loadedDaily, days: range)
                }
                self.recentItems = loadedRecent
            } catch {
                Logger.error("Failed to load stats: \(error)", log: .database)
            }
        }
    }

    /// Reloads just the daily-uploads chart when the range picker changes, without re-fetching
    /// the summary cards, health dashboard, or recent-activity log.
    ///
    /// A generation counter guards against out-of-order completion: if the range is switched
    /// again before this request resolves, the newer call's incremented generation makes this
    /// one's result get discarded instead of clobbering the chart with stale data.
    private func loadDailyUploads() {
        dailyUploadsGeneration += 1
        let generation = dailyUploadsGeneration
        let range = dailyUploadsRange.rawValue
        Task {
            do {
                let loaded = try await controller.monitoringService.getDailyUploads(days: range)
                guard generation == dailyUploadsGeneration else { return }
                self.dailyUploads = DailyUploadsChartFill.fill(raw: loaded, days: range)
            } catch {
                guard generation == dailyUploadsGeneration else { return }
                Logger.error("Failed to load daily uploads: \(error)", log: .database)
            }
        }
    }

    func formattedDate(_ date: Date?) -> String {
        guard let date else { return "Never" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    func formattedAge(_ seconds: Double?) -> String {
        guard let seconds else { return "None" }
        if seconds < 60 { return "\(Int(seconds))s" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h" }
        return "\(Int(seconds / 86400))d"
    }
}

struct HealthMetricCard: View {
    let title: String
    let value: String
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            Text(value)
                .font(.title3)
                .fontWeight(.semibold)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        // Color.white.opacity(0.6) over the primary-colored text above was unreadable in dark
        // mode. Color.secondary is the same semantic (theme-adaptive) background the other cards
        // in this file already use.
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(10)
    }
}

// MARK: - Stat Card

struct StatCard: View {
    let title: String
    let value: String
    let icon: String
    let color: Color

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(color)

            Text(value)
                .font(.title3)
                .fontWeight(.bold)

            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding()
        .background(color.opacity(0.08))
        .cornerRadius(10)
    }
}
