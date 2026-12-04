import Testing
@testable import PaseoUI

/// The timeline's mounted window, against plain id arrays: each function's range, the bounds an
/// extension keeps, and the window after thousands of random changes to the list.
@Suite struct TimelineWindowTests {
    private typealias Window = TimelineWindow

    private func list(_ ids: [String]) -> TimelineWindowList {
        var index: [String: Int] = [:]
        for (i, id) in ids.enumerated() { index[id] = i }
        return TimelineWindowList(count: ids.count, id: { ids[$0] }, index: { index[$0] })
    }

    private func ids(_ n: Int, prefix: String = "i") -> [String] { (0..<n).map { "\(prefix)\($0)" } }

    @Test func rangeResolvesEachKindOfWindow() {
        let l = list(ids(1_000))
        // No first item, or one that is gone: the tail.
        #expect(Window().range(in: l) == 880..<1_000)
        #expect(Window(firstID: "gone", count: 10).range(in: l) == 880..<1_000)
        // Attached runs to the end; detached stops after its count, clamped to the list.
        #expect(Window(firstID: "i500", count: nil).range(in: l) == 500..<1_000)
        #expect(Window(firstID: "i500", count: 81).range(in: l) == 500..<581)
        #expect(Window(firstID: "i990", count: 81).range(in: l) == 990..<1_000)
        #expect(Window().range(in: list([])) == 0..<0)
        #expect(Window().range(in: list(ids(30))) == 0..<30)
    }

    @Test func tailIsTheLastItemsAttached() {
        #expect(Window.tail(in: list([])) == Window())
        #expect(Window.tail(in: list(ids(30))) == Window(firstID: "i0", count: nil))
        let tail = Window.tail(in: list(ids(1_000)))
        #expect(tail == Window(firstID: "i880", count: nil))
        #expect(tail.attached)
    }

    @Test func aroundKeepsTheTargetAndAttachesAtTheEnd() {
        let l = list(ids(1_000))
        #expect(Window.around(500, in: l) == Window(firstID: "i480", count: 81))
        #expect(Window.around(500, in: l).range(in: l) == 480..<561)
        // At the start: nothing above to take.
        #expect(Window.around(0, in: l).range(in: l) == 0..<61)
        #expect(Window.around(5, in: l).range(in: l) == 0..<66)
        // Within `after` of the end: attached.
        let end = Window.around(950, in: l)
        #expect(end.attached && end.range(in: l) == 930..<1_000)
        #expect(Window.around(999, in: l).attached)
        // One item short of the end stays detached.
        let short = Window.around(938, in: l)
        #expect(!short.attached && short.range(in: l) == 918..<999)
        #expect(Window.around(3, in: list([])) == Window())
    }

    @Test func extensionsKeepTheirSideAndTheCap() throws {
        let l = list(ids(1_000))
        // Earlier from a jump's window: 60 more above, nothing dropped below.
        let jumped = Window.around(500, in: l)
        let earlier = try #require(jumped.extendedEarlier(in: l))
        #expect(earlier.range(in: l) == 420..<561)
        // Repeated, the top keeps moving up and the bottom is dropped past the cap.
        var window = earlier
        for _ in 0..<6 {
            let next = try #require(window.extendedEarlier(in: l))
            let before = window.range(in: l), after = next.range(in: l)
            #expect(after.count <= Window.cap)
            #expect(after.lowerBound == max(0, before.lowerBound - Window.page))
            window = next
        }
        #expect(window.range(in: l).lowerBound == 60)
        window = try #require(window.extendedEarlier(in: l))
        #expect(window.range(in: l).lowerBound == 0)
        #expect(window.extendedEarlier(in: l) == nil)

        // Later: 60 more below, the top dropped past the cap, attached once it reaches the end.
        var later = Window.around(500, in: l)
        var steps = 0
        while let next = later.extendedLater(in: l) {
            let before = later.range(in: l), after = next.range(in: l)
            #expect(after.count <= Window.cap)
            #expect(after.upperBound == min(1_000, before.upperBound + Window.page))
            later = next
            steps += 1
        }
        #expect(later.attached && later.range(in: l).upperBound == 1_000)
        #expect(later.range(in: l).count == Window.cap)
        #expect(steps == 8)

        // An attached window extended earlier past the cap detaches.
        let tail = Window.tail(in: l)
        let up1 = try #require(tail.extendedEarlier(in: l))
        #expect(up1.attached && up1.range(in: l) == 820..<1_000)
        let up2 = try #require(up1.extendedEarlier(in: l))
        #expect(up2.attached && up2.range(in: l) == 760..<1_000)
        let up3 = try #require(up2.extendedEarlier(in: l))
        #expect(!up3.attached && up3.range(in: l) == 700..<940)
    }

