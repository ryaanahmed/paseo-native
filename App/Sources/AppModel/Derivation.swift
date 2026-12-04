import Observation

/// Lets an event bring followed derivations up to date at once, in the same change as the event, instead of on
/// each follower's next turn. Navigation uses it: the sidebar and the tab strip depend on the page in front, and a
/// value one turn behind would draw the window once with the old value and again with the new.
@MainActor final class DerivationRefresh {
    private var followers: [Int: () -> Void] = [:]
    private var nextToken = 0

    /// Derives every follower's value now.
    func callAsFunction() {
        for derive in followers.values { derive() }
    }

    fileprivate func add(_ derive: @escaping () -> Void) -> Int {
        nextToken += 1
        followers[nextToken] = derive
        return nextToken
    }

    fileprivate func remove(_ token: Int) {
        followers[token] = nil
    }
}

/// The shortest time from the start of one derivation of a follower to the start of its next while its inputs keep
/// changing. A burst of session updates then costs each whole-table derivation at most ten runs a second, however
/// many updates arrive.
let derivationInterval: Duration = .milliseconds(100)

/// Derives a value from observable state and hands it to `publish`, then derives again after anything `make` read
/// has changed, until the calling task is cancelled. Several changes before the task next runs make one
/// derivation, so the work runs once per change of the inputs and never inside a view's `body`.
///
/// While changes keep arriving, derivations start at most once per `interval`. The first change after a quiet
/// interval derives on the task's next turn; a change within the interval of the last derivation waits for the
/// interval's end, and every change that arrives meanwhile is folded into that one derivation. Nothing runs while
/// nothing changes: the task waits for a change, and sleeps only to the end of an interval that has one pending.
///
/// `refresh` derives at once when an event calls it. A change that the refresh already covered does not derive
/// again on the follower's turn: each derivation has a generation, and a change reported for an older one is
/// dropped.
///
/// `cost`, when given, is told how long each derivation took, `make` and `publish` together.
///
/// `publish` must not write anything `make` reads, or each derivation would start the next.
@MainActor func followDerivation<Value>(_ make: @escaping () -> Value, refresh: DerivationRefresh? = nil,
                                        cost: DerivationCost? = nil, interval: Duration = derivationInterval,
                                        publish: @escaping (Value) -> Void) async {
    let clock = ContinuousClock()
    let (changes, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var generation = 0
    var lastStart = clock.now
    let derive = {
        generation += 1
        let derived = generation
        lastStart = clock.now
        let value = withObservationTracking { make() } onChange: { continuation.yield(derived) }
        publish(value)
        cost?.record(lastStart.duration(to: clock.now))
    }
    let token = refresh?.add(derive)
    derive()

    // Ends when the calling task is cancelled.
    for await changed in changes where changed == generation {
        let due = lastStart + interval
        if clock.now < due {
            try? await clock.sleep(until: due)
            if Task.isCancelled { break }
            // A refresh while waiting derived already; its own change, if any, comes under the newer generation.
            if changed != generation { continue }
        }
        derive()
    }
    continuation.finish()
    if let token { refresh?.remove(token) }
}
