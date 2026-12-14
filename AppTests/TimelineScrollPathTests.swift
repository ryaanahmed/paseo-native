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
        /// Updates of the display items that moved them to another buffer: a whole copy.
        var itemsCopied = 0
        /// The rest check changed the mounted window during the step.
        var extended = false
        /// A scroll came to rest during the step and turned following on or off.
        var followChanged = false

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
            itemsCopied = metrics.count(of: "itemsCopied")
        }

        /// Parsing, attributed text and text layout done on the main thread.
        var textWork: Int { markdown + inline + document + highlight + textLayout }

        var description: String {
            "\(extended ? "extended " : "")\(followChanged ? "follow " : "")body=\(sessionBody) scroller=\(scrollerBody) md=\(markdown) inline=\(inline) doc=\(document) hl=\(highlight) layout=\(textLayout) display=\(displayRows) copied=\(itemsCopied) rowBodies=\(rows)"
        }
    }

    private func measure(_ body: () async -> Void) async -> Step {
        let metrics = TimelineScrollMetrics()
        let followChanges = TimelineFollowCounters.followChanges
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        await body()
        var step = Step(metrics)
        step.followChanged = TimelineFollowCounters.followChanges != followChanges
        return step
    }

    /// Opens the session, appends while following, reads upward with the wheel, then scrolls back
    /// down over the same rows. Opening mounts and measures one window of rows. Appending a row walks
    /// that row's turn, not the session, and the bottom stays in view. A scroll step does not run the
    /// session view's body. A row that comes back into view parses and measures nothing. Every
    /// expectation is a count; the watchdog fails the run if one pass does not return in 30 s.
    @Test func longSessionScrollAndAppendWork() async throws {
        try await withFullTimelineDetail {
            let timeline = longMixedSession(turns: 6_000)
            #expect(timeline.rows.count == 30_000)
            let watchdog = MainThreadWatchdog(limit: .seconds(30))
            defer { watchdog.stop() }
            watchdog.enter("mount")
            let fixture = try TimelineScrollFixture(timeline: timeline)
            defer { fixture.close() }
            let mount = await measure { _ = await fixture.settle { false } }
            print("SCROLLPATH mount \(mount) \(fixture.geometrySummary)")
            let scroll = try #require(fixture.scroll)
            let window = try #require(fixture.view.window)
            print("SCROLLPATH window=\(fixture.view.bounds.size) scale=\(window.backingScaleFactor) "
                  + "clip=\(scroll.contentView.bounds.size) legacy=\(scroll.scrollerStyle == .legacy)")

            // An append can prepare rows missed on open. Check before it gets that chance.
            let items = fixture.display.mounted(fixture.reading.window)
            let rows = ToolPreviewWindow(items: items, expanded: fixture.reading.expanded,
                                         fullDetail: true, autoExpandReasoning: false).rowsDrawn()
            let missing = fixture.display.renders.pending(rows, streaming: timeline.rows.last?.id, whole: true)
            #expect(missing.isEmpty, "\(missing.count) rows still cold after opening")

            // What the clip view reads at the bottom: it reaches under the composer.
            let bottom = fixture.distanceFromBottom
            var seq = timeline.rows.count

            @MainActor func stream(_ item: JSONValue) {
                _ = fixture.host.timelines[fixture.agent.id]?.applyStream(
                    ["epoch": "fixture", "seq": .number(Double(seq)), "event": ["type": "timeline", "item": item]])
                seq += 1
            }

            // Appended rows at the bottom while following: a finished tool row, then a reply.
            watchdog.enter("append")
            var appends: [Step] = []
            var appendMounted: [Int] = []
            for i in 0..<8 {
                fixture.display.resetMountedCounts()
                appends.append(await measure {
                    if i.isMultiple(of: 2) {
                        stream(["type": "tool_call", "callId": .string("append-\(i)"), "name": "shell", "status": "completed",
                                "detail": ["type": "shell", "command": "swift test", "output": "ok", "exitCode": 0]])
                    } else {
                        stream(["type": "assistant_message", "text": .string("Appended reply \(i) with **bold** text.")])
                    }
                    await fixture.pump(.milliseconds(120))
                })
                appendMounted.append(fixture.display.mostMounted)
            }
            for (i, step) in appends.enumerated() { print("SCROLLPATH append \(i) \(step) mounted=\(appendMounted[i])") }
            let followed = await fixture.settle { fixture.distanceFromBottom - bottom < 40 }
            print("SCROLLPATH followed=\(followed) passes=\(fixture.settledPasses) \(fixture.geometrySummary)")
            #expect(followed, "the appended rows are followed to the bottom")

            // Steps shorter than the viewport, so every row on the way is mounted once. The rows of
            // the first steps are far out of view, and let go by the lazy stack, by the time the
            // steps back down reach them again.
            watchdog.enter("wheel up")
            var up: [Step] = []
            for i in 0..<40 {
                let window = fixture.display.mountedRange
                up.append(await measure {
                    fixture.wheel(500)
                    await fixture.pump(.milliseconds(100))
                })
                up[i].extended = fixture.display.mountedRange != window
                print("SCROLLPATH up \(i) \(up[i]) \(fixture.geometrySummary)")
            }
            #expect(fixture.distanceFromBottom > 15_000)

            watchdog.enter("wheel back down")
            var down: [Step] = []
            for i in 0..<40 {
                let window = fixture.display.mountedRange
                down.append(await measure {
                    fixture.wheel(-500)
                    await fixture.pump(.milliseconds(100))
                })
                down[i].extended = fixture.display.mountedRange != window
                print("SCROLLPATH down \(i) \(down[i]) \(fixture.geometrySummary)")
            }
            watchdog.expectNoStall()
            print("SCROLLPATH totals up textWork=\(up.map(\.textWork).reduce(0, +)) down textWork=\(down.map(\.textWork).reduce(0, +)) appends display=\(appends.map(\.displayRows))")

            // Opening walks every row once on the main thread, to build the display items and the
            // events beside them (two walks of the rows); a second build would double it. What it
            // mounts, parses and lays out is what fits the window, not the session.
            #expect(mount.displayRows <= 2 * timeline.rows.count, "display rows walked at open \(mount.displayRows)")
            #expect(mount.rows < 100, "row bodies at open \(mount.rows)")
            #expect(mount.textWork < 60, "text work at open \(mount.textWork)")
            // A 500-point step mounts the rows that come into view, a handful.
            #expect((up + down).allSatisfy { $0.rows <= 30 }, "row bodies per step \((up + down).map(\.rows))")
            // A plain step does not run the session view's body. The session view draws following
            // turning on or off (the chip): off where the wheel first comes to rest away from the
            // bottom, and on again where it comes to rest at the bottom on the way down. The test's
            // wheel reports no scroll phases, so SwiftUI ends each scroll on its own timer, and the
            // step a rest falls in, and whether the last rest falls inside the measured steps at
            // all, is timing. The redraw runs in the pass after the decision, which can be the next
            // step's first. A step whose rest extends the mounted window draws the session view for
            // the new slice, at most three times (the slice, and the hold that keeps the read row in
            // place). The hold runs up to 16 ticks of 16 ms, so it can end in the 100 ms step after
            // the extension: the two steps are counted together.
            func plain(_ steps: [Step]) -> [Step] {
                steps.indices.filter { !steps[$0].extended && ($0 == 0 || !steps[$0 - 1].extended) }.map { steps[$0] }
            }
            func extensions(_ steps: [Step]) -> [Int] {
                steps.indices.filter { steps[$0].extended }.map { i in
                    steps[i].sessionBody + (i + 1 < steps.count && !steps[i + 1].extended ? steps[i + 1].sessionBody : 0)
                }
            }
            // The steps up and down are one sequence: an extension on the last step up has its hold
            // end on the first step down.
            let steps = up + down
            let unexplained = plain(steps.indices.map { i in
                var step = steps[i]
                if step.followChanged || (i > 0 && steps[i - 1].followChanged) { step.sessionBody = 0 }
                return step
            })
            let followChanges = steps.filter(\.followChanged).count
            #expect(followChanges <= 2, "following turned on or off \(followChanges) times")
            let followUp = up.indices.filter { up[$0].followChanged }
            let followDown = down.indices.filter { down[$0].followChanged }
            #expect(unexplained.allSatisfy { $0.sessionBody == 0 } && plain(steps).allSatisfy { $0.sessionBody <= 2 },
                    "session bodies per step up \(up.map(\.sessionBody)) down \(down.map(\.sessionBody)), follow changed up \(followUp) down \(followDown)")
            #expect(extensions(up + down).allSatisfy { $0 <= 3 },
                    "session bodies per extension and the step after it \(extensions(up + down))")
            // Replies are parsed, built and measured off the main actor when they arrive, and kept by
            // the session's render cache: a row coming into view, for the first time or again, parses
            // and measures nothing on the main thread.
            #expect(up.allSatisfy { $0.textWork == 0 }, "text work per step up \(up.map(\.textWork))")
            #expect(down.allSatisfy { $0.textWork == 0 }, "text work per step down \(down.map(\.textWork))")
            // An appended reply is the one row that parses, builds and lays out its text.
            #expect(appends.allSatisfy { $0.textWork <= 3 }, "text work per append \(appends.map(\.textWork))")
            // The display items are updated from the appended row's group, not rebuilt from every row.
            #expect(appends.allSatisfy { $0.displayRows <= 20 }, "display rows walked per append \(appends.map(\.displayRows))")
            // The session view holds no second reference to the display items, so an append updates
            // them in place; the one copy allowed is the array outgrowing its capacity.
            #expect(appends.map(\.itemsCopied).reduce(0, +) <= 1, "display item copies per append \(appends.map(\.itemsCopied))")
            // What `ForEach` compares per append is the mounted window, not the session.
            #expect(appendMounted.allSatisfy { $0 <= TimelineWindow.cap }, "items mounted per append \(appendMounted)")
        }
    }
}
