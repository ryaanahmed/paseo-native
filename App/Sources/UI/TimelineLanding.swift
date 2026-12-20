import CoreGraphics

/// Brings a row to a distance from the top of the viewport, one 16 ms tick at a
/// time. A pure step function: the scroller feeds it what the viewport recorded and performs the
/// action it returns, so the rule is tested without a window.
///
/// A row's recorded frame is used only when it agrees with the offset it is read with. Right after
/// the mounted rows change while a wheel scroll's phase is still open, the first frame a row
/// reports can belong to another offset (its top lies outside the document), and a row can leave
/// the lazy stack without clearing its frame, which then stops moving when the offset does. A hold
/// that trusted either scrolled to the end of the list, or walked the list to its bottom by the
/// same distance on every tick.
///
/// The mounted extent locates a target before its view exists. Once it appears the actual frame
/// handles any difference between a control's natural height and its reserved scroll distance.
struct TimelineLanding: Equatable {
    /// Where a jump puts its target's top, in points below the top of the viewport.
    static let inset: CGFloat = 16
    /// The most ticks one landing runs.
    static let maxTicks = 16
    /// The most times a landing issues the id scroll again after the first.
    static let maxReissues = 3

    /// What the viewport recorded at a tick. `minY` is the target row's top relative to the
    /// viewport, nil when no frame is recorded for it.
    struct Observation: Equatable {
        var offset: CGFloat
        var contentHeight: CGFloat
        var viewport: CGFloat
        var minY: CGFloat?
        /// Document coordinate reserved for the target, including the column's top margin.
        var reservedTop: CGFloat? = nil
        /// Where the target's top lies from the top of the viewport, estimated from the rows on
        /// screen (negative above); nil when that is unknown. Read only when `minY` is nil.
        var targetAway: CGFloat? = nil
        /// A bottom landing derives its target top from the row and viewport heights.
        var targetTop: CGFloat? = nil
    }

    /// The native clip's offset and scrollable end, sampled only while a landing is active.
    struct ClipPosition {
        let offset: CGFloat
        let end: CGFloat

        func movedOutsideLanding(from previous: Self, toward target: CGFloat, following: Bool) -> Bool {
            // The scroll request may still be queued. Layout can also clamp either position
            // when the estimated document shrinks, or hold the bottom during latest recovery.
            if abs(offset - previous.offset) <= 1 || isAt(previous.offset) { return false }
            if isAt(target) { return false }
            if following, isAt(previous.offset + end - previous.end) { return false }
            return true
        }

        private func isAt(_ expected: CGFloat) -> Bool {
            abs(offset - min(end, max(0, expected))) <= 1
        }
    }

    enum Action: Equatable {
        /// Nothing to do this tick.
        case wait
        /// Issue the id scroll to the target again.
        case reissue
        /// Scroll to this offset.
        case scroll(CGFloat)
        /// The landing is over.
        case done
    }

    struct Step: Equatable {
        var action: Action
        /// The recorded frame disagreed with the offset and was not used this tick.
        var rejected = false
        /// The frame stopped moving with the offset: the row left the stack without clearing it,
        /// and the caller forgets it. A frame outside the document is kept: the offset or the
        /// content height it was read with can be a pass behind, and a row that does not move never
        /// reports its frame again.
        var forget = false
    }

    /// The target's top, in points below the top of the viewport.
    let top: CGFloat
    private let landingLatest: Bool
    private(set) var ticks = 0
    private(set) var reissues = 0
    private(set) var finished = false
    private var missing = 0
    private var settled = 0
    /// The direction of the walk toward a target with no frame: true up, false down.
    private var walkingUp: Bool?
    /// The walk's first step went most of an estimated distance, which can overshoot: the walk may
    /// turn round once after it.
    private var leapt = false
    /// A walk turned round: the target was passed without a frame, and the landing walks no more.
    private var walkTurned = false
    /// The offset and the row's top when the last correction was issued.
    private var correctionOffset: CGFloat?
    private var correctionMinY: CGFloat?

    init(top: CGFloat, landingLatest: Bool = false) {
        self.top = top
        self.landingLatest = landingLatest
    }

    mutating func step(_ seen: Observation) -> Step {
        guard !finished else { return Step(action: .done) }
        ticks += 1
        let step = decide(seen)
        if step.action == .done || ticks >= Self.maxTicks { finished = true }
        return step
    }

