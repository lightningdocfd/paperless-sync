// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import XCTest

@testable import PaperlessSyncCore

/// Pins the grow-then-shrink bug on the Stats tab. Each card grid measured its *own* width to pick
/// a column count, while every column also declared a `.flexible(minimum:)` floor. Widening the
/// window raised the count (7 health columns × 200pt), which then held the grid at ≥1472pt, so the
/// measured width could never fall and the count never came back down: after shrinking to 700pt
/// the content stayed ~1500pt wide, centred and clipped on both edges. The root `.frame(minHeight:
/// 650)` also exceeded the window's minimum content height, clipping the top.
@MainActor
final class StatsShrinkLayoutTests: XCTestCase {
    private func settle(_ window: NSWindow, _ hosting: NSView, seconds: TimeInterval = 0.3) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            hosting.layoutSubtreeIfNeeded()
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private func widestDescendant(of view: NSView) -> CGFloat {
        view.subviews.reduce(0) { max($0, $1.frame.width, widestDescendant(of: $1)) }
    }

    private func resize(_ window: NSWindow, _ hosting: NSView, to size: NSSize) {
        window.setContentSize(size)
        hosting.frame = NSRect(origin: .zero, size: size)
        settle(window, hosting)
    }

    func testStatsContentShrinksBackAfterWindowWasWidened() {
        let controller = IsolatedRuntime.makeController()
        let hosting = NSHostingView(rootView: StatsView(controller: controller))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 530),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.autoresizingMask = [.width, .height]
        defer { window.close() }

        settle(window, hosting, seconds: 1.0)  // let loadData() populate the grids
        let initialWidest = widestDescendant(of: hosting)

        resize(window, hosting, to: NSSize(width: 1900, height: 1000))
        XCTAssertGreaterThan(widestDescendant(of: hosting), 1700, "precondition: content grew with the window")

        resize(window, hosting, to: NSSize(width: 700, height: 530))
        let shrunkWidest = widestDescendant(of: hosting)
        XCTAssertLessThanOrEqual(
            shrunkWidest, max(initialWidest, 700) + 1,
            "Stats content stayed \(shrunkWidest)pt wide after shrinking back to a 700pt window")
        for sub in hosting.subviews {
            XCTAssertGreaterThanOrEqual(sub.frame.minY, -1, "Stats content is clipped: \(sub.frame) extends outside a 700x530 window")
            XCTAssertLessThanOrEqual(sub.frame.height, 531, "Stats content is clipped: \(sub.frame) is taller than a 700x530 window")
        }
    }
}
