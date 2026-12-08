import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Runs `body` with the timeline drawn in `detail`, then restores the setting. The test preferences
/// suite belongs to this process; the check after `body` names the failure if anything else changed
/// the setting mid-test.
@MainActor func withTimelineDetail(_ detail: TimelineDetail, _ body: @MainActor () async throws -> Void) async rethrows {
    let detailKey = "timelineDetail"
    let oldDetail = AppDefaults.store.object(forKey: detailKey)
    AppDefaults.store.set(detail.rawValue, forKey: detailKey)
    defer { AppDefaults.store.set(oldDetail, forKey: detailKey) }
    try await body()
    #expect(AppDefaults.store.string(forKey: detailKey) == detail.rawValue,
            "another test process changed timelineDetail in the shared test preferences during this test")
}

/// The far jump on a 30,000-row session of mixed row heights, offscreen. A jump mounts the items
/// around its target in place of the window and lands the target's text 20 points below the top; a
/// return to latest mounts the last 120. Every expectation is a count or a position; the main
/// thread's longest hold per event is printed, not judged, and the watchdog fails a pass held 30 s.
@Suite(.serialized) @MainActor struct TimelineFarJumpTests {
    @MainActor private final class Session {
        let fixture: TimelineScrollFixture
        let watchdog = MainThreadWatchdog(limit: .seconds(30))
        let turns: Int
        private var seq: Int
        private var sent = 0
        /// What `distanceFromBottom` reads at the bottom: the clip view reaches under the composer.
        private(set) var bottom: CGFloat = 0

        init(turns: Int) async throws {
            let timeline = longMixedSession(turns: turns)
            self.turns = turns
            seq = timeline.rows.count
            watchdog.enter("mount")
            fixture = try TimelineScrollFixture(timeline: timeline)
            _ = await fixture.settle { false }
            bottom = fixture.distanceFromBottom
        }

        /// Points above the bottom, 0 at the bottom.
        var gap: CGFloat { fixture.distanceFromBottom - bottom }
        var mounted: Int { fixture.display.mountedRange.count }
        var window: TimelineWindow { fixture.reading.window }

        func stream(_ item: JSONValue) {
            _ = fixture.host.timelines[fixture.agent.id]?.applyStream(
                ["epoch": "fixture", "seq": .number(Double(seq)), "event": ["type": "timeline", "item": item]])
            seq += 1
        }

        func text(_ text: String) { stream(["type": "assistant_message", "text": .string(text)]) }

        func tool(_ id: String, lines: Int = 2) {
            let output = (0..<lines).map { "line \($0) of \(id)" }.joined(separator: "\n")
            stream(["type": "tool_call", "callId": .string(id), "name": "shell", "status": "completed",
                    "detail": ["type": "shell", "command": "swift test", "output": .string(output), "exitCode": 0]])
        }

        /// A message sent from the composer: the session view returns to latest, as the chip does.
        func send() {
            sent += 1
            stream(["type": "user_message", "messageId": .string("far-sent-\(sent)"), "text": .string("Sent \(sent).")])
        }

        /// The reply "Turn N is ready." about `back` turns above the newest, and its row id.
        func target(back: Int) -> (id: String, marker: String) {
            var turn = turns - 1 - back
            if turn.isMultiple(of: 4) { turn -= 1 }
            return ("seq-\(turn * 5 + 3)", "Turn \(turn) is ready.")
        }

        /// The marker's text is on screen with its top 20 points below the top, within 2.
        func landed(_ marker: String) -> Bool {
            fixture.top(of: marker).map { abs($0 - 20) <= 2 } ?? false
        }

        /// The first reply on screen below the top, and where its top is.
        func readReply() -> (text: String, top: CGFloat)? {
            guard let clip = fixture.scroll?.contentView else { return nil }
            var best: (String, CGFloat)?
            for view in fixture.replyViews {
                let frame = view.convert(view.bounds, to: clip)
                guard frame.intersects(clip.bounds) else { continue }
                let top = frame.minY - clip.bounds.minY
                if top > 0, best == nil || top < best!.1 { best = (view.replyStorage.string, top) }
            }
            return best
        }

