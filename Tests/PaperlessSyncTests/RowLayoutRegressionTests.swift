// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import XCTest

@testable import PaperlessSyncCore

/// Pins a second regression from 225b42b (replacing the grouped `Form` on the Settings detail
/// pages with `SettingsPage`/`SettingsCard`, a `ScrollView` + `VStack`), found by visual
/// inspection of the rebuilt app after `ToggleStyleRegressionTests` fixed the checkbox-vs-switch
/// part of the same root cause.
///
/// Inside a real grouped `Form`, a bare `Toggle`/`Picker`/`Stepper` (and a `TextField`/
/// `SecureField` given a title) is spread across the full row: the label sits at the row's
/// leading edge and the control sits at the trailing edge. That spread is `Form` row layout, not
/// anything the controls do on their own — hosted the same controls directly in `SettingsCard`'s
/// `ScrollView`/`VStack` (see the measurements below) and every one of them collapsed back to
/// SwiftUI's bare default: control packed immediately next to its own label at the row's leading
/// edge, and for `TextField`/`SecureField` the title silently became in-field placeholder text
/// with no separate visible label at all. `SettingsRow` (`Sources/PaperlessSyncCore/Views/Components/
/// SettingsCard.swift`) restores the Form spread by hand, and every affected call site on
/// ConnectionSettingsView, NotificationSettingsView, PowerSettingsView, and
/// AdvancedSettingsView now goes through it.
@MainActor
final class RowLayoutRegressionTests: XCTestCase {

    private let rowWidth: CGFloat = 700

    private func host<V: View>(_ view: V) -> NSWindow {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: rowWidth, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = NSRect(x: 0, y: 0, width: rowWidth, height: 400)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        return window
    }

    /// The rightmost edge (in window coordinates) of the first AppKit view matching `predicate`.
    /// See `AppKitControlLookup.swift` (shared with the other layout regression test files) for
    /// why this searches by control type rather than by private AppKit bridge class name.
    private func trailingEdge(_ view: NSView, where predicate: (NSView) -> Bool) -> CGFloat? {
        firstFrame(view, where: predicate)?.maxX
    }

    func testToggleControlSitsNearRowTrailingEdge() throws {
        struct CardToggle: View {
            @State var flag = true
            var body: some View {
                SettingsPage {
                    SettingsCard {
                        SettingsRow("Allow Self-Signed Certificates") {
                            Toggle("Allow Self-Signed Certificates", isOn: $flag)
                        }
                    }
                }
            }
        }
        let window = host(CardToggle())
        defer { window.close() }
        let contentView = try XCTUnwrap(window.contentView)
        let edge = try XCTUnwrap(trailingEdge(contentView, where: isSwitchControl))
        XCTAssertGreaterThan(
            edge, rowWidth - 120,
            "A Toggle's switch must sit near the row's trailing edge like it did inside a grouped "
                + "Form, not immediately after its own label — measured trailing edge \(edge)pt in a "
                + "\(rowWidth)pt window"
        )
    }

    func testPickerControlSitsNearRowTrailingEdge() throws {
        enum Opt: String, CaseIterable, Identifiable {
            case a, b
            var id: String { rawValue }
        }
        struct CardPicker: View {
            @State var sel: Opt = .a
            var body: some View {
                SettingsPage {
                    SettingsCard {
                        SettingsRow("Method") {
                            Picker("Method", selection: $sel) {
                                ForEach(Opt.allCases) { Text($0.rawValue).tag($0) }
                            }
                            .background(WidthProbe())
                        }
                    }
                }
            }
        }
        let window = host(CardPicker())
        defer { window.close() }
        let contentView = try XCTUnwrap(window.contentView)
        // Measured through a marker behind the Picker, not by finding its NSPopUpButton: on macOS 27
        // SwiftUI draws the Picker itself, with no AppKit control and no accessibility element.
        let edge = try XCTUnwrap(trailingEdge(contentView, where: { $0 is WidthProbeNSView }))
        XCTAssertGreaterThan(
            edge, rowWidth - 120,
            "A Picker's popup button must sit near the row's trailing edge like it did inside a "
                + "grouped Form, not immediately after its own label — measured trailing edge \(edge)pt "
                + "in a \(rowWidth)pt window"
        )
    }

