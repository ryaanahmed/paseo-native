import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The composer sits in the session view's bottom inset, so every layout of the session view can
/// measure it. The hangs of 4 December spent their time there, laying out a long draft again on
/// every cycle. Scrolling up from the bottom, with output arriving, must not lay out the draft per
/// step: its text and width do not change.
@Suite(.serialized) @MainActor struct ComposerLayoutCostTests {
    @Test func scrollingUpDoesNotRemeasureTheComposer() async throws {
        let draft = (1...30).map { "Line \($0) of a long draft that wraps across the composer's width once or twice." }
            .joined(separator: "\n")
        let timeline = longMixedSession(turns: 80)
        let fixture = try TimelineScrollFixture(timeline: timeline, draft: draft)
        defer { fixture.close() }
        _ = await fixture.settle { false }
        let composer = try #require(Self.composerText(in: fixture.view))
        #expect(composer.string == draft)

        var seq = timeline.rows.count
        var calls: [Int] = []
        var layouts: [Int] = []
        for step in 0..<12 {
            ComposerTextMeasurement.calls = 0
            ComposerTextMeasurement.layouts = 0
            fixture.wheel(400)
            if step.isMultiple(of: 2) {
                _ = fixture.host.timelines[fixture.agent.id]?.applyStream(
                    ["epoch": "fixture", "seq": .number(Double(seq)),
                     "event": ["type": "timeline", "item": ["type": "assistant_message", "text": .string("\n\nOutput \(step).")]]])
                seq += 1
            }
            await fixture.pump(.milliseconds(120))
            calls.append(ComposerTextMeasurement.calls)
            layouts.append(ComposerTextMeasurement.layouts)
        }
        print("COMPOSER calls per step \(calls) layouts per step \(layouts) \(fixture.geometrySummary)")
        #expect(fixture.distanceFromBottom > 2_000)
        // One step turns follow off and shows the scroll-to-bottom chip, which changes what the
        // composer is built from. Which step that is depends on when the wheel's rest check runs (the
        // first on one run, the sixth on another), so the counts allow it on one step. On every other
        // step a step without output does not measure the composer; one with output asks again (cache
        // hits) and lays out nothing. Before: 8 and 16 calls per step, 2 and 4 layouts of the draft.
        #expect(layouts.filter { $0 > 0 }.count <= 1, "layouts per step \(layouts)")
        #expect(calls.filter { $0 > 4 }.count <= 1 && calls.allSatisfy { $0 <= 8 }, "calls per step \(calls)")
    }

