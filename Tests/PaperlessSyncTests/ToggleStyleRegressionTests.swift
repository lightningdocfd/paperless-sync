// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import XCTest

@testable import PaperlessSyncCore

/// Pins a regression from 225b42b (replacing the grouped `Form` on the Settings detail pages
/// with `SettingsPage`/`SettingsCard`, a `ScrollView` + `VStack`).
///
/// A bare `Toggle` (no explicit `.toggleStyle`) renders as a checkbox on macOS by default, but
/// `Form`/`.formStyle(.grouped)` overrides that default to `.switch` for every `Toggle` inside
/// it — confirmed directly below by hosting the same `Toggle` in each container and inspecting
/// the AppKit view SwiftUI bridges it to (`AppKitSwitch`/`PlatformSwitch` vs `Checkbox`).
/// `SettingsCard`'s `ScrollView` + `VStack` container does not opt back into `.switch`, so every
/// plain `Toggle` across all six Settings detail pages ("Enable Notifications", "Start at
/// Login", "Show Menu Bar Badge", "Skip Duplicates (Check SHA256)", "Extract Folder Tags",
/// "Pause when Low Power Mode is enabled", the TLS toggles, etc.) silently reverted from a
/// switch to a checkbox — a real visual regression the commit's own description ("reproduces
/// the grouped-Form look... by hand") did not intend.
@MainActor
final class ToggleStyleRegressionTests: XCTestCase {

    private func host<V: View>(_ view: V) -> NSWindow {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        return window
    }

    /// Whether a `Toggle`'s AppKit bridge view is a switch (`NSSwitch`) rather than a checkbox
    /// (any other bridge, typically an `NSButton` configured as a checkbox). Searched by control
    /// *type* — `NSSwitch` is a public, stable AppKit class — rather than by the private,
    /// OS-version-dependent bridge class name SwiftUI happens to use. See
    /// `AppKitControlLookup.swift`.
    private func rendersAsSwitch(_ view: NSView) -> Bool {
        firstFrame(view, where: isSwitchControl) != nil
    }

    func testBareToggleInsideRealFormRendersAsSwitch() throws {
        struct FormToggle: View {
            @State var flag = true
            var body: some View {
                Form {
                    Section { Toggle("X", isOn: $flag) }
                }.formStyle(.grouped)
            }
        }
        let window = host(FormToggle())
        defer { window.close() }
        XCTAssertTrue(
            rendersAsSwitch(try XCTUnwrap(window.contentView)),
            "A bare Toggle inside a real grouped Form must render as a switch — this establishes "
                + "the baseline appearance SettingsCard must reproduce"
        )
    }

    func testBareToggleInsideSettingsCardRendersAsSwitch() throws {
        struct CardToggle: View {
            @State var flag = true
            var body: some View {
                SettingsPage {
                    SettingsCard { Toggle("X", isOn: $flag) }
                }
            }
        }
        let window = host(CardToggle())
        defer { window.close() }
        XCTAssertTrue(
            rendersAsSwitch(try XCTUnwrap(window.contentView)),
            "A bare Toggle inside SettingsPage/SettingsCard must render as a switch, matching the "
                + "grouped-Form look every Settings page used to have — not silently fall back to "
                + "macOS's default checkbox style now that Form is gone"
        )
    }

    /// An explicit `.toggleStyle(.button)` override (used by the header-disclosure toggles in
    /// ConnectionSettingsView) must still win over the environment default `SettingsPage` sets.
    ///
    /// Pins the visual-inspection regression: a bare `Toggle` rendered inside a real grouped
    /// `Form` at roughly 34x15pt, but the same `.switch`-style `Toggle` hosted in `SettingsPage`/
    /// `SettingsCard` (post-`SettingsCardRowLayout`) rendered at its full, un-shrunk ~54x24pt
    /// size — every switch across all six Settings detail pages visibly grew. `SettingsPage` now
    /// applies `SettingsSwitchToggleStyle` (`Components/SettingsCard.swift`), which wraps
    /// `.toggleStyle(.switch)` with `.controlSize(.mini)` scoped inside the style's own
    /// `makeBody`, reproducing the Form measurement.
    func testSwitchControlSizeMatchesFormMeasurement() throws {
        struct FormToggle: View {
            @State var flag = true
            var body: some View {
                Form {
                    Section { Toggle("X", isOn: $flag) }
                }.formStyle(.grouped)
            }
        }
        struct CardToggle: View {
            @State var flag = true
            var body: some View {
                SettingsPage {
                    SettingsCard { Toggle("X", isOn: $flag) }
                }
            }
        }

        let formWindow = host(FormToggle())
        defer { formWindow.close() }
        let cardWindow = host(CardToggle())
        defer { cardWindow.close() }

        let formSwitchFrame = try XCTUnwrap(
            firstFrame(try XCTUnwrap(formWindow.contentView), where: isSwitchControl),
            "Could not locate the switch inside the real grouped Form baseline"
        )
        let cardSwitchFrame = try XCTUnwrap(
            firstFrame(try XCTUnwrap(cardWindow.contentView), where: isSwitchControl),
            "Could not locate the switch inside SettingsPage/SettingsCard"
        )

        XCTAssertEqual(
            cardSwitchFrame.width, formSwitchFrame.width, accuracy: 4,
            "SettingsCard's switch width (\(cardSwitchFrame.width)pt) must match the grouped "
                + "Form's switch width (\(formSwitchFrame.width)pt), not render at the larger "
                + "un-shrunk default size"
        )
        XCTAssertEqual(
            cardSwitchFrame.height, formSwitchFrame.height, accuracy: 4,
            "SettingsCard's switch height (\(cardSwitchFrame.height)pt) must match the grouped "
                + "Form's switch height (\(formSwitchFrame.height)pt), not render at the larger "
                + "un-shrunk default size"
        )
    }

    func testExplicitButtonToggleStyleStillOverridesEnvironmentDefault() throws {
        struct ButtonToggle: View {
            @State var flag = true
            var body: some View {
                SettingsPage {
                    SettingsCard {
                        Toggle("X", isOn: $flag)
                            .toggleStyle(.button)
                    }
                }
            }
        }
        let window = host(ButtonToggle())
        defer { window.close() }
        XCTAssertFalse(
            rendersAsSwitch(try XCTUnwrap(window.contentView)),
            "An explicit .toggleStyle(.button) on a Toggle must still override SettingsPage's "
                + "environment-level .switch default"
        )
    }
}
