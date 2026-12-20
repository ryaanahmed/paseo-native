import PaseoKit
import SwiftUI

/// 只在本次运行中保留阅读位置，不持久化聊天内容。
@Observable @MainActor final class TimelineReadingState {
    @ObservationIgnored var restoreOnNextAppearance = false
    var expanded: [String: Bool] = [:]
    var historyWindow: AgentTimeline?
    /// Which of the live display items the timeline mounts. Changed only by the session view's
    /// event handlers, through `TimelineWindow`'s functions.
    var window = TimelineWindow()
    @ObservationIgnored var atBottom = true
    @ObservationIgnored var hasPosition = false
    @ObservationIgnored var firstRowID: String?
    @ObservationIgnored var anchor: TimelineReadingAnchor?

    func shouldRestorePosition(enabled: Bool, liveFirstRowID: String?) -> Bool {
        enabled && hasPosition && !atBottom &&
            (historyWindow != nil || firstRowID == liveFirstRowID)
    }
}

enum TimelineSearch {
    static func matches(_ query: String, in rows: [TimelineRow]) -> [String] {
        guard !query.isEmpty else { return [] }
        return rows.compactMap { row in
            switch row.item {
            case .userMessage(let text, _), .assistantMessage(let text, _):
                return text.lowercased().contains(query) ? row.id : nil
            default:
                return nil
            }
        }
    }
}

/// The whole conversation joined to the live tail, and the rows of it that start a turn, for find,
/// the outline and the history window. The join reads every row of the history, tens of thousands in
/// a long session, so it runs off the main actor: the owner calls `update(history:live:)` from an
/// event while a reader shows, and the readers draw the last finished join, which can trail the live
/// tail by one join.
@Observable @MainActor final class TimelineHistoryCache {
    /// The history snapshot joined to the live tail, as of the inputs of the last finished join; the
    /// live timeline itself when there is no history.
    private(set) var joined: AgentTimeline?
    /// The rows of `joined` that start a turn, for the outline. Assigned only when a row in it was
    /// added, removed or changed, so the outline does not redraw for a reply's text.
    private(set) var turnStarts: [TimelineRow] = []

    typealias Join = @Sendable (_ history: AgentTimeline?, _ live: AgentTimeline?) -> AgentTimeline?

    /// What a join is made from.
    private struct Inputs: Sendable {
        let history: AgentTimeline?
        let live: AgentTimeline?
        var key: Key { Key(history: history?.revision, live: live?.revision) }
    }

    /// The revisions of the inputs: a timeline's revision changes whenever its rows do.
    private struct Key: Equatable, Sendable {
        let history: Int?
        let live: Int?
    }

    private struct Result: Sendable {
        let key: Key
        let joined: AgentTimeline?
        /// nil when the turn starts are the ones the join began with.
        let turnStarts: [TimelineRow]?
    }

    @ObservationIgnored private let join: Join
    @ObservationIgnored private var joinedKey: Key?
    /// The inputs of the join in flight; nil when none runs or the one that runs was stopped.
    @ObservationIgnored private var running: Key?
    /// The newest inputs that arrived while a join ran; each arrival replaces the one before.
    @ObservationIgnored private var waiting: Inputs?
    /// The join in flight. Kept until its detached work ends, even when stopped, so two never run.
    @ObservationIgnored private var task: Task<Void, Never>?

    init(join: @escaping Join = { history, live in history?.includingLiveTail(live) ?? live }) {
        self.join = join
    }

    /// Joins `history` to `live` off the main actor, unless the stored join was made from them. While
    /// a join runs, the inputs wait, and newer inputs replace them.
    func update(history: AgentTimeline?, live: AgentTimeline?) {
        let inputs = Inputs(history: history, live: live)
        if task != nil {
            waiting = inputs.key == running ? nil : inputs
            return
        }
        guard inputs.key != joinedKey else { return }
        start(inputs)
    }

    /// The last reader closed or the view went: the join in flight is not installed and nothing waits.
    /// What the store holds stays for the next reader.
    func stop() {
        task?.cancel()
        running = nil
        waiting = nil
    }

    /// Another session: drops the join and stops the one in flight.
    func reset() {
        stop()
        joinedKey = nil
        joined = nil
        if !turnStarts.isEmpty { turnStarts = [] }
    }

