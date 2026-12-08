import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Fails a test when one update pass holds the main thread past `limit`, and stops the process when
/// a pass does not return at all. A runaway pass never returns to the test, so the test cannot
/// notice it itself; this thread does. A pass that holds the main thread past `limit` and then
/// returns is a stall: it is kept in `stalls` with its step, and the test fails it through
/// `expectNoStall()`, so the rest of the run stays in one process. A pass still running at
/// `limit + 90 s` is a hang: the thread samples the process and stops it with a message instead of
/// leaving the suite hung. The watchdog measures elapsed time while the Mac is awake, including time
/// the main thread spends waiting on other threads.
final class MainThreadWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var lastAnswer = SuspendingClock.now
    private var step = "start"
    private var stopped = false
    /// The step a stall began in and the last answer before it, while the main thread is held past
    /// the limit.
    private var silentStep: String?
    private var stallStart = SuspendingClock.now
    private var recorded: [String] = []

    init(limit: Duration) {
        let hang = limit + .seconds(90)
        Thread.detachNewThread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 0.25)
                lock.lock()
                let done = stopped, silent = lastAnswer.duration(to: .now), current = step
                let newStall = silent > limit && silentStep == nil
                if newStall { silentStep = current; stallStart = lastAnswer }
                lock.unlock()
                if done { return }
                if newStall {
                    print("STALL main thread silent for \(silent) during step \(current)")
                    // Keep the main thread's stack while it is still in the pass. The sample runs on its
                    // own; this thread keeps asking the main thread, so the stall's end is timed.
                    let sample = Process()
                    sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                    sample.arguments = [String(getpid()), "3", "-mayDie", "-file", NSTemporaryDirectory() + "paseo-timeline-hang.txt"]
                    try? sample.run()
                    print("STALL sample going to \(NSTemporaryDirectory())paseo-timeline-hang.txt")
                }
                if silent > hang {
                    fatalError("Main thread stuck in one update pass for \(silent) during step \(current)")
                }
                DispatchQueue.main.async { [self] in
                    lock.lock(); answered(); lock.unlock()
                }
            }
        }
    }

    /// The main thread is running: ends a stall in progress, timed from the last answer before it.
    /// Called with the lock held, on the main thread.
    private func answered() {
        if let stalled = silentStep {
            let length = stallStart.duration(to: .now)
            recorded.append("main thread held for \(length) during step \(stalled)")
            print("STALL ended after \(length) during step \(stalled)")
            silentStep = nil
        }
        lastAnswer = .now
    }

    /// Stalls past the limit that ended, with their steps.
    var stalls: [String] { lock.withLock { recorded } }

    /// Ends a stall in progress (the main thread is running this) and hands over the stalls
    /// recorded so far, clearing them.
    @MainActor func takeStalls() -> [String] {
        lock.withLock {
            answered()
            defer { recorded.removeAll() }
            return recorded
        }
    }

    @MainActor func expectNoStall(sourceLocation: SourceLocation = #_sourceLocation) {
        let stalls = takeStalls()
        #expect(stalls.isEmpty, "\(stalls)", sourceLocation: sourceLocation)
    }

    func enter(_ name: String) {
        lock.lock(); answered(); step = name; lock.unlock()
    }

    func stop() {
        lock.lock(); stopped = true; lock.unlock()
    }
}

/// A session as long as the one that hung: 30,000 rows whose heights differ by an order of magnitude,
/// so the lazy stack's estimate for the rows it has not measured is wrong everywhere. `imageEvery`
/// adds an image to every n-th long reply; an image changes its row's height when it loads.
/// Built once per run: the reducer's tool-call lookup makes building it quadratic, about 20 s.
@MainActor private var longSessions: [String: AgentTimeline] = [:]

@MainActor func longMixedSession(turns: Int, imageEvery: Int = 0) -> AgentTimeline {
    let key = "\(turns)-\(imageEvery)"
    if let cached = longSessions[key] { return cached }
    let entries = longMixedEntries(turns: turns, imageEvery: imageEvery)
    var timeline = AgentTimeline()
    timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries),
                        "startCursor": ["seq": 0], "endCursor": ["seq": .number(Double(entries.count - 1))]])
    longSessions[key] = timeline
    return timeline
}

