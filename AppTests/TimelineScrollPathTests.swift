import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The work the session view does on a 30,000-row session per scroll step and per appended row,
/// counted with `TimelineScrollMetrics` in an offscreen window. Each step reports its counts; the
/// expectations are what the scroll path is allowed to cost.
@Suite(.serialized) @MainActor struct TimelineScrollPathTests {
    /// The counts one step left behind.
    struct Step: CustomStringConvertible {
        var sessionBody = 0
        var scrollerBody = 0
        var markdown = 0
        var inline = 0
        var document = 0
        var highlight = 0
        var textLayout = 0
        var displayRows = 0
        var rows = 0

        @MainActor init(_ metrics: TimelineScrollMetrics) {
            sessionBody = metrics.count(of: "sessionBody")
            scrollerBody = metrics.count(of: "scrollerBody")
            markdown = metrics.count(of: "markdown")
            inline = metrics.count(of: "inline")
            document = metrics.count(of: "document")
            highlight = metrics.count(of: "highlight")
            textLayout = metrics.count(of: "textLayout")
            displayRows = metrics.count(of: "displayRows")
            rows = metrics.rows
        }

        /// Parsing, attributed text and text layout done on the main thread.
        var textWork: Int { markdown + inline + document + highlight + textLayout }

        var description: String {
            "body=\(sessionBody) scroller=\(scrollerBody) md=\(markdown) inline=\(inline) doc=\(document) hl=\(highlight) layout=\(textLayout) display=\(displayRows) rowBodies=\(rows)"
        }
    }

    private func measure(_ body: () async -> Void) async -> Step {
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        await body()
        return Step(metrics)
    }

    private func withFullDetail(_ body: @MainActor () async throws -> Void) async rethrows {
        let detailKey = "timelineDetail"
        let oldDetail = AppDefaults.store.object(forKey: detailKey)
        AppDefaults.store.set(TimelineDetail.full.rawValue, forKey: detailKey)
        defer { AppDefaults.store.set(oldDetail, forKey: detailKey) }
        try await body()
    }

    /// Appends while following, reads upward with the wheel, then scrolls back down over the same
    /// rows. Appending a row walks that row's turn, not the session. A scroll step does not run the
    /// session view's body. A row that comes back into view parses and measures nothing.
    @Test func longSessionScrollAndAppendWork() async throws {
        try await withFullDetail {
            let timeline = longMixedSession(turns: 6_000)
            #expect(timeline.rows.count == 30_000)
            let watchdog = MainThreadWatchdog(limit: .seconds(30))
            defer { watchdog.stop() }
            watchdog.enter("mount")
            let fixture = try TimelineScrollFixture(timeline: timeline)
            defer { fixture.close() }
            let mount = await measure { _ = await fixture.settle { false } }
            print("SCROLLPATH mount \(mount) \(fixture.geometrySummary)")
            var seq = timeline.rows.count

            @MainActor func stream(_ item: JSONValue) {
                _ = fixture.host.timelines[fixture.agent.id]?.applyStream(
                    ["epoch": "fixture", "seq": .number(Double(seq)), "event": ["type": "timeline", "item": item]])
                seq += 1
            }

            // Appended rows at the bottom while following: a finished tool row, then a reply.
            watchdog.enter("append")
            var appends: [Step] = []
            for i in 0..<8 {
                appends.append(await measure {
                    if i.isMultiple(of: 2) {
                        stream(["type": "tool_call", "callId": .string("append-\(i)"), "name": "shell", "status": "completed",
                                "detail": ["type": "shell", "command": "swift test", "output": "ok", "exitCode": 0]])
                    } else {
                        stream(["type": "assistant_message", "text": .string("Appended reply \(i) with **bold** text.")])
                    }
                    await fixture.pump(.milliseconds(120))
                })
            }
            for (i, step) in appends.enumerated() { print("SCROLLPATH append \(i) \(step)") }

            // Steps shorter than the viewport, so every row on the way is mounted once. The rows of
            // the first steps are far out of view, and let go by the lazy stack, by the time the
            // steps back down reach them again.
            watchdog.enter("wheel up")
            var up: [Step] = []
            for i in 0..<40 {
                up.append(await measure {
                    fixture.wheel(500)
                    await fixture.pump(.milliseconds(100))
                })
                print("SCROLLPATH up \(i) \(up[i]) \(fixture.geometrySummary)")
            }
            #expect(fixture.distanceFromBottom > 15_000)

            watchdog.enter("wheel back down")
            var down: [Step] = []
            for i in 0..<40 {
                down.append(await measure {
                    fixture.wheel(-500)
                    await fixture.pump(.milliseconds(100))
                })
                print("SCROLLPATH down \(i) \(down[i]) \(fixture.geometrySummary)")
            }
            print("SCROLLPATH totals up textWork=\(up.map(\.textWork).reduce(0, +)) down textWork=\(down.map(\.textWork).reduce(0, +)) appends display=\(appends.map(\.displayRows))")

            // The first step up turns follow off, which the session view draws (the chip).
            #expect(up.dropFirst().allSatisfy { $0.sessionBody == 0 }, "session bodies per step up \(up.map(\.sessionBody))")
            #expect(down.allSatisfy { $0.sessionBody == 0 }, "session bodies per step down \(down.map(\.sessionBody))")
            // Replies are parsed, built and measured off the main actor when they arrive, and kept by
            // the session's render cache: a row coming into view, for the first time or again, parses
            // and measures nothing on the main thread.
            #expect(up.allSatisfy { $0.textWork == 0 }, "text work per step up \(up.map(\.textWork))")
            #expect(down.allSatisfy { $0.textWork == 0 }, "text work per step down \(down.map(\.textWork))")
            // An appended reply is the one row that parses, builds and lays out its text.
            #expect(appends.allSatisfy { $0.textWork <= 3 }, "text work per append \(appends.map(\.textWork))")
            // The display items are updated from the appended row's group, not rebuilt from every row.
            #expect(appends.allSatisfy { $0.displayRows <= 20 }, "display rows walked per append \(appends.map(\.displayRows))")
        }
    }
}