    @Test func arrivalTakesInTrimsOrRecovers() {
        var all = ids(1_000)
        let tail = Window.tail(in: list(all))
        // New items under the cap are taken in.
        all += ids(100, prefix: "n")
        #expect(tail.afterArrival(in: list(all), following: true, visible: nil) == tail)
        // Over the cap: the tail again while following; stop taking new items while reading.
        all += ids(30, prefix: "m")
        #expect(tail.range(in: list(all)).count == 250)
        #expect(tail.afterArrival(in: list(all), following: true, visible: nil) == Window.tail(in: list(all)))
        let reading = tail.afterArrival(in: list(all), following: false, visible: "i900")
        #expect(reading == Window(firstID: "i880", count: Window.cap))
        // Detached: unchanged.
        #expect(reading.afterArrival(in: list(all + ["x"]), following: false, visible: nil) == reading)
        // The first item went: around the visible row, else the tail.
        let regrouped = all.filter { $0 != "i880" }
        let recovered = reading.afterArrival(in: list(regrouped), following: false, visible: "i950")
        #expect(recovered == Window.around(regrouped.firstIndex(of: "i950")!, in: list(regrouped)))
        #expect(reading.afterArrival(in: list(regrouped), following: false, visible: "gone") == Window.tail(in: list(regrouped)))
        #expect(Window().afterArrival(in: list(all), following: false, visible: nil) == Window.tail(in: list(all)))
    }

    /// A small deterministic generator, so a failure replays.
    private struct Generator {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    /// Random appends, older pages, replaced and removed tails, with jumps and extensions between
    /// them. After each change the window resolves inside the list, holds at most `cap` items (at
    /// most `cap` plus the change's new items before it is told), and keeps the row being read.
    @Test func arrivalKeepsTheWindowBoundedOverRandomChanges() {
        var generator = Generator(state: 11)
        var all = ids(500)
        var made = 0
        func fresh(_ n: Int) -> [String] {
            defer { made += n }
            return (made..<(made + n)).map { "r\($0)" }
        }
        var window = Window.tail(in: list(all))
        var detachedSteps = 0, recoveries = 0

        for step in 0..<2_000 {
            // The person moves the window now and then.
            let l = list(all)
            switch generator.next(10) {
            case 0: window = Window.around(generator.next(max(1, all.count)), in: l)
            case 1: window = window.extendedEarlier(in: l) ?? window
            case 2: window = window.extendedLater(in: l) ?? window
            case 3: window = Window.tail(in: l)
            default: break
            }
            let mounted = window.range(in: l)
            #expect(mounted.count <= Window.cap, "step \(step)")
            let following = window.attached && generator.next(2) == 0
            let visible = mounted.isEmpty ? nil : all[mounted.lowerBound + generator.next(min(mounted.count, 12))]

            // The list changes.
            var added = 0
            switch generator.next(4) {
            case 0:
                added = 1 + generator.next(130)
                all += fresh(added)
            case 1:
                all = fresh(40) + all
            case 2:
                let replaced = min(all.count, 1 + generator.next(200))
                added = 1 + generator.next(200)
                all = Array(all.dropLast(replaced)) + fresh(added)
            default:
                let removed = min(all.count - 1, generator.next(200))
                all = Array(all.dropLast(removed))
            }
            if firstIDGone(window, all) { recoveries += 1 }

            let changed = list(all)
            let before = window.range(in: changed)
            #expect(before.lowerBound >= 0 && before.upperBound <= all.count, "step \(step)")
            #expect(before.count <= Window.cap + added, "step \(step): \(before.count) before the call")
            window = window.afterArrival(in: changed, following: following, visible: visible)
            let after = window.range(in: changed)
            #expect(after.lowerBound >= 0 && after.upperBound <= all.count, "step \(step)")
            #expect(after.count <= Window.cap, "step \(step): \(after.count) after the call")
            if !following, let visible, let v = changed.index(visible) {
                #expect(after.contains(v), "step \(step): visible \(visible) at \(v) outside \(after)")
            }
            if !window.attached { detachedSteps += 1 }
        }
        // The walk reached the cases it is meant to cover.
        #expect(detachedSteps > 200)
        #expect(recoveries > 20)
    }

    private func firstIDGone(_ window: Window, _ all: [String]) -> Bool {
        guard let first = window.firstID else { return false }
        return !all.contains(first)
    }
}
