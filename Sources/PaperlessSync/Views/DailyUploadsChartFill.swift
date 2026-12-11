// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// One day's upload count for the Daily Uploads chart, with a real `Date` (unlike
/// `DailyUploadCount`, whose `date` is the raw "yyyy-MM-dd" string SQLite produces). Charts.
/// `BarMark` needs an actual date-typed x-value for bars to be day-sized and evenly spaced —
/// plotting the raw strings as a category axis is what let a single day of data draw one bar
/// spanning the whole plot.
struct ChartDailyUpload: Identifiable, Sendable, Equatable {
    let id: Date
    let date: Date
    let count: Int

    init(date: Date, count: Int) {
        self.id = date
        self.date = date
        self.count = count
    }
}

/// Fills in the zero-upload days `StatsRepository.getDailyUploads` never returns a row for, so a
/// range with a single upload does not draw as one bar spanning the whole plot.
///
/// A pure function (no view, no database) so day-boundary and time-zone behavior can be pinned.
/// `DailyUploadCount.date` is "yyyy-MM-dd", already resolved against the system's local time zone
/// by SQLite. It is rebuilt into a day via `DateComponents` (never `DateFormatter`, which would
/// reinterpret it in the `Calendar`'s time zone) and bucketed with `calendar.startOfDay`, so the
/// same calendar/time-zone pair that builds the trailing-`days` window keys the raw rows into it.
enum DailyUploadsChartFill {
    /// - Parameters:
    ///   - raw: Rows from `getDailyUploads`, in any order; duplicate day strings (shouldn't occur
    ///     given the query's `GROUP BY day`, but defensively) are summed.
    ///   - days: The size of the trailing window, inclusive of `referenceDate`'s day.
    ///   - referenceDate: "Today", i.e. the last day of the window. Defaults to now.
    ///   - calendar: Determines both day boundaries and the time zone `raw` day-strings are
    ///     interpreted in. Defaults to `.current` (the system's local calendar/time zone), which
    ///     is what SQLite's `'localtime'` modifier already resolved `raw` against.
    /// - Returns: Exactly `days` entries (or 0 if `days <= 0`), one per calendar day from
    ///   `days - 1` days before `referenceDate` through `referenceDate` itself, ascending by date,
    ///   with `count` 0 for any day `raw` had no row for.
    static func fill(
        raw: [DailyUploadCount],
        days: Int,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> [ChartDailyUpload] {
        guard days > 0 else { return [] }

        var countsByDay: [Date: Int] = [:]
        for row in raw {
            guard let day = parseDay(row.date, calendar: calendar) else { continue }
            countsByDay[day, default: 0] += row.count
        }

        let today = calendar.startOfDay(for: referenceDate)
        var result: [ChartDailyUpload] = []
        result.reserveCapacity(days)
        for offset in stride(from: days - 1, through: 0, by: -1) {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            result.append(ChartDailyUpload(date: day, count: countsByDay[day] ?? 0))
        }
        return result
    }

    /// Parses a "yyyy-MM-dd" string into the start of that calendar day, entirely through
    /// `DateComponents`/`Calendar` — never `DateFormatter` — so the string's digits are taken
    /// literally as `calendar`'s year/month/day rather than re-interpreted through a formatter's
    /// own (possibly different) time zone.
    private static func parseDay(_ raw: String, calendar: Calendar) -> Date? {
        let parts = raw.split(separator: "-")
        guard parts.count == 3,
            let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2])
        else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components) else { return nil }
        return calendar.startOfDay(for: date)
    }
}