    private mutating func decide(_ seen: Observation) -> Step {
        // The scroll view has no size yet: nothing can be read.
        guard seen.viewport > 0 else { return Step(action: .wait) }

        // 1. A frame outside the document, or one that did not move when the offset did after a
        //    correction, belongs to another offset: treat it as missing. Only the second is forgotten.
        var minY = seen.minY
        var rejected = false
        var forget = false
        if let y = minY {
            let documentTop = seen.offset + y
            let outside = documentTop < -1 || documentTop > seen.contentHeight + 1
            var stale = false
            if let offset = correctionOffset, let correctedFrom = correctionMinY {
                stale = abs(seen.offset - offset) > 1 && abs(y - correctedFrom) < 0.5
            }
            if outside || stale {
                rejected = true
                forget = stale
                minY = nil
            }
        }

        // Position a virtual row directly. A stale frame never overrides the reservation.
        if minY == nil, let reserved = seen.reservedTop {
            let last = max(0, seen.contentHeight - seen.viewport)
            let target = min(last, max(0, reserved - (seen.targetTop ?? top)))
            guard abs(target - seen.offset) > 1, reissues < Self.maxReissues else {
                return Step(action: .wait, rejected: rejected, forget: forget)
            }
            reissues += 1
            return Step(action: .scroll(target), rejected: rejected, forget: forget)
        }

        // 2. Missing for two ticks in a row: issue the id scroll again. Missing for two more after
        //    that: walk toward the target's estimate, on every tick after that while it stays
        //    missing, until the walk reaches the document's end. A walk that turns round, other than
        //    once after its first step, passed the target without a frame, and with no estimate there
        //    is no walk: then issue the id scroll again, at most `maxReissues` times in all; after
        //    that there is nothing left to try.
        guard let y = minY else {
            settled = 0
            correctionOffset = nil
            correctionMinY = nil
            missing += 1
            if !walkTurned, reissues > 0, let away = seen.targetAway, walkingUp != nil || missing >= 2 {
                let up = away < 0
                let last = max(0, seen.contentHeight - seen.viewport)
                var distance = seen.viewport
                if walkingUp == nil {
                    leapt = abs(away) > 2 * seen.viewport
                    if leapt {
                        // The short document can underestimate the distance from its end to the older row.
                        let fromEnd = abs(seen.offset - last) <= 1
                        distance = abs(away)
                        if !up || !fromEnd || landingLatest { distance -= seen.viewport }
                    }
                } else if walkingUp != up {
                    // Turned round. After the first step's estimate that is an overshoot; otherwise
                    // the walk passed the target without a frame.
                    if leapt {
                        // Reaching a document edge can lay out a different set of rows and revise the
                        // stack's estimate. Use that new distance to get back into range in one step.
                        if seen.offset <= 1 || seen.offset >= last - 1 { distance = abs(away) }
                        leapt = false
                    } else { walkTurned = true }
                }
                if !walkTurned {
                    missing = 0
                    walkingUp = up
                    let next = min(last, max(0, seen.offset + (up ? -distance : distance)))
                    guard abs(next - seen.offset) > 1 else { return Step(action: .done, rejected: rejected, forget: forget) }
                    return Step(action: .scroll(next), rejected: rejected, forget: forget)
                }
            }
            if walkingUp != nil {
                walkingUp = nil
                walkTurned = true
                missing = 2
            }
            guard missing >= 2 else { return Step(action: .wait, rejected: rejected, forget: forget) }
            missing = 0
            guard reissues < Self.maxReissues else { return Step(action: .done, rejected: rejected, forget: forget) }
            reissues += 1
            return Step(action: .reissue, rejected: rejected, forget: forget)
        }
        missing = 0
        walkingUp = nil
        leapt = false

        // 3. An accepted frame. When neither the offset nor the row moved since the last correction,
        //    that scroll had no effect (the row is too near the end to reach the inset): done.
        if let offset = correctionOffset, let correctedFrom = correctionMinY,
           abs(seen.offset - offset) <= 1, abs(y - correctedFrom) < 0.5 {
            return Step(action: .done)
        }
        let corrected = max(0, seen.offset + y - (seen.targetTop ?? top))
        if abs(corrected - seen.offset) > 1 {
            settled = 0
            correctionOffset = seen.offset
            correctionMinY = y
            return Step(action: .scroll(corrected))
        }

        // 4. Two accepted ticks in a row within a point: landed.
        settled += 1
        return Step(action: settled >= 2 ? .done : .wait)
    }
}
