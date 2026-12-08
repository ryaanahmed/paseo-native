import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The history join: the whole conversation, fetched for find, the outline and the history window,
/// joined to the live tail the session holds. The offscreen cases mount the real views on a
/// 30,000-row history with a 200-row live tail and stream 8 batches while each reader is in use; the
/// expectations are on joins counted on the main thread, not on time.
@Suite(.serialized) @MainActor struct TimelineHistoryJoinTests {
    static let turns = 6_000
    static let tailRows = 200

    /// The whole conversation, as the daemon's history fetch returns it, and the live tail a session
    /// holds: its last 200 rows, with older history to load when `hasOlder`.
    static func conversation(hasOlder: Bool) -> (history: AgentTimeline, live: AgentTimeline) {
        let history = longMixedSession(turns: turns)
        let entries = Array(longMixedEntries(turns: turns).suffix(tailRows))
        var live = AgentTimeline()
        live.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries), "hasOlder": .bool(hasOlder),
                        "startCursor": ["seq": .number(Double(turns * 5 - tailRows))],
                        "endCursor": ["seq": .number(Double(turns * 5 - 1))]])
        return (history, live)
    }

    /// The joins made on the main thread while `body` runs, and the rows they read.
    static func mainThreadJoins(_ body: () async throws -> Void) async rethrows -> (joins: Int, rows: Int) {
        let count = AgentTimeline.MainThreadJoinCount()
        AgentTimeline.mainThreadJoinCount.withLock { $0 = count }
        defer { AgentTimeline.mainThreadJoinCount.withLock { $0 = nil } }
        try await body()
        return (count.joins, count.rows)
    }

    /// Pixels of `view` drawn in another colour than its top-left corner, sampled every other pixel.
    static func inkedPixels(_ view: NSView) throws -> Int {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let background = bitmap.colorAt(x: 0, y: 0)
        var inked = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) where bitmap.colorAt(x: x, y: y) != background {
                inked += 1
            }
        }
        return inked
    }

    static func descendants<T: NSView>(_ view: NSView, of type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, of: type) }
    }

    /// A session view on the live tail, given the whole history as the outline column's navigation
    /// gives it.
    @MainActor final class Session {
        let fixture: TimelineScrollFixture
        let history: AgentTimeline
        private var seq = TimelineHistoryJoinTests.turns * 5
        private var tools = 0
        /// What `distanceFromBottom` reads at the bottom: the clip view reaches under the composer.
        private(set) var bottom: CGFloat = 0

        init() async throws {
            let (history, live) = TimelineHistoryJoinTests.conversation(hasOlder: false)
            self.history = history
            fixture = try TimelineScrollFixture(timeline: live)
            _ = await fixture.settle(passes: 100) { false }
            bottom = fixture.distanceFromBottom
        }

        /// Points above the bottom, 0 at the bottom.
        var gap: CGFloat { fixture.distanceFromBottom - bottom }
        var live: AgentTimeline? { fixture.host.timelines[fixture.agent.id] }

        func stream(_ item: JSONValue) {
            _ = fixture.host.timelines[fixture.agent.id]?.applyStream(
                ["epoch": "fixture", "seq": .number(Double(seq)), "event": ["type": "timeline", "item": item]])
            seq += 1
        }

        /// A chunk of the reply being written: one live revision, no new row.
        func chunk(_ text: String) { stream(["type": "assistant_message", "text": .string(text)]) }

        /// A tool call and then a new reply row; returns the reply's row id.
        @discardableResult func reply(_ text: String) -> String {
            tools += 1
            stream(["type": "tool_call", "callId": .string("join-tool-\(tools)"), "name": "shell", "status": "completed",
                    "detail": ["type": "shell", "command": "ls", "output": "workspace", "exitCode": 0]])
            stream(["type": "assistant_message", "text": .string(text)])
            return live?.rows.last?.id ?? ""
        }

        /// The outline column's navigation: the history snapshot comes with a row to show.
        func navigate(to rowId: String) {
            NotificationCenter.default.post(name: .scrollToMessage, object: TimelineNavigationTarget(
                serverId: fixture.host.id, agentId: fixture.agent.id, rowId: rowId, snapshot: history))
        }

        /// Gives the session the history at its newest row, then follows the bottom again.
        func takeHistory() async {
            navigate(to: live?.rows.last?.id ?? "")
            await fixture.pump(.milliseconds(100))
            fixture.returnToLatest()
            _ = await fixture.settle(passes: 200) { gap < 32 }
        }

        func openFind() async {
            NotificationCenter.default.post(name: .findInSession, object: nil)
            _ = await fixture.settle(passes: 100) { findField != nil }
        }

        /// The find bar's text field, by its placeholder.
        var findField: NSTextField? {
            TimelineHistoryJoinTests.descendants(fixture.view, of: NSTextField.self).first {
                let placeholder = $0.placeholderString ?? ""
                return $0.isEditable && (placeholder.contains("查找") || placeholder.contains("Find"))
            }
        }

        /// Types `text` into the find bar, as the keyboard does.
        func typeInFind(_ text: String) throws {
            let field = try #require(findField)
            fixture.view.window?.makeFirstResponder(field)
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }

        /// Return in the find bar: the next match.
        func submitFind() throws {
            let editor = try #require(findField?.currentEditor() as? NSTextView)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        }

        /// The text that is exactly `text` is on screen with its top 20 points below the top, within 2.
        func landed(exactly text: String) -> Bool {
            guard let clip = fixture.scroll?.contentView else { return false }
            for view in fixture.replyViews where view.replyStorage.string == text {
                let frame = view.convert(view.bounds, to: clip)
                if frame.intersects(clip.bounds) { return abs(frame.minY - clip.bounds.minY - 20) <= 2 }
            }
            return false
        }

        func visible(_ text: String) -> Bool { fixture.visibleReply(text) != nil }

        /// 8 stream batches, each a chunk of the reply, with layout passes and a pause between them as
        /// a stream gives; returns the joins made on the main thread meanwhile.
        func streamEightBatches(_ label: String) async -> (joins: Int, rows: Int) {
            let counted = await TimelineHistoryJoinTests.mainThreadJoins {
                for i in 0..<8 {
                    chunk(" \(label) \(i)")
                    await fixture.pump(.milliseconds(60))
                }
                await fixture.pump(.milliseconds(200))
            }
            print("HISTORYJOIN \(label) batches=8 mainThreadJoins=\(counted.joins) mainThreadJoinRows=\(counted.rows) gap=\(Int(gap))")
            return counted
        }

        /// 8 stream batches as `streamEightBatches` makes them; returns the session view's body passes
        /// and the joins installed meanwhile.
        func countEightBatches(_ label: String) async -> (sessionBodies: Int, joins: Int) {
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            defer { TimelineScrollMetrics.active = nil }
            for i in 0..<8 {
                chunk(" \(label) \(i)")
                await fixture.pump(.milliseconds(60))
            }
            await fixture.pump(.milliseconds(200))
            let counts = (sessionBodies: metrics.count(of: "sessionBody"), joins: metrics.count(of: "joinInstalled"))
            print("HISTORYJOIN bodies \(label) batches=8 sessionBodies=\(counts.sessionBodies) joinsInstalled=\(counts.joins) findBarBodies=\(metrics.count(of: "findBarBody")) gap=\(Int(gap))")
            return counts
        }

        func close() { fixture.close() }
    }

    // MARK: The store

    /// A join that waits at a gate the test opens, and records each call and how many ran at once.
    final class JoinGate: @unchecked Sendable {
        private let condition = NSCondition()
        private var isOpen: Bool
        private var running = 0
        private var most = 0
        private var joinedLive: [Int?] = []

        init(open: Bool = false) { isOpen = open }

        /// The live revision of each join, in the order they began.
        var calls: [Int?] { condition.withLock { joinedLive } }
        var mostAtOnce: Int { condition.withLock { most } }

        func open() { condition.withLock { isOpen = true; condition.broadcast() } }
        func close() { condition.withLock { isOpen = false } }

        func join(_ history: AgentTimeline?, _ live: AgentTimeline?) -> AgentTimeline? {
            condition.withLock {
                joinedLive.append(live?.revision)
                running += 1
                most = max(most, running)
                let deadline = Date().addingTimeInterval(10)
                while !isOpen && condition.wait(until: deadline) {}
                running -= 1
            }
            return history?.includingLiveTail(live) ?? live
        }
    }

    /// A 200-row history and its last 20 rows as the live tail.
    static func smallConversation() -> (history: AgentTimeline, live: AgentTimeline) {
        let entries = longMixedEntries(turns: 40)
        var history = AgentTimeline()
        history.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries),
                           "startCursor": ["seq": 0], "endCursor": ["seq": 199]])
        var live = AgentTimeline()
        live.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(Array(entries.suffix(20))), "hasOlder": true,
                        "startCursor": ["seq": 180], "endCursor": ["seq": 199]])
        return (history, live)
    }

    static func stream(_ live: inout AgentTimeline, _ seq: Int, _ item: JSONValue) {
        _ = live.applyStream(["epoch": "fixture", "seq": .number(Double(seq)), "event": ["type": "timeline", "item": item]])
    }

    /// Rows by id and content revision, to compare two joins.
    static func shape(_ rows: [TimelineRow]?) -> [String] { (rows ?? []).map { "\($0.id)@\($0.revision)" } }

    /// Waits up to 5 s, in 5 ms steps, for `predicate`.
    static func until(_ predicate: () -> Bool) async -> Bool {
        for _ in 0..<1_000 {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate()
    }

    /// `joined` and `turnStarts` are the join and the filter of the inputs it was given.
    static func holds(_ cache: TimelineHistoryCache, _ history: AgentTimeline?, _ live: AgentTimeline?) -> Bool {
        let expected = history?.includingLiveTail(live) ?? live
        return shape(cache.joined?.rows) == shape(expected?.rows)
            && shape(cache.turnStarts) == shape(expected?.rows.filter { $0.item.startsTurn })
    }

    /// Inputs that arrive while a join runs wait, the newest replacing the rest; one join runs at a
    /// time, and inputs already joined start nothing.
    @Test func joinsTheNewestInputsOnceAndNeverTwoAtATime() async {
        var (history, live) = Self.smallConversation()
        let gate = JoinGate()
        let cache = TimelineHistoryCache(join: gate.join)
        cache.update(history: history, live: live)
        #expect(await Self.until { gate.calls.count == 1 })

        Self.stream(&live, 200, ["type": "assistant_message", "text": "superseded"])
        cache.update(history: history, live: live)
        Self.stream(&live, 201, ["type": "assistant_message", "text": " newest"])
        cache.update(history: history, live: live)
        cache.update(history: history, live: live)
        #expect(cache.joined == nil, "nothing is installed while the first join runs")

        gate.open()
        #expect(await Self.until { Self.holds(cache, history, live) })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(gate.calls == [gate.calls.first!, live.revision], "the superseded inputs were dropped: \(gate.calls)")
        #expect(gate.mostAtOnce == 1)

        cache.update(history: history, live: live)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(gate.calls.count == 2, "inputs already joined start nothing")
    }

    /// Stopping drops the join in flight and what waits; the next update joins again, after the
    /// stopped join ends.
    @Test func stopDropsTheJoinInFlight() async {
        var (history, live) = Self.smallConversation()
        let gate = JoinGate(open: true)
        let cache = TimelineHistoryCache(join: gate.join)
        cache.update(history: history, live: live)
        #expect(await Self.until { Self.holds(cache, history, live) })
        let first = Self.shape(cache.joined?.rows)

        gate.close()
        Self.stream(&live, 200, ["type": "assistant_message", "text": "while stopping"])
        cache.update(history: history, live: live)
        #expect(await Self.until { gate.calls.count == 2 })
        cache.stop()
        gate.open()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(Self.shape(cache.joined?.rows) == first, "a stopped join is not installed")
        #expect(gate.calls.count == 2)

        // A reader opens again on the same inputs while a stopped join still runs: it waits, then joins.
        gate.close()
        Self.stream(&live, 201, ["type": "assistant_message", "text": " again"])
        cache.update(history: history, live: live)
        #expect(await Self.until { gate.calls.count == 3 })
        cache.stop()
        cache.update(history: history, live: live)
        gate.open()
        #expect(await Self.until { Self.holds(cache, history, live) })
        #expect(gate.calls.count == 4)
        #expect(gate.mostAtOnce == 1)
    }

    /// A reply's text leaves the turn starts as they were, so the outline is not told of a change; a
    /// new prompt changes them.
    @Test func turnStartsChangeOnlyWithATurn() async {
        var (history, live) = Self.smallConversation()
        let cache = TimelineHistoryCache()
        cache.update(history: history, live: live)
        #expect(await Self.until { Self.holds(cache, history, live) })

        final class Flag: @unchecked Sendable { var raised = false }
        func watch() -> Flag {
            let flag = Flag()
            withObservationTracking { _ = cache.turnStarts } onChange: { flag.raised = true }
            return flag
        }
        let text = watch()
        Self.stream(&live, 200, ["type": "assistant_message", "text": "more text"])
        cache.update(history: history, live: live)
        #expect(await Self.until { Self.holds(cache, history, live) })
        #expect(!text.raised, "a reply's text does not reassign the turn starts")

        let prompt = watch()
        Self.stream(&live, 201, ["type": "user_message", "messageId": "new-prompt", "text": "Another turn."])
        cache.update(history: history, live: live)
        #expect(await Self.until { Self.holds(cache, history, live) })
        #expect(prompt.raised)
        #expect(cache.turnStarts.last?.id == "new-prompt")
    }

    /// Without a history snapshot the join is the live timeline; a session switch drops the join.
    @Test func withoutHistoryTheJoinIsTheLiveTimeline() async {
        let (_, live) = Self.smallConversation()
        let cache = TimelineHistoryCache()
        cache.update(history: nil, live: live)
        #expect(await Self.until { Self.holds(cache, nil, live) })
        #expect(cache.joined?.revision == live.revision)
        cache.reset()
        #expect(cache.joined == nil && cache.turnStarts.isEmpty)
    }

    /// A jump uses the stored join when it holds the row, and joins once, then, for a row that
    /// arrived after it.
    @Test func aJumpJoinsOnlyForARowTheStoredJoinLacks() async throws {
        var (history, live) = Self.smallConversation()
        let gate = JoinGate(open: true)
        let cache = TimelineHistoryCache(join: gate.join)
        cache.update(history: history, live: live)
        #expect(await Self.until { Self.holds(cache, history, live) })

        let old = try #require(history.rows.first?.id)
        #expect(cache.window(around: old, history: history, live: live)?.window.rows.contains { $0.id == old } == true)
        #expect(gate.calls.count == 1)

        Self.stream(&live, 200, ["type": "tool_call", "callId": "late", "name": "shell", "status": "completed",
                                 "detail": ["type": "shell", "command": "ls", "output": "x", "exitCode": 0]])
        let late = try #require(live.rows.last?.id)
        let found = try #require(cache.window(around: late, history: history, live: live))
        #expect(found.window.rows.contains { $0.id == late })
        #expect(Self.shape(found.source.rows) == Self.shape(history.includingLiveTail(live).rows))
        #expect(gate.calls.count == 2)
        #expect(cache.window(around: "missing", history: history, live: live) == nil)
    }

    // MARK: The session view

    /// Find open, empty, while the session streams and follows the bottom: the join leaves the main
    /// thread, and follow still holds the bottom.
    @Test func findOpenWhileStreamingJoinsOffTheMainThread() async throws {
        let s = try await Session()
        defer { s.close() }
        await s.takeHistory()
        await s.openFind()
        #expect(s.findField != nil, "the find bar is drawn")
        _ = await s.fixture.settle(passes: 100) { s.gap < 32 }

        let counted = await s.streamEightBatches("find")
        #expect(counted.joins == 0, "\(counted.joins) joins of \(counted.rows) rows on the main thread")
        #expect(s.gap < 32, "follow holds the bottom with find open: gap \(s.gap)")
        #expect(s.fixture.reading.historyWindow == nil)
    }

    /// A join that finishes while find is open, or while a history window shows, redraws what reads the
    /// join (the find bar, the history window's edges) and not the session view: the session view runs
    /// as many passes per stream batch as it does with no reader open, however many joins finish.
    @Test func aFinishedJoinDoesNotRunTheSessionView() async throws {
        let s = try await Session()
        defer { s.close() }
        await s.takeHistory()
        let plain = await s.countEightBatches("no reader")

        s.navigate(to: "seq-\(3001 * 5 + 3)")
        _ = await s.fixture.settle(passes: 300) { s.fixture.reading.historyWindow != nil && s.landed(exactly: "Turn 3001 is ready.") }
        await s.fixture.pump(.milliseconds(200))
        let window = await s.countEightBatches("history window")
        #expect(window.joins > 0, "joins finished while the history window showed")
        #expect(window.sessionBodies <= plain.sessionBodies,
                "session view passes with the history window \(window.sessionBodies), with no reader \(plain.sessionBodies), joins \(window.joins)")

        s.fixture.returnToLatest()
        _ = await s.fixture.settle(passes: 300) { s.fixture.reading.historyWindow == nil && s.gap < 32 }
        await s.openFind()
        _ = await s.fixture.settle(passes: 100) { s.gap < 32 }
        await s.fixture.pump(.milliseconds(200))
        let find = await s.countEightBatches("find open")
        #expect(find.joins > 0, "joins finished while find was open")
        #expect(find.sessionBodies <= plain.sessionBodies,
                "session view passes with find open \(find.sessionBodies), with no reader \(plain.sessionBodies), joins \(find.joins)")
    }

    /// Find with a query: the match in the history opens the history window and lands; a new reply
    /// that matches becomes the last match within a join and is shown; Return steps back to the first.
    @Test func findStepsLandAndFollowNewReplies() async throws {
        let s = try await Session()
        defer { s.close() }
        await s.takeHistory()
        await s.openFind()
        let old = "Turn 3001 is ready."
        try s.typeInFind("turn 3001 is ready")
        let opened = await s.fixture.settle(passes: 300) { s.fixture.reading.historyWindow != nil && s.landed(exactly: old) }
        #expect(opened, "the match in the history lands: \(s.fixture.geometrySummary)")

        let fresh = "Turn 3001 is ready again."
        s.reply(fresh)
        let followed = await s.fixture.settle(passes: 300) { s.fixture.reading.historyWindow == nil && s.visible(fresh) }
        #expect(followed, "the new matching reply becomes the current match: \(s.fixture.geometrySummary)")

        try s.submitFind()
        let stepped = await s.fixture.settle(passes: 300) { s.fixture.reading.historyWindow != nil && s.landed(exactly: old) }
        #expect(stepped, "Return steps to the first match and lands: \(s.fixture.geometrySummary)")
    }

    /// A history window on screen while the session streams: the join for its edges leaves the main
    /// thread. Returning to latest, and an epoch change while the window is open, both end on the
    /// live tail.
    @Test func historyWindowWhileStreamingJoinsOffTheMainThread() async throws {
        let s = try await Session()
        defer { s.close() }
        let old = "Turn 3001 is ready."
        s.navigate(to: "seq-\(3001 * 5 + 3)")
        let opened = await s.fixture.settle(passes: 300) { s.fixture.reading.historyWindow != nil && s.landed(exactly: old) }
        #expect(opened, "the navigation opens the history window and lands: \(s.fixture.geometrySummary)")

        let counted = await s.streamEightBatches("history")
        #expect(counted.joins == 0, "\(counted.joins) joins of \(counted.rows) rows on the main thread")
        #expect(s.fixture.reading.historyWindow != nil && s.landed(exactly: old), "the history window stays where it was read")

        s.fixture.returnToLatest()
        let back = await s.fixture.settle(passes: 300) { s.fixture.reading.historyWindow == nil && s.gap < 32 }
        #expect(back, "return to latest: \(s.fixture.geometrySummary)")

        // An epoch change while the history window is open drops the window and the history.
        s.navigate(to: "seq-\(3001 * 5 + 3)")
        _ = await s.fixture.settle(passes: 300) { s.fixture.reading.historyWindow != nil }
        let tail = Array(longMixedEntries(turns: Self.turns).suffix(40))
        s.fixture.host.timelines[s.fixture.agent.id]?.applyPage(
            ["direction": "tail", "epoch": "fixture-restarted", "entries": .array(tail),
             "startCursor": ["seq": .number(Double(Self.turns * 5 - 40))], "endCursor": ["seq": .number(Double(Self.turns * 5 - 1))]])
        let reset = await s.fixture.settle(passes: 300) { s.fixture.reading.historyWindow == nil }
        #expect(reset, "an epoch change returns to the live tail")
    }

    /// A jump to a row that arrived after the last finished join still lands: the session joins once,
    /// on the main thread, because the jump asks for a row the stored join does not hold.
    @Test func jumpToARowAfterTheLastJoinLands() async throws {
        let s = try await Session()
        defer { s.close() }
        // A history window makes the join run; returning to latest ends it.
        s.navigate(to: "seq-\(3001 * 5 + 3)")
        _ = await s.fixture.settle(passes: 300) { s.fixture.reading.historyWindow != nil }
        await s.fixture.pump(.milliseconds(200))
        s.fixture.returnToLatest()
        _ = await s.fixture.settle(passes: 300) { s.fixture.reading.historyWindow == nil && s.gap < 32 }

        let text = "A reply after the last join."
        var landed = false
        let counted = try await Self.mainThreadJoins {
            let id = s.reply(text)
            s.fixture.jump(to: id)
            landed = await s.fixture.settle(passes: 300) { s.visible(text) }
            #expect(s.fixture.reading.historyWindow == nil)
            try #require(id.hasPrefix("seq-"))
        }
        print("HISTORYJOIN jumpAfterJoin mainThreadJoins=\(counted.joins) mainThreadJoinRows=\(counted.rows)")
        #expect(landed, "the jump lands: \(s.fixture.geometrySummary)")
        #expect(counted.joins == 1, "one join, for the row the stored join lacks")
    }

    // MARK: The outline popover

    /// The popover's content, drawn on its own: presenting the popover would open a window. It lists
    /// every sent message of the whole conversation from the stored turn starts.
    @Test func outlinePopoverDrawsTheSentMessages() async throws {
        let (history, live) = Self.conversation(hasOlder: false)
        let cache = TimelineHistoryCache()
        cache.update(history: history, live: live)
        #expect(await Self.until { cache.joined != nil })
        let sent = cache.turnStarts.filter { if case .userMessage = $0.item { true } else { false } }
        #expect(sent.count == Self.turns)

        let frame = CGRect(x: 0, y: 0, width: 380, height: 460)
        let window = offscreenWindow(contentRect: frame, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: SessionOutline(history: cache, loading: false) { _ in })
        view.sizingOptions = []
        window.contentView = view
        view.frame = frame
        for _ in 0..<10 {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        }
        let inked = try Self.inkedPixels(view)
        print("HISTORYJOIN outlinePopover sent=\(sent.count) inkedPixels=\(inked)")
        #expect(inked > 500, "the popover draws its rows")
    }

    // MARK: The outline column

    /// The outline column on a session with older history: it lists every turn of the whole
    /// conversation and follows a new prompt, and neither the join nor its filter runs on the main
    /// thread per stream batch.
    @Test func outlineColumnWhileStreamingJoinsAndFiltersOffTheMainThread() async throws {
        let (history, live) = Self.conversation(hasOlder: true)
        let host = HostStore(offer: .direct(serverId: "outline-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "Fixture", clientId: "test", appVersion: "test")
        let agent = try #require(Agent(["id": "outline-session", "status": "running", "title": "Fixture", "cwd": "/test"]))
        host.agents[agent.id] = agent
        host.timelines[agent.id] = live
        let expected = history.includingLiveTail(live).rows.filter { $0.item.startsTurn }.count

        let frame = CGRect(x: 0, y: 0, width: 320, height: 700)
        let window = offscreenWindow(contentRect: frame, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: OutlineColumn(host: host, agentId: agent.id, fetchHistory: { _ in history }))
        view.sizingOptions = []
        window.contentView = view
        view.frame = frame
        func pump(_ passes: Int = 6) async {
            for _ in 0..<passes {
                view.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        func listed() -> Int { Self.descendants(view, of: NSTableView.self).first?.numberOfRows ?? -1 }
        func settle(_ predicate: () -> Bool) async -> Bool {
            for _ in 0..<300 {
                await pump(1)
                if predicate() { return true }
            }
            return false
        }
        #expect(await settle { listed() == expected }, "the column lists every turn: \(listed()) of \(expected)")
        #expect(try Self.inkedPixels(view) > 500, "the column draws its rows")

        var seq = Self.turns * 5
        func stream(_ item: JSONValue) {
            _ = host.timelines[agent.id]?.applyStream(
                ["epoch": "fixture", "seq": .number(Double(seq)), "event": ["type": "timeline", "item": item]])
            seq += 1
        }
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        let counted = await Self.mainThreadJoins {
            for i in 0..<8 {
                stream(["type": "assistant_message", "text": .string(" outline \(i)")])
                await pump()
            }
            await pump(20)
        }
        TimelineScrollMetrics.active = nil
        let filtered = metrics.count(of: "turnStartRows")
        print("HISTORYJOIN outlineColumn batches=8 mainThreadJoins=\(counted.joins) mainThreadJoinRows=\(counted.rows) mainThreadFilterRows=\(filtered)")
        #expect(counted.joins == 0, "\(counted.joins) joins of \(counted.rows) rows on the main thread")
        #expect(filtered == 0, "\(filtered) rows filtered for turn starts on the main thread")

        stream(["type": "user_message", "messageId": "outline-new-prompt", "text": "A new prompt while the column shows."])
        #expect(await settle { listed() == expected + 1 }, "a new prompt joins the column: \(listed()) of \(expected + 1)")
    }
}
