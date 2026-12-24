// SPDX-License-Identifier: GPL-3.0-only
import XCTest

/// Pins the fix for the History table clipping its Error/Reason column at the app's smallest
/// supported window (700pt, per `MainWindowView`'s `.frame(minWidth: 700, minHeight: 550)`).
///
/// SwiftUI's `Table`/`TableColumn` don't expose their resolved column widths through any
/// runtime API (AppKit's accessibility tree collapses the NSTableView-backed columns into a
/// single opaque element), so this test parses the `.width(min:ideal:max:)` calls straight out
/// of `HistoryView+Toolbar.swift` instead of trying to measure a live view. That keeps the test
/// honest about what actually ships, while still catching the real regression: someone bumping a
/// column's `min` back up past what 700pt of window can hold.
final class HistoryColumnWidthTests: XCTestCase {
    private struct ColumnWidth {
        let id: String
        let min: Int
        let ideal: Int
        let max: Int?
    }

    private func parseColumnWidths() throws -> [ColumnWidth] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PaperlessSyncTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Sources/PaperlessSyncCore/Views/HistoryView+Toolbar.swift")
        let source = try String(contentsOf: url, encoding: .utf8)

        // Matches ".width(min: 140, ideal: 220)" and ".width(min: 90, ideal: 110, max: 160)",
        // immediately followed (allowing a doc comment in between) by ".customizationID("id")".
        let pattern =
            #"\.width\(min:\s*(\d+),\s*ideal:\s*(\d+)(?:,\s*max:\s*(\d+))?\)"# +
            #"\s*(?:\n\s*//[^\n]*)*\s*\.customizationID\("(\w+)"\)"#
        let regex = try NSRegularExpression(pattern: pattern)
        let nsSource = source as NSString
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: nsSource.length))

        return matches.map { match in
            func group(_ index: Int) -> String? {
                let range = match.range(at: index)
                guard range.location != NSNotFound else { return nil }
                return nsSource.substring(with: range)
            }
            return ColumnWidth(
                id: group(4) ?? "?",
                min: Int(group(1) ?? "") ?? 0,
                ideal: Int(group(2) ?? "") ?? 0,
                max: group(3).flatMap(Int.init)
            )
        }
    }

    /// The window's declared floor (`MainWindowView`: `.frame(minWidth: 700, ...)`).
    private let minWindowWidth = 700

    func testAllColumnsFitAtMinimumWindowWidth() throws {
        let columns = try parseColumnWidths()
        XCTAssertFalse(columns.isEmpty, "Regex failed to find any TableColumn .width(...) declarations")

        // Retries is hidden by default (`.defaultVisibility(.hidden)`) and reachable only via the
        // header's "Customize Columns..." menu, so it never competes for space at 700pt.
        let visible = columns.filter { $0.id != "retries" }
        let visibleIDs = Set(visible.map(\.id))
        XCTAssertEqual(
            visibleIDs, ["file", "status", "size", "updated", "errorReason"],
            "Unexpected column set — update this test if columns were added/removed/renamed"
        )

        let totalMin = visible.reduce(0) { $0 + $1.min }
        // Leave headroom for Table's own chrome (row-selection gutter, scrollbar, inter-column
        // dividers) — it isn't part of any TableColumn's declared width but still consumes some
        // of the 700pt.
        XCTAssertLessThanOrEqual(
            totalMin, minWindowWidth - 100,
            "Column minimums (\(totalMin)pt) leave less than 100pt of chrome headroom at the "
                + "\(minWindowWidth)pt minimum window width — Error/Reason (or another column) "
                + "will clip"
        )

        guard let errorReason = visible.first(where: { $0.id == "errorReason" }) else {
            XCTFail("Error/Reason column not found")
            return
        }
        XCTAssertGreaterThanOrEqual(
            errorReason.min, 100,
            "Error/Reason is the only place a user sees why a file was skipped or failed — it "
                + "needs a workable minimum width, not just whatever's left over"
        )
    }

    /// SwiftUI's `Table` renders columns at their **ideal** width whenever the window is wide
    /// enough to hold it — it does not shrink toward each column's `min` just because the window
    /// is narrower than the sum of ideals; it just lets the table's content outgrow the viewport
    /// and scroll horizontally. `testAllColumnsFitAtMinimumWindowWidth` above only checked the
    /// mins, which let a real regression through: at exactly the app's 700pt minimum window, a
    /// live `NSHostingView`-hosted `HistoryView` measured its `NSTableView` content at 748pt wide
    /// (680pt of ideal-summed columns + 4×17pt of AppKit's default intercolumn spacing between
    /// the 5 visible columns), 48pt past the 700pt viewport — Error/Reason needed a horizontal
    /// scroll to read in full, exactly the bug this file exists to prevent. See
    /// `HistoryTableLiveLayoutTests` for the live-hosted proof; this is the cheap, always-on
    /// guard against reintroducing it.
    func testAllColumnsIdealWidthsFitAtMinimumWindowWidth() throws {
        let columns = try parseColumnWidths()
        let visible = columns.filter { $0.id != "retries" }
        let totalIdeal = visible.reduce(0) { $0 + $1.ideal }
        // Empirically measured overhead at 700pt (see HistoryTableLiveLayoutTests): 4 gaps ×
        // 17pt AppKit intercolumn spacing for 5 visible columns, plus ~32pt of other Table chrome
        // (selection gutter, scrollbar). Require some slack beyond the bare measured total so
        // minor AppKit metric differences across OS versions don't flip this test.
        let measuredChromeOverhead = 4 * 17 + 32
        XCTAssertLessThanOrEqual(
            totalIdeal + measuredChromeOverhead, minWindowWidth,
            "Column ideal widths (\(totalIdeal)pt) plus Table's measured chrome overhead "
                + "(\(measuredChromeOverhead)pt) exceed the \(minWindowWidth)pt minimum window "
                + "width — Table renders at ideal width and won't shrink to fit, so Error/Reason "
                + "will need a horizontal scroll to read in full"
        )
    }

    /// File and Error/Reason must be the columns that grow when the window grows: they're the
    /// only two worth reading in full (a filename, and *why* something failed). Status/Size/
    /// Updated get a `max` so they don't eat width those two could use instead.
    func testFileAndErrorReasonAbsorbExtraWidth() throws {
        let columns = try parseColumnWidths()
        let byID = Dictionary(uniqueKeysWithValues: columns.map { ($0.id, $0) })

        XCTAssertNil(byID["file"]?.max, "File should have no max width so it can grow with the window")
        XCTAssertNil(byID["errorReason"]?.max, "Error/Reason should have no max width so it can grow with the window")

        for id in ["status", "size", "updated"] {
            XCTAssertNotNil(byID[id]?.max, "\(id) should cap its width so extra space goes to File/Error-Reason instead")
        }
    }
}
