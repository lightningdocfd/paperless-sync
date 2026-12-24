// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import XCTest

@testable import PaperlessSyncCore

/// Live proof for the bug `HistoryColumnWidthTests.testAllColumnsIdealWidthsFitAtMinimumWindowWidth`
/// guards against: source-level parsing of `.width(min:ideal:max:)` declarations can only check
/// what the code *says*, not what AppKit actually *does* with it. Commit 7ef0b9b retuned History's
/// column widths so every column's `min` summed comfortably under the app's 700pt minimum window
/// width, and `HistoryColumnWidthTests` (which only checked mins) passed — but SwiftUI's `Table`
/// renders columns at their **ideal** width whenever it can, not their min, and does not shrink
/// toward min just because the window is narrower than the ideal sum; it lets the table's content
/// outgrow the viewport and scroll horizontally instead. At the documented 700pt minimum, a real
/// hosted `HistoryView` measured its `NSTableView` content at 748pt (680pt of ideal-summed visible
/// columns + 4×17pt of AppKit's default intercolumn spacing) — 48pt past the viewport, so
/// Error/Reason (the rightmost column, and the only place a user sees *why* something failed)
/// needed a horizontal scroll to read in full. This test hosts the actual production `HistoryView`
/// offscreen at exactly 700pt and asserts the rightmost visible column's content stays within the
/// visible scroll area, so a future ideal-width bump gets caught by AppKit's real layout instead of
/// only by a min-width source check.
@MainActor
final class HistoryTableLiveLayoutTests: XCTestCase {
    private func host<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> (window: NSWindow, hosting: NSHostingView<V>) {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: width, height: height)
        hosting.autoresizingMask = [.width, .height]
        settle(window: window, hosting: hosting)
        return (window, hosting)
    }

    /// Forces SwiftUI/AppKit to actually run layout, same approach as `MainWindowLayoutTests`.
    private func settle<V: View>(window: NSWindow, hosting: NSHostingView<V>) {
        for _ in 0..<3 {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            window.layoutIfNeeded()
        }
    }

    private func findTableView(_ view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for sub in view.subviews {
            if let found = findTableView(sub) { return found }
        }
        return nil
    }

    /// At the app's documented 700pt minimum window width (`MainWindowView`'s
    /// `.frame(minWidth: 700, ...)`), the rightmost visible column's content must end within the
    /// visible scroll area — no horizontal scrolling required to read Error/Reason in full.
    func testErrorReasonColumnFullyVisibleAtMinimumWindowWidth() throws {
        try IsolatedRuntime.skipIfNoWindowServer()
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }

        let (window, hosting) = host(HistoryView(controller: controller), width: 700, height: 600)
        defer { window.close() }

        guard let table = findTableView(hosting) else {
            throw XCTSkip("Could not locate NSTableView in hosted HistoryView")
        }

        let visibleWidth = table.enclosingScrollView?.documentVisibleRect.width
            ?? table.enclosingScrollView?.frame.width ?? 700

        var contentEnd: CGFloat = 0
        for column in table.tableColumns where !column.isHidden {
            contentEnd += column.width + table.intercellSpacing.width
        }
        if !table.tableColumns.filter({ !$0.isHidden }).isEmpty {
            contentEnd -= table.intercellSpacing.width // no trailing gap after the last column
        }

        XCTAssertLessThanOrEqual(
            contentEnd, visibleWidth,
            "History table's visible columns extend to \(contentEnd)pt but only \(visibleWidth)pt "
                + "is visible without horizontal scrolling at the 700pt minimum window width — "
                + "Error/Reason will be clipped"
        )
    }
}
