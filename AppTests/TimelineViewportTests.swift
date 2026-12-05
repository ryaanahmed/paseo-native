import CoreGraphics
import Testing
@testable import PaseoUI

@Suite @MainActor struct TimelineViewportTests {
    /// Recording frames on scroll steps computes no anchor; saving one finds the top visible row, and
    /// after the rows drop their frames the anchor they last gave is still there to save.
    @Test func anchorIsComputedWhenSavedNotPerRecord() {
        let viewport = TimelineViewport()
        viewport.height = 600
        for step in 0..<50 {
            let shift = CGFloat(step * 10)
            for row in 0..<20 {
                viewport.record(CGRect(x: 0, y: CGFloat(row * 100) - 450 - shift, width: 600, height: 100), for: "row-\(row)")
            }
        }
        #expect(viewport.anchorComputations == 0)
        // Row 9 runs from -40 to 60 after the last step; row 8 ended at -40.
        #expect(viewport.savedAnchor == TimelineReadingAnchor(id: "row-9", top: -40))

        for row in 0..<20 { viewport.forget("row-\(row)") }
        #expect(viewport.frames.isEmpty)
        #expect(viewport.savedAnchor == TimelineReadingAnchor(id: "row-9", top: -40))
        // The rows left one after another: one computation before the first left, none after.
        #expect(viewport.anchorComputations <= 4)
    }

    /// Where a row with no frame lies, by the display items' order and the rows on screen: two
    /// rows span 200 points, so each item counts 100.
    @Test func aRowsTopIsEstimatedFromTheRowsOnScreen() {
        let viewport = TimelineViewport()
        viewport.height = 500
        #expect(viewport.estimatedTop(of: "row-3") == nil)
        viewport.itemIndex = { id in Int(id.dropFirst(4)) }
        #expect(viewport.estimatedTop(of: "row-3") == nil, "no row on screen")
        viewport.record(CGRect(x: 0, y: -20, width: 600, height: 90), for: "row-40")
        viewport.record(CGRect(x: 0, y: 80, width: 600, height: 100), for: "row-41")
        // Off screen: not counted in the mean.
        viewport.record(CGRect(x: 0, y: 900, width: 600, height: 900), for: "row-45")
        #expect(abs((viewport.estimatedTop(of: "row-3") ?? 0) - (-20 - 37 * 100)) < 0.01)
        #expect(abs((viewport.estimatedTop(of: "row-90") ?? 0) - (-20 + 50 * 100)) < 0.01)
        #expect(viewport.estimatedTop(of: "row-40") == nil)
        #expect(viewport.estimatedTop(of: "gone") == nil)
    }
}
