import SwiftUI

/// What the session view asks its scroller to do. Each value is the session view's own state; the
/// scroller clears the one-shot requests through the bindings once it has issued them.
struct TimelineScrollRequests {
    /// Following the bottom: the follow modifier holds it and turns it off when the person scrolls away.
    @Binding var following: Bool
    var followEnabled: Bool
    /// Each increment is one jump to the bottom.
    var bottomJumps: Int
    /// Changes when the displayed rows change; while following, each change checks the bottom.
    var revision: Int?
    /// The last item of the mounted window, used to verify a landing at latest.
    var latestID: String? = nil
    /// A row to bring to a distance from the top: a jump's target, a saved position, or the row
    /// being read when the mounted window changes.
    @Binding var pendingHold: TimelineHold?
    /// Moves asked for from the keyboard: by a distance, or to the top.
    var keyScrolls: TimelineKeyScrolls? = nil
    /// Called once per key scroll, after the scroll is issued. A key scroll opens no scroll phase, so
    /// the session view schedules here the rest check a wheel scroll's end schedules.
    var keyScrolled: (@MainActor () -> Void)? = nil
}

/// Scrolls the keyboard asks of one session's timeline. Made once per session view and observed by its scroller,
/// so a request redraws the scroller alone. The bottom is not here: the jump to the newest message, which also
/// turns following back on, is `ScrollToBottomRequests`.
@Observable @MainActor final class TimelineKeyScrolls {
    enum Move: Equatable {
        /// Points down the timeline; negative is up.
        case points(CGFloat)
        /// A fraction of the visible height down the timeline; negative is up.
        case pages(CGFloat)
        case top
    }

    private(set) var serial = 0
    private(set) var move = Move.top

    func request(_ move: Move) {
        self.move = move
        serial += 1
    }
}

/// The session timeline's scroll view and the position it binds.
///
/// The scroll view writes its position on every scroll step. That state lives here, so a step
/// re-runs this body and not the session view's. The rows are built by the session view and passed
/// in as `content`, which a step leaves unchanged, so they are not rebuilt either.
struct TimelineScroller<Content: View>: View {
    static var bottomID: String { "paseo-timeline-bottom" }

    @State private var position: ScrollPosition
    @State private var clip = TimelineClipReader()
    let requests: TimelineScrollRequests
    /// Where the list is, written by the session view's geometry callbacks; read here by the tasks.
    let viewport: TimelineViewport
    private let mountedRange: Range<Int>
    let content: Content

    init(initialPosition: ScrollPosition, requests: TimelineScrollRequests, viewport: TimelineViewport, mountedRange: Range<Int>,
         @ViewBuilder content: () -> Content) {
        _position = State(initialValue: initialPosition)
        self.requests = requests
        self.viewport = viewport
        self.mountedRange = mountedRange
        self.content = content()
    }

    var body: some View {
        #if DEBUG
        let _ = TimelineScrollMetrics.active?.count("scrollerBody")
        #endif
        ScrollView {
            #if os(macOS)
            content.background(TimelineClipProbe(reader: clip))
            #else
            content
            #endif
        }
            .scrollPosition($position)
            .onChange(of: position) { StallRecorder.shared.count(.scrollPosition) }
            .modifier(TimelineBottomFollow(following: requests.$following, position: $position,
                                           enabled: requests.followEnabled,
                                           jumps: requests.bottomJumps, revision: requests.revision, clip: clip,
                                           latest: latest))
            .task(id: requests.pendingHold) {
                guard let hold = requests.pendingHold else { return }
                #if DEBUG
                TimelineFollowCounters.note("hold \(hold.reason) \(hold.anchor.id) top=\(Int(hold.anchor.top))")
                #endif
                StallRecorder.shared.programmaticScroll()
                guard await land(hold.anchor, canScroll: { requests.pendingHold == hold }) else { return }
                // The landing's corrections leave the position holding a point, which SwiftUI applies
                // again on the next content change unless a scroll it counts as the person's replaced
                // it: the clip view moved by AppKit after a landing went back on the next output.
                // A position with no target holds nothing to apply.
                position = ScrollPosition(idType: String.self)
                requests.pendingHold = nil
            }
            // One scroll per key press, from the press; never from a geometry callback.
            .onChange(of: requests.keyScrolls?.serial) { performKeyScroll() }
    }
}

extension TimelineScroller {
    private var latest: TimelineBottomFollow.Latest? {
        guard let id = requests.latestID else { return nil }
        return TimelineBottomFollow.Latest(isVisible: { latestIsVisible(id) }, viewportIsBlank: {
            viewport.isBlank(in: clip.visibleDocumentY)
        }, land: { canScroll in
            let anchor = TimelineReadingAnchor(id: id, top: TimelineLanding.inset)
            StallRecorder.shared.programmaticScroll()
            let keySerial = requests.keyScrolls?.serial
            guard await land(anchor, latest: true, canScroll: {
                canScroll() && requests.keyScrolls?.serial == keySerial
            }) else { return }
            position = ScrollPosition(idType: String.self)
        })
    }

    private func latestIsVisible(_ id: String) -> Bool {
        viewport.isItemVisible(id, in: clip.visibleDocumentY)
    }

