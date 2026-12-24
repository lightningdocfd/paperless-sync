// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

/// Pins the fix for the Daily Uploads chart drawing one bar spanning the whole plot when only a
/// single day in the range had uploads. `StatsRepository.getDailyUploads` only returns rows for
/// days that actually had an upload (a `GROUP BY day` over existing rows), so
/// `DailyUploadsChartFill.fill` is what backfills the zero-count days before the data reaches
/// `Chart`.
struct DailyUploadsChartFillTests {
    /// A fixed local calendar so day-boundary math is deterministic regardless of the machine
    /// running the test.
    private func calendar(timeZoneIdentifier: String = "America/New_York") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, hour: Int = 12, calendar: Calendar) throws -> Date {
        var components = DateComponents()
        components.year = y
        components.month = m
        components.day = d
        components.hour = hour
        return try #require(calendar.date(from: components))
    }

    // MARK: - Basics

    @Test func emptyInputFillsEveryDayWithZero() throws {
        let cal = calendar()
        let reference = try date(2026, 3, 15, calendar: cal)
        let result = DailyUploadsChartFill.fill(raw: [], days: 7, referenceDate: reference, calendar: cal)

        #expect(result.count == 7)
        #expect(result.allSatisfy { $0.count == 0 })

        // Ascending order, ending on the reference day.
        let last = try #require(result.last)
        let first = try #require(result.first)
        #expect(cal.startOfDay(for: last.date) == cal.startOfDay(for: reference))
        let expectedFirst = try #require(cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: reference)))
        #expect(cal.startOfDay(for: first.date) == expectedFirst)
        for index in 1..<result.count {
            #expect(result[index - 1].date < result[index].date)
        }
    }

    @Test func singleDayOfDataDoesNotSpanTheWholeRange() throws {
        // The exact bug report: one day of uploads in a 7-day window must not collapse the chart
        // down to a single bar — every other day must still be present, at zero.
        let cal = calendar()
        let reference = try date(2026, 3, 15, calendar: cal)
        let raw = [DailyUploadCount(date: "2026-03-15", count: 4)]
        let result = DailyUploadsChartFill.fill(raw: raw, days: 7, referenceDate: reference, calendar: cal)

        #expect(result.count == 7)
        let nonZero = result.filter { $0.count > 0 }
        #expect(nonZero.count == 1)
        #expect(nonZero.first?.count == 4)
        #expect(result.filter { $0.count == 0 }.count == 6)
    }

    @Test func duplicateDayRowsAreSummed() throws {
        let cal = calendar()
        let reference = try date(2026, 3, 15, calendar: cal)
        let raw = [
            DailyUploadCount(date: "2026-03-15", count: 2),
            DailyUploadCount(date: "2026-03-15", count: 3)
        ]
        let result = DailyUploadsChartFill.fill(raw: raw, days: 7, referenceDate: reference, calendar: cal)
        #expect(result.last?.count == 5)
    }

    // MARK: - Ranges

    @Test func test90DayRangeProducesExactly90Entries() throws {
        let cal = calendar()
        let reference = try date(2026, 3, 15, calendar: cal)
        let result = DailyUploadsChartFill.fill(raw: [], days: 90, referenceDate: reference, calendar: cal)
        #expect(result.count == 90)

        let last = try #require(result.last)
        let first = try #require(result.first)
        #expect(cal.startOfDay(for: last.date) == cal.startOfDay(for: reference))
        let expectedFirst = try #require(cal.date(byAdding: .day, value: -89, to: cal.startOfDay(for: reference)))
        #expect(cal.startOfDay(for: first.date) == expectedFirst)
    }

    @Test func zeroOrNegativeDaysProducesEmptyResult() {
        let cal = calendar()
        #expect(DailyUploadsChartFill.fill(raw: [], days: 0, calendar: cal).count == 0)
        #expect(DailyUploadsChartFill.fill(raw: [], days: -3, calendar: cal).count == 0)
    }

    // MARK: - Day boundaries / time zone

    @Test func rowOutsideTheWindowIsIgnored() throws {
        let cal = calendar()
        let reference = try date(2026, 3, 15, calendar: cal)
        // 10 days before the reference day, outside a 7-day window.
        let raw = [DailyUploadCount(date: "2026-03-05", count: 9)]
        let result = DailyUploadsChartFill.fill(raw: raw, days: 7, referenceDate: reference, calendar: cal)
        #expect(result.reduce(0) { $0 + $1.count } == 0)
    }

    @Test func malformedDayStringIsIgnoredRatherThanCrashing() throws {
        let cal = calendar()
        let reference = try date(2026, 3, 15, calendar: cal)
        let raw = [DailyUploadCount(date: "not-a-date", count: 9), DailyUploadCount(date: "2026-03-15", count: 1)]
        let result = DailyUploadsChartFill.fill(raw: raw, days: 7, referenceDate: reference, calendar: cal)
        #expect(result.reduce(0) { $0 + $1.count } == 1)
    }

    @Test func consistentAcrossDifferentTimeZonesGivenMatchingCalendar() throws {
        // The raw "yyyy-MM-dd" string carries no time-zone tag of its own — it's already a
        // resolved local calendar day (from SQLite's `'localtime'` modifier). As long as the
        // `Calendar` passed to `fill` is consistent, the same day string must always land on the
        // same bucket regardless of which time zone that calendar uses.
        for timeZoneIdentifier in ["America/New_York", "UTC", "Pacific/Kiritimati", "Pacific/Niue"] {
            let cal = calendar(timeZoneIdentifier: timeZoneIdentifier)
            let reference = try date(2026, 3, 15, calendar: cal)
            let raw = [DailyUploadCount(date: "2026-03-15", count: 7)]
            let result = DailyUploadsChartFill.fill(raw: raw, days: 7, referenceDate: reference, calendar: cal)
            #expect(result.last?.count == 7,
                "time zone \(timeZoneIdentifier) should still bucket the reference day's row onto the last entry")
            #expect(result.reduce(0) { $0 + $1.count } == 7, "time zone \(timeZoneIdentifier)")
        }
    }

    @Test func referenceDateNearMidnightStaysOnItsOwnCalendarDay() throws {
        let cal = calendar()
        // 11:59 PM local time — still March 15th in this calendar/time zone.
        let reference = try date(2026, 3, 15, hour: 23, calendar: cal)
        let raw = [DailyUploadCount(date: "2026-03-15", count: 6)]
        let result = DailyUploadsChartFill.fill(raw: raw, days: 1, referenceDate: reference, calendar: cal)
        #expect(result.count == 1)
        #expect(result.first?.count == 6)
    }

    @Test func monthAndYearBoundariesAreHandled() throws {
        let cal = calendar()
        // Jan 3rd, 7-day window crosses back into the previous December/year.
        let reference = try date(2026, 1, 3, calendar: cal)
        let raw = [
            DailyUploadCount(date: "2025-12-30", count: 1),
            DailyUploadCount(date: "2026-01-03", count: 2)
        ]
        let result = DailyUploadsChartFill.fill(raw: raw, days: 7, referenceDate: reference, calendar: cal)
        #expect(result.count == 7)
        let priorYearDay = try date(2025, 12, 30, calendar: cal)
        #expect(result.first(where: { cal.isDate($0.date, inSameDayAs: priorYearDay) })?.count == 1)
        #expect(result.last?.count == 2)
    }
}