    /// The joined timeline for a jump to `id`, and the window around it. The stored join, when it
    /// holds the row; otherwise one join made now, on the main actor, because the row arrived after
    /// the last finished join. A jump is an event, and it already reads the rows to find its target.
    func window(around id: String, history: AgentTimeline?, live: AgentTimeline?) -> (source: AgentTimeline, window: AgentTimeline)? {
        guard let history else {
            guard let live, let window = live.window(around: id) else { return nil }
            return (live, window)
        }
        if let joined, let window = joined.window(around: id) { return (joined, window) }
        guard let now = join(history, live), let window = now.window(around: id) else { return nil }
        return (now, window)
    }

    private func start(_ inputs: Inputs) {
        running = inputs.key
        let join = join, previous = turnStarts
        task = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Self.make(inputs, join: join, previousTurnStarts: previous)
            }.value
            self?.finish(result, installing: !Task.isCancelled)
        }
    }

    private func finish(_ result: Result, installing: Bool) {
        task = nil
        running = nil
        if installing {
            #if DEBUG
            TimelineScrollMetrics.active?.count("joinInstalled")
            #endif
            joined = result.joined
            if let turnStarts = result.turnStarts { self.turnStarts = turnStarts }
            joinedKey = result.key
        }
        if let next = waiting {
            waiting = nil
            if next.key != joinedKey { start(next) }
        }
    }

    /// Runs off the main actor: the join, its turn starts, and whether they differ from `previous`,
    /// each a walk of every joined row.
    private nonisolated static func make(_ inputs: Inputs, join: Join, previousTurnStarts previous: [TimelineRow]) -> Result {
        let joined = join(inputs.history, inputs.live)
        let starts = (joined?.rows ?? []).filter { $0.item.startsTurn }
        #if DEBUG
        if Thread.isMainThread { MainActor.assumeIsolated { TimelineScrollMetrics.active?.count("turnStartRows", joined?.rows.count ?? 0) } }
        #endif
        let same = starts.count == previous.count
            && zip(starts, previous).allSatisfy { $0.id == $1.id && $0.revision == $1.revision }
        return Result(key: inputs.key, joined: joined, turnStarts: same ? nil : starts)
    }
}

extension EnvironmentValues {
    @Entry var timelineReadingState: TimelineReadingState? = nil
}

struct TimelineReadingAnchor: Equatable {
    let id: String
    let top: CGFloat
}

/// A row to put at a distance from the top of the viewport, and why.
struct TimelineHold: Equatable {
    enum Reason {
        /// Find, the outline or a link: the person's scroll cancels it.
        case jump
        /// A saved reading position: the person's scroll cancels it.
        case restore
        /// Keep the read row in place when the mounted window changes. An open scroll phase
        /// alone does not cancel the hold.
        case windowChange
    }
    let anchor: TimelineReadingAnchor
    let reason: Reason
}

/// The extent locates even an unmounted row. Visible rows also report their painted frames,
/// so the reader can return to the same line inside a control with no prepared measurement.
@MainActor final class TimelineViewport {
    var extent: TimelineExtent?
    var columnTop: CGFloat = 0

    private(set) var frames: [String: CGRect] = [:]
    /// Each mounted row's top in the scroll content, which a scroll does not change. With the row's
    /// frame it gives the offset when the geometry callback's offset is a pass behind.
    private(set) var documentTops: [String: CGFloat] = [:]
    var offset: CGFloat = 0
    var height: CGFloat = 0
    var contentHeight: CGFloat = 0
    /// The display whose first geometry this viewport already reported.
    var openGeometry: SessionOpenPhases.Display?
    /// The edge check a scroll's rest schedules, or an edge button's extension; one at a time,
    /// cancelled by a scroll that starts and when the view goes.
    var restCheck: Task<Void, Never>?
    /// A display item's index on the route on screen, set once by the session view. A landing uses
    /// it to locate a missing target relative to the visible anchor and mounted window.
    var itemIndex: (@MainActor (String) -> Int?)?
    /// The anchor as the mounted rows last stood, for saving a position after the rows have gone:
    /// a closing session's rows may drop their frames before the session saves its position.
    private(set) var lastAnchor: TimelineReadingAnchor?
    /// A frame was recorded since `lastAnchor` was computed.
    private var anchorStale = false
    /// The last reported frame and content top of rows that left the lazy stack, for `reappear(_:)`.
    /// Emptied when they reach `departedLimit` entries, twice the most items a window mounts.
    private var departedFrames: [String: CGRect] = [:]
    private var departedTops: [String: CGFloat] = [:]
    static let departedLimit = 2 * TimelineWindow.cap
    #if DEBUG
    private(set) var anchorComputations = 0
    #endif

