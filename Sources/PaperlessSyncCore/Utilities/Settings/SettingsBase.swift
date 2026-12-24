// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import PaperlessSyncShared

/// Base class for settings objects that persist values to `UserDefaults`.
///
/// Subclasses call `persist(_:forKey:)` from `didSet` blocks instead of
/// writing `UserDefaults.standard.set(...)` directly, removing the
/// repetitive boilerplate from every settings property.
@MainActor
@Observable
class SettingsBase {

    /// The domain this object reads from and writes to.
    ///
    /// Injectable so a test can hand in a throwaway suite; it defaults to `SettingsStore.defaults`,
    /// which is the user's own domain in the app and an isolated suite in a test process.
    let defaults: UserDefaults

    /// Declared explicitly so subclasses' `override init()` inherit `@MainActor` isolation.
    /// Without it the compiler infers a nonisolated implicit initializer, and every subclass
    /// that seeds observable storage in `init` warns about mutating main-actor state
    /// from a nonisolated context.
    init(defaults: UserDefaults = SettingsStore.defaults) {
        self.defaults = defaults
    }

    /// Writes `value` to the backing `UserDefaults` under `key`.
    ///
    /// Centralised here so the call site in each `didSet` is a single,
    /// readable line:
    /// ```swift
    /// didSet { persist(myProp, forKey: Keys.myProp) }
    /// ```
    func persist<T>(_ value: T, forKey key: String) {
        defaults.set(value, forKey: key)
    }
}
