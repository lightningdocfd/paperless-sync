// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

/// Keeps an `observeChanges` subscription alive; dropping or cancelling it ends the subscription.
@MainActor
package final class ObservationToken {
    private(set) var isCancelled = false
    private let rearm: @MainActor (ObservationToken) -> Void

    fileprivate init(rearm: @escaping @MainActor (ObservationToken) -> Void) {
        self.rearm = rearm
    }

    // periphery:ignore - stops observation early; called by tests
    package func cancel() { isCancelled = true }

    fileprivate func fire() {
        guard !isCancelled else { return }
        rearm(self)
    }
}

/// Calls `onChange` with the freshly read value each time an `@Observable` property read by `read` changes.
/// Delivery is one main-actor hop after the mutation, and a burst of synchronous changes collapses into one call.
/// `emitInitial` also delivers the current value, one hop after subscribing.
@MainActor
package func observeChanges<Value>(
    emitInitial: Bool = false,
    _ read: @escaping @MainActor () -> Value,
    onChange: @escaping @MainActor (Value) -> Void
) -> ObservationToken {
    let token = ObservationToken { token in
        let value = withObservationTracking {
            read()
        } onChange: { [weak token] in
            Task { @MainActor in token?.fire() }
        }
        onChange(value)
    }
    withObservationTracking {
        _ = read()
    } onChange: { [weak token] in
        Task { @MainActor in token?.fire() }
    }
    if emitInitial {
        Task { @MainActor [weak token] in
            guard let token, !token.isCancelled else { return }
            onChange(read())
        }
    }
    return token
}