        func top(ofExactly text: String) -> CGFloat? {
            guard let clip = fixture.scroll?.contentView else { return nil }
            for view in fixture.replyViews where view.replyStorage.string == text {
                let frame = view.convert(view.bounds, to: clip)
                if frame.intersects(clip.bounds) { return frame.minY - clip.bounds.minY }
            }
            return nil
        }

        /// What one event cost: whether `done` held after it settled and still held 300 ms later,
        /// the layout passes it took, the longest main-thread hold, row bodies, counted scrolls and
        /// the most items one mounted slice held.
        struct Cost: CustomStringConvertible {
            var done: Bool
            var passes: Int
            var hold: Duration
            var rowBodies: Int
            var scrolls: Int
            var mounted: Int
            /// Timeline rows walked to build display items.
            var displayRows: Int

            var description: String {
                let ms = Double(hold.components.seconds) * 1_000 + Double(hold.components.attoseconds) / 1e15
                return "done=\(done) passes=\(passes) hold=\(String(format: "%.0f", ms))ms rowBodies=\(rowBodies) scrolls=\(scrolls) mounted=\(mounted) displayRows=\(displayRows)"
            }
        }

        func measure(_ name: String, _ action: () -> Void, until done: () -> Bool) async -> Cost {
            watchdog.expectNoStall()
            watchdog.enter(name)
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            defer { TimelineScrollMetrics.active = nil }
            TimelineFollowCounters.scrolls = 0
            TimelineFollowCounters.log = []
            fixture.display.resetMountedCounts()
            fixture.resetHold()
            let actionTime = ContinuousClock().measure { action() }
            var held = await fixture.settle(done)
            let passes = fixture.settledPasses
            await fixture.pump(.milliseconds(300))
            held = held && done()
            return Cost(done: held, passes: passes, hold: max(actionTime, fixture.longestHold), rowBodies: metrics.rows,
                        scrolls: TimelineFollowCounters.scrolls, mounted: max(fixture.display.mostMounted, mounted),
                        displayRows: metrics.count(of: "displayRows"))
        }

        /// One wheel step or key scroll and the 400 ms after it, in which the rest check may extend the window.
        struct Rest {
            var before: Range<Int>
            var after: Range<Int>
            /// The reply read on the last pass before the window changed, and its top after the hold.
            var read: (text: String, top: CGFloat)?
            var readAfter: CGFloat?
            var scrolls: Int
            var hold: Duration
            var extended: Bool { before != after }
            /// How far the read reply moved across the extension; nil when it left the screen.
            var moved: CGFloat? {
                guard let read, let readAfter else { return nil }
                return abs(readAfter - read.top)
            }
        }

        func wheelToRest(_ points: Int32) async -> Rest {
            await toRest("wheel \(points)") { fixture.wheel(points) }
        }

        func keyToRest(_ move: TimelineKeyScrolls.Move) async -> Rest {
            await toRest("key \(move)") { fixture.keyScroll(move) }
        }

        private func toRest(_ name: String, _ scroll: () -> Void) async -> Rest {
            watchdog.expectNoStall()
            watchdog.enter(name)
            let before = fixture.display.mountedRange
            let first = window
            TimelineFollowCounters.scrolls = 0
            TimelineFollowCounters.log = []
            fixture.resetHold()
            scroll()
            var read = readReply()
            // One pass per iteration; the read is taken only while the window is the one the scroll
            // started in, so it is the position before any extension.
            for _ in 0..<40 {
                await fixture.pump(.milliseconds(10))
                if window == first { read = readReply() }
            }
            return Rest(before: before, after: fixture.display.mountedRange, read: read,
                        readAfter: read.flatMap { top(ofExactly: $0.text) },
                        scrolls: TimelineFollowCounters.scrolls, hold: fixture.longestHold)
        }

        func close() {
            watchdog.expectNoStall()
            fixture.close()
            watchdog.stop()
        }
    }

