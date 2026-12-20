import PaseoKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

#if DEBUG
/// Counts the programmatic scrolls the session timeline issues, so a test can bound them per event,
/// and keeps the last 64 follow decisions for its report.
@MainActor enum TimelineFollowCounters {
    static var scrolls = 0
    /// Times a scroll the person made came to rest and turned following on or off. The session view
    /// draws each change (the chip), so a test that counts session bodies per step allows for these.
    static var followChanges = 0
    static var log: [String] = []
    /// The follow modifier's latest scroll geometry, for a test to set beside AppKit's.
    static var geometry = TimelineFollowGeometry(offset: 0, height: 0, viewport: 0)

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
    var openDisplay: SessionOpenPhases.Display?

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

    init(_ geometry: ScrollGeometry, openDisplay: SessionOpenPhases.Display? = nil) {
        self.init(offset: geometry.contentOffset.y, height: geometry.contentSize.height,
                  viewport: geometry.containerSize.height)
        self.openDisplay = openDisplay
    }
}

/// AppKit's own scroll view under the timeline. SwiftUI's scroll geometry can run ahead of it: when
/// the size-change anchor holds the bottom as content grows, SwiftUI can move its offset while the
/// clip view stays where it was, and the geometry then reads the bottom while the new content sits
/// below the fold. The follow check reads the distance here when it has one.
@MainActor final class TimelineClipReader {
    #if os(macOS)
    weak var scrollView: NSScrollView?
    #endif

    /// Points of document below the visible area, as AppKit lays it out: the composer's inset at the
    /// bottom of the clip view is not visible area. nil before the scroll view is found, and on iOS.
    var distanceFromBottom: CGFloat? {
        #if os(macOS)
        guard let scrollView, let document = scrollView.documentView else { return nil }
        let clip = scrollView.contentView.bounds
        return document.frame.height - (clip.maxY - scrollView.contentInsets.bottom)
        #else
        return nil
        #endif
    }

    var visibleDocumentY: Range<CGFloat>? {
        #if os(macOS)
        guard let scrollView else { return nil }
        let bounds = scrollView.contentView.bounds
        let top = bounds.minY + scrollView.contentInsets.top
        return top..<max(top, bounds.maxY - scrollView.contentInsets.bottom)
        #else
        return nil
        #endif
    }

    var landingPosition: TimelineLanding.ClipPosition? {
        guard let visible = visibleDocumentY, !visible.isEmpty, let gap = distanceFromBottom else { return nil }
        return TimelineLanding.ClipPosition(offset: visible.lowerBound, end: max(0, visible.lowerBound + gap))
    }

    /// Moves the clip view to the end of the document. Used only when SwiftUI's geometry already
    /// reads the bottom: a SwiftUI scroll to where SwiftUI believes the list is changes nothing, and
    /// this puts AppKit where SwiftUI believes it is, so the two agree again.
    func scrollToBottom() {
        #if os(macOS)
        guard let scrollView, let document = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let y = max(-scrollView.contentInsets.top,
                    document.frame.height - clip.bounds.height + scrollView.contentInsets.bottom)
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: y))
        scrollView.reflectScrolledClipView(clip)
        #endif
    }
}

/// One check of the follow task: is the bottom in view, and if not, which scroll brings it back.
enum TimelineFollowCheck: Equatable {
    /// The end of the document is in view.
    case held
    /// A SwiftUI scroll to the bottom marker.
    case scroll
    /// SwiftUI reads the bottom and AppKit does not: move the clip view itself.
    case clip

    /// `reported` is SwiftUI's distance from the bottom; `appKit` is AppKit's, nil when there is
    /// none (iOS, or before the scroll view is found). A clip view more than the tolerance past the
    /// end of the document (the document shrank under it) is not at the bottom either.
    static func decide(reported: CGFloat, appKit: CGFloat?) -> TimelineFollowCheck {
        let tolerance = TimelineFollowGeometry.tolerance
        guard let appKit else { return reported < tolerance ? .held : .scroll }
        if appKit < tolerance && appKit > -tolerance { return .held }
        return reported < tolerance && reported > -tolerance ? .clip : .scroll
    }
}

#if os(macOS)
/// Placed behind the timeline's content: finds the scroll view that holds it, once it is in a window.
struct TimelineClipProbe: NSViewRepresentable {
    let reader: TimelineClipReader

    final class ProbeView: NSView {
        let reader: TimelineClipReader
        init(reader: TimelineClipReader) { self.reader = reader; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reader.scrollView = enclosingScrollView
        }
    }

