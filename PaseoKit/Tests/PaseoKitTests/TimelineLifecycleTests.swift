import Observation
import Synchronization
import Testing
@testable import PaseoKit

@Suite @MainActor struct TimelineLifecycleTests {
    @Test func observationTracksOneSessionAndTaskChipsIgnoreText() {
        let timelines = SessionTimelines()
        let timelineChanges = Atomic(0)
        let todoChanges = Atomic(0)
        withObservationTracking {
            _ = timelines["viewed"]
        } onChange: {
            _ = timelineChanges.add(1, ordering: .relaxed)
        }
        withObservationTracking {
            _ = timelines.latestTodos("viewed")
        } onChange: {
            _ = todoChanges.add(1, ordering: .relaxed)
        }

        var timeline = AgentTimeline()
        _ = timeline.applyStream(["event": ["type": "timeline", "item": ["type": "assistant_message", "text": "chunk"]]])
        timelines["other"] = timeline
        #expect(timelineChanges.load(ordering: .relaxed) == 0)
        #expect(todoChanges.load(ordering: .relaxed) == 0)

        // Establish the viewed timeline before observing task changes from text updates.
        timelines["viewed"] = timeline
        #expect(timelineChanges.load(ordering: .relaxed) == 1)
        withObservationTracking {
            _ = timelines.latestTodos("viewed")
        } onChange: {
            _ = todoChanges.add(1, ordering: .relaxed)
        }
        let changesBeforeText = todoChanges.load(ordering: .relaxed)
        _ = timeline.applyStream(["event": ["type": "timeline", "item": ["type": "assistant_message", "text": " more"]]])
        timelines["viewed"] = timeline
        #expect(todoChanges.load(ordering: .relaxed) == changesBeforeText)
        timeline.appendPendingUserMessage(text: "next", messageId: "next")
        timelines["viewed"] = timeline
        #expect(todoChanges.load(ordering: .relaxed) == changesBeforeText + 1)
    }

    @Test func multipleViewsKeepTimelineAliveUntilLastCloseAndInactiveCacheIsBounded() {
        let host = HostStore(offer: .direct(serverId: "test", endpoint: "localhost:1", useTls: false, password: nil),
                             label: "测试", clientId: "test", appVersion: "test")
        // 不启动网络连接；两个窗口打开同一会话，关闭其中一个不能淘汰另一个正在读的内容。
        host.timelines["shared"] = AgentTimeline()
        host.openTimeline("shared")
        host.openTimeline("shared")
        host.closeTimeline("shared")
        for i in 0..<12 {
            let id = "session-\(i)"
            host.timelines[id] = AgentTimeline()
            host.openTimeline(id)
            host.closeTimeline(id)
        }
        #expect(host.timelines["shared"] != nil)
        #expect(host.timelines.count == 9)
        #expect(host.timelines["session-3"] == nil)
        #expect(host.timelines["session-4"] != nil)
        host.closeTimeline("shared")
        #expect(host.timelines.count == 8)
        #expect(host.timelines["shared"] == nil)
    }
}