/// The page entries of `longMixedSession`, five per turn, with `seqStart` and `seqEnd` equal to the
/// entry's index.
func longMixedEntries(turns: Int, imageEvery: Int = 0) -> [JSONValue] {
    let image = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "App/Resources/Assets.xcassets/AppIcon.appiconset/icon-mac-512.png")
    var entries: [JSONValue] = []
    entries.reserveCapacity(turns * 5)
    func add(_ item: JSONValue) {
        let seq = JSONValue.number(Double(entries.count))
        entries.append(["seqStart": seq, "seqEnd": seq, "item": item])
    }
    for turn in 0..<turns {
        let outputLines = 4 + (turn * 7) % 40
        let output = (0..<outputLines).map { "[\($0)/\(outputLines)] Compile module \(turn) and verify symbols" }
            .joined(separator: "\n")
        let paragraphs = 1 + (turn * 5) % 9
        let reply = turn.isMultiple(of: 4)
            ? "## Inspection \(turn)\n\n" + String(repeating: "The **workspace** holds a module and its tests. Review the callers before changing the reader.\n\n", count: paragraphs)
                + "1. Read the package.\n2. Compare the `read` callers.\n\n```swift\n"
                + (0..<(turn % 12)).map { "let value\($0) = try reader.read(\"File\($0).swift\")" }.joined(separator: "\n")
                + "\n```"
                + (imageEvery > 0 && turn.isMultiple(of: imageEvery) ? "\n\n![Preview](\(image.absoluteString))" : "")
            : "Turn \(turn) is ready."
        add(["type": "user_message", "messageId": .string("prompt-\(turn)"), "text": .string("Inspect the workspace, turn \(turn).")])
        add(["type": "reasoning", "text": "Check the package first.\nThen follow its callers."])
        add(["type": "tool_call", "callId": .string("build-\(turn)"), "name": "shell", "status": "completed",
             "detail": ["type": "shell", "command": "swift build", "output": .string(output), "exitCode": 0]])
        add(["type": "assistant_message", "text": .string(reply)])
        add(["type": "assistant_message", "text": "Checking the focused tests next."])
    }
    return entries
}

/// Runs `body` with the timeline in full detail, then restores the setting. The test preferences
/// suite (`AppDefaults.testingSuite`) belongs to this process; the check after `body` names the
/// failure if anything else changed the setting mid-test, since the view would then rebuild every
/// display item and start the scroll view again, and counts and positions stop meaning anything.
@MainActor func withFullTimelineDetail(_ body: @MainActor () async throws -> Void) async rethrows {
    let detailKey = "timelineDetail"
    let oldDetail = AppDefaults.store.object(forKey: detailKey)
    AppDefaults.store.set(TimelineDetail.full.rawValue, forKey: detailKey)
    defer { AppDefaults.store.set(oldDetail, forKey: detailKey) }
    try await body()
    let after = AppDefaults.store.string(forKey: detailKey)
    #expect(after == TimelineDetail.full.rawValue,
            "another test process changed timelineDetail in the shared test preferences to \(after ?? "nil") during this test")
}

@Suite(.serialized) @MainActor struct TimelineFollowHangTests {
    /// The long-session fixture, with follow on and the assertions each step shares.
    @MainActor private final class Session {
        let fixture: TimelineScrollFixture
        let watchdog: MainThreadWatchdog
        private var seq: Int
        /// What `distanceFromBottom` reads at the bottom: the clip view reaches under the composer.
        private(set) var bottom: CGFloat = 0

        init(timeline: AgentTimeline) async throws {
            watchdog = MainThreadWatchdog(limit: .seconds(30))
            seq = timeline.rows.count
            watchdog.enter("mount at the bottom")
            fixture = try TimelineScrollFixture(timeline: timeline)
            _ = await fixture.settle { false }
            bottom = fixture.distanceFromBottom
        }

        /// Points above the bottom, 0 at the bottom.
        var gap: CGFloat { fixture.distanceFromBottom - bottom }

        func reachedTail(of marker: String) -> Bool {
            guard let scroll = fixture.scroll, let reply = fixture.visibleReply(marker) else { return false }
            let clip = scroll.contentView
            let visibleTop = clip.bounds.minY + scroll.contentInsets.top
            let visibleBottom = clip.bounds.maxY - scroll.contentInsets.bottom
            let replyBottom = reply.convert(reply.bounds, to: clip).maxY
            let endGap = fixture.distanceFromBottom + scroll.contentInsets.bottom
            return abs(endGap) <= 2 && replyBottom > visibleTop && replyBottom <= visibleBottom + 1
        }

