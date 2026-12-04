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
        // The first step turns follow off and shows the scroll-to-bottom chip; after it, nothing the
        // composer is built from changes. A step without output does not measure the composer; one
        // with output asks again (cache hits) and lays out nothing. Before: 8 and 16 calls per step,
        // 2 and 4 layouts of the draft.
        #expect(layouts.dropFirst().allSatisfy { $0 == 0 }, "layouts per step \(layouts)")
        #expect(calls.dropFirst().allSatisfy { $0 <= 4 }, "calls per step \(calls)")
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
