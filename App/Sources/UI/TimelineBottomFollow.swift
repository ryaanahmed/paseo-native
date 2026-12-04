import SwiftUI

#if DEBUG
/// Counts the programmatic scrolls the session timeline issues, so a test can bound them per event,
/// and keeps the last 64 follow decisions for its report.
@MainActor enum TimelineFollowCounters {
    static var scrolls = 0
    static var log: [String] = []

    static func note(_ entry: String) {
        log.append(entry)
        if log.count > 64 { log.removeFirst(log.count - 64) }
    }
}
#endif

/// The scroll view's position along the timeline. `viewport` is the container's height, which already
/// excludes the safe-area insets (the composer below, the toolbar above): at the bottom,
/// `offset + viewport == height`. Adding `contentInsets.bottom` again made a view at the bottom read as
/// the composer's height short of it.
struct TimelineFollowGeometry: Equatable {
    var offset: CGFloat
    var height: CGFloat
    var viewport: CGFloat

    static let tolerance: CGFloat = 32

    var distanceFromBottom: CGFloat { height - offset - viewport }
    var nearBottom: Bool { distanceFromBottom < Self.tolerance }

    /// Follow intent once a scroll the person made has come to rest: on at the bottom, and on when
    /// the scroll reached the bottom at `bottomOffset` and did not move up after it. Content that
    /// arrives during the gesture grows below a view the anchor no longer holds, so the rest point
    /// can be short of the bottom without the person having moved away from it.
    func followingAfterUserScroll(bottomOffset: CGFloat?) -> Bool {
        if nearBottom { return true }
        guard let bottomOffset else { return false }
        return offset >= bottomOffset - 1
    }

    init(offset: CGFloat, height: CGFloat, viewport: CGFloat) {
        self.offset = offset; self.height = height; self.viewport = viewport
    }

    init(_ geometry: ScrollGeometry) {
        self.init(offset: geometry.contentOffset.y, height: geometry.contentSize.height,
                  viewport: geometry.containerSize.height)
    }
}

/// Where a scroll phase change sits in a scroll the person makes.
enum TimelineUserScroll: Equatable {
    case began, ended, neither

    static func isUser(_ phase: ScrollPhase) -> Bool {
        phase == .tracking || phase == .interacting || phase == .decelerating
    }

    init(from old: ScrollPhase, to new: ScrollPhase) {
        if Self.isUser(new) && !Self.isUser(old) { self = .began }
        else if !Self.isUser(new) && Self.isUser(old) { self = .ended }
        else { self = .neither }
    }
}

/// The scroll view's latest geometry and gesture state, for the tasks below. A reference that no view
/// body reads: writing it from the geometry callback invalidates nothing.
@MainActor final class TimelineFollowTracker {
    var geometry = TimelineFollowGeometry(offset: 0, height: 0, viewport: 0) {
        didSet { geometryChanges += 1 }
    }
    private(set) var geometryChanges = 0
    var userScrolling = false
    /// Set from a scroll's start until its rest is decided.
    var userScrollStart: TimelineFollowGeometry?
    /// The latest offset at which that scroll was at the bottom (its start counts only while following).
    var userScrollBottomOffset: CGFloat?
    var jumpsDone = 0
}

private struct TimelineBottomKey: Equatable {
    let jumps: Int
    let revision: Int?
    let resumes: Int
}

/// Keeps the bottom of the timeline in view while the person follows it.
///
/// The size-change anchor holds the bottom as content grows. Follow intent changes only on scroll
/// phase events: a scroll the person starts turns the anchor off for its duration, and where it comes
/// to rest decides whether following continues. The modifier scrolls only from a task keyed on an
/// event (a jump, new content while following, following resumed short of the bottom), at most a
/// fixed number of times, and never from a geometry or phase callback, so no layout pass starts another.
struct TimelineBottomFollow: ViewModifier {
    @Binding var following: Bool
    @Binding var position: ScrollPosition
    var enabled: Bool
    var bottomID: String? = nil
    /// Each increment is one jump to the bottom: one scroll, then the bounded corrections.
    var jumps = 0
    /// Changes when content arrives; while following, each change checks the bottom is still in view.
    var revision: Int? = nil

