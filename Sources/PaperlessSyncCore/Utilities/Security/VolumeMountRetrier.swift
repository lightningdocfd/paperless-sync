// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation

/// Re-resolves unavailable watch-folder bookmarks shortly after a volume mounts.
@MainActor
final class VolumeMountRetrier {
    private let center: NotificationCenter
    private let delay: Duration
    private let hasUnavailable: @MainActor () -> Bool
    private let restore: @MainActor () -> Void
    private var observer: NSObjectProtocol?
    private var pending: Task<Void, Never>?

    init(
        center: NotificationCenter = NSWorkspace.shared.notificationCenter,
        delay: Duration = .seconds(2),
        hasUnavailable: @escaping @MainActor () -> Bool,
        restore: @escaping @MainActor () -> Void
    ) {
        self.center = center
        self.delay = delay
        self.hasUnavailable = hasUnavailable
        self.restore = restore
    }

    func start() {
        guard observer == nil else { return }
        // The block runs on the main queue but is not main-actor isolated, so it hops explicitly.
        observer = center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.volumeDidMount() }
        }
    }

    func stop() {
        if let observer { center.removeObserver(observer) }
        observer = nil
        pending?.cancel()
        pending = nil
    }

    /// Debounces a burst of mounts into one re-resolve, checked again when it fires.
    private func volumeDidMount() {
        guard observer != nil, hasUnavailable() else { return }
        pending?.cancel()
        let delay = delay
        pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            pending = nil
            if hasUnavailable() { restore() }
        }
    }
}