    /// Called for each mounted row on each scroll step, so it stores the frame and nothing else.
    func record(_ frame: CGRect, for id: String) {
        StallRecorder.shared.count(frames[id] == nil ? .rowAppeared : .rowFrame)
        frames[id] = frame
        anchorStale = true
    }

    /// Called when a row's place in the content changes: when rows above it are measured or
    /// change, not when the list scrolls.
    func recordDocumentTop(_ top: CGFloat, for id: String) {
        documentTops[id] = top
    }

    /// A row left the list. Before the first removal after a change, the anchor of the rows as they
    /// stood is kept in `lastAnchor`; that is at most once per row that leaves, not per scroll step.
    /// The row's last reported place is kept for `reappear(_:)`.
    func forget(_ id: String) {
        if anchorStale, let anchor { lastAnchor = anchor }
        anchorStale = false
        if departedFrames.count >= Self.departedLimit {
            departedFrames.removeAll()
            departedTops.removeAll()
        }
        departedFrames[id] = frames[id]
        departedTops[id] = documentTops[id]
        frames[id] = nil
        StallRecorder.shared.count(.rowDisappeared)
        documentTops[id] = nil
    }

    /// A row came back into the list. SwiftUI calls a row's geometry actions only when their value
    /// changes, and keeps the last value while the row is out of the lazy stack, so a row that comes
    /// back to the place it left reports nothing: a window extension lays out its new rows at the top
    /// before the hold moves the list down, and a scroll to the top brings them back to that place.
    /// Such a row takes its last reported place again; a row that comes back anywhere else reports
    /// its new place, which replaces it. Once per row that appears, not per scroll step.
    func reappear(_ id: String) {
        if frames[id] == nil, let frame = departedFrames[id] {
            frames[id] = frame
            anchorStale = true
        }
        if documentTops[id] == nil, let top = departedTops[id] { documentTops[id] = top }
        departedFrames[id] = nil
        departedTops[id] = nil
    }

    /// Locate the top row in the same coordinate system that chooses the visible slice.
    /// Once it has a frame, preserve its painted top across a change of neighbours.
    var windowAnchor: TimelineReadingAnchor? {
        guard let extent, height > 0 else { return nil }
        let start = offset - columnTop
        guard let row = extent.visible(in: start..<(start + height)).first else { return nil }
        return TimelineReadingAnchor(id: row.id, top: row.top - start)
    }

    /// The mounted row nearest the top of the viewport, computed when asked.
    var anchor: TimelineReadingAnchor? {
        #if DEBUG
        anchorComputations += 1
        #endif
        if let anchor = windowAnchor {
            return TimelineReadingAnchor(id: anchor.id, top: frames[anchor.id]?.minY ?? anchor.top)
        }
        var best: (id: String, top: CGFloat)?
        for (id, frame) in frames where frame.maxY > 0 && frame.minY < height {
            if best == nil || frame.minY < best!.top { best = (id, frame.minY) }
        }
        return best.map { TimelineReadingAnchor(id: $0.id, top: $0.top) }
    }

    /// Estimate a missing row's position from the visible rows. At a document edge, use the
    /// available space in the mounted window after the lazy stack has laid out that end.
    func estimatedTop(of id: String, in mounted: Range<Int>, landingLatest: Bool = false) -> CGFloat? {
        guard let itemIndex, let target = itemIndex(id), mounted.contains(target) else { return nil }
        guard let shown = anchor else {
            // The last item can stay unmounted through an id reissue in blank space. Start
            // two viewports back, then let the landing walk from whatever rows come into view.
            return landingLatest && offset > 1 ? -3 * height : nil
        }
        guard let index = itemIndex(shown.id), target != index, mounted.contains(index) else { return nil }
        // A tall reply can be the only row on screen after an id scroll. Its height says nothing
        // about the rows below it. Approach its measured end before estimating those rows.
        if landingLatest, target > index, let frame = frames[shown.id], frame.maxY > height {
            return frame.maxY
        }
        let lastOffset = max(0, contentHeight - height)
        if offset > 1, offset < lastOffset - 1 {
            var count = 0
            var first = CGFloat.infinity, last = -CGFloat.infinity
            for frame in frames.values where frame.maxY > 0 && frame.minY < height {
                count += 1
                first = min(first, frame.minY)
                last = max(last, frame.maxY)
            }
            guard count > 0 else { return nil }
            return shown.top + CGFloat(target - index) * (last - first) / CGFloat(count)
        }

        let documentTop = offset + shown.top
        guard documentTop >= 0, documentTop <= contentHeight else { return nil }
        if target < index {
            let fraction = CGFloat(index - target) / CGFloat(index - mounted.lowerBound)
            return shown.top - fraction * documentTop
        }
        let fraction = CGFloat(target - index) / CGFloat(mounted.upperBound - index)
        let estimate = shown.top + fraction * (contentHeight - documentTop)
        return max(frames[shown.id]?.maxY ?? shown.top, estimate)
    }