    func makeNSView(context: Context) -> ProbeView { ProbeView(reader: reader) }
    func updateNSView(_ view: ProbeView, context: Context) {}
}
#endif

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
    struct Latest {
        let isVisible: @MainActor () -> Bool
        let viewportIsBlank: @MainActor () -> Bool
        let land: @MainActor (_ canScroll: @MainActor () -> Bool) async -> Void
    }

    @Binding var following: Bool
    @Binding var position: ScrollPosition
    var enabled: Bool
    var bottomID: String? = nil
    /// Each increment is one jump to the bottom: one scroll, then the bounded corrections.
    var jumps = 0
    /// Changes when content arrives; while following, each change checks the bottom is still in view.
    var revision: Int? = nil
    /// AppKit's distance from the bottom, which the check prefers to SwiftUI's geometry.
    var clip: TimelineClipReader? = nil
    var latest: Latest? = nil

    @State private var tracker = TimelineFollowTracker()
    @State private var selectingText = false
    @State private var userScrolling = false
    @State private var userScrollEnds = 0
    @State private var resumes = 0

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(ReplySelectionPreference.self) { selected in
                StallRecorder.shared.selection(selected)
                if selectingText != selected { selectingText = selected }
                if selected, following { following = false }
            }
            .defaultScrollAnchor(following && enabled && !selectingText && !userScrolling ? .bottom : .top,
                                 for: .sizeChanges)
            .onScrollGeometryChange(for: TimelineFollowGeometry.self) { TimelineFollowGeometry($0) } action: { _, new in
                tracker.geometry = new
                #if DEBUG
                TimelineFollowCounters.geometry = new
                #endif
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
                if next != following {
                    following = next
                    #if DEBUG
                    TimelineFollowCounters.followChanges += 1
                    #endif
                }
                if next, !end.nearBottom { resumes += 1 }
            }
            // The only place follow scrolls: once for a jump, then at most 12 checks 16 ms apart, each
            // scrolling again only when the list is more than the tolerance from the bottom, as AppKit
            // has it on macOS. It stops when the person scrolls or follow turns off, and once the
            // bottom held twice.
            .task(id: TimelineBottomKey(jumps: jumps, revision: following && enabled ? revision : nil, resumes: resumes)) {
                guard following, enabled else { return }
                if jumps != tracker.jumpsDone {
                    tracker.jumpsDone = jumps
                    scrollToBottom("jump")
                }
                var held = 0
                var hidden = 0
                for check in 0..<12 {
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    // A scroll the person made decides follow first; the decision restarts this task.
                    guard following, enabled, !tracker.userScrolling, tracker.userScrollStart == nil else { return }
                    let reported = tracker.geometry.distanceFromBottom
                    let appKit = clip?.distanceFromBottom
                    let decision = TimelineFollowCheck.decide(reported: reported, appKit: appKit)
                    if decision == .held, let latest, !latest.isVisible() {
                        held = 0
                        hidden += 1
                        #if DEBUG
                        TimelineFollowCounters.note("check \(check) last item outside viewport")
                        #endif
                        // Give the latest row a tick to report its frame. An earlier item can
                        // still be in view while the latest row is being laid out.
                        if hidden == 2 {
                            guard latest.viewportIsBlank() else { return }
                            await latest.land {
                                following && enabled && !tracker.userScrolling && tracker.userScrollStart == nil
                            }
                            return
                        }
                        continue
                    }
                    hidden = 0
                    #if DEBUG
                    TimelineFollowCounters.note("check \(check) distance=\(appKit.map { Int($0) } ?? -1) reported=\(Int(reported)) \(decision)")
                    #endif
                    switch decision {
                    case .held:
                        held += 1
                        if held == 2 { return }
                    case .scroll:
                        held = 0
                        scrollToBottom("correct")
                    case .clip:
                        held = 0
                        #if DEBUG
                        TimelineFollowCounters.scrolls += 1
                        TimelineFollowCounters.note("correct clip")
                        #endif
                        clip?.scrollToBottom()
                    }
                }
            }
    }

    private func scrollToBottom(_ reason: String) {
        #if DEBUG
        TimelineFollowCounters.scrolls += 1
        TimelineFollowCounters.note(reason)
        #endif
        StallRecorder.shared.programmaticScroll()
        // The session column reserves its full height before drawing rows. Follow that edge,
        // including any permission cards after the last row.
        if let bottomID { position.scrollTo(id: bottomID, anchor: .bottom) }
        else { position.scrollTo(edge: .bottom) }
    }
}
