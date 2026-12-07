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

    @Test func clipMovementGivesWayToAScrollOutsideTheLanding() {
        typealias Clip = TimelineLanding.ClipPosition
        let before = Clip(offset: 600, end: 9_925)
        // The restore asked for 1,041. The reader reached 1,200 before its next tick.
        let reader = Clip(offset: 1_200, end: 10_201)
        #expect(reader.movedOutsideLanding(from: before, toward: 1_041, following: false))
        #expect(!before.movedOutsideLanding(from: before, toward: 1_041, following: false))
        let landed = Clip(offset: 1_041.5, end: 10_201)
        #expect(!landed.movedOutsideLanding(from: before, toward: 1_041, following: false))
        let clamped = Clip(offset: 950, end: 950)
        #expect(!clamped.movedOutsideLanding(from: before, toward: 1_041, following: false))
        let followed = Clip(offset: 1_100, end: 10_425)
        #expect(!followed.movedOutsideLanding(from: before, toward: 1_041, following: true))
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

    @Test func aBottomLandingCanPlaceATallRowsEndInView() {
        var landing = TimelineLanding(top: 16)
        let seen = Seen(offset: 1_000, contentHeight: 3_000, viewport: 600, minY: 700, targetTop: -316)
        #expect(landing.step(seen) == .init(action: .scroll(2_016)))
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

    /// Traced: a restore into a freshly mounted stack landed at offset 2,947 with turn 3506 on
    /// screen and its target in turn 3499 above, and three reissued id scrolls left it there. After
    /// one reissue, with the direction known, the landing walks up one viewport per tick and
    /// corrects once the target has a frame.
    @Test func aTargetWithNoFrameIsWalkedToward() {
        var landing = TimelineLanding(top: 16)
        func above(_ offset: CGFloat, _ minY: CGFloat? = nil) -> Seen {
            Seen(offset: offset, contentHeight: 7_100, viewport: 532, minY: minY, targetAway: minY == nil ? -900 : nil)
        }
        #expect(landing.step(above(2_947)) == .init(action: .wait))
        #expect(landing.step(above(2_947)) == .init(action: .reissue))
        #expect(landing.step(above(2_947)) == .init(action: .wait))
        #expect(landing.step(above(2_947)) == .init(action: .scroll(2_415)))
        // Every tick it stays missing walks on, without waiting a second tick.
        #expect(landing.step(above(2_415)) == .init(action: .scroll(1_883)))
        #expect(landing.step(above(1_883, 140)) == .init(action: .scroll(2_007)))
        #expect(landing.step(above(2_007, 16)) == .init(action: .wait))
        #expect(landing.step(above(2_007, 16)) == .init(action: .done))
        #expect(landing.reissues == 1)
    }

    /// Traced: a jump issued while a wheel step's phase was open lost both id scrolls, and the
    /// list stayed at the bottom of the window, about 7,500 points below the target. The first
    /// step goes all but a viewport of the estimate; an overshoot turns the walk round once.
    @Test func aFarTargetIsReachedInOneStepAndAnOvershootWalkedBack() {
        var landing = TimelineLanding(top: 16)
        func seen(_ offset: CGFloat, _ minY: CGFloat?, away: CGFloat?) -> Seen {
            Seen(offset: offset, contentHeight: 11_300, viewport: 532, minY: minY, targetAway: away)
        }
        #expect(landing.step(seen(10_800, nil, away: -7_600)) == .init(action: .wait))
        #expect(landing.step(seen(10_800, nil, away: -7_600)) == .init(action: .reissue))
        #expect(landing.step(seen(10_800, nil, away: -7_600)) == .init(action: .wait))
        #expect(landing.step(seen(10_800, nil, away: -7_600)) == .init(action: .scroll(3_732)))
        // The estimate overshot: the target is now below, and the walk turns round a viewport.
        #expect(landing.step(seen(3_732, nil, away: 700)) == .init(action: .scroll(4_264)))
        #expect(landing.step(seen(4_264, 200, away: nil)) == .init(action: .scroll(4_448)))
        #expect(landing.step(seen(4_448, 16, away: nil)) == .init(action: .wait))
        #expect(landing.step(seen(4_448, 16, away: nil)) == .init(action: .done))
        #expect(landing.reissues == 1 && landing.ticks == 8)
    }

    @Test func aLeapToTheEdgeUsesTheNewLayoutForTheReturnStep() {
        var landing = TimelineLanding(top: 16)
        // A wheel-then-jump left the target unmounted and the visible rows gave an estimate
        // above the start. At zero the stack revised its height and the target lay below.
        let before = Seen(offset: 2_974, contentHeight: 8_140, viewport: 532, minY: nil, targetAway: -4_000)
        #expect(landing.step(before) == .init(action: .wait))
        #expect(landing.step(before) == .init(action: .reissue))
        #expect(landing.step(before) == .init(action: .wait))
        #expect(landing.step(before) == .init(action: .scroll(0)))
        let atEdge = Seen(offset: 0, contentHeight: 10_908, viewport: 532, minY: nil, targetAway: 2_690)
        #expect(landing.step(atEdge) == .init(action: .scroll(2_690)))
        #expect(landing.step(seen(2_690, 273)) == .init(action: .scroll(2_947)))
        #expect(landing.step(seen(2_947, 16)) == .init(action: .wait))
        #expect(landing.step(seen(2_947, 16)) == .init(action: .done))
    }

    @Test func aJumpToAnOlderRowUsesTheFullEstimateFromTheDocumentEnd() {
        // After both ID scrolls, the short document still puts only later rows on screen.
        let atEnd = Seen(offset: 3_183, contentHeight: 3_715, viewport: 532, minY: nil, targetAway: -2_359)
        var jump = TimelineLanding(top: 16)
        #expect(jump.step(atEnd) == .init(action: .wait))
        #expect(jump.step(atEnd) == .init(action: .reissue))
        #expect(jump.step(atEnd) == .init(action: .wait))
        #expect(jump.step(atEnd) == .init(action: .scroll(824)))
        let laidOut = Seen(offset: 824, contentHeight: 13_983, viewport: 532, minY: nil, targetAway: -380)
        #expect(jump.step(laidOut) == .init(action: .scroll(292)))
        #expect(jump.step(seen(292, 168)) == .init(action: .scroll(444)))
        #expect(jump.step(seen(444, 16)) == .init(action: .wait))
        #expect(jump.step(seen(444, 16)) == .init(action: .done))

        var latest = TimelineLanding(top: 16, landingLatest: true)
        #expect(latest.step(atEnd) == .init(action: .wait))
        #expect(latest.step(atEnd) == .init(action: .reissue))
        #expect(latest.step(atEnd) == .init(action: .wait))
        #expect(latest.step(atEnd) == .init(action: .scroll(1_356)))
    }

    @Test func aWalkStopsAtTheDocumentsEnds() {
        var up = TimelineLanding(top: 16)
        let top = Seen(offset: 300, contentHeight: 7_100, viewport: 532, minY: nil, targetAway: -900)
        #expect(up.step(top) == .init(action: .wait))
        #expect(up.step(top) == .init(action: .reissue))
        #expect(up.step(top) == .init(action: .wait))
        #expect(up.step(top) == .init(action: .scroll(0)))
        // At the top with the target still above: it is not in the mounted window.
        #expect(up.step(Seen(offset: 0, contentHeight: 7_100, viewport: 532, minY: nil, targetAway: -900)) == .init(action: .done))
        var down = TimelineLanding(top: 16)
        let bottom = Seen(offset: 6_400, contentHeight: 7_100, viewport: 532, minY: nil, targetAway: 900)
        #expect(down.step(bottom) == .init(action: .wait))
        #expect(down.step(bottom) == .init(action: .reissue))
        #expect(down.step(bottom) == .init(action: .wait))
        #expect(down.step(bottom) == .init(action: .scroll(6_568)))
    }

    /// The rows on screen go from below the target to above it without its frame appearing: the
    /// walk passed it, and the id scroll, now among measured rows, is asked for instead.
    @Test func aWalkThatTurnsRoundReissuesAndWalksNoMore() {
        var landing = TimelineLanding(top: 16)
        func seen(_ offset: CGFloat, _ up: Bool) -> Seen {
            Seen(offset: offset, contentHeight: 7_100, viewport: 532, minY: nil, targetAway: up ? -900 : 900)
        }
        #expect(landing.step(seen(3_000, true)) == .init(action: .wait))
        #expect(landing.step(seen(3_000, true)) == .init(action: .reissue))
        #expect(landing.step(seen(3_000, true)) == .init(action: .wait))
        #expect(landing.step(seen(3_000, true)) == .init(action: .scroll(2_468)))
        #expect(landing.step(seen(2_468, false)) == .init(action: .reissue))
        #expect(landing.step(seen(2_468, false)) == .init(action: .wait))
        #expect(landing.step(seen(2_468, false)) == .init(action: .reissue))
        #expect(landing.step(seen(2_468, false)) == .init(action: .wait))
        #expect(landing.step(seen(2_468, false)) == .init(action: .done))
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
