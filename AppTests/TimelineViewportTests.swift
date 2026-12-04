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
}