        func step(_ name: String) {
            watchdog.expectNoStall()
            watchdog.enter(name)
            TimelineFollowCounters.scrolls = 0
            TimelineFollowCounters.log = []
        }

        func stream(_ item: JSONValue) {
            _ = fixture.host.timelines[fixture.agent.id]?.applyStream(
                ["epoch": "fixture", "seq": .number(Double(seq)), "event": ["type": "timeline", "item": item]])
            seq += 1
        }

        func text(_ text: String) { stream(["type": "assistant_message", "text": .string(text)]) }

        func report(_ name: String) {
            print("FOLLOW step=\(name) scrolls=\(TimelineFollowCounters.scrolls) gap=\(Int(gap)) \(fixture.geometrySummary) log=\(TimelineFollowCounters.log.suffix(16))")
        }

        func close() {
            watchdog.expectNoStall()
            fixture.close()
            watchdog.stop()
        }
    }

    /// What the owner did in the session that hung, on 30,000 rows with expanded tool rows: follow on
    /// while output grows, a tool row at the tail, reading upward with a mouse wheel, back down to the
    /// bottom, a jump to a message and the jump back on send. Every step settles, follow issues a
    /// bounded number of scrolls for it, and returning to the bottom by hand resumes following.
    @Test func longSessionFollowsAndJumpsWithBoundedScrolls() async throws {
        try await withFullTimelineDetail {
            let timeline = longMixedSession(turns: 6_000)
            #expect(timeline.rows.count == 30_000)
            let session = try await Session(timeline: timeline)
            defer { session.close() }
            #expect(session.fixture.visibleReply("Checking the focused tests next.") != nil)

            session.step("grow the live reply")
            for i in 0..<12 {
                session.text(String(repeating: "\n\nStreaming paragraph \(i) grows the reply.", count: 3))
                await session.fixture.pump()
            }
            #expect(await session.fixture.settle { session.gap < 40 })
            session.report("grow")
            #expect(TimelineFollowCounters.scrolls <= 13)

            session.step("tool row at the tail")
            let output = (0..<120).map { "line \($0) of the live tool" }.joined(separator: "\n")
            session.stream(["type": "tool_call", "callId": "live-tool", "name": "shell", "status": "completed",
                            "detail": ["type": "shell", "command": "swift test", "output": .string(output), "exitCode": 0]])
            session.text("Live end marker.")
            #expect(await session.fixture.settle { session.fixture.visibleReply("Live end marker.") != nil && session.gap < 40 })
            session.report("tool")
            #expect(TimelineFollowCounters.scrolls <= 13)

            // A mouse wheel step reports interacting, then idle: reading upward ends follow.
            session.step("wheel up while streaming")
            for i in 0..<10 {
                session.fixture.wheel(600)
                session.text("\n\nMore output \(i).")
                await session.fixture.pump()
            }
            session.report("wheel up")
            #expect(session.gap > 2_000)
            // The rest check after a wheel step waits at most eight 16 ms frames for the movement to be
            // laid out. When the first step's layout lands later than that (one full run: 40 of 600
            // points), follow stays on for that step and corrects it once; the next step turns it off.
            // The bound is one event's corrections, not zero.
            #expect(TimelineFollowCounters.scrolls <= 13)

            session.step("stream while reading")
            let readingOffset = try #require(session.fixture.scroll?.contentView.bounds.minY)
            for i in 0..<4 { session.text("\n\nWhile reading \(i).") }
            await session.fixture.pump()
            session.report("reading")
            #expect(abs((session.fixture.scroll?.contentView.bounds.minY ?? 0) - readingOffset) < 400)
            #expect(TimelineFollowCounters.scrolls == 0)

            // Back to the bottom by hand: following resumes, so new output stays in view.
            session.step("wheel back to the bottom")
            for _ in 0..<40 where session.gap > 0 {
                session.fixture.wheel(-900)
                await session.fixture.pump(.milliseconds(40))
            }
            await session.fixture.pump()
            #expect(session.reachedTail(of: "While reading 3."))
            for i in 0..<4 {
                session.text(String(repeating: "\n\nAfter returning \(i).", count: 4))
                await session.fixture.pump()
            }
            #expect(await session.fixture.settle { session.reachedTail(of: "After returning 3.") })
            session.report("wheel down")
            #expect(TimelineFollowCounters.scrolls <= 13)

            // A jump to a message 15,000 rows up through the find and outline route, then the jump
            // back to the bottom that sending runs (the chip runs the same function). The jump mounts
            // the items around its target in place of the tail, so neither scroll crosses more items
            // than the window holds. Before, the jump landed short, and from about 139,000 points up
            // the send's jump to the bottom held the main thread about 30 s in one layout pass.
            session.step("jump to a message")
            session.fixture.resetHold()
            session.fixture.jump(to: "seq-15008")
            let landed = await session.fixture.settle {
                session.fixture.top(of: "Turn 3001 is ready.").map { abs($0 - 20) <= 2 } ?? false
            }
            #expect(landed, "the target's text lands 20 points below the top")
            let jumpHold = session.fixture.longestHold
            let landingGap = session.gap
            session.text("\n\nOutput after the jump.")
            await session.fixture.pump()
            session.report("jump")
            #expect(TimelineFollowCounters.scrolls <= 5)
            #expect(session.fixture.top(of: "Turn 3001 is ready.").map { abs($0 - 20) <= 2 } ?? false,
                    "output arriving while reading does not move the target")
            #expect(session.fixture.display.mountedRange.count <= TimelineWindow.cap)

            session.step("jump to the bottom on send")
            session.fixture.resetHold()
            session.stream(["type": "user_message", "messageId": "sent-1", "text": "Sent from the composer."])
            #expect(await session.fixture.settle { session.gap < 40 })
            session.report("send")
            #expect(TimelineFollowCounters.scrolls <= 13)
            #expect(session.fixture.display.mountedRange.count <= TimelineWindow.tailCount + 1)
            print("FARJUMP longSession landed=\(landed) landingGap=\(Int(landingGap)) jumpHold=\(jumpHold) sendHold=\(session.fixture.longestHold)")

            session.step("follow after the jump")
            for i in 0..<6 {
                session.text(String(repeating: "\n\nAfter the jump \(i).", count: 4))
                await session.fixture.pump()
            }
            #expect(await session.fixture.settle { session.reachedTail(of: "After the jump 5.") })
            session.report("follow")
            #expect(TimelineFollowCounters.scrolls <= 13)
        }
    }

    /// The input that hung before this change: 30,000 rows with images, read upward and back with a
    /// mouse wheel, sends that jump to the bottom from far up while output arrives, then a window
    /// made short and tall again while following. Before, the main thread did not come back from
    /// one update pass (the watchdog stopped the run at 30 s, in the send step and in the short
    /// window step on separate runs).
    @Test func longSessionWithImagesSendsAndResizesWithoutAHang() async throws {
        try await withFullTimelineDetail {
            let session = try await Session(timeline: longMixedSession(turns: 6_000, imageEvery: 8))
            defer { session.close() }

            session.step("wheel up")
            for _ in 0..<30 { session.fixture.wheel(900); await session.fixture.pump(.milliseconds(12)) }
            session.report("wheel up")
            #expect(session.gap > 10_000)
            session.step("wheel down while streaming")
            for i in 0..<40 {
                session.fixture.wheel(-900)
                if i.isMultiple(of: 3) { session.text("\n\nchunk \(i)") }
                await session.fixture.pump(.milliseconds(12))
            }
            session.report("wheel down")

            for round in 0..<3 {
                session.step("far up, then send \(round)")
                session.fixture.move(to: CGFloat(round) * 50_000)
                await session.fixture.pump(.milliseconds(300))
                TimelineFollowCounters.scrolls = 0
                session.stream(["type": "user_message", "messageId": .string("sent-\(round)"), "text": "Sent."])
                for i in 0..<10 {
                    session.text("\n\nreply \(i)")
                    await session.fixture.pump(.milliseconds(16))
                }
                #expect(await session.fixture.settle { session.gap < 40 })
                session.report("send \(round)")
                // One jump and the corrections of the eleven events after it.
                #expect(TimelineFollowCounters.scrolls <= 13 * 11)
            }

            for height in [420.0, 300, 700, 380] {
                session.step("window \(Int(height)) points tall")
                session.fixture.view.frame = CGRect(x: 0, y: 0, width: 900, height: height)
                for i in 0..<5 {
                    session.text("\n\nresize \(height) \(i)")
                    await session.fixture.pump(.milliseconds(16))
                }
                #expect(await session.fixture.settle { session.gap < 40 })
                session.report("window \(Int(height))")
                #expect(TimelineFollowCounters.scrolls <= 13 * 5)
            }
        }
    }
}