    func testStepperControlSitsNearRowTrailingEdge() throws {
        struct CardStepper: View {
            @State var v = 30
            var body: some View {
                SettingsPage {
                    SettingsCard {
                        SettingsRow("Keep History: \(v) days") {
                            Stepper("Keep History: \(v) days", value: $v, in: 0...365)
                        }
                    }
                }
            }
        }
        let window = host(CardStepper())
        defer { window.close() }
        let contentView = try XCTUnwrap(window.contentView)
        let edge = try XCTUnwrap(trailingEdge(contentView, where: isStepperControl))
        XCTAssertGreaterThan(
            edge, rowWidth - 120,
            "A Stepper's control must sit near the row's trailing edge like it did inside a grouped "
                + "Form, not immediately after its own label — measured trailing edge \(edge)pt in a "
                + "\(rowWidth)pt window"
        )
    }

    /// `SettingsRow` still needs the switch style restored: it wraps its control in
    /// `.labelsHidden()`, which does not touch `.toggleStyle`, so this only holds because
    /// `SettingsPage` sets `.toggleStyle(.switch)` in the environment (`ToggleStyleRegressionTests`).
    func testToggleInsideSettingsRowStillRendersAsSwitch() throws {
        struct CardToggle: View {
            @State var flag = true
            var body: some View {
                SettingsPage {
                    SettingsCard {
                        SettingsRow("X") {
                            Toggle("X", isOn: $flag)
                        }
                    }
                }
            }
        }
        let window = host(CardToggle())
        defer { window.close() }
        let contentView = try XCTUnwrap(window.contentView)
        XCTAssertNotNil(
            trailingEdge(contentView, where: isSwitchControl),
            "A Toggle wrapped in SettingsRow must still render as a switch, not fall back to a checkbox"
        )
    }

    /// Pins the visual-inspection regression on `AdvancedSettingsView`'s "Processing" section
    /// ("Extract Folder Tags", "Skip Duplicates (Check SHA256)", "Enable Hash Deduplication
    /// (Local Cache)"): a row with a trailing `HelpButton` accessory used a bare
    /// `Toggle("Label", isOn:)` followed by `Spacer()` and the `HelpButton`, so the label+switch
    /// pair (a single `Toggle` packs both together) sat at the row's *leading* edge and only the
    /// `HelpButton` reached the trailing edge — leaving a large gap between the switch and its
    /// own accessory button instead of the two sitting together at the trailing edge the way
    /// `SettingsRow`'s numeric-field rows (`Text` + `Spacer` + `TextField` + `HelpButton`) already
    /// do elsewhere in the same file. The fix separates the label into its own leading `Text` and
    /// moves the (now-labels-hidden) `Toggle` next to the `HelpButton` at the trailing edge.
    func testToggleWithAccessoryButtonSwitchSitsNearRowTrailingEdge() throws {
        struct CardToggleWithHelp: View {
            @State var flag = true
            var body: some View {
                SettingsPage {
                    SettingsCard {
                        HStack {
                            Text("Extract Folder Tags")
                            Spacer()
                            Toggle("", isOn: $flag)
                                .labelsHidden()
                                .accessibilityLabel(Text("Extract Folder Tags"))
                            HelpButton(text: "Extracts tags based on the watch root and any nested subfolder names.")
                        }
                    }
                }
            }
        }
        let window = host(CardToggleWithHelp())
        defer { window.close() }
        let contentView = try XCTUnwrap(window.contentView)
        let edge = try XCTUnwrap(trailingEdge(contentView, where: isSwitchControl))
        XCTAssertGreaterThan(
            edge, rowWidth - 150,
            "A Toggle with a trailing HelpButton accessory must place its switch near the row's "
                + "trailing edge, next to the accessory button, not immediately after its own "
                + "label at the leading edge — measured trailing edge \(edge)pt in a \(rowWidth)pt window"
        )
    }

    /// Pins the visual-inspection regression on `PostUploadActionSection` ("After Upload" →
    /// "Action" on `SyncRulesView`): the `Picker` was a bare `Picker("Action", selection:)` with
    /// no `SettingsRow`, so — like every other bare control outside `SettingsRow` on these pages —
    /// it collapsed to label-and-control packed together at the row's leading edge instead of
    /// label-left/control-right. Hosts the real `PostUploadActionSection` production view, not a
    /// reproducer, the way `SyncRulesView` embeds it inside `SettingsCard`.
    func testPostUploadActionPickerSitsNearRowTrailingEdge() throws {
        let settings = SyncSettings(permissionManager: PermissionManager())
        struct Wrapped: View {
            var settings: SyncSettings
            var body: some View {
                SettingsPage {
                    SettingsCard {
                        Label("After Upload", systemImage: "arrow.up.doc")
                    } content: {
                        PostUploadActionSection(settings: settings)
                    }
                }
            }
        }
        let window = host(Wrapped(settings: settings))
        defer { window.close() }
        let contentView = try XCTUnwrap(window.contentView)
        // This hosts the production view, so no marker can be placed behind its Picker. On macOS 27
        // SwiftUI draws the Picker with no NSPopUpButton, leaving nothing to measure; the reproducer
        // in testPickerControlSitsNearRowTrailingEdge still covers SettingsRow's spread there.
        guard let edge = trailingEdge(contentView, where: isPopUpButtonControl) else {
            throw XCTSkip("SwiftUI rendered this Picker without an NSPopUpButton; nothing to measure")
        }
        XCTAssertGreaterThan(
            edge, rowWidth - 150,
            "The After Upload 'Action' Picker's popup button must sit near the row's trailing "
                + "edge, not immediately after its own label at the leading edge — measured "
                + "trailing edge \(edge)pt in a \(rowWidth)pt window"
        )
    }