    /// Typing into a draft of several thousand characters, in a 30,000-row session at the bottom.
    /// A keystroke changes the composer's own text, so it lays out the draft again, a bounded number
    /// of times; the draft is past the composer's 12-line cap, so its height and the timeline's
    /// bottom inset stay put, and the timeline lays out, parses and walks none of its rows.
    @Test func typingALongDraftInALongSessionLaysOutOnlyTheComposer() async throws {
        let draft = (1...60).map { "Line \($0) of a long draft that wraps across the composer's width once or twice." }
            .joined(separator: "\n")
        #expect(draft.count > 4_000)
        let timeline = longMixedSession(turns: 6_000)
        #expect(timeline.rows.count == 30_000)
        let watchdog = MainThreadWatchdog(limit: .seconds(30))
        defer { watchdog.stop() }
        watchdog.enter("mount with a long draft")
        let fixture = try TimelineScrollFixture(timeline: timeline, draft: draft)
        defer { fixture.close() }
        _ = await fixture.settle { false }
        let editor = try #require(Self.composerText(in: fixture.view))
        #expect(editor.string == draft)
        let bottom = fixture.distanceFromBottom

        struct Keystroke: CustomStringConvertible {
            var calls = 0, layouts = 0, composerBodies = 0, sessionBodies = 0, scrollerBodies = 0
            var rowBodies = 0, rowTextWork = 0, displayRows = 0, followScrolls = 0
            var description: String {
                "calls=\(calls) layouts=\(layouts) composer=\(composerBodies) session=\(sessionBodies) scroller=\(scrollerBodies) rows=\(rowBodies) rowText=\(rowTextWork) display=\(displayRows) scrolls=\(followScrolls)"
            }
        }
        watchdog.enter("typing")
        var keystrokes: [Keystroke] = []
        for i in 0..<40 {
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            DailyUseBodyCounters.counts = .init()
            ComposerTextMeasurement.calls = 0
            ComposerTextMeasurement.layouts = 0
            TimelineFollowCounters.scrolls = 0
            // Every tenth key is Return; the rest type into the last line, where the caret sits.
            let end = NSRange(location: (editor.string as NSString).length, length: 0)
            editor.insertText(i % 10 == 9 ? "\n" : "x", replacementRange: end)
            await fixture.pump(.milliseconds(40))
            var key = Keystroke()
            key.calls = ComposerTextMeasurement.calls
            key.layouts = ComposerTextMeasurement.layouts
            key.composerBodies = DailyUseBodyCounters.counts?.composer ?? 0
            key.sessionBodies = metrics.count(of: "sessionBody")
            key.scrollerBodies = metrics.count(of: "scrollerBody")
            key.rowBodies = metrics.rows
            key.rowTextWork = ["markdown", "inline", "document", "highlight", "textLayout"].map { metrics.count(of: $0) }.reduce(0, +)
            key.displayRows = metrics.count(of: "displayRows")
            key.followScrolls = TimelineFollowCounters.scrolls
            keystrokes.append(key)
            TimelineScrollMetrics.active = nil
            DailyUseBodyCounters.counts = nil
        }
        watchdog.expectNoStall()
        for (i, key) in keystrokes.enumerated() { print("TYPING key \(i) \(key)") }
        print("TYPING \(fixture.geometrySummary)")

        #expect(editor.string.count == draft.count + 40)
        #expect(abs(fixture.distanceFromBottom - bottom) < 1, "the composer's height and the timeline's position stay put")
        #expect(keystrokes.allSatisfy { $0.layouts <= 2 }, "draft layouts per keystroke \(keystrokes.map(\.layouts))")
        #expect(keystrokes.allSatisfy { $0.calls <= 6 }, "draft measurements per keystroke \(keystrokes.map(\.calls))")
        #expect(keystrokes.allSatisfy { $0.composerBodies <= 2 }, "composer bodies per keystroke \(keystrokes.map(\.composerBodies))")
        #expect(keystrokes.allSatisfy { $0.sessionBodies == 0 }, "session bodies per keystroke \(keystrokes.map(\.sessionBodies))")
        #expect(keystrokes.allSatisfy { $0.rowBodies == 0 }, "timeline row bodies per keystroke \(keystrokes.map(\.rowBodies))")
        #expect(keystrokes.allSatisfy { $0.rowTextWork == 0 }, "timeline text work per keystroke \(keystrokes.map(\.rowTextWork))")
        #expect(keystrokes.allSatisfy { $0.displayRows == 0 }, "display rows walked per keystroke \(keystrokes.map(\.displayRows))")
        #expect(keystrokes.allSatisfy { $0.scrollerBodies == 0 }, "timeline scroller bodies per keystroke \(keystrokes.map(\.scrollerBodies))")
        #expect(keystrokes.allSatisfy { $0.followScrolls == 0 }, "follow scrolls per keystroke \(keystrokes.map(\.followScrolls))")
    }

    /// A stack probes the composer at one width and then lays it out at another; both stay measured
    /// until the draft or the font size changes.
    @Test func measurementKeepsTheWidthsOneLayoutAsksFor() {
        let measurement = ComposerTextMeasurement()
        let draft = String(repeating: "A draft that wraps across the composer. ", count: 20)
        ComposerTextMeasurement.layouts = 0
        let narrow = measurement.size(draft, width: 62, fontSize: 14)
        let wide = measurement.size(draft, width: 792, fontSize: 14)
        for _ in 0..<5 {
            #expect(measurement.size(draft, width: 62, fontSize: 14) == narrow)
            #expect(measurement.size(draft, width: 792, fontSize: 14) == wide)
        }
        #expect(ComposerTextMeasurement.layouts == 2)
        #expect(narrow.height > wide.height)

        _ = measurement.size(draft + "More.", width: 792, fontSize: 14)
        _ = measurement.size(draft + "More.", width: 792, fontSize: 16)
        #expect(ComposerTextMeasurement.layouts == 4)
    }

    private static func composerText(in view: NSView) -> NSTextView? {
        if let text = view as? NSTextView, text.isEditable { return text }
        for child in view.subviews { if let found = composerText(in: child) { return found } }
        return nil
    }
}
