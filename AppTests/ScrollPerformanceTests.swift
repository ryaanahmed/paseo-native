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
