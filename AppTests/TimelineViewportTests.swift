import CoreGraphics
import Testing
@testable import PaseoUI

@Suite @MainActor struct TimelineViewportTests {
    @Test func anEndWithAnEarlierItemInViewIsNotBlank() {
        let viewport = TimelineViewport()
        #expect(!viewport.isBlank(in: nil))
        viewport.height = 500
        viewport.record(CGRect(x: 0, y: 100, width: 600, height: 50), for: "earlier")
        viewport.recordDocumentTop(1_000, for: "earlier")

        #expect(!viewport.isItemVisible("latest", in: 900..<1_400))
        #expect(!viewport.isBlank(in: 900..<1_400))
        #expect(!viewport.isBlank(in: nil))
        // AppKit can move beyond the replies before SwiftUI updates their viewport frames.
        #expect(viewport.isBlank(in: 1_050..<1_550))
    }

    @Test func aViewportFrameWithoutADocumentTopNeedsMatchingNativeBounds() {
        let viewport = TimelineViewport()
        viewport.height = 556
        viewport.offset = 20_209
        viewport.record(CGRect(x: 0, y: -717, width: 820, height: 1_258), for: "latest")

        #expect(viewport.isItemVisible("latest", in: 20_209..<20_765))
        #expect(!viewport.isBlank(in: 20_209..<20_765))
        #expect(!viewport.isItemVisible("latest", in: 20_750..<21_306))
        #expect(!viewport.isItemVisible("latest", in: 20_209..<20_500))
    }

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

    /// SwiftUI reports nothing for a row that comes back to the place it left, so the row takes back
    /// the frame it had; a row that reported a new place keeps that one, and a reset forgets both.
    @Test func aRowThatReappearsTakesBackItsLastFrame() {
        let viewport = TimelineViewport()
        viewport.height = 532
        let top = CGRect(x: 0, y: 54, width: 600, height: 26)
        viewport.record(top, for: "first")
        viewport.recordDocumentTop(54, for: "first")
        viewport.forget("first")
        #expect(viewport.anchor == nil)

        viewport.reappear("first")
        #expect(viewport.frames["first"] == top)
        #expect(viewport.anchor == TimelineReadingAnchor(id: "first", top: 54))
        #expect(viewport.isItemVisible("first", in: 0..<532))

        // A new place recorded before the row's appearance is kept.
        viewport.forget("first")
        let moved = CGRect(x: 0, y: 300, width: 600, height: 26)
        viewport.record(moved, for: "first")
        viewport.reappear("first")
        #expect(viewport.frames["first"] == moved)

        // A row that never reported a place has nothing to take back, nor has one after a reset.
        viewport.reappear("never")
        #expect(viewport.frames["never"] == nil)
        viewport.forget("first")
        viewport.reset()
        viewport.reappear("first")
        #expect(viewport.frames.isEmpty)
    }

    @Test func estimatesAMissingRowFromTheMountedWindowAtTheDocumentEdge() {
        let viewport = TimelineViewport()
        let mounted = 100..<181
        viewport.height = 532
        viewport.contentHeight = 10_908
        #expect(viewport.estimatedTop(of: "row-120", in: mounted) == nil)
        viewport.itemIndex = { id in Int(id.dropFirst(4)) }
        #expect(viewport.estimatedTop(of: "row-120", in: mounted) == nil, "no row on screen")
        // The first row is tall. The estimate for its immediate successor stays below it.
        viewport.record(CGRect(x: 0, y: 0, width: 600, height: 500), for: "row-100")
        let below: CGFloat = 10_908 * 20 / 81
        #expect(abs((viewport.estimatedTop(of: "row-120", in: mounted) ?? 0) - below) < 0.01)
        #expect(viewport.estimatedTop(of: "row-101", in: mounted) == 500)
        viewport.forget("row-100")

        viewport.offset = viewport.contentHeight - viewport.height
        viewport.record(CGRect(x: 0, y: 0, width: 600, height: 200), for: "row-178")
        let above: CGFloat = -10_376 * 58 / 78
        #expect(abs((viewport.estimatedTop(of: "row-120", in: mounted) ?? 0) - above) < 0.01)
        #expect(viewport.estimatedTop(of: "row-178", in: mounted) == nil)
        #expect(viewport.estimatedTop(of: "row-99", in: mounted) == nil)
        #expect(viewport.estimatedTop(of: "gone", in: mounted) == nil)
    }

    @Test func aMissingLatestItemLandsPastTheMeasuredEndOfATallReply() {
        let viewport = TimelineViewport()
        viewport.height = 556
        viewport.offset = 7_560
        viewport.contentHeight = 15_171
        viewport.itemIndex = { id in Int(id.dropFirst(4)) }
        viewport.record(CGRect(x: 0, y: -5_027, width: 820, height: 6_896), for: "row-1")

        #expect(viewport.estimatedTop(of: "row-3", in: 0..<4, landingLatest: true) == 1_869)

        viewport.forget("row-1")
        #expect(viewport.estimatedTop(of: "row-3", in: 0..<4, landingLatest: true) == -1_668)
    }
}