    /// Case 1 and 2: a jump 15,000 rows up from each prior state lands its target's text at 20 points
    /// in at most 5 scrolls, mounting at most 240 items and drawing at most 120 rows; returning to
    /// latest afterwards reaches the bottom with the last 120 mounted, and output keeps it there.
    /// Case 11: a wheel step followed at once by a jump leaves follow off.
    private func jumpsFromEveryState(_ s: Session, wheelRounds: Int) async {
        var round = 0
        func jumpAndReturn(_ state: String, wheelFirst: Bool = false) async {
            round += 1
            let target = s.target(back: s.turns / 2 + round * 7)
            let jump = await s.measure("jump after \(state)", {
                s.fixture.jump(to: target.id)
            }, until: { s.landed(target.marker) })
            print("FARJUMP jump state=\(state) \(jump) top=\(s.fixture.top(of: target.marker).map { Int($0) } ?? -1) \(s.fixture.geometrySummary)")
            #expect(jump.done, "\(state): the target lands at 20 points, \(String(describing: s.fixture.top(of: target.marker))), log \(TimelineFollowCounters.log)")
            #expect(jump.scrolls <= 5, "\(state): \(TimelineFollowCounters.log)")
            #expect(jump.mounted <= TimelineWindow.cap, "\(state)")
            #expect(jump.rowBodies <= 120, "\(state)")
            #expect(!s.window.attached)
            if wheelFirst {
                // Follow stays off: a second later the list has not moved toward the bottom.
                await s.fixture.pump(.seconds(1))
                #expect(s.landed(target.marker), "\(state): still at the target a second later")
            }

            let back = await s.measure("return after \(state)", { s.send() }, until: { s.gap < 32 })
            print("FARJUMP return state=\(state) \(back) gap=\(Int(s.gap)) \(s.fixture.geometrySummary)")
            #expect(back.done, "\(state): back at the bottom")
            #expect(s.window.attached && s.mounted <= TimelineWindow.tailCount, "\(state): \(s.mounted) mounted")
            s.text("\n\nAfter returning \(round).")
            #expect(await s.fixture.settle { s.gap < 32 },
                    "\(state): output after the return stays followed: gap=\(Int(s.gap)) \(s.fixture.geometrySummary) window=\(s.window) log=\(TimelineFollowCounters.log.suffix(24))")
        }

        await jumpAndReturn("fresh")

        for i in 0..<4 {
            s.text(String(repeating: "\n\nGrowth \(round) \(i).", count: 4))
            await s.fixture.pump()
        }
        #expect(await s.fixture.settle { s.gap < 32 })
        await jumpAndReturn("grown")

        s.tool("live-tool-\(round)", lines: 120)
        s.text("Live end marker \(round).")
        #expect(await s.fixture.settle { s.gap < 32 })
        await jumpAndReturn("tool")

        for _ in 0..<10 {
            s.fixture.wheel(600)
            await s.fixture.pump()
        }
        await jumpAndReturn("wheel")

