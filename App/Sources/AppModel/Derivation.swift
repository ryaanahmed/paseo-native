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

/// Derives a value from observable state and hands it to `publish`, then derives again after anything `make` read
/// has changed, until the calling task is cancelled. Several changes before the task next runs make one
/// derivation, so the work runs once per change of the inputs and never inside a view's `body`.
///
/// `refresh` derives at once when an event calls it. A change that the refresh already covered does not derive
/// again on the follower's turn: each derivation has a generation, and a change reported for an older one is
/// dropped.
///
/// `publish` must not write anything `make` reads, or each derivation would start the next.
@MainActor func followDerivation<Value>(_ make: @escaping () -> Value, refresh: DerivationRefresh? = nil,
                                        publish: @escaping (Value) -> Void) async {
    let (changes, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var generation = 0
    let derive = {
        generation += 1
        let derived = generation
        let value = withObservationTracking { make() } onChange: { continuation.yield(derived) }
        publish(value)
    }
    let token = refresh?.add(derive)
    derive()

    // Ends when the calling task is cancelled.
    for await changed in changes where changed == generation {
        derive()
    }
    continuation.finish()
    if let token { refresh?.remove(token) }
}
