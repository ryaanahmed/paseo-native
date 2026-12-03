import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import Paseo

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
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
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
        reading.renderStartID = "user-2760"
        reading.offset = 400

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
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
        print("SCROLL timelineView rows=3000 revealed=240 layout24=\(layout)")
    }

    private func mixedHistory() -> AgentTimeline {
        let image = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "App/Resources/Assets.xcassets/AppIcon.appiconset/icon-mac-512.png")
        let code = (0..<100).map { "let result\($0) = try await workspace.read(path: \"Sources/Module\($0).swift\")" }
            .joined(separator: "\n")
        let output = (0..<200).map { "[\($0)/200] Compile Swift module and verify object symbols" }.joined(separator: "\n")
        var entries: [JSONValue] = []
        for turn in 0..<440 {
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

    @Test func scrollRevealedMixedHistory() async throws {
        let host = HostStore(offer: .direct(serverId: "mixed-scroll-test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "Fixture", clientId: "test", appVersion: "test")
        let agent = try #require(Agent(["id": "mixed-session", "status": "running", "title": "Fixture", "cwd": "/test"]))
        let timeline = mixedHistory()
        host.agents[agent.id] = agent
        host.timelines[agent.id] = timeline
        let model = AppModel(testHosts: [host])
        let reading = TimelineReadingState()
        reading.hasPosition = true
        reading.atBottom = false
        reading.restoreOnNextAppearance = true
        reading.firstRowID = timeline.rows.first?.id
        reading.renderStartID = "prompt-0"
        reading.offset = 750
        let detailKey = "timelineDetail"
        let oldDetail = AppDefaults.store.object(forKey: detailKey)
        AppDefaults.store.set(TimelineDetail.full.rawValue, forKey: detailKey)
        defer { AppDefaults.store.set(oldDetail, forKey: detailKey) }
        let items = DisplayItem.build(timeline.rows, lastTurnActive: true, collapse: false, separateReasoning: true)
        #expect(items.count >= 2000)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: AgentView(host: host, agentId: agent.id, workspace: nil, reading: reading)
            .environment(model).environment(\.colorScheme, .light))
        view.sizingOptions = []
        let clock = ContinuousClock()
        let initial = TimelineScrollMetrics()
        TimelineScrollMetrics.active = initial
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
        let originalOffset = scroll.contentView.bounds.minY
        for step in 1...16 {
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            let streaming = step > 8
            if streaming {
                host.timelines[agent.id]?.applyStream(chunk(2200 + step - 9))
            }
            let duration = clock.measure {
                scroll.contentView.scroll(to: CGPoint(x: 0, y: originalOffset + CGFloat(step) * 300))
                scroll.reflectScrolledClipView(scroll.contentView)
                view.layoutSubtreeIfNeeded()
            }
            // Include work queued when the clip view moves, without adding the sleep to layout time.
            try await Task.sleep(for: .milliseconds(20))
            let settledLayout = clock.measure { view.layoutSubtreeIfNeeded() }
            print("SCROLL mixed step=\(step) streaming=\(streaming) layout=\(duration + settledLayout) \(metrics.summary)")
        }
        #expect(scroll.contentView.bounds.minY > originalOffset + 4000)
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