    /// The position to save: the rows on screen, or as they last stood.
    var savedAnchor: TimelineReadingAnchor? { anchor ?? lastAnchor }

    func isItemVisible(_ id: String, in documentY: Range<CGFloat>?) -> Bool {
        guard let frame = frames[id], !frame.isEmpty else { return false }
        if let documentY {
            guard !documentY.isEmpty else { return false }
            if let top = documentTops[id] {
                return top < documentY.upperBound && top + frame.height > documentY.lowerBound
            }

            // The viewport frame can return before the document-top report, which only
            // fires when the row's document position changes. Use the frame if SwiftUI
            // and AppKit agree on the visible range.
            guard abs(documentY.lowerBound - offset) <= 1,
                  abs(documentY.upperBound - (offset + height)) <= 1 else { return false }
        }
        return height > 0 && frame.minY < height && frame.maxY > 0
    }

    /// Checked only when follow reaches the end twice without seeing the latest item.
    func isBlank(in documentY: Range<CGFloat>?) -> Bool {
        guard height > 0, documentY?.isEmpty != true else { return false }
        return !frames.keys.contains { isItemVisible($0, in: documentY) }
    }

    /// The mounted row nearest the bottom of the viewport, computed when asked.
    var lastVisible: String? {
        var best: (id: String, bottom: CGFloat)?
        for (id, frame) in frames where frame.maxY > 0 && frame.minY < height {
            if best == nil || frame.maxY > best!.bottom { best = (id, frame.maxY) }
        }
        return best?.id
    }

    /// The mounted window was replaced by one that shares no row with it: the recorded frames and
    /// the anchor they gave belong to rows that are gone.
    func reset() {
        extent = nil
        frames.removeAll()
        documentTops.removeAll()
        departedFrames.removeAll()
        departedTops.removeAll()
        lastAnchor = nil
        anchorStale = false
    }
}

/// What a session's timeline keeps between visits: its display derivations and its reading position. Each
/// host keeps as many as it keeps timelines for: the session on screen and the most recently closed
/// `HostStore.closedTimelinesKept`. Opening one more on a host drops both for that host's least recent, so
/// a session whose rows the host still holds never has its display items built again from nothing.
/// Network subscriptions are not touched.
@MainActor final class SessionDisplayCaches {
    static let limitPerHost = HostStore.closedTimelinesKept + 1

    private struct Entry {
        let display: DisplayItemCache
        let reading: TimelineReadingState
    }
    private var entries: [AgentRef: Entry] = [:]
    /// Least recent first; at most `limitPerHost` refs of each host.
    private var recent: [AgentRef] = []

    func cache(for ref: AgentRef) -> DisplayItemCache { entry(for: ref).display }

    func readingState(for ref: AgentRef) -> TimelineReadingState { entry(for: ref).reading }

    /// Whether the session's caches are kept, without making it the most recent.
    func holds(_ ref: AgentRef) -> Bool { entries[ref] != nil }

    /// Marks the session the most recent, making its entry if needed and dropping its host's least recent
    /// beyond the limit.
    private func entry(for ref: AgentRef) -> Entry {
        if recent.last != ref {
            recent.removeAll { $0 == ref }
            recent.append(ref)
        }
        if let entry = entries[ref] { return entry }
        let entry = Entry(display: DisplayItemCache(), reading: TimelineReadingState())
        entries[ref] = entry
        let sameHost = recent.indices.filter { recent[$0].serverId == ref.serverId }
        if sameHost.count > Self.limitPerHost {
            entries[recent.remove(at: sameHost[0])] = nil
        }
        return entry
    }
}
