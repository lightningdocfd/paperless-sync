// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import XCTest

@testable import PaperlessSyncCore

/// Pins the fix for the Settings detail pane staying pinned to a narrow, content-driven column
/// no matter how wide the main window grew.
///
/// **Root cause, measured directly:** hosting a real `Form`/`.formStyle(.grouped)` page
/// (`ConnectionSettingsView`, before this fix) offscreen in an `NSHostingView`/`NSWindow` and
/// walking the resulting AppKit view tree shows every row's content view (`_NSGraphicsView`,
/// the box AppKit draws each grouped row inside) capped at a fixed ~704pt width regardless of
/// how wide the surrounding `.frame(maxWidth: 900)`/`.frame(maxWidth: .infinity)` container was —
/// 900pt, 1200pt, and 2000pt outer caps all produced the identical 704pt row width. A `ScrollView`
/// + `VStack` with the same `.frame(maxWidth: 900)` cap does not have this problem: measured with
/// the same harness, a `TextField` inside it reached the full 900pt. That is the fix implemented
/// here — `SettingsPage`/`SettingsCard` (`Sources/PaperlessSyncCore/Views/Components/SettingsCard.swift`)
/// replace the grouped `Form` on every Settings detail page with a `ScrollView` + `VStack` of
/// hand-styled cards (header `Label`, rounded background, `Divider` between rows, footer
/// caption) that reproduces the grouped look without the width cap.
///
/// This test hosts the *real* `SettingsView` (not a synthetic reproduction) at both the 700pt
/// window minimum and a 1400pt wide window, then measures the actual on-screen width of the
/// widest `TextField` AppKit draws inside the detail pane at each size. Before the fix this
/// method reported ~660pt at both sizes (an `AppKitTextField` inside a capped `_NSGraphicsView`
/// row, itself capped by the ~704pt/~482pt cap seen above minus its row padding) — i.e. the
/// content barely moved between a 700pt and a 1400pt window. After the fix it reports 454pt at
/// 700pt (filling what a 700pt window leaves after the sidebar and card padding) and 832pt at
/// 1400pt (most of the 900pt readable cap) — it actually grows with the window, and still fills
/// the narrow 700pt minimum rather than floating in dead space.
@MainActor
final class SettingsDetailWidthTests: XCTestCase {

    // MARK: - Harness

    private func host<V: View>(_ view: V, width: CGFloat) -> (window: NSWindow, hosting: NSHostingView<V>) {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 1000),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: width, height: 1000)
        hosting.autoresizingMask = [.width, .height]

        settle(window: window, hosting: hosting)
        return (window, hosting)
    }

    private func settle<V: View>(window: NSWindow, hosting: NSHostingView<V>) {
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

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

    /// The widest `NSTextField` (the concrete view SwiftUI hosts a `TextField`'s text-editing
    /// surface in on macOS) anywhere in the tree — a stable, content-bearing, public-API marker,
    /// unlike an outer container `NSView`/`NSVisualEffectView` whose frame reflects an ancestor
    /// `.frame(maxWidth: .infinity)` rather than the actual capped-and-padded row content the
    /// user reads text in. See `AppKitControlLookup.swift` for why this searches by AppKit
    /// control type rather than by private bridge class name.
    private func widestTextFieldWidth(windowWidth: CGFloat) -> CGFloat {
        let controller = IsolatedRuntime.makeController()
        let view = SettingsView(dependencies: makeSettingsDependencies(controller: controller))
        let (window, hosting) = host(view, width: windowWidth)
        defer { window.close() }
        return widestFrame(hosting, where: { $0 is NSTextField })
    }

    // MARK: - Pixel measurements (the real regression guard)

    /// The old, broken behavior measured a `TextField` at ~660pt regardless of window width; this
    /// is a floor well above that so the test only passes once content actually reaches close to
    /// the readable ~900pt cap in a wide window.
    private let oldBrokenWidth: CGFloat = 660

    func testDetailPaneTextFieldGrowsPastOldCapInWideWindow() {
        let widest = widestTextFieldWidth(windowWidth: 1400)
        XCTAssertGreaterThan(
            widest, oldBrokenWidth + 100,
            "A 1400pt window should let Settings content grow well past the old ~\(oldBrokenWidth)pt "
                + "grouped-Form cap toward the readable ~900pt maximum, but measured \(widest)pt"
        )
    }

    func testDetailPaneTextFieldFillsNarrowMinimumWindow() {
        let widest = widestTextFieldWidth(windowWidth: 700)
        XCTAssertGreaterThan(
            widest, 350,
            "At the 700pt minimum window, Settings content should still fill most of the available "
                + "detail pane width rather than floating in dead space, but measured \(widest)pt"
        )
    }

    func testDetailPaneTextFieldWidensAsWindowGrows() {
        let narrow = widestTextFieldWidth(windowWidth: 700)
        let wide = widestTextFieldWidth(windowWidth: 1400)
        XCTAssertGreaterThan(
            wide, narrow + 200,
            "Settings content must actually grow with the window (narrow=\(narrow)pt, wide=\(wide)pt) "
                + "rather than sitting at a fixed content-driven width"
        )
    }

    // MARK: - Source-level checks

    private func sourceText(_ relativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PaperlessSyncTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testSettingsViewUsesProminentDetailSplitStyle() throws {
        let source = try sourceText("Sources/PaperlessSyncCore/Views/SettingsView.swift")
        XCTAssertTrue(
            source.contains(".navigationSplitViewStyle(.prominentDetail)"),
            "SettingsView must give the detail column priority for extra space — .balanced sizes "
                + "it from the content's own ideal width instead, which is what pinned it narrow"
        )
    }

    /// Every detail page must use the `SettingsPage`/`SettingsCard` container instead of a
    /// grouped `Form`, which is what actually lets content grow past the ~704pt AppKit cap
    /// documented above and proven by the pixel measurements in this file.
    func testEveryDetailPageUsesGrowableSettingsPage() throws {
        let pages = [
            "Sources/PaperlessSyncCore/Views/ConnectionSettingsView.swift",
            "Sources/PaperlessSyncCore/Views/SyncRulesView.swift",
            "Sources/PaperlessSyncCore/Views/NotificationSettingsView.swift",
            "Sources/PaperlessSyncCore/Views/CorrespondentSettingsView.swift",
            "Sources/PaperlessSyncCore/Views/PowerSettingsView.swift",
            "Sources/PaperlessSyncCore/Views/AdvancedSettingsView.swift",
            "Sources/PaperlessSyncCore/Views/AboutSettingsView.swift"
        ]
        for page in pages {
            let source = try sourceText(page)
            XCTAssertTrue(
                source.contains("SettingsPage {"),
                "\(page) must wrap its top-level content in SettingsPage so it can grow with the window"
            )
            XCTAssertFalse(
                source.contains("Form {"),
                "\(page) must not reintroduce a grouped Form, which caps its own content width to "
                    + "~704pt on macOS regardless of any outer frame — see this file's type doc comment. "
                    + "(Checking for the literal `Form {` rather than `.formStyle(.grouped)` because some "
                    + "pages still carry historical doc comments explaining why a field uses "
                    + ".labelsHidden(), which mention that modifier without using it.)"
            )
        }
    }
}
