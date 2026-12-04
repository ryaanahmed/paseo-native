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
    /// A saved offset to restore once, when the timeline is loaded.
    @Binding var restoreOffset: CGFloat?
    var loaded: Bool
    /// A row to bring to a distance from the top: a jump's target, a saved position, or the row
    /// being read when the mounted window changes.
    @Binding var pendingHold: TimelineHold?
}

/// The session timeline's scroll view and the position it binds.
///
/// The scroll view writes its position on every scroll step. That state lives here, so a step
/// re-runs this body and not the session view's. The rows are built by the session view and passed
/// in as `content`, which a step leaves unchanged, so they are not rebuilt either.
struct TimelineScroller<Content: View>: View {
    static var bottomID: String { "paseo-timeline-bottom" }

    @State private var position: ScrollPosition
    let requests: TimelineScrollRequests
    /// Where the list is, written by the session view's geometry callbacks; read here by the tasks.
    let viewport: TimelineViewport
    let content: Content

    init(initialPosition: ScrollPosition, requests: TimelineScrollRequests, viewport: TimelineViewport,
         @ViewBuilder content: () -> Content) {
        _position = State(initialValue: initialPosition)
        self.requests = requests
        self.viewport = viewport
        self.content = content()
    }

    var body: some View {
        #if DEBUG
        let _ = TimelineScrollMetrics.active?.count("scrollerBody")
        #endif
        ScrollView { content }
            .scrollPosition($position)
            .modifier(TimelineBottomFollow(following: requests.$following, position: $position,
                                           enabled: requests.followEnabled, bottomID: Self.bottomID,
                                           jumps: requests.bottomJumps, revision: requests.revision))
            // A saved reading offset is restored once, when the session opens with its timeline loaded:
            // from this task, after the scroll view has a size, never from a geometry callback.
            .task(id: TimelineRestoreRequest(offset: requests.restoreOffset, loaded: requests.loaded)) {
                guard let offset = requests.restoreOffset, requests.loaded else { return }
                for _ in 0..<30 where viewport.height <= 0 {
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                }
                requests.restoreOffset = nil
                guard viewport.height > 0 else { return }
                #if DEBUG
                TimelineFollowCounters.scrolls += 1
                #endif
                position.scrollTo(y: min(offset, max(0, viewport.contentHeight - viewport.height)))
            }
            .task(id: requests.pendingHold) {
                guard let hold = requests.pendingHold else { return }
                guard await land(hold.anchor) else { return }
                requests.pendingHold = nil
            }
    }
}

extension TimelineScroller {
    /// Brings `anchor`'s row to its distance from the top: one id scroll, then the corrections
    /// `TimelineLanding` decides, one per 16 ms tick, at most `TimelineLanding.maxTicks` ticks.
    /// false when the task was cancelled before the landing finished.
    private func land(_ anchor: TimelineReadingAnchor) async -> Bool {
        countScroll("land \(anchor.id)")
        position.scrollTo(id: anchor.id, anchor: .top)
        var landing = TimelineLanding(top: anchor.top)
        while !landing.finished {
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return false }
            let minY = viewport.frames[anchor.id]?.minY
            // The geometry callback's offset can be a pass behind the rows: right after the mounted
            // window is replaced while a wheel scroll's phase is open, it still names the old
            // document. When it puts the row outside the document, the row's own top in the
            // content and in the viewport give the offset instead.
            var offset = viewport.offset
            if let minY, let documentTop = viewport.documentTops[anchor.id],
               offset + minY < -1 || offset + minY > viewport.contentHeight + 1 {
                #if DEBUG
                TimelineFollowCounters.note("land offset \(Int(offset)) behind; from the row \(Int(documentTop - minY))")
                #endif
                offset = documentTop - minY
            }
            let step = landing.step(TimelineLanding.Observation(
                offset: offset, contentHeight: viewport.contentHeight, viewport: viewport.height, minY: minY))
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
                countScroll("land reissue")
                position.scrollTo(id: anchor.id, anchor: .top)
            case .scroll(let y):
                countScroll("land correct")
                position.scrollTo(y: y)
            }
        }
        #if DEBUG
        TimelineFollowCounters.note("landed \(anchor.id) minY=\(viewport.frames[anchor.id].map { Int($0.minY.rounded()) } ?? -1)")
        #endif
        return true
    }

    private func countScroll(_ reason: String) {
        #if DEBUG
        TimelineFollowCounters.scrolls += 1
        TimelineFollowCounters.note(reason)
        #endif
    }
}

private struct TimelineRestoreRequest: Equatable {
    let offset: CGFloat?
    let loaded: Bool
}
