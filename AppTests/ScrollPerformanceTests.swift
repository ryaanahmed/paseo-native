import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

@Suite(.serialized) @MainActor struct ScrollPerformanceTests {
    private func scrollViews(_ view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }

    @Test func concentratedSidebarScroll() async throws {
        let host = HostStore(offer: .direct(serverId: "scroll-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "Fixture", clientId: "test", appVersion: "test")
        let model = AppModel(testHosts: [host])
        model.grouping = .project
        model.sort = .created
        model.search = "workspace"
        func agent(_ i: Int, status: String) throws -> Agent {
            try #require(Agent(["id": .string("agent-\(i)"), "workspaceId": .string("workspace-\(i)"),
                                "cwd": "/test/project", "title": .string("Workspace \(i)"), "status": .string(status),
                                "createdAt": .string(Date(timeIntervalSince1970: Double(i)).ISO8601Format())]))
        }
        for i in 0..<400 { host.agents["agent-\(i)"] = try agent(i, status: "idle") }
        #expect(model.groups.first?.rows.count == 400)
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 800),
                              styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: SidebarView(showSettings: .constant(false), showAddHost: .constant(false))
            .environment(model).environment(\.colorScheme, .light))
        view.sizingOptions = []
        SidebarLayoutCounters.rowCount = 0
        let clock = ContinuousClock()
        let initialLayout = clock.measure {
            window.contentView = view
            view.frame = NSRect(x: 0, y: 0, width: 300, height: 800)
            view.layoutSubtreeIfNeeded()
        }
        let initialRows = SidebarLayoutCounters.rowCount
        let scroll = try #require(scrollViews(view).first { ($0.documentView?.frame.height ?? 0) > 2000 })
        var layout = Duration.zero
        var projection = Duration.zero
        for i in 0..<12 {
            let updated = try agent(i, status: "running")
            projection += clock.measure {
                host.agents[updated.id] = updated
                _ = model.groups
                _ = model.sidebarSessionIndex()
                _ = model.sidebarUnreadIndex()
            }
            // Let SwiftUI process the agent update before measuring the scroll layout.
            await Task.yield()
            layout += clock.measure {
                scroll.contentView.scroll(to: CGPoint(x: 0, y: CGFloat(i + 1) * 380))
                scroll.reflectScrolledClipView(scroll.contentView)
                view.layoutSubtreeIfNeeded()
            }
        }
        #expect(initialRows > 0)
        #expect(initialRows < 100)
        #expect(scroll.contentView.bounds.minY > 4000)
        print("SCROLL sidebar workspaces=400 initial=\(initialLayout) initialRows=\(initialRows) projection12=\(projection) layout12=\(layout) rowsBuilt=\(SidebarLayoutCounters.rowCount)")
    }

    private func longHistory() -> AgentTimeline {
        let entries: [JSONValue] = (0..<3000).map { i in
            let item: JSONValue = i.isMultiple(of: 2)
                ? ["type": "user_message", "text": "Inspect the workspace.", "messageId": .string("user-\(i)")]
                : ["type": "assistant_message", "text": "The workspace contains **the implementation** and its tests."]
            return ["seqStart": .number(Double(i)), "seqEnd": .number(Double(i)), "item": item]
        }
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries),
                            "startCursor": ["seq": 0], "endCursor": ["seq": 2999]])
        return timeline
    }

    private func chunk(_ sequence: Int) -> JSONValue {
        ["epoch": "fixture", "seq": .number(Double(sequence)), "event": ["type": "timeline",
            "item": ["type": "assistant_message", "text": " More output."]]]
    }

    @Test func longTimelineStream() throws {
        var timeline = longHistory()
        let events = (3000..<3300).map(chunk)
        let cache = DisplayItemCache()
        let clock = ContinuousClock()
        let initial = cache.items(timeline, lastTurnActive: true, collapse: true, separateReasoning: true)
        #expect(initial.count == 3000)
        let visibleIDs = initial.suffix(10).map(\.id)
        var reduce = Duration.zero
        var derive = Duration.zero
        var visibility = Duration.zero
        var items = initial
        for event in events {
            reduce += clock.measure { _ = timeline.applyStream(event) }
            derive += clock.measure { items = cache.items(timeline, lastTurnActive: true, collapse: true, separateReasoning: true) }
            visibility += clock.measure { _ = cache.firstVisibleID(in: visibleIDs) }
        }
        #expect(timeline.endSeq == 3299)
        #expect(items.map(\.id) == initial.map(\.id))
        guard case .row(let row, _, _) = try #require(items.last),
              case .assistantMessage(let text, _) = row.item else {
            Issue.record("Expected the streamed assistant row")
            return
        }
        #expect(text.hasSuffix(String(repeating: " More output.", count: 300)))
        #expect(cache.firstVisibleID(in: visibleIDs) == visibleIDs.first)
        print("SCROLL timeline rows=3000 chunks=300 reduce=\(reduce) derive=\(derive) visibility=\(visibility)")
    }

    @Test func readingTimelineWhileStreaming() async throws {
        let host = HostStore(offer: .direct(serverId: "scroll-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "Fixture", clientId: "test", appVersion: "test")
        let agent = try #require(Agent(["id": "session", "status": "running", "title": "Fixture", "cwd": "/test"]))
        host.agents[agent.id] = agent
        host.timelines[agent.id] = longHistory()
        let model = AppModel(testHosts: [host])
        let reading = TimelineReadingState()
        reading.hasPosition = true
        reading.atBottom = false
        reading.restoreOnNextAppearance = true
        reading.firstRowID = "user-0"
        reading.anchor = TimelineReadingAnchor(id: "user-2890", top: TimelineLanding.inset)

        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: AgentView(host: host, agentId: agent.id, workspace: nil, reading: reading)
            .environment(model).environment(\.colorScheme, .light))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        view.layoutSubtreeIfNeeded()
        let scroll = try #require(scrollViews(view).first { ($0.documentView?.frame.height ?? 0) > 5000 })
        let clock = ContinuousClock()
        var layout = Duration.zero
        for i in 0..<24 {
            host.timelines[agent.id]?.applyStream(chunk(3000 + i))
            await Task.yield()
            layout += clock.measure {
                scroll.contentView.scroll(to: CGPoint(x: 0, y: CGFloat(i + 1) * 300))
                scroll.reflectScrolledClipView(scroll.contentView)
                view.layoutSubtreeIfNeeded()
            }
        }
        #expect(scroll.contentView.bounds.minY > 5000)
        #expect(host.timelines[agent.id]?.endSeq == 3023)
        print("SCROLL timelineView rows=3000 revealed=3000 layout24=\(layout)")
    }

    private func mixedHistory(turns: Int) -> AgentTimeline {
        let image = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "App/Resources/Assets.xcassets/AppIcon.appiconset/icon-mac-512.png")
        let code = (0..<100).map { "let result\($0) = try await workspace.read(path: \"Sources/Module\($0).swift\")" }
            .joined(separator: "\n")
        let output = (0..<200).map { "[\($0)/200] Compile Swift module and verify object symbols" }.joined(separator: "\n")
        var entries: [JSONValue] = []
        for turn in 0..<turns {
            let rich = turn.isMultiple(of: 10)
            let reply = rich ? """
                ## Workspace inspection \(turn)

                \(String(repeating: "The **workspace** contains a module and its integration tests. Review the call sites before changing the file reader. ", count: 12))

                1. Read the workspace package.
                2. Compare the `read` callers.
                3. Run the focused tests.

                | Target | Status |
                | --- | --- |
                | App | Ready |
                | Integration | Pending |

                ```swift
                \(code)
                ```

                ![Workspace preview](\(image.absoluteString))
                """ : "The **workspace** contains the module and its tests. Turn \(turn) is ready."
            let items: [JSONValue] = [
                ["type": "user_message", "messageId": .string("prompt-\(turn)"), "text": "Inspect the workspace."],
                ["type": "reasoning", "text": "Check the package first.\nThen follow its callers and find the test entry point."],
                ["type": "tool_call", "callId": .string("build-\(turn)"), "name": "shell", "status": "completed",
                 "detail": ["type": "shell", "command": "swift build", "output": .string(output), "exitCode": 0]],
                ["type": "assistant_message", "text": .string(reply)],
                ["type": "assistant_message", "text": "I’ll check the focused tests next."]
            ]
            for item in items {
                let seq = JSONValue.number(Double(entries.count))
                entries.append(["seqStart": seq, "seqEnd": seq, "item": item])
            }
        }
        var result = AgentTimeline()
        result.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries),
                          "startCursor": ["seq": 0], "endCursor": ["seq": .number(Double(entries.count - 1))]])
        return result
    }

    @Test(arguments: [440, 2_000]) func scrollRevealedMixedHistory(turns: Int) async throws {
        let host = HostStore(offer: .direct(serverId: "mixed-scroll-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "Fixture", clientId: "test", appVersion: "test")
        let agent = try #require(Agent(["id": "mixed-session", "status": "running", "title": "Fixture", "cwd": "/test"]))
        let timeline = mixedHistory(turns: turns)
        host.agents[agent.id] = agent
        host.timelines[agent.id] = timeline
        let model = AppModel(testHosts: [host])
        let reading = TimelineReadingState()
        reading.hasPosition = true
        reading.atBottom = false
        reading.restoreOnNextAppearance = true
        reading.firstRowID = timeline.rows.first?.id
        // The window mounted around this row leaves the 2,400 points the steps below scroll.
        let anchorID = "prompt-\(turns / 2)"
        reading.anchor = TimelineReadingAnchor(id: anchorID, top: TimelineLanding.inset)
        let detailKey = "timelineDetail"
        let oldDetail = AppDefaults.store.object(forKey: detailKey)
        AppDefaults.store.set(TimelineDetail.full.rawValue, forKey: detailKey)
        defer { AppDefaults.store.set(oldDetail, forKey: detailKey) }
        let items = DisplayItem.build(timeline.rows, lastTurnActive: true, collapse: false, separateReasoning: true)
        #expect(items.count >= 2000)

        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: AgentView(host: host, agentId: agent.id, workspace: nil, reading: reading)
            .environment(model).environment(\.colorScheme, .light))
        view.sizingOptions = []
        let clock = ContinuousClock()
        let initial = TimelineScrollMetrics()
        TimelineScrollMetrics.active = initial
        TimelineFollowCounters.log = []
        defer { TimelineScrollMetrics.active = nil }
        let mount = clock.measure {
            window.contentView = view
            view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
            view.layoutSubtreeIfNeeded()
        }
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()
        let scroll = try #require(scrollViews(view).first { ($0.documentView?.frame.height ?? 0) > 5000 })
        print("SCROLL mixed initial revealed=\(items.count) mount=\(mount) \(initial.summary)")
        #expect(initial.rows > 0 && initial.rows < 150)
        guard turns == 440 else { return }
        // Let restore finish and release its scroll position before moving the clip directly.
        // A wheel nudge here can schedule a window extension during the measured scrolls.
        let landing = "landed \(anchorID) "
        var restored = false
        for _ in 0..<300 {
            view.layoutSubtreeIfNeeded()
            if TimelineFollowCounters.log.contains(where: { $0.hasPrefix(landing) }) {
                restored = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(restored, "Restore must finish before measuring scrolls. \(TimelineFollowCounters.log)")
        let originalOffset = scroll.contentView.bounds.minY

        func wheel(_ points: Int32) throws -> NSEvent {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                            wheelCount: 1, wheel1: -points, wheel2: 0, wheel3: 0))
            return try #require(NSEvent(cgEvent: event))
        }
        let scrollStep = try wheel(300)
        var streamingOffset: CGFloat?
        for step in 1...16 {
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            let streaming = step > 8
            if streaming {
                _ = host.timelines[agent.id]?.applyStream(chunk(turns * 5 + step - 9))
            }
            let duration = clock.measure {
                if streaming {
                    scroll.scrollWheel(with: scrollStep)
                } else {
                    scroll.contentView.scroll(to: CGPoint(x: 0, y: originalOffset + CGFloat(step) * 300))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
                view.layoutSubtreeIfNeeded()
            }
            // SwiftUI can process wheel movement on the next main-queue turn.
            let yield = clock.now
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            let queueDelay = yield.duration(to: clock.now)
            try await Task.sleep(for: .milliseconds(20))
            let settledLayout = clock.measure { view.layoutSubtreeIfNeeded() }
            let offset = scroll.contentView.bounds.minY
            print("SCROLL mixed step=\(step) streaming=\(streaming) layout=\(duration + settledLayout) yield=\(queueDelay) offset=\(offset) \(metrics.summary)")
            if step == 8 { #expect(abs(offset - originalOffset - 2400) < 64) }
            // The first streaming step can change the estimated height above the clip.
            // Measure further wheel movement from the corrected offset.
            if step == 9 { streamingOffset = offset }
        }
        let correctedOffset = try #require(streamingOffset)
        #expect(scroll.contentView.bounds.minY - correctedOffset > 1600)
    }

    private func navigationHistory() -> AgentTimeline {
        let entries: [JSONValue] = (0..<300).map { i in
            let seq = JSONValue.number(Double(1_000 + i))
            let name = "Anchor reply \(i)."
            let text = i.isMultiple(of: 11)
                ? name + String(repeating: "\n\nA long reply changes the estimated height when it comes into view.", count: 12)
                : name
            return ["seqStart": seq, "seqEnd": seq,
                    "item": ["type": "assistant_message", "messageId": .string("reply-\(i)"), "text": .string(text)]]
        }
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries),
                            "hasOlder": true, "startCursor": ["seq": 1_000], "endCursor": ["seq": 1_299]])
        return timeline
    }

    /// A reply that grows at the bottom stays followed. Judged by work, not time: the bottom comes
    /// into view within the fixture's 300 layout passes, follow issues a bounded number of scrolls
    /// for the change (one, and at most 12 corrections), and nothing waits on a wall-clock limit, so
    /// a busy Mac only makes the passes slower.
    @Test func lazyTimelineFollowsStreamingAtTheBottom() async throws {
        let session = try TimelineScrollFixture(timeline: navigationHistory())
        defer { session.close() }
        #expect(await session.settle { session.visibleReply("Anchor reply 299.") != nil })
        await session.pump()
        TimelineFollowCounters.scrolls = 0
        TimelineFollowCounters.log = []
        let growth = String(repeating: "\n\nStreaming paragraph grows the reply.", count: 24)
        _ = session.host.timelines[session.agent.id]?.applyStream([
            "epoch": "fixture", "seq": 1300, "event": ["type": "timeline", "item":
                ["type": "assistant_message", "text": .string(growth + "\n\nLive end marker.")]]
        ])
        let followed = await session.settle {
            guard session.visibleReply("Live end marker.") != nil,
                  let scroll = session.scroll, let document = scroll.documentView else { return false }
            return document.frame.height - scroll.contentView.bounds.maxY < 80
        }
        print("SCROLL follow followed=\(followed) passes=\(session.settledPasses) scrolls=\(TimelineFollowCounters.scrolls) \(session.geometrySummary) log=\(TimelineFollowCounters.log.suffix(16))")
        #expect(followed)
        #expect(TimelineFollowCounters.scrolls <= 13)
    }

    @Test func lazyTimelineFindsAnUnmountedReplyAndRestoresItsReadingPosition() async throws {
        let session = try TimelineScrollFixture(timeline: navigationHistory())
        defer { session.close() }
        #expect(await session.settle { session.visibleReply("Anchor reply 299.") != nil })
        #expect(session.replyViews.allSatisfy { !$0.replyStorage.string.hasPrefix("Anchor reply 99.") })
        let history = try #require(session.host.timelines[session.agent.id])
        let match = try #require(TimelineSearch.matches("anchor reply 99.", in: history.rows).first)
        // Find and outline both route the selected match through AgentView.showMessage.
        session.jump(to: match)
        #expect(await session.settle { session.visibleReply("Anchor reply 99.") != nil })
        // The landing runs a few ticks after the row shows. A reader's scroll would cancel it through
        // the scroll phase; the move below reports none, so it waits for the landing to end.
        await session.pump(.milliseconds(300))
        let scroll = try #require(session.scroll)
        session.move(to: scroll.contentView.bounds.minY + 83)
        #expect(await session.settle { session.visibleReply("Anchor reply 99.") != nil })
        let before = try #require(session.top(of: "Anchor reply 99."))
        _ = session.host.timelines[session.agent.id]?.applyStream([
            "epoch": "fixture", "seq": 1_300, "event": ["type": "timeline", "item":
                ["type": "assistant_message", "text": .string(String(repeating: "\n\nMore live output.", count: 30))]]
        ])
        try await Task.sleep(for: .milliseconds(100))
        session.view.layoutSubtreeIfNeeded()
        #expect(abs((session.top(of: "Anchor reply 99.") ?? 10_000) - before) < 8,
                "before=\(before) after=\(String(describing: session.top(of: "Anchor reply 99."))) \(session.geometrySummary) log=\(TimelineFollowCounters.log.suffix(30))")
        session.unmount()
        #expect(await session.settle { session.reading.hasPosition && session.reading.anchor != nil })
        session.reading.restoreOnNextAppearance = true
        session.mount()
        let restored = await session.settle {
            guard let top = session.top(of: "Anchor reply 99.") else { return false }
            return abs(top - before) < 8
        }
        if !restored {
            print("SCROLL restore before=\(before) after=\(String(describing: session.top(of: "Anchor reply 99."))) anchor=\(String(describing: session.reading.anchor)) restoredOffset=\(String(describing: session.scroll?.contentView.bounds.minY)) atBottom=\(session.reading.atBottom) \(session.geometrySummary) log=\(TimelineFollowCounters.log.suffix(20))")
        }
        #expect(restored)
    }

    /// A session whose last reply is taller than the viewport opens at the end of that reply, with the
    /// reply on screen: the stack's first estimate of the reply's height is far from its measured
    /// height, and the scroll view must not be left past the end of the document. Once for a long
    /// paragraph and once for a large table.
    @Test(arguments: ["paragraph", "table"])
    func sessionOpensAtTheEndOfAReplyTallerThanTheViewport(_ kind: String) async throws {
        // At the end of the reply, so the text view that holds it is on screen at the bottom.
        let marker = "Tall reply end."
        let body = kind == "table"
            ? "| " + (0..<8).map { "Column \($0)" }.joined(separator: " | ") + " |\n|" + String(repeating: " --- |", count: 8) + "\n"
                + (0..<60).map { row in "| " + (0..<8).map { "cell \(row)-\($0)" }.joined(separator: " | ") + " |" }.joined(separator: "\n")
            : String(repeating: "A long paragraph that wraps across many lines of the reading column and keeps going. ", count: 400)
        let entries: [JSONValue] = [
            ["seqStart": 1, "seqEnd": 1, "item": ["type": "user_message", "messageId": "question", "text": "Show me something tall."]],
            ["seqStart": 2, "seqEnd": 2, "item": ["type": "assistant_message", "messageId": "tall", "text": .string(body + "\n\n" + marker)]],
        ]
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries),
                            "hasOlder": false, "startCursor": ["seq": 1], "endCursor": ["seq": 2]])
        let session = try TimelineScrollFixture(timeline: timeline)
        defer { session.close() }
        func atEnd() -> Bool {
            guard let scroll = session.scroll else { return false }
            return abs(session.distanceFromBottom + scroll.contentInsets.bottom) < 32
        }
        let opened = await session.settle { session.visibleReply(marker) != nil && atEnd() }
        await session.pump(.milliseconds(300))
        print("SCROLL tall \(kind) opened=\(opened) \(session.geometrySummary) log=\(TimelineFollowCounters.log.suffix(12))")
        let replies = session.replyViews.compactMap { reply -> String? in
            guard let clip = session.scroll?.contentView else { return nil }
            let frame = reply.convert(reply.bounds, to: clip)
            return "\(reply.replyStorage.string.prefix(12))…\(reply.replyStorage.string.suffix(16))@\(Int(frame.minY))..\(Int(frame.maxY))"
        }
        // Measured 4 December 2026: the document stays taller than its content (7,368 points for
        // the paragraph with no reply view mounted at its end; 674 blank points below the table),
        // and SwiftUI's own geometry agrees with AppKit's, so the follow check reads the end of a
        // document whose end is empty. Not caused by the mounted window, which holds two items here.
        withKnownIssue("the stack's height estimate for one tall reply leaves the document too tall", isIntermittent: true) {
            #expect(opened && session.visibleReply(marker) != nil && atEnd(),
                    "\(kind): \(session.geometrySummary) replies=\(replies) log=\(TimelineFollowCounters.log.suffix(12))")
        }
    }

    /// An older page lands above the mounted window, which is keyed by its first item: the mounted
    /// ids do not change, no scroll is issued, and the reply being read does not move. Once with the
    /// window in the middle of the loaded rows and once with it at the first loaded row.
    @Test func lazyTimelineKeepsItsVisibleReplyWhenOlderRowsArrive() async throws {
        let session = try TimelineScrollFixture(timeline: navigationHistory())
        defer { session.close() }
        #expect(await session.settle { session.visibleReply("Anchor reply 299.") != nil })

        func olderPage(_ seqs: Range<Int>) {
            let older: [JSONValue] = seqs.map { i in
                ["seqStart": .number(Double(i)), "seqEnd": .number(Double(i)),
                 "item": ["type": "assistant_message", "text": .string(String(repeating: "Earlier paragraph.\n\n", count: i % 20 + 1))]]
            }
            session.host.timelines[session.agent.id]?.applyPage([
                "direction": "before", "epoch": "fixture", "entries": .array(older), "hasOlder": true,
                "startCursor": ["seq": .number(Double(seqs.lowerBound))], "endCursor": ["seq": .number(Double(seqs.upperBound - 1))]
            ])
        }

        func pageKeepsTheWindow(reading marker: String, page: Range<Int>) async throws {
            let before = try #require(session.top(of: marker))
            let mounted = session.display.mounted(session.reading.window).map(\.id)
            let lower = session.display.mountedRange.lowerBound
            TimelineFollowCounters.scrolls = 0
            olderPage(page)
            await session.pump(.milliseconds(300))
            #expect(session.display.mounted(session.reading.window).map(\.id) == mounted, "\(marker): the mounted rows")
            #expect(session.display.mountedRange.lowerBound == lower + page.count)
            #expect(TimelineFollowCounters.scrolls == 0, "\(marker): \(TimelineFollowCounters.log)")
            #expect(abs((session.top(of: marker) ?? 10_000) - before) < 2, "\(marker) moved from \(before) to \(String(describing: session.top(of: marker)))")
        }

        // The window in the middle of the loaded rows.
        session.jump(to: "seq-1044")
        #expect(await session.settle { session.visibleReply("Anchor reply 44.") != nil })
        await session.pump(.milliseconds(300))
        #expect(session.display.mountedRange.lowerBound > 0)
        try await pageKeepsTheWindow(reading: "Anchor reply 44.", page: 960..<1000)

        // The window at the first loaded row.
        session.jump(to: "seq-962")
        #expect(await session.settle { session.visibleReply("Earlier paragraph.") != nil })
        await session.pump(.milliseconds(300))
        #expect(session.display.mountedRange.lowerBound == 0)
        session.jump(to: "seq-1004")
        #expect(await session.settle { session.visibleReply("Anchor reply 4.") != nil })
        await session.pump(.milliseconds(300))
        #expect(session.display.mountedRange.lowerBound == 0)
        try await pageKeepsTheWindow(reading: "Anchor reply 4.", page: 920..<960)
    }

    @Test func lazyTimelineMeasuresVariableHeightAndCopiesSelectedReplyText() async throws {
        let session = try TimelineScrollFixture(timeline: navigationHistory())
        defer { session.close() }
        #expect(await session.settle { session.visibleReply("Anchor reply 299.") != nil })
        session.jump(to: "seq-1099")
        #expect(await session.settle { (session.visibleReply("Anchor reply 99.")?.frame.height ?? 0) > 300 })
        let reply = try #require(session.visibleReply("Anchor reply 99."))
        #expect(reply.isSelectable && !reply.isEditable)
        let selection = NSRange(location: 0, length: "Anchor reply 99.".utf16.count)
        let window = try #require(reply.window)
        #expect(window.makeFirstResponder(reply))
        reply.replySelectedRange = selection
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let types = reply.writablePasteboardTypes
        #expect(reply.writeSelection(to: pasteboard, types: types))
        let richText = pasteboard.data(forType: .rtf).flatMap { NSAttributedString(rtf: $0, documentAttributes: nil)?.string }
        #expect((pasteboard.string(forType: .string) ?? richText) == "Anchor reply 99.")
        let scroll = try #require(session.scroll)
        let offset = scroll.contentView.bounds.minY
        let height = try #require(scroll.documentView).frame.height
        session.move(to: offset + 50)
        #expect(await session.settle { session.visibleReply("Anchor reply 99.") != nil })
        #expect(reply.replySelectedRange == selection)
        #expect(abs(scroll.contentView.bounds.minY - offset) < 120)
        let newHeight = try #require(scroll.documentView).frame.height
        #expect(abs(newHeight - height) < height * 0.15)
    }

    @Test func lazyGalleryUsesAnOffscreenImageSourceAndTheMountedThumbnail() throws {
        let gallery = LightboxGallery()
        let timeline = mixedHistory(turns: 11)
        var items = DisplayItem.build(timeline.rows, lastTurnActive: false, collapse: false, separateReasoning: true)
        let offscreen = TimelineRow(id: "offscreen", turnId: nil, timestamp: nil,
            item: .assistantMessage(text: "![Older snapshot](/work/older.png)", messageId: nil),
            isStreaming: false, isPending: false)
        items.insert(.row(offscreen, footer: false), at: 0)
        let content = TimelineGalleryContent(reader: nil, detail: .full, expanded: [:], sent: [:], received: [:])
        let pages = content.pages(in: items)
        let selected = try #require(pages.last)
        gallery.timelinePages = { _ in pages }
        var thumbnail = selected
        thumbnail.placeholder = Image(systemName: "photo")
        gallery.register("mounted", page: thumbnail, frame: CGRect(x: 0, y: 60, width: 100, height: 100))
        let lightbox = try #require(gallery.item(startingAt: "mounted"))
        #expect(lightbox.pages.count == 2)
        #expect(lightbox.pages.first?.id == "local|/work/older.png")
        #expect(lightbox.pages.first?.source != nil)
        #expect(lightbox.pages[lightbox.index].placeholder != nil)
    }

    @Test func unchangedReplyReusesDocumentAndEditsInvalidateIt() {
        let cache = ReplyDocumentCache()
        var environment = EnvironmentValues()
        environment.colorScheme = .light
        let source = "The **workspace** is ready."
        let blocks = MarkdownBlock.parse(source)
        let initial = cache.document(blocks, query: "", environment: environment)
        #expect(cache.document(MarkdownBlock.parse(source), query: "", environment: environment).text === initial.text)

        let found = cache.document(blocks, query: "workspace", environment: environment)
        #expect(found.text !== initial.text)
        let range = (found.text.string as NSString).range(of: "workspace")
        #expect(found.text.attribute(.backgroundColor, at: range.location, effectiveRange: nil) != nil)

        environment.colorScheme = .dark
        let dark = cache.document(blocks, query: "workspace", environment: environment)
        #expect(dark.text !== found.text)
        let changed = cache.document(MarkdownBlock.parse(source + " Continue."), query: "workspace", environment: environment)
        #expect(changed.text.string.hasSuffix(" Continue."))
    }

    @Test func timelineCacheRefreshesEarlierRowsBetweenTextChunks() {
        let cache = DisplayItemCache()
        var timeline = AgentTimeline()
        let items: [JSONValue] = [
            ["type": "user_message", "messageId": "prompt", "text": "Inspect the workspace."],
            ["type": "tool_call", "callId": "shell", "name": "shell", "status": "running",
             "detail": ["type": "shell", "command": "ls"]],
            ["type": "user_message", "messageId": "follow-up", "text": "Continue."],
            ["type": "assistant_message", "text": "Initial reply."]
        ]
        let entries: [JSONValue] = items.enumerated().map { i, item in
            ["seqStart": .number(Double(i)), "seqEnd": .number(Double(i)), "item": item]
        }
        timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries), "endCursor": ["seq": 3]])
        _ = cache.items(timeline, lastTurnActive: true, collapse: true, separateReasoning: true)
        _ = timeline.applyStream(chunk(4))
        _ = cache.items(timeline, lastTurnActive: true, collapse: true, separateReasoning: true)

        _ = timeline.applyStream(["epoch": "fixture", "seq": 5, "event": ["type": "timeline", "item":
            ["type": "tool_call", "callId": "shell", "name": "shell", "status": "completed",
             "detail": ["type": "shell", "command": "ls", "output": "workspace"]]]])
        // Skip reading the cache until more text arrives, as SwiftUI does when several updates share one pass.
        _ = timeline.applyStream(chunk(6))
        let actual = cache.items(timeline, lastTurnActive: true, collapse: true, separateReasoning: true)
        let expected = DisplayItem.build(timeline.rows, lastTurnActive: true, collapse: true, separateReasoning: true)
        #expect(String(reflecting: actual) == String(reflecting: expected))
    }
}


