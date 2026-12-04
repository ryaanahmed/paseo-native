import CoreGraphics
import Testing
@testable import PaseoUI

/// The landing check against scripted frames, including the values traced in the far-jump probe
/// where the old hold scrolled to the end of the list or walked it to the bottom.
@Suite struct TimelineLandingTests {
    private typealias Seen = TimelineLanding.Observation

    private func seen(_ offset: CGFloat, _ minY: CGFloat?, content: CGFloat = 20_000) -> Seen {
        Seen(offset: offset, contentHeight: content, viewport: 600, minY: minY)
    }

    @Test func aConsistentFrameCorrectsOnceAndFinishes() {
        var landing = TimelineLanding(top: TimelineLanding.inset)
        #expect(landing.step(seen(1_000, 300)) == .init(action: .scroll(1_284)))
        #expect(landing.step(seen(1_284, 16)) == .init(action: .wait))
        #expect(landing.step(seen(1_284, 16.4)) == .init(action: .done))
        #expect(landing.finished && landing.ticks == 3)
        // Already in place: two ticks and done, no scroll.
        var still = TimelineLanding(top: 16)
        #expect(still.step(seen(800, 16)) == .init(action: .wait))
        #expect(still.step(seen(800, 16)) == .init(action: .done))
    }

    /// Traced: offset 12,961 plus minY 915 is 13,876 in a 13,493-point document. The old hold
    /// scrolled to the end of the list from it.
    @Test func aFrameOutsideTheDocumentIsRejectedAndTheScrollReissued() {
        var landing = TimelineLanding(top: 16)
        #expect(landing.step(seen(12_961, 915, content: 13_493)) == .init(action: .wait, rejected: true))
        #expect(landing.step(seen(12_961, 915, content: 13_493)) == .init(action: .reissue, rejected: true))
        #expect(landing.reissues == 1)
        // The reissued scroll mounts the row where the offset says.
        #expect(landing.step(seen(3_500, 120, content: 13_493)) == .init(action: .scroll(3_604)))
        #expect(landing.step(seen(3_604, 16, content: 13_493)) == .init(action: .wait))
        #expect(landing.step(seen(3_604, 16, content: 13_493)) == .init(action: .done))
        // Above the document's top is outside too. Neither is forgotten: the frame can be right and
        // the offset a pass behind; it is read again on the next tick.
        var above = TimelineLanding(top: 16)
        let outside = above.step(seen(100, -400))
        #expect(outside.rejected && !outside.forget)
        // The offset catches up: the same frame is accepted.
        #expect(above.step(seen(500, -400)) == .init(action: .scroll(84)))
    }

    /// Traced: the row's minY stayed at 1,336 while the offset moved from 12,958 to 4,515. A hold
    /// that added that minY to the offset on every tick walked the list to its bottom.
    @Test func aFrameThatDoesNotMoveWithTheOffsetIsRejected() {
        var landing = TimelineLanding(top: 16)
        #expect(landing.step(seen(12_958, 1_336)) == .init(action: .scroll(14_278)))
        #expect(landing.step(seen(4_515, 1_336)) == .init(action: .wait, rejected: true, forget: true))
        #expect(landing.step(seen(4_515, nil)) == .init(action: .reissue))
        // A frame that moves with the offset is accepted again.
        #expect(landing.step(seen(3_400, 220)) == .init(action: .scroll(3_604)))
        #expect(landing.step(seen(3_604, 16)) == .init(action: .wait))
        #expect(landing.step(seen(3_604, 16)) == .init(action: .done))
    }

    @Test func threeReissuesAndThenDone() {
        var landing = TimelineLanding(top: 16)
        let actions = (0..<8).map { _ in landing.step(seen(5_000, nil)).action }
        #expect(actions == [.wait, .reissue, .wait, .reissue, .wait, .reissue, .wait, .done])
        #expect(landing.reissues == TimelineLanding.maxReissues)
        #expect(landing.finished)
    }

    /// The row sits too near the end of the list to reach the inset: the correction moves nothing.
    @Test func aCorrectionWithNoEffectFinishes() {
        var landing = TimelineLanding(top: 16)
        #expect(landing.step(seen(5_000, 400)) == .init(action: .scroll(5_384)))
        #expect(landing.step(seen(5_000, 400)) == .init(action: .done))
        #expect(landing.finished)
    }

    @Test func aViewportWithoutASizeWaits() {
        var landing = TimelineLanding(top: 16)
        let empty = Seen(offset: 0, contentHeight: 0, viewport: 0, minY: nil)
        #expect(landing.step(empty) == .init(action: .wait))
        #expect(landing.step(empty) == .init(action: .wait))
        #expect(landing.reissues == 0)
    }

    /// A row that keeps moving away (its content still growing) never settles; the landing stops
    /// after `maxTicks` all the same.
    @Test func neverMoreThanSixteenSteps() {
        var landing = TimelineLanding(top: 16)
        var steps = 0, offset: CGFloat = 1_000, minY: CGFloat = 300
        while !landing.finished {
            _ = landing.step(seen(offset, minY))
            steps += 1
            offset += 90
            minY += 70
            #expect(steps <= TimelineLanding.maxTicks)
            if steps > 40 { break }
        }
        #expect(steps == TimelineLanding.maxTicks)
        #expect(landing.step(seen(offset, minY)) == .init(action: .done))
    }
}
