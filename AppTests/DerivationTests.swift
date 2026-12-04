import Observation
import Testing
@testable import PaseoUI

@MainActor @Observable private final class DerivationSource {
    var value = 0
}

/// A followed derivation runs once per change: on the follower's turn, or at once when an event refreshes it.
@MainActor struct DerivationTests {
    @Test func aRefreshDerivesAtOnceAndTheFollowerDoesNotRepeatIt() async {
        let source = DerivationSource()
        let refresh = DerivationRefresh()
        var makes = 0
        var published: [Int] = []
        let follower = Task {
            await followDerivation({ makes += 1; return source.value }, refresh: refresh) { published.append($0) }
        }
        defer { follower.cancel() }
        #expect(await eventually { published == [0] })

        // An event changes the input and refreshes, as a navigation does: the value is current before any task runs.
        source.value = 1
        refresh()
        #expect(published == [0, 1])
        try? await Task.sleep(for: .milliseconds(200))
        #expect(makes == 2)

        // A change without a refresh is derived on the follower's turn, once for several writes.
        source.value = 2
        source.value = 3
        #expect(await eventually { published.last == 3 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(makes == 3)

        // Once the follower stops, a refresh derives nothing.
        follower.cancel()
        try? await Task.sleep(for: .milliseconds(100))
        refresh()
        #expect(makes == 3)
    }
}
