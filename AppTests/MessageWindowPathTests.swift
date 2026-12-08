import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor @Suite struct MessageWindowPathTests {
    /// The message window opens a sender's session and goes back to the one it came from. Going back,
    /// or opening a session it showed before, takes in what changed on that session's display cache;
    /// a new cache for each session it opened built every row again.
    @Test func returningToASessionKeepsItsDisplayItems() {
        let timeline = longMixedSession(turns: 840)
        let a = AgentRef(serverId: "host", agentId: "a"), b = AgentRef(serverId: "host", agentId: "b")
        func walked(_ cache: DisplayItemCache) -> Int {
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            defer { TimelineScrollMetrics.active = nil }
            _ = cache.items(timeline, lastTurnActive: false, collapse: true, separateReasoning: true)
            return metrics.count(of: "displayRows")
        }

        let path = MessageWindowPath(initial: a)
        let readingA = path.reading
        let cacheA = path.displayCache
        let opened = walked(cacheA)
        path.open(b)
        _ = walked(path.displayCache)
        #expect(path.displayCache !== cacheA)

        path.goBack()
        #expect(path.current == a)
        #expect(path.reading === readingA && readingA.restoreOnNextAppearance)
        #expect(path.displayCache === cacheA)
        let back = walked(path.displayCache)
        let freshCache = walked(DisplayItemCache())
        print("MESSAGEWINDOW rows=\(timeline.rows.count) open=\(opened) back=\(back) back on a new cache=\(freshCache)")
        #expect(back == 0, "rows walked going back \(back)")
        #expect(freshCache == opened)

        // Opening it again from another session starts a new reading position on the same display items.
        path.open(b)
        path.open(a)
        #expect(path.reading !== readingA)
        #expect(path.displayCache === cacheA)
        #expect(path.returnPath.map { $0.ref } == [a, b])
    }
}
