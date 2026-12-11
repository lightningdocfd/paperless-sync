// SPDX-License-Identifier: GPL-3.0-only
import AppKit

/// Shared AppKit-view-tree search helpers for the layout regression tests
/// (`RowLayoutRegressionTests`, `ToggleStyleRegressionTests`, `SettingsDetailWidthTests`).
///
/// These used to search the tree for a view whose *class name* contained a needle like
/// `"Switch"` or `"PopUpButton"` — matching SwiftUI's private AppKit bridge class names
/// (e.g. `AppKitPopUpButton`/`SwiftUIPopupButton`). Those private names are not stable across
/// OS versions: CI's macOS 15 runner (Swift 6.1.2) uses different bridge class names than the
/// macOS 26 machine these tests were written on, so the name search silently found nothing and
/// `XCTUnwrap` failed even though the layout itself was correct.
///
/// Search by concrete AppKit control **type** instead — `NSPopUpButton`, `NSStepper`,
/// `NSSwitch`, `NSTextField` are all public, stable AppKit classes that SwiftUI has bridged its
/// `Picker`/`Stepper`/`Toggle(.switch)`/`TextField` controls to for many OS releases, so the
/// lookup is OS-independent by construction.

/// The frame (in window coordinates) of the first view in the tree — depth-first, pre-order —
/// matching `predicate`.
@MainActor
func firstFrame(
    _ view: NSView,
    where predicate: (NSView) -> Bool,
    originX: CGFloat = 0,
    originY: CGFloat = 0
) -> NSRect? {
    let frameInWindow = NSRect(
        x: originX + view.frame.minX, y: originY + view.frame.minY,
        width: view.frame.width, height: view.frame.height)
    if predicate(view) {
        return frameInWindow
    }
    for sub in view.subviews {
        if let found = firstFrame(
            sub, where: predicate, originX: frameInWindow.minX, originY: frameInWindow.minY
        ) {
            return found
        }
    }
    return nil
}

/// The width of the widest view anywhere in the tree matching `predicate`.
@MainActor
func widestFrame(
    _ view: NSView,
    where predicate: (NSView) -> Bool,
    originX: CGFloat = 0,
    originY: CGFloat = 0
) -> CGFloat {
    var widest: CGFloat = 0
    let frameInWindow = NSRect(
        x: originX + view.frame.minX, y: originY + view.frame.minY,
        width: view.frame.width, height: view.frame.height)
    if predicate(view) {
        widest = max(widest, frameInWindow.width)
    }
    for sub in view.subviews {
        widest = max(
            widest,
            widestFrame(sub, where: predicate, originX: frameInWindow.minX, originY: frameInWindow.minY))
    }
    return widest
}

/// Matches the AppKit control a SwiftUI `Picker` (menu style, the macOS default) bridges to.
func isPopUpButtonControl(_ view: NSView) -> Bool {
    view is NSPopUpButton
}

/// Matches the AppKit control a SwiftUI `Stepper` bridges to.
func isStepperControl(_ view: NSView) -> Bool {
    view is NSStepper
}

/// Matches the AppKit control a SwiftUI `Toggle(.switch)` (or the `Form`-default switch style)
/// bridges to. Public since macOS 10.15, distinct from the checkbox-style `NSButton` a bare,
/// unstyled `Toggle` renders as.
func isSwitchControl(_ view: NSView) -> Bool {
    view is NSSwitch
}
