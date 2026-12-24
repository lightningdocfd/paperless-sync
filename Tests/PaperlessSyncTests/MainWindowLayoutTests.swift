// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import XCTest

@testable import PaperlessSyncCore

/// Pins the fix in commit 2ce5a1c: `SettingsView`, `HistoryView`, and `StatsView` used to pin their
/// root view to a fixed `.frame(width:height:)` (680x520, 550x450, 600x650 respectively), so
/// enlarging the main `NSWindow` just added empty margin instead of growing the content. These
/// tests host each view in an offscreen `NSWindow`/`NSHostingView` and assert that the content
/// actually stretches to fill a large window, and that `WindowCoordinator` configures the window
/// with the expected minimum size and autosave name.
///
/// Screen recording permission is unavailable in this environment, so screenshots cannot be taken.
/// Layout is instead verified programmatically.
///
/// **How the assertion was chosen (see task step 2):** `NSHostingView.fittingSize` and
/// `.intrinsicContentSize` turned out NOT to distinguish pre-fix from post-fix code here, because
/// they report SwiftUI's *ideal* size for a `.frame(minWidth:minHeight:)` modifier, which is the
/// `minWidth`/`minHeight` value itself — and that value was deliberately kept equal to the old
/// fixed size when 2ce5a1c replaced `.frame(width:680,height:520)` with
/// `.frame(minWidth:680,minHeight:520)`. So `fittingSize` reports `(680, 520)` both before AND
/// after the fix; asserting against it produces a false failure on the current (fixed) code — this
/// was confirmed by running the test against the real views before landing on a different signal.
///
/// What genuinely differs is the hosting view's own **realized frame** after being placed inside a
/// window's content view with an autoresizing mask and given a real layout pass. Reproduced side by
/// side in a throwaway script (not committed): a view built exactly like the pre-fix pattern
/// (`ScrollView { ... }.frame(width:680,height:520)`) keeps `hosting.frame == (0,0,680,520)` even
/// after being dropped into a 1400x1000 window — the fixed frame overrides the resizing mask. A
/// view built like the post-fix pattern (`.frame(minWidth:680,minHeight:520)` +
/// `.frame(maxWidth:.infinity,maxHeight:.infinity)`) grows to `hosting.frame == (0,0,1400,1000)` in
/// the same harness. That is exactly what `assertHostingViewFillsWindow` below checks against the
/// real `SettingsView`/`HistoryView`/`StatsView`/`MainWindowView`: it fails against the pre-fix
/// pattern and passes against the current code.
@MainActor
final class MainWindowLayoutTests: XCTestCase {

    // MARK: - Harness

