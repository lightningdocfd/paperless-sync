// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import XCTest

@testable import PaperlessSyncCore

/// The optional Dock icon: the Show in Dock setting, the activation policy it applies, and the Dock click.
@MainActor
final class DockVisibilityTests: XCTestCase {
    private let key = "showInDock"

    override func setUp() async throws {
        IsolatedRuntime.defaults.removeObject(forKey: key)
    }

    override func tearDown() async throws {
        IsolatedRuntime.defaults.removeObject(forKey: key)
    }

    private func makeSettings(applied: @escaping @MainActor (Bool) -> Void) -> GeneralSettings {
        GeneralSettings(defaults: IsolatedRuntime.defaults, dockVisibilityApplier: applied)
    }

    func testSettingIsOffByDefaultAndInitAppliesNothing() {
        var applied: [Bool] = []
        let settings = makeSettings { applied.append($0) }

        XCTAssertFalse(settings.showInDock)
        XCTAssertEqual(applied, [])
    }

    func testTogglingPersistsAndAppliesAtOnce() {
        var applied: [Bool] = []
        let settings = makeSettings { applied.append($0) }

        settings.showInDock = true
        XCTAssertEqual(applied, [true])
        XCTAssertTrue(makeSettings { _ in }.showInDock, "the choice must survive a relaunch")

        settings.showInDock = false
        XCTAssertEqual(applied, [true, false])
        XCTAssertFalse(makeSettings { _ in }.showInDock)
    }

    func testApplyingAtLaunchUsesTheSavedValue() {
        IsolatedRuntime.defaults.set(true, forKey: key)
        var applied: [Bool] = []
        let settings = makeSettings { applied.append($0) }

        settings.applyDockVisibility()

        XCTAssertEqual(applied, [true])
    }

    func testApplyChoosesTheActivationPolicyAndDoesNotActivateWithoutWindows() {
        let app = FakeApplication()

        XCTAssertNil(DockVisibility.apply(showInDock: true, to: app))
        XCTAssertNil(DockVisibility.apply(showInDock: false, to: app))

        XCTAssertEqual(app.policies, [.regular, .accessory])
        XCTAssertEqual(app.activations, 0, "launching must not steal focus")
    }

    func testApplyBringsBackOnScreenWindowsWithTheKeyWindowInFront() async {
        var ordered: [String] = []
        let front = RecordingWindow(name: "key", onScreen: true) { ordered.append($0) }
        let other = RecordingWindow(name: "other", onScreen: true) { ordered.append($0) }
        let closed = RecordingWindow(name: "closed", onScreen: false) { ordered.append($0) }
        let app = FakeApplication()
        app.windows = [front, closed, other]
        app.keyWindow = front

        await DockVisibility.apply(showInDock: false, to: app)?.value

        XCTAssertEqual(app.activations, 1)
        XCTAssertEqual(ordered, ["other", "key"])
    }

    func testDockClickOpensTheMainWindowOnTheCurrentTab() {
        // Saved before the controller loads it, so the test runner's activation policy is never changed.
        IsolatedRuntime.defaults.set(true, forKey: key)
        let controller = makeController()
        defer { controller.shutdown() }
        let previousProvider = AppDelegate.controllerProvider
        AppDelegate.controllerProvider = { controller }
        defer { AppDelegate.controllerProvider = previousProvider }
        controller.uiOrchestrator.selectedTab = .history

        let handledByAppKit = AppDelegate().applicationShouldHandleReopen(.shared, hasVisibleWindows: false)

        XCTAssertFalse(handledByAppKit)
        XCTAssertEqual(controller.openedTabs, [.history])
    }

    func testReopenIsLeftToAppKitWithoutTheDockIcon() {
        let controller = makeController()
        defer { controller.shutdown() }
        let previousProvider = AppDelegate.controllerProvider
        AppDelegate.controllerProvider = { controller }
        defer { AppDelegate.controllerProvider = previousProvider }

        let handledByAppKit = AppDelegate().applicationShouldHandleReopen(.shared, hasVisibleWindows: false)

        XCTAssertTrue(handledByAppKit)
        XCTAssertEqual(controller.openedTabs, [])
    }

    /// Records instead of putting a window on screen.
    private final class RecordingController: AppController {
        var openedTabs: [MainWindowView.Tab] = []

        override func openWindow(tab: MainWindowView.Tab) {
            openedTabs.append(tab)
        }
    }

    private func makeController() -> RecordingController {
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: IsolatedRuntime.temporaryDatabasePath())
        return RecordingController(dependencies: runtime.makeAppControllerDependencies())
    }
}

@MainActor
private final class FakeApplication: DockPresenting {
    var windows: [NSWindow] = []
    var keyWindow: NSWindow?
    var policies: [NSApplication.ActivationPolicy] = []
    var activations = 0

    func setActivationPolicy(_ activationPolicy: NSApplication.ActivationPolicy) -> Bool {
        policies.append(activationPolicy)
        return true
    }

    func activate() {
        activations += 1
    }
}

private final class RecordingWindow: NSWindow {
    private var testName = ""
    private var onScreen = false
    private var onOrderFront: (String) -> Void = { _ in }

    convenience init(name: String, onScreen: Bool, ordered: @escaping (String) -> Void) {
        self.init(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        testName = name
        self.onScreen = onScreen
        onOrderFront = ordered
    }

    override var isVisible: Bool { onScreen }
    override var canBecomeMain: Bool { true }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        onOrderFront(testName)
    }
}
