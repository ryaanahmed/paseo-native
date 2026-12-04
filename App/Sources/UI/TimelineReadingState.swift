import PaseoKit
import SwiftUI

/// 只在本次运行中保留阅读位置，不持久化聊天内容。
@Observable @MainActor final class TimelineReadingState {
    @ObservationIgnored var restoreOnNextAppearance = false
    var expanded: [String: Bool] = [:]
    var historyWindow: AgentTimeline?
    @ObservationIgnored var offset: CGFloat = 0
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

/// Mounted rows report positions relative to the viewport. Reading offsets and
/// SwiftUI's estimated content height can change as new rows are measured.
@MainActor final class TimelineViewport {
    var frames: [String: CGRect] = [:]
    var offset: CGFloat = 0
    var height: CGFloat = 0
    var contentHeight: CGFloat = 0
    private(set) var lastAnchor: TimelineReadingAnchor?

    func record(_ frame: CGRect, for id: String) {
        frames[id] = frame
        if let anchor { lastAnchor = anchor }
    }

    var anchor: TimelineReadingAnchor? {
        frames.filter { $0.value.maxY > 0 && $0.value.minY < height }
            .min { $0.value.minY < $1.value.minY }
            .map { TimelineReadingAnchor(id: $0.key, top: $0.value.minY) }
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
