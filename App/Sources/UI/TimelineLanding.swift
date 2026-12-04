import CoreGraphics

/// Brings a row to a distance from the top of the viewport after an id scroll, one 16 ms tick at a
/// time. A pure step function: the scroller feeds it what the viewport recorded and performs the
/// action it returns, so the rule is tested without a window.
///
/// A row's recorded frame is used only when it agrees with the offset it is read with. Right after
/// the mounted rows change while a wheel scroll's phase is still open, the first frame a row
/// reports can belong to another offset (its top lies outside the document), and a row can leave
/// the lazy stack without clearing its frame, which then stops moving when the offset does. A hold
/// that trusted either scrolled to the end of the list, or walked the list to its bottom by the
/// same distance on every tick.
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
    private(set) var ticks = 0
    private(set) var reissues = 0
    private(set) var finished = false
    private var missing = 0
    private var settled = 0
    /// The offset and the row's top when the last correction was issued.
    private var correctionOffset: CGFloat?
    private var correctionMinY: CGFloat?

    init(top: CGFloat) { self.top = top }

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

        // 2. Missing for two ticks in a row: issue the id scroll again, at most `maxReissues` times;
        //    after that there is nothing left to try.
        guard let y = minY else {
            settled = 0
            correctionOffset = nil
            correctionMinY = nil
            missing += 1
            guard missing >= 2 else { return Step(action: .wait, rejected: rejected, forget: forget) }
            missing = 0
            guard reissues < Self.maxReissues else { return Step(action: .done, rejected: rejected, forget: forget) }
            reissues += 1
            return Step(action: .reissue, rejected: rejected, forget: forget)
        }
        missing = 0

        // 3. An accepted frame. When neither the offset nor the row moved since the last correction,
        //    that scroll had no effect (the row is too near the end to reach the inset): done.
        if let offset = correctionOffset, let correctedFrom = correctionMinY,
           abs(seen.offset - offset) <= 1, abs(y - correctedFrom) < 0.5 {
            return Step(action: .done)
        }
        let corrected = max(0, seen.offset + y - top)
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
