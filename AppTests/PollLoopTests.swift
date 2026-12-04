import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor @Suite(.timeLimit(.minutes(1))) struct LoopWakeTests {
    @Test func aWakeEndsTheSleepBeforeItsDeadline() async {
        let wake = LoopWake()
        let start = ContinuousClock.now
        let sleeper = Task { await wake.sleep(until: Date().addingTimeInterval(60)) }
        await Task.yield()
        wake.wake()
        await sleeper.value
        #expect(start.duration(to: .now) < .seconds(5))
    }

    @Test func theSleepEndsAtItsDeadline() async {
        let wake = LoopWake()
        let start = ContinuousClock.now
        await wake.sleep(until: Date().addingTimeInterval(0.2))
        let slept = start.duration(to: .now)
        #expect(slept >= .milliseconds(150))
        #expect(slept < .seconds(5))
    }

    @Test func aDeadlineAlreadyPastReturnsAtOnce() async {
        let wake = LoopWake()
        let start = ContinuousClock.now
        await wake.sleep(until: .distantPast)
        #expect(start.duration(to: .now) < .seconds(1))
    }

    /// A wake while the loop is reading is not lost: the loop's next sleep returns at once, and only that one.
    @Test func aWakeWhileAwakeEndsTheNextSleepOnly() async {
        let wake = LoopWake()
        wake.wake()
        let start = ContinuousClock.now
        await wake.sleep(until: nil)
        #expect(start.duration(to: .now) < .seconds(1))
        await wake.sleep(until: Date().addingTimeInterval(0.2))
        #expect(start.duration(to: .now) >= .milliseconds(150))
    }

    @Test func cancellingTheTaskEndsASleepWithNoDeadline() async {
        let wake = LoopWake()
        let sleeper = Task { await wake.sleep(until: nil) }
        await Task.yield()
        sleeper.cancel()
        await sleeper.value
    }

    /// The inbox and seats loops take the faster period as soon as their page comes to the front, and the slower
    /// one as soon as it leaves.
    @Test func aPageChangeWakesTheLoopWhosePageCameOrWent() async {
        let model = AppModel(testHosts: [])
        model.destination = .newChat
        let inboxSleeper = Task { await model.inbox.wake.sleep(until: nil) }
        let seatsSleeper = Task { await model.seats.wake.sleep(until: nil) }
        await Task.yield()
        model.destination = .projects
        model.destination = .inbox
        await inboxSleeper.value
        model.destination = .seats
        await seatsSleeper.value
        // Leaving the inbox woke it again with nobody asleep: its next sleep returns at once.
        await model.inbox.wake.sleep(until: nil)
    }
}