@MainActor final class TimelineScrollFixture {
    let host: HostStore
    let agent: Agent
    let reading = TimelineReadingState()
    /// The session's display items, kept across mounts as `SessionDisplayCaches` keeps them.
    let display = DisplayItemCache()
    /// The session view's image gallery, read by the lightbox when it opens.
    let gallery = LightboxGallery()
    let view = NSHostingView(rootView: AnyView(EmptyView()))
    private let window: NSWindow
    private let model: AppModel
    private let frame = CGRect(x: 0, y: 0, width: 900, height: 700)

    init(timeline: AgentTimeline, draft: String? = nil, mountImmediately: Bool = true) throws {
        host = HostStore(offer: .direct(serverId: "lazy-scroll-test", endpoint: "localhost:1", useTls: false, password: nil),
                         label: "Fixture", clientId: "test", appVersion: "test")
        agent = try #require(Agent(["id": "virtual-timeline", "status": "running", "title": "Fixture", "cwd": "/test"]))
        host.agents[agent.id] = agent
        host.timelines[agent.id] = timeline
        model = AppModel(testHosts: [host])
        // The composer restores a saved draft when it appears.
        model.saveDraft(draft ?? "", for: agent.id)
        window = offscreenWindow(contentRect: frame, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        view.sizingOptions = []
        window.contentView = view
        view.frame = frame
        if mountImmediately { mount() }
    }

    var scroll: NSScrollView? { descendants(view, of: NSScrollView.self).first }
    var replyViews: [ReplyNativeTextView] { descendants(view, of: ReplyNativeTextView.self) }

    func visibleReply(_ marker: String) -> ReplyNativeTextView? {
        guard let clip = scroll?.contentView else { return nil }
        return replyViews.first {
            $0.replyStorage.string.contains(marker) && $0.convert($0.bounds, to: clip).intersects(clip.bounds)
        }
    }

    func top(of marker: String) -> CGFloat? {
        guard let clip = scroll?.contentView, let reply = visibleReply(marker) else { return nil }
        return reply.convert(reply.bounds, to: clip).minY - clip.bounds.minY
    }

    func jump(to id: String) {
        NotificationCenter.default.post(name: .scrollToMessage, object: id)
    }

    func returnToLatest() {
        model.keyboard.timeline(AgentRef(serverId: host.id, agentId: agent.id))?.bottom.request()
    }

    /// A scroll the keyboard asks of the session's timeline, as `g`, Space and the paging keys do.
    func keyScroll(_ move: TimelineKeyScrolls.Move) {
        model.keyboard.timeline(AgentRef(serverId: host.id, agentId: agent.id))?.scrolls.request(move)
    }

    func move(to offset: CGFloat) {
        guard let scroll else { return }
        scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Points between the bottom of the clip view and the end of the document.
    var distanceFromBottom: CGFloat {
        guard let scroll, let document = scroll.documentView else { return .infinity }
        return document.frame.height - scroll.contentView.bounds.maxY
    }

    var geometrySummary: String {
        guard let scroll, let document = scroll.documentView else { return "no scroll view" }
        let g = TimelineFollowCounters.geometry
        let all = descendants(view, of: NSScrollView.self)
        return "offset=\(Int(scroll.contentView.bounds.minY)) document=\(Int(document.frame.height)) fromBottom=\(Int(distanceFromBottom))"
            + " clip=\(Int(scroll.contentView.bounds.height)) insets=\(Int(scroll.contentInsets.top))/\(Int(scroll.contentInsets.bottom))"
            + " swiftUI=\(Int(g.offset))/\(Int(g.height))/\(Int(g.viewport)) scrollViews=\(all.count)"
    }

    /// A mouse wheel step without scroll phases; positive points move toward the top.
    func wheel(_ points: Int32) {
        guard let scroll, let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: points, wheel2: 0, wheel3: 0),
              let event = NSEvent(cgEvent: cg) else { return }
        scroll.scrollWheel(with: event)
    }

    /// The layout passes the last `settle` ran, counting the one where its condition held.
    private(set) var settledPasses = 0
    /// The longest the main thread was held by one of `pump`'s or `settle`'s layout passes, or by the
    /// tasks that ran between two of them (the gap less the 10 ms sleep). Reset by `resetHold()`.
    private(set) var longestHold: Duration = .zero
    private var lastPass: ContinuousClock.Instant?

    func resetHold() { longestHold = .zero; lastPass = nil }

    private func pass() {
        let start = ContinuousClock.now
        if let lastPass { longestHold = max(longestHold, lastPass.duration(to: start) - .milliseconds(10)) }
        view.layoutSubtreeIfNeeded()
        let end = ContinuousClock.now
        longestHold = max(longestHold, start.duration(to: end))
        lastPass = end
    }

    /// Runs one layout pass per 10 ms of `duration`, sleeping 10 ms after each so queued updates,
    /// tasks and scroll requests run. The passes are counted, not timed: on a busy Mac each pass
    /// takes longer, so the app's own timers get more time, never fewer passes.
    func pump(_ duration: Duration = .milliseconds(150)) async {
        let passes = max(1, Int(duration / .milliseconds(10)))
        for _ in 0..<passes {
            pass()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Lays out until `predicate` holds, for at most `passes` layout passes with a 10 ms sleep after
    /// each; 300 passes take about 3 s on an idle Mac. The judgment is the pass count, so a busy Mac
    /// does not fail a test that converges. The 120-second ceiling is not a judgment: it only stops
    /// a run that never converges from stalling the suite. A single pass that never returns is a
    /// hang, which `MainThreadWatchdog` reports where a test runs one.
    func settle(passes: Int = 300, _ predicate: () -> Bool) async -> Bool {
        let ceiling = ContinuousClock.now.advanced(by: .seconds(120))
        settledPasses = 0
        while settledPasses < passes && ContinuousClock.now < ceiling {
            pass()
            settledPasses += 1
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func mount() {
        view.rootView = AnyView(AgentView(host: host, agentId: agent.id, workspace: nil, reading: reading,
                                          displayCache: display, lightboxGallery: gallery).environment(model))
    }

    func unmount() { view.rootView = AnyView(EmptyView()) }
    func close() {
        window.close()
        // A draft saved for the fixture's session would be restored by the next fixture.
        model.saveDraft("", for: agent.id)
        model.flushDrafts()
    }

    private func descendants<T: NSView>(_ view: NSView, of: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, of: T.self) }
    }
}
