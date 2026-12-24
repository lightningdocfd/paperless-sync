// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Which errors count as a server outage.
struct ServerOutageClassificationTests {
    @Test(arguments: [
        (URLError(.cannotConnectToHost) as Error, true),
        (URLError(.cannotFindHost) as Error, true),
        (URLError(.dnsLookupFailed) as Error, true),
        (URLError(.timedOut) as Error, false),
        (URLError(.networkConnectionLost) as Error, false),
        (URLError(.internationalRoamingOff) as Error, true),
        (URLError(.dataNotAllowed) as Error, true),
        (NetworkError.serverError(521) as Error, true),
        (NetworkError.serverError(524) as Error, true),
        (NetworkError.serverError(530) as Error, true),
        (URLError(.notConnectedToInternet) as Error, true),
        (NetworkError.serverError(502) as Error, true),
        (NetworkError.serverError(503) as Error, true),
        (NetworkError.serverError(504) as Error, true),
        (NetworkError.connectionFailed(URLError(.timedOut)) as Error, false),
        (NetworkError.connectionFailed(URLError(.cannotConnectToHost)) as Error, true),
        (NetworkError.serverError(500) as Error, false),
        (NetworkError.serverError(501) as Error, false),
        (NetworkError.clientError(400, "bad") as Error, false),
        (NetworkError.badRequest("x") as Error, false),
        (NetworkError.unauthorized as Error, false),
        (NetworkError.connectionFailed(URLError(.cancelled)) as Error, false),
        (URLError(.cancelled) as Error, false),
        (URLError(.secureConnectionFailed) as Error, false),
        (URLError(.badServerResponse) as Error, false),
        (CancellationError() as Error, false)
    ])
    func classifiesOutage(error: Error, expected: Bool) async {
        #expect(await ServerOutage.isOutage(error) == expected)
    }

    /// A timeout or lost connection is an outage only when the probe then finds the server unreachable.
    @Test(arguments: [
        (URLError(.timedOut) as Error, true, true),
        (URLError(.timedOut) as Error, false, false),
        (URLError(.networkConnectionLost) as Error, true, true),
        (URLError(.networkConnectionLost) as Error, false, false),
        (NetworkError.connectionFailed(URLError(.timedOut)) as Error, true, true),
        (NetworkError.connectionFailed(URLError(.timedOut)) as Error, false, false),
        (NetworkError.serverError(500) as Error, true, false),
        (URLError(.cancelled) as Error, true, false)
    ])
    func ambiguousErrorsFollowTheProbe(error: Error, unreachable: Bool, expected: Bool) async {
        let result = await ServerOutage.isOutage(error, probe: { unreachable })
        #expect(result == expected)
    }

    @Test func definiteOutageSkipsTheProbe() async {
        let result = await ServerOutage.isOutage(URLError(.cannotFindHost), probe: { false })
        #expect(result)
    }
}

/// The outage hold grows with consecutive outages and clears when the server answers.
struct CircuitBreakerOutageHoldTests {
    @Test func holdGrowsAcrossConsecutiveOutagesButNotWithinOne() async {
        let clock = OutageClock()
        let breaker = CircuitBreaker(now: { clock.now })
        let doubling: @Sendable (Int) -> TimeInterval = { 30 * pow(2, Double($0)) }
        let first = await breaker.recordOutage(backoff: doubling)
        #expect(first == clock.now.addingTimeInterval(30))
        #expect(await breaker.recordOutage(backoff: { _ in 999 }) == first, "Same outage: no growth")
        clock.advance(31)
        #expect(await breaker.outageHold() == nil)
        let second = await breaker.recordOutage(backoff: doubling)
        #expect(second == clock.now.addingTimeInterval(60))
        await breaker.recordServerReachable()
        #expect(await breaker.outageHold() == nil)
        let third = await breaker.recordOutage(backoff: doubling)
        #expect(third == clock.now.addingTimeInterval(30), "Recovery restarts the growth")
    }

    @Test func resetClearsHold() async {
        let breaker = CircuitBreaker()
        _ = await breaker.recordOutage()
        #expect(await breaker.outageHold() != nil)
        await breaker.reset()
        #expect(await breaker.outageHold() == nil)
    }
}

private final class OutageClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}
