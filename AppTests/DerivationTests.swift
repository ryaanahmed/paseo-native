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

    /// The first change after a quiet interval is derived on the follower's next turn, without waiting on a clock.
    @Test func aChangeAfterAQuietIntervalDerivesOnTheNextTurn() async {
        let source = DerivationSource()
        var published: [Int] = []
        let follower = Task { await followDerivation({ source.value }) { published.append($0) } }
        defer { follower.cancel() }
        #expect(await eventually { published == [0] })
        try? await Task.sleep(for: derivationInterval * 2)

        let start = ContinuousClock.now
        source.value = 1
        var turns = 0
        while published.last != 1, turns < 10 {
            await Task.yield()
            turns += 1
        }
        #expect(published == [0, 1])
        #expect(start.duration(to: .now) < derivationInterval / 2)
    }

    /// A burst of changes, one per main-actor turn as pushes arrive, starts at most one derivation per interval,
    /// still derives while the burst lasts, and ends on the last value.
    @Test func aBurstDerivesAtMostOncePerIntervalAndKeepsTheLastChange() async {
        let source = DerivationSource()
        var published: [Int] = []
        var starts: [ContinuousClock.Instant] = []
        let follower = Task {
            await followDerivation({ starts.append(.now); return source.value }) { published.append($0) }
        }
        defer { follower.cancel() }
        #expect(await eventually { published == [0] })
        try? await Task.sleep(for: derivationInterval * 2)
        let before = starts.count

        // One change per main-actor turn for 600 ms: thousands of changes.
        let burstStart = ContinuousClock.now
        var value = 0
        while burstStart.duration(to: .now) < .milliseconds(600) {
            value += 1
            source.value = value
            await Task.yield()
        }
        let elapsed = burstStart.duration(to: .now)
        let duringBurst = starts.count - before

        // Never two starts closer than the interval, so no more than one per interval of the burst and one more.
        let gaps = zip(starts.dropFirst(before), starts.dropFirst(before + 1)).map { $0.duration(to: $1) }
        #expect(gaps.allSatisfy { $0 >= derivationInterval })
        #expect(duringBurst <= Int((elapsed / derivationInterval).rounded(.up)) + 1)
        // Folded, not deferred to the end: the burst still shows progress while it lasts.
        #expect(duringBurst >= 2)
        #expect(value > 1_000)

        // The last change is derived within one interval of the burst's end.
        #expect(await eventually { published.last == value })
        #expect(ContinuousClock.now - burstStart < elapsed + derivationInterval * 3)
    }

    /// With nothing changing the follower runs nothing: no timer, no derivation. A change folded into a pending
    /// derivation is derived once, and a refresh while it waits stands in for it.
    @Test func nothingRunsWhenNothingChanges() async {
        let source = DerivationSource()
        let refresh = DerivationRefresh()
        var makes = 0
        var published: [Int] = []
        let follower = Task {
            await followDerivation({ makes += 1; return source.value }, refresh: refresh) { published.append($0) }
        }
        defer { follower.cancel() }
        #expect(await eventually { published == [0] })
        try? await Task.sleep(for: derivationInterval * 3)
        #expect(makes == 1)

        // Two changes inside one interval: the second waits and is folded with anything after it.
        source.value = 1
        #expect(await eventually { published.last == 1 })
        source.value = 2
        source.value = 3
        try? await Task.sleep(for: derivationInterval * 3)
        #expect(published == [0, 1, 3])
        #expect(makes == 3)

        // A refresh while a change waits derives at once; the end of the interval derives nothing more.
        source.value = 4
        #expect(await eventually { published.last == 4 })
        source.value = 5
        refresh()
        #expect(published.last == 5)
        try? await Task.sleep(for: derivationInterval * 3)
        #expect(published == [0, 1, 3, 4, 5])
        #expect(makes == 5)
    }
}
