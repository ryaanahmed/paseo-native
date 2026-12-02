import PaseoKit

enum LocalAttentionPolicy {
    /// Post a local notification unless the daemon chose another client or the user is looking at that session.
    @MainActor static func shouldPost(_ event: AttentionEvent, isViewing: @MainActor () -> Bool) -> Bool {
        event.shouldNotify && !isViewing()
    }
}
