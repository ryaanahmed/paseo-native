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

@MainActor final class TimelineHistoryCache {
    private var key: [Int] = []
    private var value: AgentTimeline?
    func snapshot(_ history: AgentTimeline?, live: AgentTimeline?) -> AgentTimeline? {
        let next = [history?.revision ?? -1, live?.revision ?? -1]
        if key != next { value = history?.includingLiveTail(live) ?? live; key = next }
        return value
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

/// Mounted rows report positions relative to the viewport. Reading offsets and
/// SwiftUI's estimated content height can change as new rows are measured.
@MainActor final class TimelineViewport {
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

    /// The mounted row nearest the top of the viewport, computed when asked.
    var anchor: TimelineReadingAnchor? {
        #if DEBUG
        anchorComputations += 1
        #endif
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
        frames.removeAll()
        documentTops.removeAll()
        departedFrames.removeAll()
        departedTops.removeAll()
        lastAnchor = nil
        anchorStale = false
    }
}

/// What a session's timeline keeps between visits: its display derivations and its reading position. The eight
/// most recently opened sessions keep theirs; opening a ninth drops both for the least recent. Network
/// subscriptions are not touched.
@MainActor final class SessionDisplayCaches {
    static let limit = 8

    private struct Entry {
        let display: DisplayItemCache
        let reading: TimelineReadingState
    }
    private var entries: [AgentRef: Entry] = [:]
    /// Least recent first; at most `limit` refs.
    private var recent: [AgentRef] = []

    func cache(for ref: AgentRef) -> DisplayItemCache { entry(for: ref).display }

    func readingState(for ref: AgentRef) -> TimelineReadingState { entry(for: ref).reading }

    /// Marks the session the most recent, making its entry if needed and dropping the least recent beyond the limit.
    private func entry(for ref: AgentRef) -> Entry {
        if recent.last != ref {
            recent.removeAll { $0 == ref }
            recent.append(ref)
        }
        if let entry = entries[ref] { return entry }
        let entry = Entry(display: DisplayItemCache(), reading: TimelineReadingState())
        entries[ref] = entry
        if recent.count > Self.limit { entries[recent.removeFirst()] = nil }
        return entry
    }
}