    /// An invisible marker `NSView` used to measure a SwiftUI view's resolved layout width by
    /// searching the AppKit tree for it by class name, the same technique the rest of this file
    /// uses for `Toggle`/`Picker`/`Stepper`. Used here instead of `GeometryReader` +
    /// `PreferenceKey`: measured directly, an `onPreferenceChange` attached above a `ScrollView`
    /// in this file's `host()` harness never actually fires (no live `NSApplication` run loop
    /// processes the SwiftUI preference-propagation cycle the way it would in a real running
    /// app), silently reporting a `0` default instead of a real measurement or a test failure.
    private final class WidthProbeNSView: NSView {}

    private struct WidthProbe: NSViewRepresentable {
        func makeNSView(context: Context) -> WidthProbeNSView { WidthProbeNSView() }
        func updateNSView(_ nsView: WidthProbeNSView, context: Context) {}
    }

    /// Pins the visual-inspection regression on `CorrespondentSettingsView`'s empty state: the
    /// "No Mappings Configured" `ContentUnavailableView` sizes itself to its intrinsic content
    /// width when hosted bare inside `SettingsCardRowLayout` (which, unlike a `List`/`Form` row,
    /// does not stretch a child to the row's full width on its own), leaving it visibly narrower
    /// than the card around it and than every other row.
    func testCorrespondentEmptyStateFillsCardWidth() throws {
        // Reproduces CorrespondentSettingsView's exact empty-state row (its `content:` closure
        // when `settings.correspondentMappings.isEmpty`) with a `WidthProbe` tapped onto the
        // ContentUnavailableView itself — measuring width at that specific leaf, not the whole
        // page, is the only way to catch it sizing narrower than the card around it.
        struct EmptyStateRow: View {
            var body: some View {
                SettingsPage {
                    SettingsCard {
                        Label("Folder → Correspondent Mapping", systemImage: "person.text.rectangle")
                    } content: {
                        ContentUnavailableView(
                            "No Mappings Configured",
                            systemImage: "person.crop.circle.badge.questionmark",
                            description: Text("Add a folder-to-correspondent mapping below.")
                        )
                        .frame(maxWidth: .infinity, minHeight: 100)
                        .background(WidthProbe())
                    }
                }
            }
        }

        // A same-card sibling row, probed the same way, standing in for "the card's full content
        // width" every other row already reaches.
        struct SiblingRowHost: View {
            var body: some View {
                SettingsPage {
                    SettingsCard {
                        Label("Folder → Correspondent Mapping", systemImage: "person.text.rectangle")
                    } content: {
                        Text("Sibling Row")
                            .frame(maxWidth: .infinity, minHeight: 100, alignment: .leading)
                            .background(WidthProbe())
                    }
                }
            }
        }

        let emptyStateWindow = host(EmptyStateRow())
        defer { emptyStateWindow.close() }
        let siblingWindow = host(SiblingRowHost())
        defer { siblingWindow.close() }

        let emptyStateWidth = try XCTUnwrap(
            firstFrame(try XCTUnwrap(emptyStateWindow.contentView), where: { $0 is WidthProbeNSView })
        ).width
        let siblingWidth = try XCTUnwrap(
            firstFrame(try XCTUnwrap(siblingWindow.contentView), where: { $0 is WidthProbeNSView })
        ).width

        XCTAssertGreaterThan(siblingWidth, 0, "Sibling row width must have been measured")
        XCTAssertEqual(
            emptyStateWidth, siblingWidth, accuracy: 2,
            "The empty-state box must fill the card's width like every other row does — measured "
                + "\(emptyStateWidth)pt vs. a \(siblingWidth)pt sibling row"
        )
    }
}