    /// Hosts `view` in an offscreen 1400x1000 `NSWindow`, forces layout, and hands back the
    /// `NSHostingView` and its content view for inspection. The window is retained by the caller
    /// via the returned tuple so it isn't torn down mid-assertion.
    private func host<V: View>(_ view: V) -> (window: NSWindow, hosting: NSHostingView<V>) {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1400, height: 1000),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 1400, height: 1000)
        hosting.autoresizingMask = [.width, .height]

        settle(window: window, hosting: hosting)
        return (window, hosting)
    }

    /// Forces SwiftUI to actually run layout. A single `layoutSubtreeIfNeeded()` is not always
    /// enough for `NSHostingView` to have processed the latest SwiftUI update, so this also spins
    /// the run loop briefly, matching the approach the task calls for.
    private func settle<V: View>(window: NSWindow, hosting: NSHostingView<V>) {
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// Recursively collects every descendant `NSView` frame.
    private func allDescendantFrames(of view: NSView) -> [NSRect] {
        var result: [NSRect] = []
        for sub in view.subviews {
            result.append(sub.frame)
            result.append(contentsOf: allDescendantFrames(of: sub))
        }
        return result
    }

    /// True if some descendant grew to at least `minWidth`x`minHeight` — proof that content
    /// stretched to fill the window rather than being stranded at a small fixed size with empty
    /// margin around it.
    private func hasDescendantFilling(_ view: NSView, minWidth: CGFloat, minHeight: CGFloat) -> Bool {
        allDescendantFrames(of: view).contains { $0.width >= minWidth && $0.height >= minHeight }
    }

    // MARK: - Dependency builders

    private func makeSettingsDependencies(controller: AppController) -> SettingsDependencies {
        SettingsDependencies(
            connectionSettings: controller.connectionSettings,
            syncSettings: controller.syncSettings,
            notificationSettings: controller.notificationSettings,
            powerSettings: controller.powerSettings,
            generalSettings: controller.generalSettings,
            power: controller.powerMonitor,
            fileMonitor: controller.monitor,
            db: controller.db,
            controller: controller
        )
    }

    // MARK: - SettingsView

    func testSettingsViewFillsAResizedWindow() {
        let controller = IsolatedRuntime.makeController()
        let (window, hosting) = host(SettingsView(dependencies: makeSettingsDependencies(controller: controller)))
        defer { window.close() }

        assertHostingViewFillsWindow(hosting, viewName: "SettingsView")
        XCTAssertTrue(
            hasDescendantFilling(hosting, minWidth: 1300, minHeight: 900),
            "SettingsView should have a descendant (e.g. the detail column) that stretched to fill the 1400x1000 window"
        )
    }

    // MARK: - HistoryView

    func testHistoryViewFillsAResizedWindow() {
        let controller = IsolatedRuntime.makeController()
        let (window, hosting) = host(HistoryView(controller: controller))
        defer { window.close() }

        assertHostingViewFillsWindow(hosting, viewName: "HistoryView")
        XCTAssertTrue(
            hasDescendantFilling(hosting, minWidth: 1300, minHeight: 900),
            "HistoryView should have a descendant (e.g. the list) that stretched to fill the 1400x1000 window"
        )
    }

    // MARK: - StatsView

    func testStatsViewFillsAResizedWindow() {
        let controller = IsolatedRuntime.makeController()
        let (window, hosting) = host(StatsView(controller: controller))
        defer { window.close() }

        assertHostingViewFillsWindow(hosting, viewName: "StatsView")
        XCTAssertTrue(
            hasDescendantFilling(hosting, minWidth: 1300, minHeight: 900),
            "StatsView should have a descendant (e.g. the scroll view) that stretched to fill the 1400x1000 window"
        )
    }

    // MARK: - MainWindowView

    func testMainWindowViewFillsAResizedWindow() {
        let controller = IsolatedRuntime.makeController()
        let (window, hosting) = host(MainWindowView(controller: controller))
        defer { window.close() }

        assertHostingViewFillsWindow(hosting, viewName: "MainWindowView")
        XCTAssertTrue(
            hasDescendantFilling(hosting, minWidth: 1300, minHeight: 900),
            "MainWindowView should have a descendant (e.g. the TabView content) that stretched to fill the 1400x1000 window"
        )
    }

    /// Shrinking the window below the declared minimum (700x550) must not shrink the hosting
    /// view's own fitting size below that minimum — `minWidth`/`minHeight` on the root view is
    /// what SwiftUI reports back through `fittingSize` regardless of how small the container is.
    func testMainWindowViewFittingSizeRespectsDeclaredMinimumWhenWindowIsShrunk() {
        let controller = IsolatedRuntime.makeController()
        let hosting = NSHostingView(rootView: MainWindowView(controller: controller))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        defer { window.close() }

        settle(window: window, hosting: hosting)

        let fitting = hosting.fittingSize
        XCTAssertGreaterThanOrEqual(
            fitting.width, 700,
            "MainWindowView declares a 700 minWidth; a smaller window must not shrink the fitting size below it"
        )
        XCTAssertGreaterThanOrEqual(
            fitting.height, 550,
            "MainWindowView declares a 550 minHeight; a smaller window must not shrink the fitting size below it"
        )
    }

    /// Common assertion for all four hosted views: after being dropped into a 1400x1000 window's
    /// content view with an autoresizing mask and laid out, the hosting view's own realized `frame`
    /// must have grown to (near) the full window size rather than snapping back to a small
    /// hard-coded size with empty margin around it. See the type-level doc comment for why this
    /// signal was chosen over `fittingSize`/`intrinsicContentSize`.
    private func assertHostingViewFillsWindow<V: View>(
        _ hosting: NSHostingView<V>, viewName: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertGreaterThanOrEqual(
            hosting.frame.width, 1300,
            "\(viewName)'s hosting view frame did not stretch to fill the 1400-wide window (got \(hosting.frame))",
            file: file, line: line
        )
        XCTAssertGreaterThanOrEqual(
            hosting.frame.height, 900,
            "\(viewName)'s hosting view frame did not stretch to fill the 1000-tall window (got \(hosting.frame))",
            file: file, line: line
        )
    }

    // MARK: - WindowCoordinator

    func testOpenMainWindowConfiguresMinSizeAndAutosaveName() {
        let controller = IsolatedRuntime.makeController()
        let coordinator = WindowCoordinator()

        coordinator.openMainWindow(controller: controller)
        defer { coordinator.closeMainWindow() }

        guard let window = NSApp.windows.first(where: { $0.frameAutosaveName == "PaperlessSyncMainWindow" }) else {
            XCTFail("Expected WindowCoordinator to have created a window with the PaperlessSyncMainWindow autosave name")
            return
        }

        // `WindowCoordinator` sets `contentMinSize` to 700x550, and AppKit derives the frame
        // `minSize` from it by adding the title bar (52pt with the macOS 26 tab strip, so 700x602).
        // Width is unaffected by the title bar and must match exactly; height only needs to be at
        // least 550. `testContentAreaHoldsTheSwiftUIMinimumAtTheSmallestWindowSize` checks the
        // content area itself.
        XCTAssertEqual(window.minSize.width, 700)
        XCTAssertGreaterThanOrEqual(window.minSize.height, 550)
        XCTAssertEqual(window.frameAutosaveName, "PaperlessSyncMainWindow")
    }

    /// At the smallest size AppKit allows, the content area must still hold MainWindowView's
    /// declared minimum. `minSize` used to be set as a frame size, which on macOS 26 (52pt title
    /// bar with the tab strip) left 518pt of content for a 550pt root, so the top of each tab was
    /// clipped under the tab bar after the window was shrunk.
    func testContentAreaHoldsTheSwiftUIMinimumAtTheSmallestWindowSize() {
        let controller = IsolatedRuntime.makeController()
        let coordinator = WindowCoordinator()

        coordinator.openMainWindow(controller: controller)
        defer { coordinator.closeMainWindow() }

        guard let window = NSApp.windows.first(where: { $0.frameAutosaveName == "PaperlessSyncMainWindow" }),
              let content = window.contentView else {
            XCTFail("Expected WindowCoordinator to have created the main window")
            return
        }

        window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: 1, height: 1)), display: true)
        window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true)
        content.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertGreaterThanOrEqual(
            content.frame.height, content.fittingSize.height,
            "At minSize \(window.minSize) the content area is \(content.frame.size) but the SwiftUI root needs \(content.fittingSize)")
        XCTAssertGreaterThanOrEqual(content.frame.width, content.fittingSize.width)
    }
}