    /// Brings `anchor`'s row to its distance from the top with the bounded corrections
    /// `TimelineLanding` decides, one per 16 ms tick, at most `TimelineLanding.maxTicks` ticks.
    /// false when the task was cancelled before the landing finished.
    private func land(_ anchor: TimelineReadingAnchor, latest: Bool = false,
                      canScroll: @MainActor () -> Bool) async -> Bool {
        guard canScroll() else { return false }
        // Wait for the new slice's origin before issuing a point scroll. Its target can be well
        // outside the visible rows, where no SwiftUI scroll target exists.
        var landing = TimelineLanding(top: anchor.top, landingLatest: latest)
        var visible = false
        var previousClip: TimelineLanding.ClipPosition?
        var pointTarget: CGFloat?
        for _ in 0..<TimelineLanding.maxTicks {
            guard !landing.finished else { break }
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return false }
            guard canScroll() else { return false }

            // A native scroll can move the clip without a SwiftUI phase. A point correction
            // gives us an expected offset so the landing can give way to the reader.
            let currentClip = clip.landingPosition
            if let pointTarget, let previousClip, let currentClip,
               currentClip.movedOutsideLanding(from: previousClip, toward: pointTarget, following: latest) {
                #if DEBUG
                TimelineFollowCounters.note("land interrupted \(anchor.id) tick=\(landing.ticks + 1) clip=\(previousClip.offset)->\(currentClip.offset)")
                #endif
                if latest, requests.following { requests.following = false }
                return true
            }
            previousClip = currentClip
            if latest, latestIsVisible(anchor.id) {
                if visible {
                    #if DEBUG
                    TimelineFollowCounters.note("latest visible \(anchor.id)")
                    #endif
                    return true
                }
                visible = true
                continue
            }
            visible = false
            let frame = viewport.frames[anchor.id]
            var minY = frame?.minY
            // The geometry callback's offset can be a pass behind the rows: right after the mounted
            // window is replaced while a wheel scroll's phase is open, it still names the old
            // document. When it puts the row outside the document, the row's own top in the
            // content and in the viewport give the offset instead.
            var offset = viewport.offset
            if latest, let clip = clip.visibleDocumentY {
                offset = clip.lowerBound
                minY = frame.flatMap { _ in viewport.documentTops[anchor.id].map { $0 - offset } }
            } else if let minY, let documentTop = viewport.documentTops[anchor.id],
               offset + minY < -1 || offset + minY > viewport.contentHeight + 1 {
                #if DEBUG
                TimelineFollowCounters.note("land offset \(Int(offset)) behind; from the row \(Int(documentTop - minY))")
                #endif
                offset = documentTop - minY
            }
            let reservation = viewport.extent?.row(anchor.id)
            let reservedTop = reservation.map { viewport.columnTop + $0.top }
            let targetHeight = frame?.height ?? reservation?.height
            let step = landing.step(TimelineLanding.Observation(
                offset: offset, contentHeight: viewport.contentHeight, viewport: viewport.height, minY: minY,
                reservedTop: reservedTop,
                targetAway: minY == nil && reservation == nil
                    ? viewport.estimatedTop(of: anchor.id, in: mountedRange, landingLatest: latest) : nil,
                targetTop: latest ? targetHeight.map { viewport.height - $0 - anchor.top } : nil))
            if step.forget { viewport.forget(anchor.id) }
            #if DEBUG
            if step.rejected {
                TimelineFollowCounters.note("land rejected minY=\(Int(viewport.frames[anchor.id]?.minY ?? -1)) offset=\(Int(viewport.offset)) content=\(Int(viewport.contentHeight)) forget=\(step.forget)")
            }
            #endif
            switch step.action {
            case .wait, .done:
                break
            case .reissue:
                #if DEBUG
                let shown = viewport.frames.filter { $0.value.maxY > 0 && $0.value.minY < viewport.height }
                    .sorted { $0.value.minY < $1.value.minY }.prefix(3).map { "\($0.key)@\(Int($0.value.minY))" }
                TimelineFollowCounters.note("land missing \(anchor.id): offset=\(Int(viewport.offset)) height=\(Int(viewport.height)) content=\(Int(viewport.contentHeight)) frames=\(viewport.frames.count) shown=\(shown)")
                #endif
                pointTarget = nil
                countScroll("land reissue")
                position.scrollTo(id: anchor.id, anchor: latest ? .bottom : .top)
            case .scroll(let y):
                countScroll("land \(minY == nil ? "locate" : "correct") minY=\(minY.map { Int($0) } ?? -1) offset=\(Int(offset)) content=\(Int(viewport.contentHeight)) to=\(Int(y))")
                pointTarget = y
                position.scrollTo(y: y)
            }
        }
        #if DEBUG
        TimelineFollowCounters.note(latest ? "latest landing exhausted \(anchor.id)" :
            "landed \(anchor.id) minY=\(viewport.frames[anchor.id].map { Int($0.minY.rounded()) } ?? -1)")
        #endif
        return true
    }

    private func countScroll(_ reason: String) {
        #if DEBUG
        TimelineFollowCounters.scrolls += 1
        TimelineFollowCounters.note(reason)
        #endif
    }

    /// Moves by the keyboard's request from where the list is now, within the content. A move up leaves the bottom,
    /// so following stops, as when the person scrolls up; a move that reaches the bottom follows again.
    private func performKeyScroll() {
        guard let keys = requests.keyScrolls, viewport.height > 0 else { return }
        let last = max(0, viewport.contentHeight - viewport.height)
        let target: CGFloat
        switch keys.move {
        case .top: target = 0
        case .points(let distance): target = min(max(0, viewport.offset + distance), last)
        case .pages(let fraction): target = min(max(0, viewport.offset + fraction * viewport.height), last)
        }
        // The key owns the next position and supersedes any anchor landing.
        if requests.pendingHold != nil { requests.pendingHold = nil }
        let following = last - target < TimelineFollowGeometry.tolerance
        if requests.following != following { requests.following = following }
        #if DEBUG
        TimelineFollowCounters.scrolls += 1
        #endif
        StallRecorder.shared.programmaticScroll()
        if keys.move == .top { position.scrollTo(edge: .top) } else { position.scrollTo(y: target) }
        requests.keyScrolled?()
    }
}
