import AppKit
import Testing
@testable import PaseoKit
@testable import PaseoUI

@Suite(.serialized) @MainActor struct TimelineReadingStallTests {
    @Test(arguments: [24, 300]) func wheelSettlesWhileToolsAndRepliesArrive(turns: Int) async throws {
        try await withFullTimelineDetail {
            let timeline = longMixedSession(turns: turns)
            let fixture = try TimelineScrollFixture(timeline: timeline)
            defer { fixture.close() }
            let watchdog = MainThreadWatchdog(limit: .seconds(30))
            defer { watchdog.stop() }
            var seq = timeline.rows.count

            @MainActor func stream(_ item: JSONValue) {
                let result = fixture.host.timelines[fixture.agent.id]?.applyStream(
                    ["epoch": "fixture", "seq": .number(Double(seq)), "event": ["type": "timeline", "item": item]])
                #expect(result == .applied)
                seq += 1
            }

            let table = studyTable(columns: 6, rows: 24)
            @MainActor func appendPair(includeTable: Bool) {
                stream(["type": "tool_call", "callId": .string("tool-\(seq)"), "name": "shell", "status": "completed",
                        "detail": ["type": "shell", "command": "swift build", "output": "ok", "exitCode": 0]])
                let text = includeTable
                    ? "Inspection \(seq).\n\n" + table + "\n\nEnd of inspection."
                    : "Inspection \(seq) complete."
                stream(["type": "assistant_message", "text": .string(text)])
            }

            // Grow the attached tail to 200 items. The smaller session fits entirely in that window.
            try #require(await fixture.settle {
                fixture.reading.window.firstID != nil && !fixture.display.mountedRange.isEmpty
            })
            let pairs = (200 - fixture.display.mountedRange.count) / 2
            for i in 0..<pairs { appendPair(includeTable: i.isMultiple(of: 2)) }
            try #require(await fixture.settle { fixture.display.mountedRange.count == 200 })
            if turns == 24 { #expect(fixture.display.list().count == 200) }
            await fixture.pump(.milliseconds(400))

            // Measure the first wheel rest separately. Leaving follow can add the composer chip
            // and change the viewport even when no stream revision arrives.
            watchdog.enter("wheel away from the bottom")
            TimelineFollowCounters.log.removeAll()
            let restMetrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = restMetrics
            defer { TimelineScrollMetrics.active = nil }
            fixture.resetHold()
            await fixture.pump(.milliseconds(10))
            let initialHeight = TimelineFollowCounters.geometry.viewport
            for _ in 0..<4 {
                fixture.wheel(500)
                await fixture.pump()
            }
            try #require(fixture.distanceFromBottom > 700 && fixture.distanceFromBottom.isFinite)
            // SwiftUI can end the wheel phase after the last pump. Wait for the follow task
            // to make its rest decision before measuring the viewport and streaming again.
            try #require(await fixture.settle {
                TimelineFollowCounters.log.contains { $0.hasSuffix("following=false") }
            }, "\(fixture.geometrySummary) log=\(TimelineFollowCounters.log)")
            let restHeight = TimelineFollowCounters.geometry.viewport
            print("READINGREST total=\(fixture.display.list().count) mounted=\(fixture.display.mountedRange.count) "
                  + "hold=\(fixture.longestHold) viewport=\(initialHeight)->\(restHeight) \(restMetrics.summary)")
            let tables = tableViews(in: fixture.view).count
            try #require(tables > 0)

            // Include the synchronous wheel dispatch, the stream publication and deferred graph updates.
            watchdog.enter("reading during arrivals")
            TimelineFollowCounters.scrolls = 0
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            fixture.resetHold()
            await fixture.pump(.milliseconds(10))
            for i in 0..<8 {
                fixture.wheel(200)
                appendPair(includeTable: i.isMultiple(of: 2))
                await fixture.pump(.milliseconds(70))
            }
            await fixture.pump(.milliseconds(400))
            print("READINGSTALL hold=\(fixture.longestHold) tables=\(tables) replies=\(fixture.replyViews.count) "
                  + "mounted=\(fixture.display.mountedRange.count) scrolls=\(TimelineFollowCounters.scrolls) \(metrics.summary)")
            #expect(fixture.display.mountedRange.count == 216)
            #expect(TimelineFollowCounters.scrolls == 0)
            #expect(fixture.longestHold < .seconds(30))
            watchdog.expectNoStall()
        }
    }
}