        // The jump is issued while the wheel step's phase is still open (it stays open past 150 ms).
        for _ in 0..<wheelRounds {
            s.fixture.wheel(600)
            await s.fixture.pump(.milliseconds(20))
            await jumpAndReturn("wheel then jump", wheelFirst: true)
        }
    }

    @Test func farJumpsInFullDetail() async throws {
        try await withTimelineDetail(.full) {
            let s = try await Session(turns: 6_000)
            defer { s.close() }
            #expect(s.mounted <= TimelineWindow.tailCount)
            await jumpsFromEveryState(s, wheelRounds: 20)

            // Case 3: a jump to an item inside the window leaves the window as it is and lands.
            let inside = s.target(back: 4)
            let before = s.window
            let near = await s.measure("jump inside the window", { s.fixture.jump(to: inside.id) },
                                       until: { s.landed(inside.marker) })
            print("FARJUMP inside \(near)")
            #expect(near.done && near.scrolls <= 5)
            #expect(s.window == before)

            // Case 11 inside the window: the window stays attached, so only the dropped wheel scroll
            // keeps follow from deciding it is back at the bottom.
            s.fixture.wheel(600)
            await s.fixture.pump(.milliseconds(20))
            let again = s.target(back: 6)
            let wheeled = await s.measure("wheel then jump inside", { s.fixture.jump(to: again.id) },
                                          until: { s.landed(again.marker) })
            #expect(wheeled.done)
            await s.fixture.pump(.seconds(1))
            #expect(s.landed(again.marker), "a second later the list has not moved to the bottom")
            #expect(s.gap > 1_000)
            #expect(await s.measure("return", { s.send() }, until: { s.gap < 32 }).done)
        }
    }

    @Test func olderPageKeepsRegroupedJumpInTheMountedWindow() async throws {
        try await withTimelineDetail(.full) {
            func entry(_ seq: Int, _ item: JSONValue) -> JSONValue {
                ["seqStart": .number(Double(seq)), "seqEnd": .number(Double(seq)), "turnId": "one", "item": item]
            }
            func tool(_ id: String) -> JSONValue {
                ["type": "tool_call", "callId": .string(id), "name": "shell", "status": "completed",
                 "detail": ["type": "shell", "command": "make test"]]
            }

            var timeline = AgentTimeline()
            let replies = (42...440).map { seq in
                entry(seq, ["type": "assistant_message", "messageId": .string("reply-\(seq)"), "text": .string("Reply \(seq)")])
            }
            timeline.applyPage(["direction": "tail", "epoch": "fixture", "hasOlder": true,
                                "startCursor": ["seq": 41], "endCursor": ["seq": 440],
                                "entries": .array([entry(41, tool("page-head"))] + replies)])
            let fixture = try TimelineScrollFixture(timeline: timeline)
            defer { fixture.close() }
            _ = await fixture.settle { fixture.display.mountedRange.count == TimelineWindow.tailCount }

            let oldGroup = "g-tool-page-head"
            let newGroup = "g-tool-before"
            fixture.jump(to: "tool-page-head")
            let landed = await fixture.settle {
                TimelineFollowCounters.log.contains { $0.hasPrefix("landed \(oldGroup) ") }
            }
            try #require(landed && fixture.reading.window.firstID == oldGroup)
            #expect(!fixture.reading.window.attached && fixture.reading.historyWindow == nil)

            fixture.host.timelines[fixture.agent.id]?.applyPage([
                "direction": "before", "epoch": "fixture", "hasOlder": false,
                "startCursor": ["seq": 39], "endCursor": ["seq": 40],
                "entries": .array([entry(39, ["type": "user_message", "text": "Start.", "messageId": "prompt"]),
                                   entry(40, tool("before"))]),
            ])
            let recovered = await fixture.settle {
                guard let index = fixture.display.index(of: newGroup) else { return false }
                return fixture.display.mountedRange.contains(index) && fixture.reading.window.firstID == newGroup
            }
            #expect(recovered, "window=\(fixture.reading.window) mounted=\(fixture.display.mountedRange)")
            #expect(!fixture.reading.window.attached && fixture.reading.historyWindow == nil)
            #expect(fixture.display.mountedRange.count <= TimelineWindow.cap)
            #expect(fixture.display.itemID(drawing: "tool-page-head") == newGroup)
        }
    }

    @Test func farJumpsWithFoldedTurns() async throws {
        try await withTimelineDetail(.collapseTurns) {
            let s = try await Session(turns: 6_000)
            defer { s.close() }
            await jumpsFromEveryState(s, wheelRounds: 5)

            // Case 10: a reply in a past turn is drawn in the folded list, so the jump stays on the
            // live route. A tool row inside a turn summary is not: the jump opens the history window
            // and lands that row at the inset. Returning walks the live list's change, not its rows.
            let reply = s.target(back: 3_000)
            let live = await s.measure("jump to a reply in a folded turn", { s.fixture.jump(to: reply.id) },
                                       until: { s.landed(reply.marker) })
            print("FARJUMP folded reply \(live)")
            #expect(live.done && s.fixture.reading.historyWindow == nil)

            let turn = s.turns - 1 - 3_100
            // The turn's tool row, which the history window draws inside its tool group.
            let tool = "tool-build-\(turn)"
            let group = "g-" + tool
            let history = await s.measure("jump into a turn summary", { s.fixture.jump(to: tool) }, until: {
                TimelineFollowCounters.log.contains { $0.hasPrefix("landed \(group) ") }
            })
            let landing = TimelineFollowCounters.log.last { $0.hasPrefix("landed \(group) ") } ?? "none"
            print("FARJUMP folded history \(history) \(landing)")
            #expect(history.done && s.fixture.reading.historyWindow != nil)
            let minY = landing.split(separator: "=").last.flatMap { Int($0) }
            #expect(minY.map { abs($0 - Int(TimelineLanding.inset)) <= 2 } ?? false, "\(TimelineFollowCounters.log)")

            let back = await s.measure("return from the history window", { s.send() }, until: { s.gap < 32 })
            print("FARJUMP folded return \(back)")
            #expect(back.done && s.fixture.reading.historyWindow == nil)
            #expect(back.displayRows <= 10, "display rows walked on the way back: \(back.displayRows)")
        }
    }

    /// Case 4: while following, 300 items arrive. After each arrival settles at most 240 are mounted
    /// and the bottom is in view; a trim costs at most 2 scrolls.
    /// Case 5: three wheel steps up, then 300 items arrive: the reply being read does not move, at
    /// most 240 are mounted, the window detaches, and a return brings back the newest.
    @Test func arrivalsWhileFollowingAndWhileReading() async throws {
        try await withTimelineDetail(.full) {
            let s = try await Session(turns: 6_000)
            defer { s.close() }

            s.watchdog.enter("arrivals while following")
            var trims = 0
            for i in 0..<150 {
                let first = s.window.firstID
                TimelineFollowCounters.scrolls = 0
                s.tool("follow-\(i)")
                s.text("Arrival \(i) while following.")
                let followed = await s.fixture.settle { s.gap < 32 }
                await s.fixture.pump(.milliseconds(60))
                #expect(followed && s.gap < 32, "arrival \(i): \(s.fixture.geometrySummary)")
                #expect(s.mounted <= TimelineWindow.cap, "arrival \(i): \(s.mounted) mounted")
                if s.window.firstID != first {
                    trims += 1
                    print("FARJUMP trim arrival=\(i) scrolls=\(TimelineFollowCounters.scrolls) mounted=\(s.mounted) gap=\(Int(s.gap))")
                    #expect(TimelineFollowCounters.scrolls <= 2, "trim at arrival \(i)")
                }
            }
            #expect(trims >= 2)
            #expect(s.window.attached)

            s.watchdog.expectNoStall()
            s.watchdog.enter("arrivals while reading")
            for _ in 0..<3 {
                s.fixture.wheel(600)
                await s.fixture.pump()
            }
            await s.fixture.pump(.milliseconds(300))
            let read = try #require(s.readReply())
            for i in 0..<150 {
                s.tool("read-\(i)")
                s.text("Arrival \(i) while reading.")
                if i.isMultiple(of: 10) { await s.fixture.pump(.milliseconds(60)) }
            }
            await s.fixture.pump(.milliseconds(300))
            let after = s.top(ofExactly: read.text)
            print("FARJUMP reading before=\(Int(read.top)) after=\(after.map { Int($0) } ?? -1) mounted=\(s.mounted) attached=\(s.window.attached)")
            #expect(after.map { abs($0 - read.top) < 2 } ?? false, "the read reply stays where it was")
            #expect(s.mounted <= TimelineWindow.cap)
            #expect(!s.window.attached)

            let back = await s.measure("return", { s.send() }, until: { s.gap < 32 })
            #expect(back.done && s.window.attached)
            #expect(s.fixture.visibleReply("Arrival 149 while reading.") != nil || s.fixture.visibleReply("Sent 1.") != nil)
        }
    }

    /// Case 6: after a far jump, wheel steps up. Each rest within `edgeMargin` items of the window's
    /// top adds `page` items above it, and the reply being read stays within 2 points of where it was;
    /// at most `cap` items are mounted.
    @Test func wheelingUpExtendsTheWindowAtRest() async throws {
        try await withTimelineDetail(.full) {
            let s = try await Session(turns: 6_000)
            defer { s.close() }
            let target = s.target(back: 2_500)
            #expect(await s.measure("jump", { s.fixture.jump(to: target.id) }, until: { s.landed(target.marker) }).done)

            var extensions = 0
            var steps = 0
            while extensions < 6 && steps < 80 {
                steps += 1
                let rest = await s.wheelToRest(600)
                #expect(rest.after.count <= TimelineWindow.cap)
                guard rest.extended else { continue }
                extensions += 1
                let moved = rest.moved
                print("FARJUMP extend up step=\(steps) \(rest.before)->\(rest.after) scrolls=\(rest.scrolls) hold=\(rest.hold) read=\(rest.read.map { Int($0.top) } ?? -1) moved=\(moved.map { String(format: "%.1f", $0) } ?? "gone")")
                #expect(rest.after.lowerBound == max(0, rest.before.lowerBound - TimelineWindow.page), "step \(steps)")
                #expect(rest.after.upperBound <= rest.before.upperBound, "step \(steps)")
                #expect(moved.map { $0 < 2 } ?? false, "step \(steps): the read reply moved")
            }
            #expect(extensions == 6, "\(extensions) extensions in \(steps) wheel steps")
            #expect(!s.window.attached)
        }
    }

    /// After a far jump, `g` scrolls to the top of the mounted window. It moves by the keyboard, with no
    /// scroll phase, and its rest extends the window by `page` items above as a wheel rest does, with
    /// the reply being read within 2 points of where it was. A key scroll to the window's bottom
    /// extends it below the same way.
    @Test func keyScrollsAtTheWindowsEdgesExtendIt() async throws {
        try await withTimelineDetail(.full) {
            let s = try await Session(turns: 6_000)
            defer { s.close() }
            let target = s.target(back: 2_500)
            #expect(await s.measure("jump", { s.fixture.jump(to: target.id) }, until: { s.landed(target.marker) }).done)

            for press in 1...3 {
                let rest = await s.keyToRest(.top)
                let moved = rest.moved
                print("FARJUMP key top press=\(press) \(rest.before)->\(rest.after) scrolls=\(rest.scrolls) hold=\(rest.hold) read=\(rest.read.map { Int($0.top) } ?? -1) moved=\(moved.map { String(format: "%.1f", $0) } ?? "gone")")
                #expect(rest.after.lowerBound == max(0, rest.before.lowerBound - TimelineWindow.page),
                        "press \(press): \(rest.before) -> \(rest.after), log \(TimelineFollowCounters.log.suffix(12))")
                #expect(rest.after.upperBound <= rest.before.upperBound, "press \(press)")
                #expect(rest.after.count <= TimelineWindow.cap, "press \(press)")
                #expect(moved.map { $0 < 2 } ?? false, "press \(press): the read reply moved")
            }

            var extended: Session.Rest?
            var presses = 0
            while extended == nil && presses < 20 {
                presses += 1
                let rest = await s.keyToRest(.points(100_000))
                if rest.extended { extended = rest }
            }
            let rest = try #require(extended, "a key scroll to the window's bottom extends it within \(presses) presses")
            print("FARJUMP key down presses=\(presses) \(rest.before)->\(rest.after) moved=\(rest.moved.map { String(format: "%.1f", $0) } ?? "gone")")
            #expect(rest.after.upperBound == rest.before.upperBound + TimelineWindow.page || s.window.attached)
            #expect(rest.after.count <= TimelineWindow.cap)
            // At the window's bottom a tall tool block can fill the screen with no reply on it to read.
            #expect(rest.read == nil || rest.moved.map { $0 < 2 } ?? false, "the read reply moved")
        }
    }

    /// Case 7: after a jump some way above the newest, wheel steps down extend the window below until
    /// it attaches; a wheel to the bottom then resumes follow, so new output stays in view.
    @Test func wheelingDownAttachesAndResumesFollow() async throws {
        try await withTimelineDetail(.full) {
            let s = try await Session(turns: 6_000)
            defer { s.close() }
            let target = s.target(back: 60)
            #expect(await s.measure("jump", { s.fixture.jump(to: target.id) }, until: { s.landed(target.marker) }).done)
            #expect(!s.window.attached)

            var extensions = 0
            var steps = 0
            while !s.window.attached && steps < 200 {
                steps += 1
                let rest = await s.wheelToRest(-1_200)
                #expect(rest.after.count <= TimelineWindow.cap)
                guard rest.extended else { continue }
                extensions += 1
                let moved = rest.moved
                print("FARJUMP extend down step=\(steps) \(rest.before)->\(rest.after) scrolls=\(rest.scrolls) hold=\(rest.hold) moved=\(moved.map { String(format: "%.1f", $0) } ?? "gone")")
                #expect(rest.after.upperBound == rest.before.upperBound + TimelineWindow.page || s.window.attached, "step \(steps)")
                #expect(moved.map { $0 < 2 } ?? false, "step \(steps): the read reply moved")
            }
            #expect(s.window.attached, "attached after \(extensions) extensions in \(steps) wheel steps")

            var down = 0
            while s.gap >= 32 && down < 40 {
                down += 1
                _ = await s.wheelToRest(-1_200)
            }
            #expect(s.gap < 32, "at the bottom after \(down) more wheel steps: \(s.fixture.geometrySummary)")
            s.text(String(repeating: "Follow resumed after wheeling down.\n\n", count: 8))
            #expect(await s.fixture.settle { s.gap < 32 }, "new output stays in view: \(s.fixture.geometrySummary)")
            await s.fixture.pump(.milliseconds(300))
            #expect(s.gap < 32)
        }
    }

    /// Case 9: a far jump, the session closed and opened again with restore on: the target is where
    /// it was. Decision 6: a position saved without an anchor row opens at latest.
    @Test func farJumpRestoresAfterReopening() async throws {
        try await withTimelineDetail(.full) {
            let s = try await Session(turns: 6_000)
            defer { s.close() }
            let target = s.target(back: 2_500)
            let jump = await s.measure("jump", { s.fixture.jump(to: target.id) }, until: { s.landed(target.marker) })
            #expect(jump.done)
            let before = try #require(s.fixture.top(of: target.marker))
            s.fixture.unmount()
            #expect(await s.fixture.settle { s.fixture.reading.hasPosition && s.fixture.reading.anchor != nil })
            s.fixture.reading.restoreOnNextAppearance = true
            let restore = await s.measure("restore", { s.fixture.mount() }, until: {
                s.fixture.top(of: target.marker).map { abs($0 - before) < 2 } ?? false
            })
            print("FARJUMP restore \(restore) before=\(Int(before)) after=\(s.fixture.top(of: target.marker).map { Int($0) } ?? -1)")
            let mountedIDs = s.fixture.display.mounted(s.window).map(\.id)
            #expect(restore.done, "\(s.fixture.geometrySummary) anchor=\(String(describing: s.fixture.reading.anchor)) mounted=\(s.fixture.display.mountedRange) holdsAnchor=\(mountedIDs.contains(s.fixture.reading.anchor?.id ?? "")) first=\(mountedIDs.prefix(3)) log=\(TimelineFollowCounters.log)")
            #expect(restore.mounted <= TimelineWindow.cap)

            // A position saved without an anchor row opens at latest, following.
            s.fixture.unmount()
            #expect(await s.fixture.settle { s.fixture.reading.hasPosition })
            s.fixture.reading.anchor = nil
            s.fixture.reading.restoreOnNextAppearance = true
            let latest = await s.measure("reopen without an anchor", { s.fixture.mount() }, until: { s.gap < 32 })
            print("FARJUMP reopen without an anchor \(latest)")
            #expect(latest.done && s.window.attached)
            s.text(String(repeating: "Output after reopening.\n\n", count: 8))
            #expect(await s.fixture.settle { s.gap < 32 }, "output after reopening stays followed")
        }
    }
}
