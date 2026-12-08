// One agent's timeline: authoritative pages from fetch_agent_timeline plus live agent_stream deltas.
// Pure value type so the sync rules are unit-testable. See docs/protocol/02-messages.md §4.4–4.6.

import Foundation
import Synchronization

public struct TimelineRow: Sendable, Identifiable {
    public let id: String
    public var turnId: String? { didSet { touch() } }
    public var timestamp: Date?
    public var item: TimelineItem { didSet { touch() } }
    /// Reasoning stops streaming as soon as any other event arrives.
    public var isStreaming: Bool { didSet { if oldValue != isStreaming { touch() } } }
    /// Local optimistic user row not yet confirmed by the daemon.
    public var isPending: Bool { didSet { if oldValue != isPending { touch() } } }
    /// 行内容的版本；快照替换和同 id 更新都必须使展示缓存失效。
    public private(set) var revision = nextRevision.add(1, ordering: .relaxed).newValue
    private static let nextRevision = Atomic<Int>(0)
    private mutating func touch() { revision = Self.nextRevision.add(1, ordering: .relaxed).newValue }
}

public struct TimelineCursor: Sendable, Equatable {
    public var epoch: String
    public var seq: Int
}

public struct AgentTimeline: Sendable {
    public private(set) var rows: [TimelineRow] = [] {
        didSet {
            let previous = revision
            revision = Self.nextRevision.add(1, ordering: .relaxed).newValue
            recordChange(from: previous, firstRow: changingRow ?? 0)
            changingRow = nil
        }
    }
    /// Changes whenever `rows` does, unique across all timelines, so views can cache what they derive from the rows.
    public private(set) var revision = 0
    private static let nextRevision = Atomic<Int>(0)

    /// One change to `rows`: the revision before and after it, and the lowest row index it touched.
    private struct RowChange: Sendable {
        let from: Int
        let to: Int
        let firstRow: Int
    }
    /// The latest changes to `rows`, oldest first, at most `changeRecordLimit`.
    private var changes: [RowChange] = []
    private static let changeRecordLimit = 128
    /// The lowest row index the change being made touches; set just before a change to `rows`.
    /// A change made without it counts as touching every row.
    private var changingRow: Int?
    private var pageRowIndex: [String: Int]?
    public private(set) var epoch: String?
    public private(set) var startSeq: Int?
    public private(set) var endSeq: Int?
    public private(set) var hasOlder = false
    /// 后台命令的结束通知，按原命令的调用 id 和任务 id 各存一份，供 `backgroundTasks` 配对。
    public private(set) var backgroundTaskEnds: [String: BackgroundTaskEnd] = [:]
    // Composer projections can outlive text-only changes to the timeline.
    private(set) var todosRevision = 0
    private(set) var backgroundTasksRevision = 0

    public enum StreamResult: Equatable, Sendable {
        case applied, stale, noSeq
        /// Fetch `after` from `endCursor` until `hasNewer == false`, then replay buffered events.
        case gap
        /// Drop local state and fetch the tail again.
        case epochChanged
    }

    public init() {}

    public var isLoaded: Bool { epoch != nil }

    /// The lowest row index that any change since `revision` touched, for caches that derive from the
    /// rows: rows before it are the rows that were there at `revision`, at the same indices; rows from
    /// it on may have changed, arrived or gone. `rows.count` when nothing changed. nil when the
    /// timeline cannot tell, because `revision` is older than its record of recent changes.
    public func firstChangedRow(since revision: Int) -> Int? {
        if revision == self.revision { return rows.count }
        guard let start = changes.firstIndex(where: { $0.from == revision }) else { return nil }
        return changes[start...].lazy.map(\.firstRow).min()
    }

    private mutating func recordChange(from previous: Int, firstRow: Int) {
        if changes.count >= Self.changeRecordLimit { changes.removeFirst(Self.changeRecordLimit / 2) }
        changes.append(RowChange(from: previous, to: revision, firstRow: firstRow))
    }

    /// Marks `index` as the lowest row the next change to `rows` touches.
    private mutating func changing(_ index: Int) {
        changingRow = min(changingRow ?? index, index)
    }

