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
    /// A row to bring back to a saved distance from the top.
    @Binding var pendingAnchor: TimelineReadingAnchor?
    /// A row to centre, from find, the outline or a link.
    @Binding var pendingJump: String?
    /// Moves asked for from the keyboard: by a distance, or to the top.
    var keyScrolls: TimelineKeyScrolls? = nil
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
            .task(id: requests.pendingAnchor) {
                guard let anchor = requests.pendingAnchor else { return }
                position.scrollTo(id: anchor.id, anchor: .top)
                // The mounted row gives the correction even when the lazy stack's
                // estimated heights leave it away from the top of the viewport.
                for _ in 0..<12 {
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    guard viewport.height > 0, let frame = viewport.frames[anchor.id] else { continue }
                    let corrected = max(0, viewport.offset + frame.minY - anchor.top)
                    if abs(corrected - viewport.offset) > 1 {
                        #if DEBUG
                        TimelineFollowCounters.scrolls += 1
                        #endif
                        position.scrollTo(y: corrected)
                    }
                }
                requests.pendingAnchor = nil
            }
            // One scroll per key press, from the press; never from a geometry callback.
            .onChange(of: requests.keyScrolls?.serial) { performKeyScroll() }
            .task(id: requests.pendingJump) {
                guard let id = requests.pendingJump else { return }
                #if DEBUG
                TimelineFollowCounters.scrolls += 1
                #endif
                position.scrollTo(id: id, anchor: .center)
                requests.pendingJump = nil
            }
    }
}

extension TimelineScroller {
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
        let following = last - target < TimelineFollowGeometry.tolerance
        if requests.following != following { requests.following = following }
        #if DEBUG
        TimelineFollowCounters.scrolls += 1
        #endif
        if keys.move == .top { position.scrollTo(edge: .top) } else { position.scrollTo(y: target) }
    }
}

private struct TimelineRestoreRequest: Equatable {
    let offset: CGFloat?
    let loaded: Bool
}
