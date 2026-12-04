import Observation

/// Derives a value from observable state and hands it to `publish`, then derives again after anything `make` read
/// has changed, until the calling task is cancelled. Several changes before the task next runs make one
/// derivation, so the work runs once per change of the inputs and never inside a view's `body`.
///
/// `publish` must not write anything `make` reads, or each derivation would start the next.
@MainActor func followDerivation<Value>(_ make: () -> Value, publish: (Value) -> Void) async {
    while !Task.isCancelled {
        let (changed, continuation) = AsyncStream<Void>.makeStream()
        let value = withObservationTracking { make() } onChange: {
            continuation.yield()
            continuation.finish()
        }
        publish(value)
        // Ends at the next change of anything `make` read, or when the task is cancelled.
        for await _ in changed { break }
    }
}