    /// 独立历史快照接上当前已加载的尾部，搜索仍能看到新回复；不写回同步状态。
    public func includingLiveTail(_ live: AgentTimeline?) -> AgentTimeline {
        guard let live, live.isLoaded else { return self }
        guard epoch == live.epoch, let first = live.rows.first else { return live }
        let start = rows.firstIndex(where: { $0.id == first.id })
        #if DEBUG
        Self.countMainThreadJoin(rows: (start ?? rows.count) + live.rows.count)
        #endif
        guard let start else { return live }
        var result = self
        // 跨回合后台工具的完成事件可能被追加到实时尾部，不能同时保留历史中的旧状态。
        let liveIDs = Set(live.rows.map(\.id))
        result.rows = rows[..<start].filter { !liveIDs.contains($0.id) } + live.rows
        result.endSeq = live.endSeq
        result.backgroundTaskEnds.merge(live.backgroundTaskEnds) { _, current in current }
        return result
    }

    /// 定位搜索结果只展示附近条目；快照不用于推进网络同步游标。
    public func window(around id: String, radius: Int = 40) -> AgentTimeline? {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return nil }
        var result = self
        result.rows = Array(rows[max(0, index - radius)..<min(rows.count, index + radius + 1)])
        result.hasOlder = false
        return result
    }
    public var startCursor: JSONValue? { cursor(startSeq) }
    public var endCursor: JSONValue? { cursor(endSeq) }

    private func cursor(_ seq: Int?) -> JSONValue? {
        guard let epoch, let seq else { return nil }
        return ["epoch": .string(epoch), "seq": .number(Double(seq))]
    }

    // MARK: Pages

    typealias LocalEdit = @Sendable (inout AgentTimeline) -> Void

    func applyingPage(_ payload: JSONValue, after edits: [LocalEdit]) -> AgentTimeline {
        var timeline = self
        for edit in edits { edit(&timeline) }
        timeline.applyPage(payload)
        return timeline
    }

    /// Installs a `fetch_agent_timeline_response` payload. `tail` (or `reset`) replaces everything.
    public mutating func applyPage(_ payload: JSONValue) {
        applyPage(payload, reconcileOlderRows: false)
    }

    /// The session's projected page can meet live updates to rows outside the loaded tail.
    /// The client reduces this page off main so it can reconcile IDs across the seam.
    mutating func applyProjectedOlderPage(_ payload: JSONValue) {
        applyPage(payload, reconcileOlderRows: true)
    }

    private mutating func applyPage(_ payload: JSONValue, reconcileOlderRows: Bool) {
        defer {
            todosRevision = Self.nextRevision.add(1, ordering: .relaxed).newValue
            backgroundTasksRevision = todosRevision
        }
        let direction = payload["direction"]?.stringValue ?? "tail"
        let reset = payload["reset"]?.boolValue == true
        let pageEpoch = payload["epoch"]?.stringValue
        let entries = payload["entries"]?.arrayValue ?? []
        let pageStart = payload["startCursor"]?["seq"]?.doubleValue.map(Int.init)
        let pageEnd = payload["endCursor"]?["seq"]?.doubleValue.map(Int.init)

        if direction == "tail" || reset || pageEpoch != epoch {
            let pending = rows.filter(\.isPending)
            rows = []
            backgroundTaskEnds = [:]
            indexingRows { timeline in for e in entries { timeline.append(entry: e) } }
            epoch = pageEpoch
            startSeq = pageStart
            endSeq = pageEnd ?? pageStart
            hasOlder = payload["hasOlder"]?.boolValue ?? false
            for p in pending where !claims(p.id) { rows.append(p) }
            return
        }

        if direction == "before" {
            var older = AgentTimeline()
            older.indexingRows { timeline in for e in entries { timeline.append(entry: e) } }
            if reconcileOlderRows { prependPageRows(older.rows) }
            else { rows.insert(contentsOf: older.rows, at: 0) }
            backgroundTaskEnds.merge(older.backgroundTaskEnds) { current, _ in current }
            startSeq = pageStart ?? startSeq
            hasOlder = payload["hasOlder"]?.boolValue ?? false
            return
        }

        // after: only entries beyond what streaming already gave us; a merged assistant/reasoning entry
        // that straddles endSeq replaces the partially streamed row.
        let local = endSeq ?? 0
        // A long catch-up indexes the rows first; a few entries search from the tail.
        if entries.count > 64 {
            indexingRows { timeline in timeline.appendAfter(entries, local: local) }
        } else {
            appendAfter(entries, local: local)
        }
        endSeq = max(local, pageEnd ?? local)
    }

    private mutating func prependPageRows(_ older: [TimelineRow]) {
        // A live update can have created a row whose original entry is in this page. Keep
        // the more recent state at its earlier position. The host merges older pages off main.
        if older.isEmpty { return }
        var combined = older
        combined.reserveCapacity(older.count + rows.count)
        let earlierPositions = Dictionary(older.enumerated().map { ($0.element.id, $0.offset) },
                                          uniquingKeysWith: { _, last in last })
        // The page reducer also folds todo snapshots by turn and adjacent compaction
        // updates. They may have different sequence IDs on opposite sides of the seam.
        var earlierTodos: [String?: Int] = [:]
        for (position, row) in older.enumerated() {
            if case .todo = row.item { earlierTodos[row.turnId] = position }
        }
        for row in rows {
            if let position = earlierPositions[row.id] {
                if !row.isPending { combined[position].item = row.item }
            } else if case .todo = row.item, let position = earlierTodos[row.turnId] {
                combined[position].item = row.item
            } else if case .compaction = row.item, let last = combined.indices.last,
                      case .compaction = combined[last].item {
                combined[last].item = row.item
            } else {
                combined.append(row)
            }
        }
        rows = combined
    }

    private mutating func appendAfter(_ entries: [JSONValue], local: Int) {
        for e in entries {
            let seqStart = Int(e["seqStart"]?.doubleValue ?? 0)
            let seqEnd = Int(e["seqEnd"]?.doubleValue ?? 0)
            guard seqEnd > local else { continue }
            if seqStart <= local, let item = e["item"], let last = rows.indices.last {
                let type = item["type"]?.stringValue
                if (type == "assistant_message" && rows[last].item.isAssistant) || (type == "reasoning" && rows[last].item.isReasoning) {
                    changing(last)
                    rows[last].item = TimelineItem(item)
                    continue
                }
            }
            append(entry: e)
        }
    }

    private mutating func append(entry e: JSONValue) {
        guard let item = e["item"] else { return }
        noteBackgroundTaskEnd(item)
        let seq = e["seqStart"]?.doubleValue.map { Int($0) }
        reduce(TimelineItem(item), turnId: e["turnId"]?.stringValue, timestamp: e["timestamp"]?.dateValue,
               fallbackId: seq.map { "seq-\($0)" }, merging: false)
    }

    // MARK: Live stream

    /// Applies one `agent_stream` payload (`event`, `seq`, `epoch`, `timestamp`).
    public mutating func applyStream(_ payload: JSONValue) -> StreamResult {
        guard let event = payload["event"] else { return .stale }
        let seq = payload["seq"]?.doubleValue.map(Int.init)
        if let seq {
            guard let epoch, let endSeq else { return .gap }
            if let e = payload["epoch"]?.stringValue, e != epoch { return .epochChanged }
            if seq <= endSeq { return .stale }
            if seq > endSeq + 1 { return .gap }
            self.endSeq = seq
        }
        if event["type"]?.stringValue == "timeline", let item = event["item"] {
            noteBackgroundTaskEnd(item)
            let decoded = TimelineItem(item)
            reduce(decoded, turnId: event["turnId"]?.stringValue, timestamp: payload["timestamp"]?.dateValue,
                   fallbackId: seq.map { "seq-\($0)" }, merging: true)
            switch decoded {
            case .todo, .userMessage: todosRevision = revision
            case .toolCall: backgroundTasksRevision = revision
            default: break
            }
        } else {
            finishStreamingReasoning()
        }
        return seq == nil ? .noSeq : .applied
    }

    // MARK: Optimistic sends

    public mutating func appendPendingUserMessage(text: String, messageId: String) {
        appendPendingUserMessage(text: text, messageId: messageId, timestamp: Date())
    }

    mutating func appendPendingUserMessage(text: String, messageId: String, timestamp: Date) {
        finishStreamingReasoning()
        changing(rows.count)
        rows.append(TimelineRow(id: messageId, turnId: nil, timestamp: timestamp,
                                item: .userMessage(text: text, messageId: messageId), isStreaming: false, isPending: true))
        todosRevision = revision
    }

    public mutating func dropPendingUserMessage(_ messageId: String) {
        let count = rows.count
        // The lowest row removed, for the change record; a failed send is rare, and removeAll reads every row anyway.
        guard let first = rows.firstIndex(where: { $0.id == messageId && $0.isPending }) else { return }
        changing(first)
        rows.removeAll { $0.id == messageId && $0.isPending }
        if rows.count != count { todosRevision = revision }
    }

    private func claims(_ messageId: String) -> Bool {
        rows.contains { $0.id == messageId && !$0.isPending }
    }

    func pendingOnly() -> AgentTimeline? {
        let pending = rows.filter(\.isPending)
        guard !pending.isEmpty else { return nil }
        var timeline = AgentTimeline()
        timeline.rows = pending
        timeline.todosRevision = timeline.revision
        return timeline
    }

    // MARK: Reduction rules (official: packages/app/src/types/stream.ts)

    private mutating func reduce(_ item: TimelineItem, turnId: String?, timestamp: Date?, fallbackId: String?, merging: Bool) {
        let id = fallbackId ?? UUID().uuidString
        if !item.isReasoning { finishStreamingReasoning() }

        switch item {
        case .userMessage(_, let messageId):
            if let messageId, let i = rowIndex(messageId) {
                changing(i)
                rows[i].item = item
                changing(i)
                rows[i].isPending = false
                changing(i)
                rows[i].turnId = turnId ?? rows[i].turnId
                return
            }
            appendRow(TimelineRow(id: messageId ?? id, turnId: turnId, timestamp: timestamp, item: item, isStreaming: false, isPending: false))

        case .assistantMessage(let text, let messageId):
            if merging, let last = rows.indices.last, case .assistantMessage(let prev, let prevId) = rows[last].item,
               messageId == nil || prevId == nil || messageId == prevId {
                updateTailText(at: last, to: .assistantMessage(text: prev + text, messageId: prevId ?? messageId))
                return
            }
            appendRow(TimelineRow(id: id, turnId: turnId, timestamp: timestamp, item: item, isStreaming: false, isPending: false))

        case .reasoning(let text):
            if merging, let last = rows.indices.last, rows[last].isStreaming, case .reasoning(let prev) = rows[last].item,
               rows[last].turnId == turnId {
                updateTailText(at: last, to: .reasoning(text: prev + text))
                return
            }
            appendRow(TimelineRow(id: id, turnId: turnId, timestamp: timestamp, item: item, isStreaming: merging, isPending: false))

        case .toolCall(let callId, _, _, _, _, _):
            let rowId = "tool-\(callId)"
            if let i = rowIndex(rowId) {
                changing(i)
                rows[i].item = item
                return
            }
            appendRow(TimelineRow(id: rowId, turnId: turnId, timestamp: timestamp, item: item, isStreaming: false, isPending: false))

        case .todo:
            if let i = rows.lastIndex(where: { if case .todo = $0.item { $0.turnId == turnId } else { false } }) {
                changing(i)
                rows[i].item = item
                return
            }
            appendRow(TimelineRow(id: id, turnId: turnId, timestamp: timestamp, item: item, isStreaming: false, isPending: false))

        case .compaction:
            if let last = rows.indices.last, case .compaction = rows[last].item {
                changing(last)
                rows[last].item = item
                return
            }
            appendRow(TimelineRow(id: id, turnId: turnId, timestamp: timestamp, item: item, isStreaming: false, isPending: false))

        case .plugin(let pid, let pluginId, _, _, _):
            // Re-appending the same id replaces the row.
            let rowId = "plugin-\(pluginId)-\(pid)"
            if let i = rowIndex(rowId) {
                changing(i)
                rows[i].item = item
                return
            }
            appendRow(TimelineRow(id: rowId, turnId: turnId, timestamp: timestamp, item: item, isStreaming: false, isPending: false))

        case .unknown:
            return

        default:
            appendRow(TimelineRow(id: id, turnId: turnId, timestamp: timestamp, item: item, isStreaming: false, isPending: false))
        }
    }

    /// The index of the last row with this id. A page of history keeps an index of the rows it
    /// adds (`pageRowIndex`), so reducing a whole session in one page does not read every row for
    /// each tool call. Otherwise the search runs from the tail: a tool call's updates, a plugin's and
    /// the confirmation of a sent message follow their row closely. A new id still reads every row.
    private func rowIndex(_ id: String) -> Int? {
        if let pageRowIndex { return pageRowIndex[id] }
        #if DEBUG
        if let count = Self.rowSearchCount {
            var read = 0
            defer { count.add(read) }
            return rows.lastIndex { read += 1; return $0.id == id }
        }
        #endif
        return rows.lastIndex { $0.id == id }
    }

    #if DEBUG
    /// Counts the rows the id lookups read, so a test can bound a lookup's work by rows instead of
    /// time. A test binds it around the reduction it measures; unbound, nothing is counted.
    final class RowSearchCount: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var rows: Int { lock.withLock { value } }
        func add(_ amount: Int) { lock.withLock { value += amount } }
    }

    @TaskLocal static var rowSearchCount: RowSearchCount?

    /// Counts the joins `includingLiveTail` makes on the main thread and the rows they read, so a
    /// test can hold the history join off the main thread by rows instead of time. A test sets it
    /// around the work it measures; unset, nothing is counted. Not a task local: the views that join
    /// run in passes the test's task does not start.
    final class MainThreadJoinCount: @unchecked Sendable {
        private let lock = NSLock()
        private var joinCount = 0
        private var rowCount = 0
        var joins: Int { lock.withLock { joinCount } }
        var rows: Int { lock.withLock { rowCount } }
        func add(rows: Int) { lock.withLock { joinCount += 1; rowCount += rows } }
    }

    static let mainThreadJoinCount = Mutex<MainThreadJoinCount?>(nil)

    private static func countMainThreadJoin(rows: Int) {
        guard Thread.isMainThread, let count = mainThreadJoinCount.withLock({ $0 }) else { return }
        count.add(rows: rows)
    }
    #endif

    private mutating func appendRow(_ row: TimelineRow) {
        changing(rows.count)
        rows.append(row)
        pageRowIndex?[row.id] = rows.count - 1
    }

    /// The rows' indices by id, while a page is reduced; nil otherwise, so a copy of the timeline
    /// never carries it.
    private mutating func indexingRows<Result>(_ body: (inout AgentTimeline) -> Result) -> Result {
        var index: [String: Int] = [:]
        index.reserveCapacity(rows.count)
        for (i, row) in rows.enumerated() { index[row.id] = i }
        pageRowIndex = index
        defer { pageRowIndex = nil }
        return body(&self)
    }

    private mutating func updateTailText(at index: Int, to item: TimelineItem) {
        changing(index)
        rows[index].item = item
    }

    private mutating func noteBackgroundTaskEnd(_ item: JSONValue) {
        guard let (keys, end) = BackgroundTaskEnd.parse(item) else { return }
        for k in keys { backgroundTaskEnds[k] = end }
    }

    private mutating func finishStreamingReasoning() {
        if let last = rows.indices.last, rows[last].isStreaming {
            changing(last)
            rows[last].isStreaming = false
        }
    }
}

extension TimelineItem {
    var isAssistant: Bool { if case .assistantMessage = self { true } else { false } }
    var isReasoning: Bool { if case .reasoning = self { true } else { false } }
}
