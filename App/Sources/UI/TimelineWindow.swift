import Foundation

/// Which of a session's display items the timeline mounts. A value; every change is one of the
/// functions below, called from an event (a session opening, a jump, a scroll coming to rest, items
/// arriving), never from `body` or a geometry callback.
///
/// A lazy stack estimates the heights of rows it has not measured, and `scrollTo(id:)` to a row far
/// from the measured ones can lay out every row between in one pass. Mounting a bounded window of
/// the items bounds what any pass can reach: no scroll crosses more items than the window holds.
///
/// The window is keyed by its first item's id, not an index, so older pages arriving above it do
/// not move it.
struct TimelineWindow: Equatable {
    /// Mounted when a session opens or returns to latest.
    static let tailCount = 120
    /// Items above a jump's target.
    static let before = 20
    /// Items below a jump's target.
    static let after = 60
    /// Items added at an edge.
    static let page = 60
    /// The most items ever mounted.
    static let cap = 240
    /// A scroll coming to rest this many items from an edge extends the window.
    static let edgeMargin = 20

    /// The first mounted item's id. nil until the list has an item.
    var firstID: String?
    /// How many items are mounted when the window stops short of the newest. nil when the window
    /// runs to the newest item and takes in each one that arrives.
    var count: Int?
    var attached: Bool { count == nil }

    /// The mounted indices. When `firstID` is nil or no longer in the list, the last `tailCount`
    /// items, so a view always has a slice to draw.
    func range(in list: TimelineWindowList) -> Range<Int> {
        let n = list.count
        guard let firstID, let lower = list.index(firstID) else { return max(0, n - Self.tailCount)..<n }
        let upper = count.map { min(n, lower + $0) } ?? n
        return lower..<max(lower, upper)
    }

    /// The last `tailCount` items, attached to the newest.
    static func tail(in list: TimelineWindowList) -> TimelineWindow {
        guard list.count > 0 else { return TimelineWindow() }
        return TimelineWindow(firstID: list.id(max(0, list.count - tailCount)), count: nil)
    }

    /// `before` items above `target`, the target, and `after` below it; attached when that reaches
    /// the newest item.
    static func around(_ target: Int, in list: TimelineWindowList) -> TimelineWindow {
        let n = list.count
        guard n > 0 else { return TimelineWindow() }
        let target = min(max(0, target), n - 1)
        let lower = max(0, target - before)
        let upper = min(n, target + after + 1)
        return window(lower, upper, in: list)
    }

    /// `page` more items above the window, dropping items at the bottom past `cap`. nil when the
    /// window already starts at the first item.
    func extendedEarlier(in list: TimelineWindowList) -> TimelineWindow? {
        let current = range(in: list)
        guard current.lowerBound > 0 else { return nil }
        let lower = max(0, current.lowerBound - Self.page)
        let upper = min(current.upperBound, lower + Self.cap)
        return Self.window(lower, upper, in: list)
    }

    /// `page` more items below the window, dropping items at the top past `cap`. nil when the window
    /// already reaches the newest item.
    func extendedLater(in list: TimelineWindowList) -> TimelineWindow? {
        let current = range(in: list)
        guard current.upperBound < list.count else { return nil }
        let upper = min(list.count, current.upperBound + Self.page)
        let lower = max(current.lowerBound, upper - Self.cap)
        return Self.window(lower, upper, in: list)
    }

    /// The window after the items changed. `following`: the person follows the newest item.
    /// `visible`: the id of the mounted row nearest the top of the viewport, asked for only when the
    /// first item is gone.
    ///
    /// - No first item yet: the tail.
    /// - The first item is gone (regrouped, folded or rewound): around the visible row if it is
    ///   still there, else the tail.
    /// - Detached: unchanged.
    /// - Attached and within `cap`: unchanged; it takes in the new items.
    /// - Attached and over `cap`: back to the tail while following; otherwise it stops taking new
    ///   items, keeping its top, which detaches it.
    func afterArrival(in list: TimelineWindowList, following: Bool, visible: @autoclosure () -> String?) -> TimelineWindow {
        guard let firstID else { return Self.tail(in: list) }
        guard let lower = list.index(firstID) else {
            if let visible = visible(), let v = list.index(visible) { return Self.around(v, in: list) }
            return Self.tail(in: list)
        }
        guard attached else { return self }
        if list.count - lower <= Self.cap { return self }
        if following { return Self.tail(in: list) }
        return TimelineWindow(firstID: firstID, count: Self.cap)
    }

    private static func window(_ lower: Int, _ upper: Int, in list: TimelineWindowList) -> TimelineWindow {
        guard lower < list.count else { return tail(in: list) }
        return TimelineWindow(firstID: list.id(lower), count: upper >= list.count ? nil : upper - lower)
    }
}

/// The list a window is resolved against: the display items' ids, read by index.
struct TimelineWindowList {
    let count: Int
    let id: (Int) -> String
    let index: (String) -> Int?
}