    @State private var tracker = TimelineFollowTracker()
    @State private var selectingText = false
    @State private var userScrolling = false
    @State private var userScrollEnds = 0
    @State private var resumes = 0

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(ReplySelectionPreference.self) { selected in
                if selectingText != selected { selectingText = selected }
                if selected, following { following = false }
            }
            .defaultScrollAnchor(following && enabled && !selectingText && !userScrolling ? .bottom : .top,
                                 for: .sizeChanges)
            .onScrollGeometryChange(for: TimelineFollowGeometry.self) { TimelineFollowGeometry($0) } action: { _, new in
                tracker.geometry = new
                if tracker.userScrollStart != nil, new.nearBottom { tracker.userScrollBottomOffset = new.offset }
            }
            .onScrollPhaseChange { old, new in
                switch TimelineUserScroll(from: old, to: new) {
                case .began:
                    tracker.userScrolling = true
                    tracker.userScrollStart = tracker.geometry
                    tracker.userScrollBottomOffset = following && tracker.geometry.nearBottom ? tracker.geometry.offset : nil
                    userScrolling = true
                case .ended:
                    tracker.userScrolling = false
                    userScrollEnds += 1
                case .neither:
                    break
                }
            }
            // While something else positions the list (a jump, a restore), a scroll that began before it
            // must not decide follow afterwards by comparing an offset from before with one after.
            .onChange(of: enabled) { _, now in
                guard !now else { return }
                tracker.userScrollStart = nil
                tracker.userScrollBottomOffset = nil
                if userScrolling { userScrolling = false }
            }
            // Where a scroll the person made came to rest. A mouse wheel step reports its phases before
            // its movement is laid out, so wait for the geometry to move and then hold still for a
            // frame, at most eight frames.
            .task(id: userScrollEnds) {
                guard userScrollEnds > 0 else { return }
                var changes = tracker.geometryChanges
                var moved = false
                for frame in 0..<8 {
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    let now = tracker.geometryChanges
                    if now != changes { moved = true }
                    else if moved || frame >= 3 { break }
                    changes = now
                }
                guard !tracker.userScrolling, let start = tracker.userScrollStart else { return }
                let bottomOffset = tracker.userScrollBottomOffset
                tracker.userScrollStart = nil
                tracker.userScrollBottomOffset = nil
                userScrolling = false
                guard enabled, !selectingText else { return }
                let end = tracker.geometry
                let next = end.followingAfterUserScroll(bottomOffset: bottomOffset)
                #if DEBUG
                TimelineFollowCounters.note("rest from \(Int(start.distanceFromBottom)) to \(Int(end.distanceFromBottom)) following=\(next)")
                #endif
                if next != following { following = next }
                if next, !end.nearBottom { resumes += 1 }
            }
            // The only place follow scrolls: once for a jump, then at most 12 checks 16 ms apart, each
            // scrolling again only when the list is more than the tolerance short of the bottom. It
            // stops when the person scrolls or follow turns off, and once the bottom held twice.
            .task(id: TimelineBottomKey(jumps: jumps, revision: following && enabled ? revision : nil, resumes: resumes)) {
                guard following, enabled else { return }
                if jumps != tracker.jumpsDone {
                    tracker.jumpsDone = jumps
                    scrollToBottom("jump")
                }
                var held = 0
                for check in 0..<12 {
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    // A scroll the person made decides follow first; the decision restarts this task.
                    guard following, enabled, !tracker.userScrolling, tracker.userScrollStart == nil else { return }
                    let distance = tracker.geometry.distanceFromBottom
                    #if DEBUG
                    TimelineFollowCounters.note("check \(check) distance=\(Int(distance))")
                    #endif
                    if distance < TimelineFollowGeometry.tolerance {
                        held += 1
                        if held == 2 { return }
                    } else {
                        held = 0
                        scrollToBottom("correct")
                    }
                }
            }
    }

    private func scrollToBottom(_ reason: String) {
        #if DEBUG
        TimelineFollowCounters.scrolls += 1
        TimelineFollowCounters.note(reason)
        #endif
        if let bottomID { position.scrollTo(id: bottomID, anchor: .bottom) }
        else { position.scrollTo(edge: .bottom) }
    }
}
