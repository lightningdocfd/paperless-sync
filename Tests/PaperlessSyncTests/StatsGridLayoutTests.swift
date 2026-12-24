// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

/// Pins the fix for Stats cards staying small and left-aligned in a wide window.
/// `LazyVGrid(.adaptive(minimum:))` computes its column count purely from the available width,
/// so with e.g. 4 summary cards in a 1400pt-wide window it produced 7 columns, filled only the
/// first 4, and left the rest of the row blank — the cards themselves were `.frame(maxWidth:
/// .infinity)` the whole time, but their *column* was only a fraction of the row.
/// `StatsGridLayout.columnCount` caps the column count at the item count so a grid full of cards
/// spans the entire row.
struct StatsGridLayoutTests {
    @Test func capsAtItemCountWhenWindowIsWide() {
        // 4 summary cards, 160pt minimum, a 1400pt-wide window: naive .adaptive math would pick
        // 7 columns (floor((1400+12)/(160+12)) == 8, clamped down by real margins, but well past
        // 4 regardless) — capping at itemCount keeps it at 4 so every card stretches to fill.
        #expect(StatsGridLayout.columnCount(itemCount: 4, minimum: 160, availableWidth: 1400) == 4)
    }

    @Test func reflowsToFewerColumnsOnNarrowWindow() {
        // At the app's 700pt minimum window width (minus padding/margins, modeled here as the
        // available width), 4 cards at 160pt minimum don't all fit on one row — the grid should
        // still reflow to fewer columns rather than clipping.
        let count = StatsGridLayout.columnCount(itemCount: 4, minimum: 160, availableWidth: 620)
        #expect(count < 4)
        #expect(count >= 1)
    }

    @Test func healthGridReflowsAtAppMinimumWidth() {
        // 7 health cards, 200pt minimum, at roughly the app's 700pt minimum window (minus
        // padding): only 3 columns fit (3*200 + 2*12 spacing = 624 <= 660 < 4*200 + 3*12 = 836).
        let count = StatsGridLayout.columnCount(itemCount: 7, minimum: 200, availableWidth: 660)
        #expect(count == 3)
    }

    @Test func neverExceedsItemCountRegardlessOfWidth() {
        #expect(StatsGridLayout.columnCount(itemCount: 4, minimum: 160, availableWidth: 10_000) == 4)
        #expect(StatsGridLayout.columnCount(itemCount: 7, minimum: 200, availableWidth: 10_000) == 7)
    }

    @Test func zeroOrNegativeWidthFallsBackToOneColumn() {
        #expect(StatsGridLayout.columnCount(itemCount: 4, minimum: 160, availableWidth: 0) == 1)
        #expect(StatsGridLayout.columnCount(itemCount: 4, minimum: 160, availableWidth: -50) == 1)
    }

    @Test func zeroItemCountFallsBackToOneColumn() {
        #expect(StatsGridLayout.columnCount(itemCount: 0, minimum: 160, availableWidth: 1400) == 1)
    }

    @Test func alwaysAtLeastOneColumnEvenWhenNarrowerThanMinimum() {
        // A window narrower than even one card's minimum should still produce exactly one
        // (overflowing) column rather than zero.
        #expect(StatsGridLayout.columnCount(itemCount: 4, minimum: 160, availableWidth: 50) == 1)
    }
}
