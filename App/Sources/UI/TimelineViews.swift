// Timeline rows. Official: components/message.tsx, tool-call-details.tsx, agent-stream/view.tsx.

import PaseoKit
import SwiftUI

/// Official chat display setting: everything expanded, tool calls folded, or finished turns folded too.
enum TimelineDetail: String, CaseIterable {
    case full, collapseTools, collapseTurns
    var label: String {
        switch self {
        case .full: String(localized: "完整显示", bundle: AppBuild.resources)
        case .collapseTools: String(localized: "折叠工具调用", bundle: AppBuild.resources)
        case .collapseTurns: String(localized: "折叠做完的回合", bundle: AppBuild.resources)
        }
    }
}

/// 展示单行消息、工具与思考分组，以及已完成操作的摘要；助手正文始终按原顺序可见。
indirect enum DisplayItem: Identifiable, Sendable {
    case row(TimelineRow, footer: Bool, turn: TurnInfo? = nil)
    case group(id: String, rows: [TimelineRow])
    case turnSummary(id: String, label: String, hidden: [DisplayItem])

    var id: String {
        switch self {
        case .row(let r, _, _): r.id
        case .group(let id, _): id
        case .turnSummary(let id, _, _): id
        }
    }

    /// `separateReasoning`: with 设置「自动展开思考过程」 on, thinking is not merged into tool-call groups, so each
    /// thought shows on its own, opened (official: presentation groups reasoning only while Expand thinking is off).
    static func build(_ rows: [TimelineRow], lastTurnActive: Bool, collapse: Bool = true,
                      separateReasoning: Bool = false, hasOlder: Bool = false) -> [DisplayItem] {
        #if DEBUG
        if Thread.isMainThread { MainActor.assumeIsolated { TimelineScrollMetrics.active?.count("buildRows", rows.count) } }
        #endif
        let rows = dropReadImageEchoes(rows)
        // Split into turns: each user message starts one.
        var turns: [[TimelineRow]] = []
        for r in rows {
            if r.item.startsTurn { turns.append([r]) }
            else if turns.isEmpty { turns.append([r]) }
            else { turns[turns.count - 1].append(r) }
        }
        var out: [DisplayItem] = []
        for (i, turn) in turns.enumerated() {
            let isLast = i == turns.count - 1
            var body = turn
            var head: TimelineRow?
            if let first = body.first, first.item.startsTurn { head = first; body.removeFirst() }
            if let head { out.append(.row(head, footer: true)) }
            var items: [DisplayItem]
            let finalIndex = body.lastIndex { if case .assistantMessage = $0.item { true } else { false } }
            // 助手正文不能因后续补充回复而被收起；只折叠已完成的普通工具操作。
            let worthFolding = finalIndex.map { body[..<$0].contains { r in
                switch r.item {
                case .toolCall(_, _, _, let detail, _, let m): m == nil && !detail.isPlan && r.item.outgoingMessage == nil
                default: false
                }
            } } ?? false
            if (isLast && lastTurnActive) || !collapse || !worthFolding {
                // A finished turn's reply gets the footer even when plugin rows follow it.
                items = groupOps(body, finalIndex: isLast && lastTurnActive ? nil : finalIndex, separateReasoning: separateReasoning)
            } else {
                let finalIndex = finalIndex!
                items = []
                var activity: [TimelineRow] = []
                func flushActivity() {
                    guard let first = activity.first else { return }
                    let hasTool = activity.contains { if case .toolCall = $0.item { true } else { false } }
                    if hasTool {
                        let label = workSummary(activity)
                        items.append(.turnSummary(id: "turn-" + first.id,
                            label: label.isEmpty ? String(localized: "查看轮次详情", bundle: AppBuild.resources) : label,
                            hidden: groupOps(activity, finalIndex: nil, separateReasoning: separateReasoning)))
                    } else {
                        items += groupOps(activity, finalIndex: nil, separateReasoning: separateReasoning)
                    }
                    activity.removeAll(keepingCapacity: true)
                }
                for row in body[..<finalIndex] {
                    switch row.item {
                    case .reasoning:
                        activity.append(row)
                    case .toolCall(_, _, _, let detail, _, let message)
                        where message == nil && !detail.isPlan && row.item.outgoingMessage == nil:
                        activity.append(row)
                    default:
                        // 正文、计划、上下文压缩提示等保持可见，操作摘要不能跨过它们。
                        flushActivity()
                        items.append(.row(row, footer: false))
                    }
                }
                flushActivity()
                items += groupOps(Array(body[finalIndex...]), finalIndex: 0, separateReasoning: separateReasoning)
            }
            // The reply that closes a finished turn carries how long it took and the whole turn's text.
            // A leading fragment still has per-message actions, but its duration and joined reply
            // are available only after paging reaches the prompt (or the beginning of history).
            let hasTurnStart = head != nil || i > 0 || !hasOlder
            if hasTurnStart, !(isLast && lastTurnActive),
               let k = items.lastIndex(where: { if case .row(let r, true, _) = $0, case .assistantMessage = r.item { true } else { false } }),
               case .row(let r, _, _) = items[k] {
                let start = head?.timestamp ?? body.first?.timestamp
                let duration = zip(start, r.timestamp).map { $1.timeIntervalSince($0) }
                let text = body.compactMap { if case .assistantMessage(let t, _) = $0.item { t } else { nil } }.joined(separator: "\n\n")
                items[k] = .row(r, footer: true, turn: TurnInfo(duration: duration, text: text))
            }
            out += items
        }
        return out
    }

    /// The items of a running last turn from one of its rows on: what `build` makes for those rows
    /// when the row starts a fresh group (`restartsActiveTurn`). `afterImageRead` is whether the row
    /// before was an image read, for the echo rule.
    static func activeTurnTail(_ rows: [TimelineRow], afterImageRead: Bool, separateReasoning: Bool) -> [DisplayItem] {
        groupOps(dropReadImageEchoes(rows, afterImageRead: afterImageRead), finalIndex: nil, separateReasoning: separateReasoning)
    }

    /// Whether a running turn's items can be rebuilt from `row` on, leaving the items before it as
    /// they are: `row` is drawn on its own (it does not join a group of tool calls or thoughts), and
    /// the row before it is not a reply, so the image-echo rule starts fresh at `row` (that row is
    /// not an image read, and a reply before it may itself have been dropped as an echo).
    static func restartsActiveTurn(_ row: TimelineRow, after previous: TimelineRow, separateReasoning: Bool) -> Bool {
        if row.item.startsTurn { return false }
        switch row.item {
        case .toolCall(_, _, _, let detail, _, let agentMessage)
            where agentMessage == nil && !detail.isPlan && row.item.outgoingMessage == nil:
            return false
        case .reasoning where !separateReasoning:
            return false
        default:
            break
        }
        if case .assistantMessage = previous.item { return false }
        return previous.readImagePath == nil
    }

    /// Merges consecutive tool calls and thinking; `finalIndex` marks the reply that gets a footer.
    private static func groupOps(_ rows: [TimelineRow], finalIndex: Int?, separateReasoning: Bool) -> [DisplayItem] {
        var out: [DisplayItem] = []
        var run: [TimelineRow] = []
        func flush() {
            if !run.isEmpty { out.append(.group(id: "g-" + run[0].id, rows: run)) }
            run = []
        }
        for (i, r) in rows.enumerated() {
            switch r.item {
            case .toolCall(_, _, _, let detail, _, let agentMessage)
                where agentMessage == nil && !detail.isPlan && r.item.outgoingMessage == nil:
                run.append(r)
            case .reasoning where !separateReasoning:
                run.append(r)
            case .assistantMessage:
                flush()
                out.append(.row(r, footer: i == finalIndex || i == rows.count - 1))
            default:
                flush()
                out.append(.row(r, footer: false))
            }
        }
        flush()
        return out
    }
}

extension DisplayItem {
    /// When a tool returns an image, the daemon follows the tool call with an assistant message that is only that
    /// image (`![Image](file:///…/paseo-attachments-…)`, provider-image-output.ts). After an image Read the picture
    /// is already shown by the read's thumbnail strip, so that echo is dropped (it showed the same image twice,
    /// once small and once large). Image messages after anything else are kept.
    static func dropReadImageEchoes(_ rows: [TimelineRow], afterImageRead initial: Bool = false) -> [TimelineRow] {
        var out: [TimelineRow] = []
        out.reserveCapacity(rows.count)
        var afterImageRead = initial
        for var r in rows {
            if afterImageRead, case .assistantMessage(let text, let messageId) = r.item {
                if isImageOnlyMarkdown(text) { continue }
                // 实时推送时回声没有消息 id，紧接着的回复会被拼进同一条（「![Image](…)时间线还在加载…」），
                // 整条就不再「只有图片」：去掉开头的附件图片，留下后面的文字。
                if let rest = droppingLeadingAttachmentImages(text) {
                    if rest.isEmpty { continue }
                    r.item = .assistantMessage(text: rest, messageId: messageId)
                }
            }
            afterImageRead = r.readImagePath != nil
            out.append(r)
        }
        return out
    }

    /// daemon 回声的图片都在 paseo-attachments 目录（provider-image-output.ts）；只认这种，别误删回复里真正的图片。
    private static let leadingAttachmentImages = try! NSRegularExpression(
        pattern: #"^\s*(?:!\[[^\]]*\]\([^)\s]*paseo-attachments[^)\s]*\)\s*)+"#)

    /// 开头是附件图片时返回去掉它们之后的文字，否则 nil。
    static func droppingLeadingAttachmentImages(_ text: String) -> String? {
        let ns = text as NSString
        guard let m = leadingAttachmentImages.firstMatch(in: text, range: NSRange(location: 0, length: min(ns.length, 4096))),
              m.range.length > 0 else { return nil }
        return ns.substring(from: m.range.upperBound).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Each run of whitespace belongs to exactly one place (leading, or after an image), so a non-matching text
    /// cannot make the matcher backtrack exponentially.
    private static let imageOnly = try! NSRegularExpression(pattern: #"^\s*(?:!\[[^\]]*\]\([^)\s]+\)\s*)+$"#)

    static func isImageOnlyMarkdown(_ text: String) -> Bool {
        // Image echoes are a line or two; anything long is a real reply, and skipping it bounds the regex work.
        guard text.utf16.count <= 4096 else { return false }
        return imageOnly.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

/// One session view's display items, kept up to date by turn. A turn's items are a function of its
/// rows, the two display settings, whether it is the first turn with older history above it, and
/// whether it is the last turn of a running session, so a change rebuilds only the turns whose rows
/// changed. When the timeline's change record (`AgentTimeline.firstChangedRow`) places the change in
/// the last turn, the last turn rebuilds from its last group boundary, so a streamed chunk or an
/// appended row costs the rows of its group, not the session. Any other change (a catch-up page, an
/// older page, a tool call finishing in an earlier turn, or more changes than the record keeps) is
/// found by comparing row revisions with the ones the items were built from, and only the turns
/// around it rebuild. A settings change rebuilds everything.
@MainActor final class DisplayItemCache {
    private struct Settings: Equatable {
        var collapse: Bool
        var separateReasoning: Bool
    }

    /// A row that feeds `foldedCompletions` or `peerServers`, by its row index.
    private struct CompletionEvent {
        var row: Int
        let rowID: String
        let source: String
        let event: String
    }
    private struct PeerEvent {
        var row: Int
        let machine: String
        let server: String
    }

    private var revision: Int?
    private var settings: Settings?
    /// Whether older history sits above the first row; it changes how the first turn is drawn.
    private var hasOlder = false
    private var lastTurnActive = false
    private var rowCount = 0
    private var items: [DisplayItem] = []
    /// The revision of each row the items were built from, in row order. `TimelineRow.revision` is
    /// unique across the process and changes with the row's content, so an equal revision at the
    /// same place is the same row.
    private var rowRevisions: [Int] = []
    /// Each turn's first row index and first item index, in order.
    private var turnRows: [Int] = []
    private var turnItems: [Int] = []
    private var completionEvents: [CompletionEvent] = []
    private var peerEvents: [PeerEvent] = []
    /// 要默认折叠的「来源会话已完成」卡片（行 id），随 items 一起算。
    private(set) var foldedCompletions: Set<String> = []
    /// paseo-peer tell 输出里的「机器名 → serverId」，让同一会话里的 who / logs / wait 也能找到对应的主机。
    private(set) var peerServers: [String: String] = [:]
    /// What the session's reply rows computed to draw themselves; lives as long as this cache.
    let renders = TimelineRenderCache()
    let heights = TimelineHeights()

    /// A build or an alignment that walks more rows than this writes a line to the diagnostics log.
    private static let loggedRowWalk = 2_000

    func items(_ timeline: AgentTimeline?, lastTurnActive: Bool, collapse: Bool, separateReasoning: Bool) -> [DisplayItem] {
        let revision = timeline?.revision ?? -1
        let settings = Settings(collapse: collapse, separateReasoning: separateReasoning)
        let hasOlder = timeline?.hasOlder == true
        if revision == self.revision, settings == self.settings, hasOlder == self.hasOlder,
           lastTurnActive == self.lastTurnActive { return items }
        let rows = timeline?.rows ?? []

        if self.settings == nil || turnRows.isEmpty {
            fullBuild(rows, reason: "first build", lastTurnActive: lastTurnActive, settings: settings, hasOlder: hasOlder)
        } else if settings != self.settings {
            fullBuild(rows, reason: "setting", lastTurnActive: lastTurnActive, settings: settings, hasOlder: hasOlder)
        } else {
            #if DEBUG
            // An update that moves the items to another buffer copied them whole: another holder kept the
            // array, or it grew past its capacity.
            let buffer = items.withUnsafeBufferPointer { $0.baseAddress }
            defer {
                if !items.isEmpty, buffer != nil, items.withUnsafeBufferPointer({ $0.baseAddress }) != buffer {
                    TimelineScrollMetrics.active?.count("itemsCopied")
                }
            }
            #endif
            // The record's answer, when the revision the items were built from is still in it.
            let recorded = self.revision.flatMap { timeline?.firstChangedRow(since: $0) }
            let lastTurn = turnRows[turnRows.count - 1]
            if hasOlder == self.hasOlder, var first = recorded, first >= lastTurn {
                // A change inside the last turn: every streamed chunk and appended row. No revision is compared.
                if lastTurnActive != self.lastTurnActive { first = lastTurn }
                update(rows, from: first, lastTurnActive: lastTurnActive, settings: settings)
                let kept = min(first, rowRevisions.count, rows.count)
                rowRevisions.replaceSubrange(kept..., with: rows[kept...].lazy.map(\.revision))
            } else if !realign(rows, knownPrefix: hasOlder == self.hasOlder ? recorded : 0,
                               lastTurnActive: lastTurnActive, settings: settings, hasOlder: hasOlder) {
                fullBuild(rows, reason: "no aligned row", lastTurnActive: lastTurnActive, settings: settings, hasOlder: hasOlder)
            }
        }
        self.revision = revision
        self.settings = settings
        self.hasOlder = hasOlder
        self.lastTurnActive = lastTurnActive
        rowCount = rows.count
        generation += 1
        return items
    }

    /// The items as the last `items(...)` call left them, for a reader that must not keep the array
    /// between passes: the lightbox gallery reads it when it opens.
    var currentItems: [DisplayItem] { items }

    // MARK: The mounted window

    /// Bumped whenever `items` changes.
    private(set) var generation = 0
    /// The indices `mounted(_:)` last sliced.
    private(set) var mountedRange: Range<Int> = 0..<0
    private var mountedItems: [DisplayItem] = []
    private var mountedGeneration = -1
    private var mountedWindow: TimelineWindow?
    /// Two remembered positions: the mounted window's first item, and the last id looked up. An
    /// append does not move either, so resolving them after one is a comparison.
    private var windowFirst: (id: String, index: Int)?
    private var lastLookup: (id: String, index: Int)?
    /// An id not found in this generation's items, so a missing first item is walked for once.
    private var missed: (id: String, generation: Int)?
    #if DEBUG
    /// How many times `mounted(_:)` made a new slice, and the most items one held.
    private(set) var mountedRemakes = 0
    private(set) var mostMounted = 0
    func resetMountedCounts() { mountedRemakes = 0; mostMounted = 0 }
    #endif

    /// The item ids, by index, for resolving a window against the items `items(...)` last returned.
    func list() -> TimelineWindowList {
        TimelineWindowList(count: items.count, id: { [unowned self] in items[$0].id },
                           index: { [unowned self] in index(of: $0) })
    }

    /// An item's index. Checks the remembered indices, then the mounted range, then walks the items
    /// from the end. The walk runs once per jump to an unmounted target and once after older rows
    /// arrive (they move every index), never per append or per frame.
    func index(of id: String) -> Int? {
        if let index = still(windowFirst, id) ?? still(lastLookup, id) { return index }
        if let missed, missed.id == id, missed.generation == generation { return nil }
        var found: Int?
        let mounted = mountedRange.clamped(to: 0..<items.count)
        if let i = items[mounted].firstIndex(where: { $0.id == id }) {
            found = i
        } else {
            #if DEBUG
            TimelineScrollMetrics.active?.count("indexWalk")
            #endif
            found = items.lastIndex { $0.id == id }
        }
        if let found { lastLookup = (id, found) } else { missed = (id, generation) }
        return found
    }

    /// The id of the item that draws row `rowID`: the row's own item, or the tool group it was merged
    /// into. nil when no drawn item holds it, as for a row inside a folded turn. A jump's target is a
    /// row; the list scrolls to items. Walks the items from the end once per jump to a grouped row.
    func itemID(drawing rowID: String) -> String? {
        if index(of: rowID) != nil { return rowID }
        for item in items.reversed() {
            if case .group(let id, let rows) = item, rows.contains(where: { $0.id == rowID }) { return id }
        }
        return nil
    }

    /// An older page can extend the first group or summary and change its id. Find where
    /// its old first row is drawn, including inside a folded summary. Jumps still use
    /// `itemID(drawing:)` so a tool hidden by a summary can open in the history window.
    func regroupedItemID(_ formerID: String) -> String? {
        let rowID: String
        if formerID.hasPrefix("g-") { rowID = String(formerID.dropFirst(2)) }
        else if formerID.hasPrefix("turn-") { rowID = String(formerID.dropFirst(5)) }
        else { return nil }

        func contains(_ item: DisplayItem) -> Bool {
            switch item {
            case .row(let row, _, _): row.id == rowID
            case .group(_, let rows): rows.contains { $0.id == rowID }
            case .turnSummary(_, _, let hidden): hidden.contains(where: contains)
            }
        }

        return items.first(where: contains)?.id
    }

    /// The remembered index when its item is still `id`.
    private func still(_ remembered: (id: String, index: Int)?, _ id: String) -> Int? {
        guard let remembered, remembered.id == id, remembered.index < items.count,
              items[remembered.index].id == id else { return nil }
        return remembered.index
    }

    /// The items `next` mounts that `current` does not, read without mounting either: what is prepared
    /// before a wider window is mounted. At most the items `next` adds are walked.
    func items(addedBy next: TimelineWindow, to current: TimelineWindow) -> [DisplayItem] {
        let list = list(), all = 0..<items.count
        let wider = next.range(in: list).clamped(to: all)
        let mounted = current.range(in: list).clamped(to: all)
        let above = wider.lowerBound..<max(wider.lowerBound, min(wider.upperBound, mounted.lowerBound))
        let below = max(above.upperBound, min(wider.upperBound, mounted.upperBound))..<wider.upperBound
        return Array(items[above] + items[below])
    }

    /// The slice of the items `window` selects, remade only when the items or the window changed.
    func mounted(_ window: TimelineWindow) -> [DisplayItem] {
        if generation == mountedGeneration, window == mountedWindow { return mountedItems }
        let range = window.range(in: list())
        if let first = window.firstID, range.lowerBound < items.count, items[range.lowerBound].id == first {
            windowFirst = (first, range.lowerBound)
        }
        mountedRange = range
        mountedItems = Array(items[range])
        mountedGeneration = generation
        mountedWindow = window
        #if DEBUG
        mountedRemakes += 1
        mostMounted = max(mostMounted, range.count)
        TimelineScrollMetrics.active?.count("mountedItems", range.count)
        #endif
        return mountedItems
    }

    /// Builds every turn and reads every row for events.
    private func fullBuild(_ rows: [TimelineRow], reason: String, lastTurnActive: Bool, settings: Settings, hasOlder: Bool) {
        let start = rows.count > Self.loggedRowWalk ? ContinuousClock.now : nil
        rebuild(rows, fromTurn: nil, lastTurnActive: lastTurnActive, settings: settings, hasOlder: hasOlder)
        spliceEvents(rows, replacing: 0..<Int.max, with: 0..<rows.count)
        rowRevisions = rows.map(\.revision)
        if let start { Self.logWalk(reason: reason, rowsBuilt: rows.count, revisionsCompared: 0, since: start) }
    }

    /// Rows from `first` on changed, arrived or went, and `first` is inside the last turn.
    private func update(_ rows: [TimelineRow], from changed: Int, lastTurnActive: Bool, settings: Settings) {
        let first = min(changed, rows.count)
        if first >= rows.count, rows.count == rowCount, lastTurnActive == self.lastTurnActive { return }
        // The turn holding `first`; when its first row changed and no longer starts a turn, its rows
        // join the turn before.
        var turn = lastTurn(startingAtOrBefore: first)
        if first == turnRows[turn], turn > 0, !(first < rows.count && rows[first].item.startsTurn) { turn -= 1 }
        let activeTurn = turn == turnRows.count - 1 && lastTurnActive && self.lastTurnActive
        if !(activeTurn && updateActiveTurn(rows, turn: turn, from: first, settings: settings)) {
            rebuild(rows, fromTurn: turn, lastTurnActive: lastTurnActive, settings: settings, hasOlder: hasOlder)
        }
        spliceEvents(rows, replacing: first..<max(first, rowCount), with: first..<rows.count)
    }

    /// Finds the rows that changed by comparing revisions with `rowRevisions`, and rebuilds only the
    /// turns around them. `knownPrefix` is how many leading rows are known to be unchanged (from the
    /// change record); without it the leading revisions are compared. false when no row lines up,
    /// for a full build.
    ///
    /// This reads up to every live row's revision on the main thread: one integer comparison per row,
    /// at a catch-up page, an older page or a change in an earlier turn, never per appended row or per
    /// scrolled frame, in place of a build of every row that costs about a thousand times more.
    private func realign(_ rows: [TimelineRow], knownPrefix: Int?, lastTurnActive: Bool, settings: Settings,
                         hasOlder: Bool) -> Bool {
        let start = ContinuousClock.now
        let oldCount = rowRevisions.count, newCount = rows.count
        let shorter = min(oldCount, newCount)
        var compared = 0

        // The rows both ends share: the same revision at the same distance from the start, then from the end.
        var prefix: Int
        if let knownPrefix {
            prefix = min(knownPrefix, shorter)
        } else {
            prefix = 0
            while prefix < shorter {
                compared += 1
                if rows[prefix].revision != rowRevisions[prefix] { break }
                prefix += 1
            }
        }
        var suffix = 0
        while suffix < shorter - prefix {
            compared += 1
            if rows[newCount - 1 - suffix].revision != rowRevisions[oldCount - 1 - suffix] { break }
            suffix += 1
        }
        #if DEBUG
        TimelineScrollMetrics.active?.count("revisionsCompared", compared)
        #endif
        if prefix == 0, suffix == 0 { return false }
        let oldChanged = prefix..<(oldCount - suffix)
        let newChanged = prefix..<(newCount - suffix)
        let shift = newCount - oldCount

        // Whole turns around the change. The first holds the row before it, which a changed row may
        // join or leave. The kept turns after it start inside the shared suffix, keep their rows and
        // do not start the timeline, so they draw as they did; a change of the running flag reaches
        // the last turn, so then the range runs to the end.
        let firstTurn = prefix == 0 ? 0 : lastTurn(startingAtOrBefore: prefix - 1)
        var endTurn: Int?
        if lastTurnActive == self.lastTurnActive {
            var turn = firstTurn + 1
            while turn < turnRows.count, turnRows[turn] < oldChanged.upperBound || turnRows[turn] + shift == 0 { turn += 1 }
            if turn < turnRows.count { endTurn = turn }
        }
        let rowStart = turnRows[firstTurn]
        let newRowEnd = endTurn.map { turnRows[$0] + shift } ?? newCount
        let itemStart = turnItems[firstTurn]
        let itemEnd = endTurn.map { turnItems[$0] } ?? items.count
        let turnEnd = endTurn ?? turnRows.count

        // Build the turns between and put them in place of the old ones; the later turns move by the
        // change in rows and in items.
        let built = buildTurns(rows, rowStart..<newRowEnd, firstItem: itemStart, lastTurnActive: lastTurnActive,
                               settings: settings, hasOlder: hasOlder)
        let itemShift = built.items.count - (itemEnd - itemStart)
        items.replaceSubrange(itemStart..<itemEnd, with: built.items)
        turnRows.replaceSubrange(firstTurn..<turnEnd, with: built.turnRows)
        turnItems.replaceSubrange(firstTurn..<turnEnd, with: built.turnItems)
        if shift != 0 || itemShift != 0 {
            for turn in (firstTurn + built.turnRows.count)..<turnRows.count {
                turnRows[turn] += shift
                turnItems[turn] += itemShift
            }
        }
        #if DEBUG
        TimelineScrollMetrics.active?.count("displayRows", newRowEnd - rowStart)
        #endif

        spliceEvents(rows, replacing: oldChanged, with: newChanged)
        rowRevisions.replaceSubrange(oldChanged, with: rows[newChanged].lazy.map(\.revision))
        if compared + (newRowEnd - rowStart) > Self.loggedRowWalk {
            Self.logWalk(reason: "aligned", rowsBuilt: newRowEnd - rowStart, revisionsCompared: compared, since: start)
        }
        return true
    }

    private static func logWalk(reason: String, rowsBuilt: Int, revisionsCompared: Int, since start: ContinuousClock.Instant) {
        let elapsed = start.duration(to: .now)
        let milliseconds = Double(elapsed.components.seconds) * 1e3 + Double(elapsed.components.attoseconds) / 1e15
        AppLog.shared.record("timeline", "Display items (\(reason)): built \(rowsBuilt) rows, compared \(revisionsCompared) "
                             + "revisions in " + String(format: "%.1f", milliseconds) + " ms")
    }

    /// The index of the last turn whose first row is at or before `row`, by binary search (0 when none is).
    private func lastTurn(startingAtOrBefore row: Int) -> Int {
        var low = 0, high = turnRows.count
        while low < high {
            let middle = (low + high) / 2
            if turnRows[middle] <= row { low = middle + 1 } else { high = middle }
        }
        return max(0, low - 1)
    }

    /// Rebuilds the turns from `fromTurn` (all of them when nil) to the end.
    private func rebuild(_ rows: [TimelineRow], fromTurn: Int?, lastTurnActive: Bool, settings: Settings, hasOlder: Bool) {
        let turn = fromTurn ?? 0
        let rowStart = turn < turnRows.count ? turnRows[turn] : 0
        let itemStart = turn < turnItems.count ? turnItems[turn] : 0
        turnRows.removeSubrange(min(turn, turnRows.count)...)
        turnItems.removeSubrange(min(turn, turnItems.count)...)
        items.removeSubrange(itemStart...)
        #if DEBUG
        TimelineScrollMetrics.active?.count("displayRows", rows.count - rowStart)
        #endif

        let built = buildTurns(rows, rowStart..<rows.count, firstItem: itemStart, lastTurnActive: lastTurnActive,
                               settings: settings, hasOlder: hasOlder)
        turnRows += built.turnRows
        turnItems += built.turnItems
        items += built.items
    }

    /// The items of the turns in `range`, which starts a turn and ends where one starts or at the end
    /// of the rows, with each turn's first row and first item (counting from `firstItem`).
    private func buildTurns(_ rows: [TimelineRow], _ range: Range<Int>, firstItem: Int, lastTurnActive: Bool,
                            settings: Settings, hasOlder: Bool) -> (items: [DisplayItem], turnRows: [Int], turnItems: [Int]) {
        var items: [DisplayItem] = [], starts: [Int] = [], itemStarts: [Int] = []
        var start = range.lowerBound
        while start < range.upperBound {
            var end = start + 1
            while end < range.upperBound, !rows[end].item.startsTurn { end += 1 }
            starts.append(start)
            itemStarts.append(firstItem + items.count)
            items += DisplayItem.build(Array(rows[start..<end]), lastTurnActive: end == rows.count && lastTurnActive,
                                       collapse: settings.collapse, separateReasoning: settings.separateReasoning,
                                       hasOlder: start == 0 && hasOlder)
            start = end
        }
        return (items, starts, itemStarts)
    }

    /// An active last turn whose first row is unchanged rebuilds from the latest row at or before
    /// `first` that starts a fresh group (`DisplayItem.restartsActiveTurn`). false when the change
    /// starts a new turn or the row's item is not found; the caller then rebuilds the turn.
    private func updateActiveTurn(_ rows: [TimelineRow], turn: Int, from first: Int, settings: Settings) -> Bool {
        let turnStart = turnRows[turn]
        guard turnStart < rows.count else { return false }
        let hasHead = rows[turnStart].item.startsTurn
        let bodyStart = hasHead ? turnStart + 1 : turnStart
        guard first >= bodyStart else { return false }
        if rows[first...].contains(where: { $0.item.startsTurn }) { return false }

        var restart = min(first, rowCount - 1, rows.count - 1)
        while restart > bodyStart,
              !DisplayItem.restartsActiveTurn(rows[restart], after: rows[restart - 1], separateReasoning: settings.separateReasoning) {
            restart -= 1
        }
        restart = max(restart, bodyStart)
        let itemIndex: Int
        if restart == bodyStart {
            itemIndex = turnItems[turn] + (hasHead ? 1 : 0)
        } else {
            let id = rows[restart].id
            guard let found = items[turnItems[turn]...].lastIndex(where: {
                if case .row(let row, _, _) = $0 { row.id == id } else { false }
            }) else { return false }
            itemIndex = found
        }
        guard itemIndex <= items.count else { return false }
        let afterImageRead = restart == bodyStart && hasHead && rows[turnStart].readImagePath != nil
        #if DEBUG
        TimelineScrollMetrics.active?.count("displayRows", rows.count - restart)
        #endif
        let tail = DisplayItem.activeTurnTail(Array(rows[restart...]), afterImageRead: afterImageRead,
                                              separateReasoning: settings.separateReasoning)
        items.replaceSubrange(itemIndex..., with: tail)
        return true
    }

    /// The events of the rows in `old` go, the rows in `new` are read for events in their place, and
    /// the events of later rows move by the change in row count. The two derived values are refolded
    /// only when an event went or came. Walks the rows in `new` and the events after `old`.
    private func spliceEvents(_ rows: [TimelineRow], replacing old: Range<Int>, with new: Range<Int>) {
        let shift = new.upperBound - old.upperBound
        let completionRange = Self.eventPositions(of: old, in: completionEvents.lazy.map(\.row))
        let peerRange = Self.eventPositions(of: old, in: peerEvents.lazy.map(\.row))
        if shift != 0 {
            for index in completionRange.upperBound..<completionEvents.count { completionEvents[index].row += shift }
            for index in peerRange.upperBound..<peerEvents.count { peerEvents[index].row += shift }
        }

        // Read the new rows.
        var completions: [CompletionEvent] = [], peers: [PeerEvent] = []
        let read = new.clamped(to: 0..<rows.count)
        #if DEBUG
        TimelineScrollMetrics.active?.count("displayRows", read.count)
        #endif
        for index in read {
            let row = rows[index]
            guard case .toolCall(_, _, _, let detail, _, let message) = row.item else { continue }
            if let message, let id = message["sender"]?["id"]?.stringValue, !id.isEmpty {
                let source = (message["sender"]?["serverId"]?.stringValue ?? "") + ":" + id
                completions.append(CompletionEvent(row: index, rowID: row.id, source: source,
                                                   event: message["event"]?.stringValue ?? "message"))
            }
            if message == nil, case .shell(_, _, let output?, _) = detail, output.contains("serverId"),
               let outgoing = row.item.outgoingMessage, let machine = outgoing.machine, let server = outgoing.serverId {
                peers.append(PeerEvent(row: index, machine: machine, server: server))
            }
        }
        let changed = !completionRange.isEmpty || !peerRange.isEmpty || !completions.isEmpty || !peers.isEmpty
        completionEvents.replaceSubrange(completionRange, with: completions)
        peerEvents.replaceSubrange(peerRange, with: peers)
        guard changed else { return }

        // Refold the derived values from the events, in row order.
        var messaged: Set<String> = [], folded: Set<String> = []
        for event in completionEvents {
            switch event.event {
            case "message": messaged.insert(event.source)
            case "finished": if messaged.remove(event.source) != nil { folded.insert(event.rowID) }
            default: break
            }
        }
        foldedCompletions = folded
        var servers: [String: String] = [:]
        for event in peerEvents { servers[event.machine] = event.server }
        peerServers = servers
    }

    /// The positions of the events whose row is in `range`, by binary search over the events' rows,
    /// which are in order.
    private static func eventPositions<Rows: RandomAccessCollection>(of range: Range<Int>, in rows: Rows) -> Range<Int>
        where Rows.Element == Int, Rows.Index == Int {
        func firstPosition(atOrAfter row: Int) -> Int {
            var low = 0, high = rows.count
            while low < high {
                let middle = (low + high) / 2
                if rows[middle] < row { low = middle + 1 } else { high = middle }
            }
            return low
        }
        let lower = firstPosition(atOrAfter: range.lowerBound)
        return lower..<max(lower, firstPosition(atOrAfter: range.upperBound))
    }

    static func peerServers(_ rows: [TimelineRow]) -> [String: String] {
        var out: [String: String] = [:]
        for row in rows {
            guard case .toolCall(_, _, _, .shell(_, _, let output?, _), _, nil) = row.item, output.contains("serverId"),
                  let message = row.item.outgoingMessage, let machine = message.machine, let server = message.serverId else { continue }
            out[machine] = server
        }
        return out
    }

    /// 来源会话这一轮发过主动消息时，完成通知里的最后回复多半只是收尾，折叠；没发过时最后回复就是它交来的结果，展开。
    /// 「这一轮」= 同一来源上一次完成之后。会话 id 只在所属主机内唯一，所以带上 serverId。
    static func foldedCompletions(_ rows: [TimelineRow]) -> Set<String> {
        var messaged: Set<String> = []
        var folded: Set<String> = []
        for row in rows {
            guard case .toolCall(_, _, _, _, _, let message?) = row.item,
                  let id = message["sender"]?["id"]?.stringValue, !id.isEmpty else { continue }
            let source = (message["sender"]?["serverId"]?.stringValue ?? "") + ":" + id
            switch message["event"]?.stringValue ?? "message" {
            case "message": messaged.insert(source)
            case "finished": if messaged.remove(source) != nil { folded.insert(row.id) }
            default: break
            }
        }
        return folded
    }
}

private func zip(_ a: Date?, _ b: Date?) -> (Date, Date)? {
    guard let a, let b else { return nil }
    return (a, b)
}

#if DEBUG
@MainActor final class TimelineScrollMetrics {
    static var active: TimelineScrollMetrics?
    private let clock = ContinuousClock()
    var rows = 0
    private var work: [String: (count: Int, elapsed: Duration)] = [:]

    func start() -> ContinuousClock.Instant { clock.now }

    func record(_ name: String, since start: ContinuousClock.Instant) {
        let elapsed = start.duration(to: clock.now)
        let previous = work[name, default: (0, .zero)]
        work[name] = (previous.count + 1, previous.elapsed + elapsed)
    }

    /// Adds `amount` to a count that has no duration, such as rows walked.
    func count(_ name: String, _ amount: Int = 1) {
        let previous = work[name, default: (0, .zero)]
        work[name] = (previous.count + amount, previous.elapsed)
    }

    func count(of name: String) -> Int { work[name]?.count ?? 0 }

    /// For code that runs on any thread: starts timing only on the main thread, where the counts apply.
    nonisolated static func mainThreadStart() -> ContinuousClock.Instant? {
        guard Thread.isMainThread else { return nil }
        return MainActor.assumeIsolated { active?.start() }
    }

    nonisolated static func mainThreadRecord(_ name: String, since start: ContinuousClock.Instant?) {
        guard let start, Thread.isMainThread else { return }
        MainActor.assumeIsolated { active?.record(name, since: start) }
    }

    var summary: String {
        (["rows=\(rows)"] + work.keys.sorted().map { name in
            let sample = work[name]!
            return "\(name)=\(sample.count)/\(sample.elapsed)"
        }).joined(separator: " ")
    }
}
#endif

struct TimelineItemView: View {
    let item: DisplayItem

    var body: some View {
        #if DEBUG
        let _ = TimelineScrollMetrics.active?.rows += 1
        #endif
        switch item {
        case .row(let r, let footer, let turn): RowView(row: r, footer: footer, turn: turn)
        case .group(_, let rows): ToolGroupView(rows: rows)
        case .turnSummary(let id, let label, let hidden): TurnSummaryView(id: id, label: label, hidden: hidden)
        }
    }
}

private struct TurnSummaryView: View {
    let id: String
    /// What the turn did; how long it took is under the reply.
    let label: String
    let hidden: [DisplayItem]
    @State private var localExpanded = false
    @Environment(\.timelineReadingState) private var reading
    private var expanded: Bool { reading?.expanded[id] ?? localExpanded }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { withAnimation(.snappy(duration: 0.2)) {
                let next = !expanded
                localExpanded = next
                reading?.expanded[id] = next
            } } label: {
                HStack(spacing: 4) {
                    Text(label).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.right").font(.ui(size: 11, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.ui(size: Theme.base))
                .foregroundStyle(Theme.muted)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                ForEach(hidden) { TimelineItemView(item: $0) }
            } else {
                ReadImageStrip(rows: hidden.flatMap(\.rows))
            }
        }
    }
}

/// Gallery order follows the displayed timeline and its fold state. Image bytes
/// stay with the image loader, so opening a gallery does not mount other rows.
@MainActor struct TimelineGalleryContent {
    let reader: HostFileReader?
    let detail: TimelineDetail
    let expanded: [String: Bool]
    let sent: [String: [ImageAttachment]]
    let received: [String: [MessageImage]]

    func pages(in items: [DisplayItem]) -> [LightboxPage] {
        items.flatMap(pages)
    }

    private func pages(_ item: DisplayItem) -> [LightboxPage] {
        switch item {
        case .turnSummary(let id, _, let hidden):
            if expanded[id] == true { return pages(in: hidden) }
            return readImages(hidden.flatMap(\.rows))
        case .group(_, let rows):
            return toolPages(rows)
        case .row(let row, _, _):
            switch row.item {
            case .assistantMessage(let text, _):
                return markdownImages(text)
            case .userMessage:
                if let images = sent[row.id], !images.isEmpty {
                    return images.map { LightboxPage(id: $0.id.uuidString, source: ImageSource(name: "", data: $0.data)) }
                }
                return (received[row.id] ?? []).compactMap {
                    MarkdownImage.galleryPage(alt: "Image", url: $0.path, reader: reader)
                }
            case .toolCall(_, _, _, let detail, _, nil):
                if case .plan(let text) = detail { return markdownImages(text) }
                return row.item.outgoingMessage == nil ? toolPages([row]) : []
            default:
                return []
            }
        }
    }

    private func toolPages(_ rows: [TimelineRow]) -> [LightboxPage] {
        guard let first = rows.first else { return [] }
        guard expanded["tools-" + first.id] ?? (detail == .full) else { return readImages(rows) }
        return rows.flatMap { row -> [LightboxPage] in
            if row.readImagePath != nil { return readImages([row]) }
            guard case .toolCall(_, _, _, let detail, _, _) = row.item else { return [] }
            switch detail {
            case .fetch, .plainText, .unknown: return markdownImages(ToolPreview.markdown(detail) ?? "")
            case .plan(let text): return markdownImages(text)
            default: return []
            }
        }
    }

    private func readImages(_ rows: [TimelineRow]) -> [LightboxPage] {
        rows.compactMap { row in
            guard let path = row.readImagePath else { return nil }
            return MarkdownImage.galleryPage(alt: (path as NSString).lastPathComponent, url: path,
                                             snapshotKey: row.id, reader: reader)
        }
    }

    private func markdownImages(_ text: String) -> [LightboxPage] {
        guard text.contains("![") else { return [] }
        return MarkdownBlock.parse(text).compactMap { block in
            guard case .image(let alt, let url) = block else { return nil }
            return MarkdownImage.galleryPage(alt: alt, url: url, reader: reader)
        }
    }
}

/// Images the agent looked at (screenshots…), kept visible while their steps are folded away.
/// The read result carries no pixels: they are fetched by path the first time they show and kept
/// (ImageSnapshotCache), so a file overwritten later doesn't change older steps.
struct ReadImageStrip: View {
    let rows: [TimelineRow]

    /// Every read, in order: the same path read twice may have shown two different pictures.
    private var images: [TimelineRow] { rows.filter { $0.readImagePath != nil } }

    var body: some View {
        let images = images
        if !images.isEmpty {
            // Lazy, so a group that read hundreds of images mounts and loads only the thumbnails in view.
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(images) { r in
                        let p = r.readImagePath ?? ""
                        MarkdownImage(alt: (p as NSString).lastPathComponent, url: p, maxSize: CGSize(width: 220, height: 140), cacheKey: r.id)
                            .frame(height: 140)
                    }
                }
            }
            .scrollDisabled(images.count < 3)
        }
    }
}

extension DisplayItem {
    /// Every timeline row inside, in order.
    var rows: [TimelineRow] {
        switch self {
        case .row(let r, _, _): [r]
        case .group(_, let rows): rows
        case .turnSummary(_, _, let hidden): hidden.flatMap(\.rows)
        }
    }
}

extension TimelineRow {
    static func isImagePath(_ path: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"].contains((path as NSString).pathExtension.lowercased())
    }

    /// A file the agent read that is an image.
    var readImagePath: String? {
        guard case .toolCall(_, _, _, let detail, _, _) = item, case .read(let path, _) = detail, Self.isImagePath(path) else { return nil }
        return path
    }
}

func formatDuration(_ t: TimeInterval) -> String {
    let s = max(0, Int(t.rounded()))
    if s < 60 { return String(localized: "\(s)秒", bundle: AppBuild.resources) }
    if s < 3600 { return String(localized: "\(s / 60)分钟\(s % 60)秒", bundle: AppBuild.resources) }
    return String(localized: "\(s / 3600)小时\(s % 3600 / 60)分钟", bundle: AppBuild.resources)
}

func formatTimestamp(_ d: Date) -> String {
    let cal = Calendar.current
    let time = d.formatted(date: .omitted, time: .shortened)
    if cal.isDateInToday(d) { return time }
    if cal.isDateInYesterday(d) { return String(localized: "昨天 \(time)", bundle: AppBuild.resources) }
    return d.formatted(.dateTime.month().day()) + " " + time
}

/// Per-agent actions reachable from timeline rows.
/// Message actions handed down the timeline. A class so the environment value keeps its identity across
/// re-renders (a fresh struct of closures made every row redraw on every streamed token).
final class TimelineActions {
    let rewindModes: () -> [String]
    let rewind: (String, String) -> Void
    /// Fork the conversation up to an assistant message: into a new tab of this workspace, or a new workspace.
    let fork: (_ messageId: String?, _ newWorkspace: Bool) -> Void

    init(rewindModes: @escaping () -> [String] = { [] }, rewind: @escaping (String, String) -> Void = { _, _ in },
         fork: @escaping (String?, Bool) -> Void = { _, _ in }) {
        self.rewindModes = rewindModes
        self.rewind = rewind
        self.fork = fork
    }
}

/// Reads a file on the agent's machine; stable identity for the same reason as TimelineActions.
final class HostFileReader: Sendable {
    let cacheScope: String
    let read: @Sendable (String) async -> Data?
    let messageImages: @Sendable (String) async throws -> [MessageImage]
    init(cacheScope: String = UUID().uuidString,
         messageImages: @escaping @Sendable (String) async throws -> [MessageImage] = { _ in [] },
         _ read: @escaping @Sendable (String) async -> Data?) {
        self.cacheScope = cacheScope
        self.read = read
        self.messageImages = messageImages
    }
}

final class AgentTitleLookup {
    let lookup: @MainActor (String) -> String?
    init(_ lookup: @escaping @MainActor (String) -> String?) { self.lookup = lookup }
}

struct MessageSender {
    let name: String
    let ref: AgentRef?

    @MainActor static func resolve(_ sender: JSONValue?, host: HostStore?) -> MessageSender {
        let id = sender?["id"]?.stringValue ?? ""
        // 会话 ID 只在所属主机内唯一；短 ID 也必须唯一匹配才能导航。
        let matches = id.isEmpty || host?.agents[id] != nil ? [] : (host?.agents.values.filter { $0.id == id || $0.id.hasPrefix(id) } ?? [])
        let agent = host?.agents[id] ?? (matches.count == 1 ? matches.first : nil)
        let title = agent?.displayTitle ?? sender?["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            ?? (id.isEmpty ? String(localized: "其他会话", bundle: AppBuild.resources) : String(id.prefix(7)))
        let workspace = agent?.workspaceId.flatMap { host?.workspaces[$0] }
        let workspaceName = workspace.flatMap { $0.name.isEmpty ? nil : $0.name }
        return MessageSender(name: workspaceName.map { "\($0) / \(title)" } ?? title,
                             ref: host.flatMap { host in agent.map { AgentRef(serverId: host.id, agentId: $0.id) } })
    }
}

final class MessageSenderLookup {
    let lookup: @MainActor (JSONValue?) -> MessageSender
    let open: @MainActor (AgentRef) -> Void
    let sourceHost: @MainActor (JSONValue?) -> HostStore?
    let currentHostID: String
    let showHistory: @MainActor () -> Void
    /// paseo-peer 的机器短名 → App 里的主机：local 是当前主机；否则主机名等于或包含短名（studio ↔「Gavin的Mac Studio」），唯一才算。
    let hostNamed: @MainActor (String) -> HostStore?
    init(host: HostStore, model: AppModel, navigate: (@MainActor (AgentRef) -> Void)? = nil) {
        currentHostID = host.id
        hostNamed = { name in
            let key = name.lowercased()
            if key == "local" { return host }
            let labels = model.hosts.map { ($0, $0.label.lowercased()) }
            if let exact = labels.filter({ $0.1 == key }).map(\.0).first { return exact }
            let partial = labels.filter { $0.1.contains(key) }.map(\.0)
            return partial.count == 1 ? partial[0] : nil
        }
        sourceHost = { sender in sender?["serverId"]?.stringValue.map { model.host($0) } ?? host }
        lookup = { sender in
            let source = sender?["serverId"]?.stringValue.map { model.host($0) } ?? host
            return MessageSender.resolve(sender, host: source)
        }
        open = navigate ?? { model.openMessageSender($0) }
        showHistory = { model.destination = .history; model.revealDetail += 1 }
    }
}

/// 来源信息集中展示，菜单与恢复入口在手机和桌面保持一致。
struct MessageSenderButton: View {
    let sender: JSONValue
    var textAlignment: TextAlignment = .trailing
    /// 跨会话卡片的标题：把来源名放进整句（如「…」发来消息），名字用强调色表示可点；nil 时是用户消息下的「由…发送」。
    var phrase: ((String) -> String)? = nil
    /// 整句的字体和颜色（工具步骤里用更小、更淡的字）。
    var phraseFont: Font = .ui(size: 13)
    var phraseColor: Color = Theme.foreground
    var phraseLineLimit = 2
    @Environment(\.messageSender) private var lookup
    @Environment(\.openWindow) private var openWindow
    @State private var showingDetails = false

    private var source: MessageSender? { lookup?.lookup(sender) }
    private var host: HostStore? { lookup?.sourceHost(sender) }
    private var fullName: String {
        let name = source?.name ?? sender["title"]?.stringValue ?? sender["id"]?.stringValue ?? String(localized: "其他会话", bundle: AppBuild.resources)
        if let host, host.id != lookup?.currentHostID { return "\(host.label) · \(name)" }
        return name
    }
    private var link: URL? {
        guard let ref = source?.ref else { return nil }
        return SessionLink.url(serverId: ref.serverId, agentId: ref.agentId)
    }

    var body: some View {
        Button {
            if let ref = source?.ref, host?.state == .connected, host?.agents[ref.agentId]?.archivedAt == nil {
                lookup?.open(ref)
            } else { showingDetails = true }
        } label: {
            if let phrase {
                Text(Self.sentence(phrase(fullName), name: fullName))
                    .font(phraseFont).foregroundStyle(phraseColor)
                    .lineLimit(phraseLineLimit).truncationMode(.middle).multilineTextAlignment(textAlignment)
                    #if os(iOS)
                    .frame(minHeight: 32)
                    #endif
                    .contentShape(Rectangle())
            } else {
                Label("由「\(fullName)」发送", systemImage: "bubble.left.and.text.bubble.right")
                    .font(.ui(size: 11)).foregroundStyle(Theme.muted)
                    .lineLimit(2).multilineTextAlignment(textAlignment)
                    .padding(.vertical, 6)
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #endif
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain).help(fullName)
        .contextMenu {
            Button("查看完整名称与状态") { showingDetails = true }
            if let link {
                Button("复制会话链接", systemImage: "link") { Pasteboard.copy(link.absoluteString) }
            }
            #if os(macOS)
            if let ref = source?.ref {
                Button("在新窗口打开", systemImage: "macwindow.badge.plus") { openWindow(value: ref) }
            }
            #endif
        }
        .sheet(isPresented: $showingDetails) {
            MessageSenderDetails(sender: sender, lookup: lookup)
        }
    }
}

extension MessageSenderButton {
    /// 整句里只给来源名上强调色。
    static func sentence(_ text: String, name: String) -> AttributedString {
        var out = AttributedString(text)
        if let range = out.range(of: name) { out[range].foregroundColor = Theme.accentBright }
        return out
    }
}

struct MessageSenderDetails: View {
    let sender: JSONValue
    let lookup: MessageSenderLookup?
    @Environment(\.dismiss) private var dismiss
    @State private var fetched: Agent?
    @State private var error: String?
    @State private var loading = false
    private var host: HostStore? { lookup?.sourceHost(sender) }
    private var source: MessageSender? { lookup?.lookup(sender) }
    private var agent: Agent? { fetched ?? source?.ref.flatMap { host?.agents[$0.agentId] } }

    private var fetchedName: String? {
        guard let fetched else { return nil }
        let workspace = fetched.workspaceId.flatMap { host?.workspaces[$0] }
        return workspace.flatMap { $0.name.isEmpty ? nil : $0.name }.map { "\($0) / \(fetched.displayTitle)" } ?? fetched.displayTitle
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(fetchedName ?? source?.name ?? sender["title"]?.stringValue ?? sender["id"]?.stringValue ?? String(localized: "其他会话", bundle: AppBuild.resources))
                        .font(.ui(.headline)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if let host { Text(host.label).foregroundStyle(Theme.muted) }
                    if host == nil {
                        Text("发送方主机尚未添加。请先从侧栏添加对应主机。")
                    } else if host?.state != .connected {
                        Text("发送方主机未连接，连接后可以查看会话。")
                        if host?.automaticConnectionPaused == true {
                            Button("恢复自动连接") { host?.setAutomaticConnectionPaused(false) }
                        } else {
                            Button("连接主机") { host?.reconnectNow() }
                        }
                    } else if let agent {
                        Text(agent.archivedAt == nil ? "会话可访问" : "这个会话已归档")
                        Button(agent.archivedAt == nil ? "打开会话" : "在历史中查找") {
                            guard let host else { return }
                            if agent.archivedAt != nil { lookup?.showHistory() }
                            else { lookup?.open(AgentRef(serverId: host.id, agentId: agent.id)) }
                            dismiss()
                        }
                        if let url = host.flatMap({ SessionLink.url(serverId: $0.id, agentId: agent.id) }) {
                            Button("复制会话链接", systemImage: "link") { Pasteboard.copy(url.absoluteString) }
                        }
                    } else if !loading && error == nil {
                        Text("会话不在当前列表中，可以向主机查询。")
                    }
                    if let error { Text(error).foregroundStyle(Theme.destructive).textSelection(.enabled) }
                    if loading { ProgressView() }
                    if host?.state == .connected {
                        Button("重新查询") { Task { await refresh() } }.disabled(loading)
                    }
                    Button("查看会话历史") { lookup?.showHistory(); dismiss() }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
            .navigationTitle("消息来源")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("关闭") { dismiss() } } }
        }
        .frame(minWidth: 300, idealWidth: 440, minHeight: 320)
        .task(id: host?.state == .connected) {
            if agent == nil { await refresh() }
        }
    }

    private func refresh() async {
        guard !loading, let host, host.state == .connected, let id = sender["id"]?.stringValue else { return }
        loading = true; error = nil
        defer { loading = false }
        do { fetched = try await host.fetchAgentSnapshot(source?.ref?.agentId ?? id) }
        catch { self.error = String(localized: "无法查询会话：\(String(describing: error))", bundle: AppBuild.resources) }
    }
}

extension EnvironmentValues {
    @Entry var messageSender: MessageSenderLookup? = nil
    @Entry var sentImages: [String: [ImageAttachment]] = [:]
    @Entry var messageImagesConnected = false
    @Entry var timelineActions = TimelineActions()
    /// Reads a file on the agent's machine (images in replies that live there). Paths may be relative to the agent's cwd.
    /// Agent id → title on the same host, for tool details that target other sessions.
    @Entry var agentTitle: AgentTitleLookup? = nil
    /// Text being searched in the session; every occurrence is highlighted.
    @Entry var findQuery: String = ""
    /// DisplayItemCache.foldedCompletions：默认折叠的完成卡片。
    @Entry var foldedCompletions: Set<String> = []
    @Entry var hostFileReader: HostFileReader? = nil
}

private struct MessageMenu: View {
    let text: String
    var messageId: String? = nil
    var isAssistant = false
    /// Whole turn's replies (only on the turn's last reply).
    var turnText: String? = nil
    @Environment(\.timelineActions) private var actions
    @State private var selecting = false

    var body: some View {
        Menu {
            Button("复制", systemImage: "doc.on.doc") { Pasteboard.copy(text) }
            Button("选择文本", systemImage: "text.cursor") { selecting = true }
            if let turnText, turnText != text { Button("复制整轮回复", systemImage: "doc.on.doc.fill") { Pasteboard.copy(turnText) } }
            let modes = actions.rewindModes()
            if let messageId, !modes.isEmpty {
                Divider()
                ForEach(modes, id: \.self) { mode in
                    Button(mode == "conversation" ? "回退对话到这里" : mode == "files" ? "回退文件到这里" : "回退对话和文件到这里",
                           systemImage: "arrow.uturn.backward") { actions.rewind(messageId, mode) }
                }
            }
            if isAssistant {
                Divider()
                Button("分叉到新标签页", systemImage: "arrow.triangle.branch") { actions.fork(messageId, false) }
                Button("分叉到新工作区", systemImage: "folder.badge.plus") { actions.fork(messageId, true) }
            }
        } label: {
            // 无边框样式下只认图标画出来的像素：「⋯」只有三个小点，必须给整块矩形作为点击区域，否则很难点中。
            Image(systemName: "ellipsis").frame(width: 28, height: 24).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("消息操作")
        // Replies are Markdown; show them as plain text. The user's own messages are already plain.
        .sheet(isPresented: $selecting) { SelectTextSheet(text: isAssistant ? MarkdownBlock.plainText(text) : text) }
    }
}

/// The user's (or another agent's) message, folded when long. Official: user-message.tsx "Show more".
struct UserBubble: View {
    let text: String
    var pending = false
    /// Another session sent this (official "Sent by …").
    var sender: String? = nil
    var openSender: (() -> Void)? = nil
    var senderMetadata: JSONValue? = nil
    @State private var expanded = false
    @State private var localMarkdownCache = MarkdownRenderCache()
    @Environment(\.timelineRenderRow) private var renderRow
    @Environment(\.findQuery) private var findQuery

    private func senderLabel(_ name: String) -> some View {
        Label("由「\(name)」发送", systemImage: "bubble.left.and.text.bubble.right")
            .font(.ui(size: 11)).foregroundStyle(Theme.muted)
            .lineLimit(2).multilineTextAlignment(.trailing)
            .contentShape(Rectangle())
    }

    private static let foldLines = 14
    /// A timeline row's message parses into the session's render cache, which outlives this view.
    private var markdownCache: MarkdownRenderCache { renderRow?.entry.markdown ?? localMarkdownCache }
    private var hasTable: Bool { markdownCache.blocks(text).contains { if case .table = $0 { true } else { false } } }
    private var long: Bool { text.count > 900 || text.split(separator: "\n", omittingEmptySubsequences: false).count > Self.foldLines }

    var body: some View {
        if sender == nil, senderMetadata == nil, let transcript = QuestionAnswerTranscript(text: text, role: "user") {
            QuestionAnswerHistory(transcript: transcript, pending: pending)
        } else {
            ordinaryBubble
        }
    }

    private var ordinaryBubble: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if let senderMetadata {
                MessageSenderButton(sender: senderMetadata)
            } else if let sender {
                if let openSender {
                    Button(action: openSender) { senderLabel(sender) }
                        .buttonStyle(.plain)
                        .help(sender)
                } else {
                    senderLabel(sender)
                }
            }
            HStack {
                Spacer(minLength: 64)
                VStack(alignment: .leading, spacing: 6) {
                    if hasTable {
                        MarkdownView(text: text, renderMedia: false)
                    } else {
                        Text({ var a = AttributedString(text); highlight(&a, findQuery); return a }())
                        .font(.ui(size: Theme.content))
                        .lineSpacing(MarkdownView.lineSpacing)
                        .textSelection(.enabled)
                        .lineLimit(long && !expanded && findQuery.isEmpty ? Self.foldLines : nil)
                    }
                    if long && !hasTable {
                        Button(expanded ? "收起" : "显示全部") { withAnimation(.snappy(duration: 0.2)) { expanded.toggle() } }
                            .buttonStyle(.plain).font(.ui(size: 12)).foregroundStyle(Theme.accent)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 22))
                .opacity(pending ? 0.6 : 1)
            }
        }
    }
}

/// 新会话的第一条消息：点「开始」到 daemon 回复之间。
struct PendingStart {
    let text: String
    let images: [ImageAttachment]
}

/// daemon 要先把提供方进程拉起来才回复（实测 2～3 秒），这段时间先显示刚发的消息，不让界面停在草稿页。
/// 官方 workspace-tab.tsx 提交中同样先渲染会话视图。
struct PendingStartView: View {
    let pending: PendingStart

    var body: some View {
        ScrollView {
            VStack(alignment: .trailing, spacing: 6) {
                if !pending.images.isEmpty {
                    UserMessageImages(messageId: "pending-start", localImages: pending.images)
                }
                UserBubble(text: pending.text, pending: true)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在启动会话…").font(.ui(size: 13)).foregroundStyle(Theme.muted)
                    Spacer()
                }
                .padding(.top, 8)
            }
            .padding(4)
            .modifier(ReadingColumn())
            .padding(.vertical, 12)
        }
        .defaultScrollAnchor(.bottom)
        .frame(maxHeight: .infinity)
    }
}

struct TurnInfo: Sendable {
    let duration: TimeInterval?
    /// All assistant text of the turn, for "复制整轮回复".
    let text: String
}

private struct RowView: View {
    @Environment(\.messageSender) private var messageSender
    @Environment(\.timelineRenderCache) private var renderCache
    @Environment(\.foldedCompletions) private var foldedCompletions
    /// paseo-peer tell 失败（退出码非 0）时的输出末尾，显示在「发给…失败」卡片里。
    static func shellFailure(_ detail: ToolCallDetail) -> String? {
        guard case .shell(_, _, let output, let code?) = detail, code != 0 else { return nil }
        let tail = (output ?? "").trimmingCharacters(in: .whitespacesAndNewlines).suffix(400)
        return tail.isEmpty ? String(localized: "退出码 \(code)", bundle: AppBuild.resources) : String(tail)
    }
    let row: TimelineRow
    let footer: Bool
    var turn: TurnInfo? = nil

    /// Copy, message menu, time and duration under the last reply of a turn.
    @ViewBuilder private func footerActions(text: String, messageId: String?) -> some View {
        // 两个图标按钮各带 28×24 的点击区域，彼此不再加间距，看起来和原来一样近
        HStack(spacing: 0) {
            Button { Pasteboard.copy(text) } label: { Image(systemName: "doc.on.doc").frame(width: 28, height: 24).contentShape(Rectangle()) }
                .buttonStyle(.plain).help("复制")
                .accessibilityLabel("复制")
            MessageMenu(text: text, messageId: messageId, isAssistant: true, turnText: turn?.text)
        }
        // 图标本身仍和正文左边对齐（点击区域往左多出的部分不占版面）
        .padding(.leading, -7)
        if let t = row.timestamp { Text(formatTimestamp(t)).lineLimit(1) }
        if let d = turn?.duration, d >= 1 { Text(String(localized: "用时 \(formatDuration(d))", bundle: AppBuild.resources)).lineLimit(1) }
    }
    @Environment(\.sentImages) private var sentImages

    var body: some View {
        switch row.item {
        case .userMessage(let text, _):
            VStack(alignment: .trailing, spacing: 6) {
                UserMessageImages(messageId: row.id, localImages: sentImages[row.id] ?? [])
                // 只发图片时文字为空，不画空气泡。
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    UserBubble(text: text, pending: row.isPending)
                        .environment(\.timelineRenderRow, renderCache.map {
                            TimelineRenderRow(cache: $0, key: .init(rowID: row.id, slot: 0), revision: row.revision)
                        })
                }
                HStack(spacing: 12) {
                    if !row.isPending { MessageMenu(text: text, messageId: row.id) }
                    if let t = row.timestamp { Text(row.isPending ? String(localized: "发送中…", bundle: AppBuild.resources) : formatTimestamp(t)) }
                }
                .font(.ui(size: 11))
                .foregroundStyle(Theme.extraMuted)
            }
            .padding(.top, 16)
        case .assistantMessage(let text, let messageId):
            VStack(alignment: .leading, spacing: 8) {
                MarkdownView(text: text, continuousSelection: true)
                    .environment(\.timelineRenderRow, renderCache.map {
                        TimelineRenderRow(cache: $0, key: .init(rowID: row.id, slot: 0), revision: row.revision)
                    })
                if footer {
                    HStack(spacing: 14) { footerActions(text: text, messageId: messageId) }
                    .font(.ui(size: 12))
                    .foregroundStyle(Theme.extraMuted)
                }
            }
        case .reasoning:
            ToolGroupView(rows: [row])
        case .toolCall(_, _, _, let detail, _, let agentMessage):
            if let agentMessage, agentMessage["event"]?.stringValue == "message", let text = agentMessage["text"]?.stringValue {
                CrossSessionMessageCard(message: agentMessage, text: text, timestamp: row.timestamp)
                    .padding(.top, 16)
            } else if let agentMessage {
                CrossSessionMessageCard(message: agentMessage, text: agentMessage["text"]?.stringValue ?? "",
                                        foldable: foldedCompletions.contains(row.id), timestamp: row.timestamp)
            } else if case .plan(let text) = detail, case .toolCall(_, _, let status, _, _, _) = row.item {
                PlanCard(text: text, status: status)
            } else if let outgoing = row.item.outgoingMessage, case .toolCall(_, _, let status, let detail, let error, _) = row.item {
                OutgoingMessageCard(message: outgoing, status: status, error: error, shellFailure: Self.shellFailure(detail),
                                    timestamp: row.timestamp)
            } else {
                ToolGroupView(rows: [row])
            }
        case .todo(let items):
            TodoCard(items: items)
        case .error(let message):
            Banner(level: "error", message: message)
        case .notification(let level, let message):
            Banner(level: level, message: message)
        case .compaction(let status, let trigger, let preTokens):
            HStack {
                VStack { Divider() }
                Text(status == "loading" ? String(localized: "正在压缩上下文…", bundle: AppBuild.resources)
                     : (trigger == "manual" ? String(localized: "已手动压缩上下文", bundle: AppBuild.resources) : trigger == "auto" ? String(localized: "已自动压缩上下文", bundle: AppBuild.resources) : String(localized: "上下文已压缩", bundle: AppBuild.resources))
                        + (preTokens.map { String(localized: "（压缩前 \(formatTokens($0))）", bundle: AppBuild.resources) } ?? ""))
                    .font(.ui(.caption)).foregroundStyle(Theme.muted)
                VStack { Divider() }
            }
        case .plugin(_, let pluginId, let kind, _, let data):
            PluginRowView(rowId: row.id, pluginId: pluginId, kind: kind, data: data)
        case .unknown:
            EmptyView()
        }
    }
}

// MARK: Tool calls and thinking

struct ToolGroupView: View {
    let rows: [TimelineRow]
    @Environment(\.toolDetailsAction) private var details
    @AppStorage("autoExpandReasoning", store: AppDefaults.store) private var autoExpandReasoning = true
    @AppStorage("timelineDetail", store: AppDefaults.store) private var timelineDetail = TimelineDetail.collapseTurns.rawValue
    @State private var userExpanded: Bool?
    @Environment(\.timelineReadingState) private var reading
    private var expansionKey: String { "tools-" + (rows.first?.id ?? "") }
    private var expanded: Bool {
        reading?.expanded[expansionKey] ?? userExpanded ?? (timelineDetail == TimelineDetail.full.rawValue
            || (autoExpandReasoning && rows.allSatisfy { if case .reasoning = $0.item { true } else { false } }))
    }

    private func toggleExpanded() {
        let next = !expanded
        userExpanded = next
        reading?.expanded[expansionKey] = next
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading) {
                if rows.count == 1, case .reasoning(let text) = rows[0].item { reasoning(text) }
                else { group }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if let details, let first = rows.first {
                Button { details.open(first.id) } label: {
                    Image(systemName: "arrow.up.right.square").frame(width: 36, height: 36)
                }.buttonStyle(.plain).accessibilityLabel("查看工具详情").help("查看工具详情")
            }
        }
    }

    /// A thought on its own, laid out like the other step rows (same icon column, title weight and text
    /// start), without the completed tick or a second heading. Collapsed it previews the first line.
    @ViewBuilder private func reasoning(_ raw: String) -> some View {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let streaming = rows[0].isStreaming
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(.snappy(duration: 0.2)) { toggleExpanded() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: "brain").font(.ui(size: 15, weight: .light)).frame(width: 18)
                        .foregroundStyle(Theme.muted)
                    Text(streaming ? "思考中…" : "思考").font(.ui(size: Theme.base))
                        .foregroundStyle(Theme.foreground.opacity(0.75))
                    if !expanded {
                        Text(text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")
                            .font(.ui(size: Theme.base)).lineLimit(1).truncationMode(.tail)
                            .foregroundStyle(Theme.muted)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded, !text.isEmpty {
                Text(text).font(.ui(size: Theme.base)).foregroundStyle(Theme.muted)
                    .lineSpacing(3).textSelection(.enabled)
                    .padding(.leading, 26)
                    .transition(.opacity)
            }
        }
    }

    private var group: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(.snappy(duration: 0.2)) { toggleExpanded() } } label: {
                HStack(spacing: 8) {
                    icon
                    if let command {
                        // A command line is data, not a heading: one quiet monospaced line.
                        Text(isBackground ? "后台运行" : "运行").font(.ui(size: Theme.base))
                            .foregroundStyle(Theme.foreground.opacity(0.75))
                        Text(command).lineLimit(1).truncationMode(.tail)
                            .font(.ui(size: Theme.code))
                            .foregroundStyle(Theme.muted)
                    } else if headerAction == nil {
                        Text(summary).lineLimit(1).truncationMode(.middle)
                            .font(.ui(size: Theme.base))
                            .foregroundStyle(Theme.foreground.opacity(0.75))
                    }
                    Spacer(minLength: 0)
                }
                .font(.ui(size: Theme.base))
                .foregroundStyle(Theme.muted)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // 会话名要能单独点，不能放进展开 / 收起的按钮里：盖在图标右边。
            .overlay(alignment: .leading) {
                if let headerAction { PaseoAgentActionLabel(action: headerAction).padding(.leading, 26).padding(.trailing, 8) }
            }
            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(rows) { ToolDetailView(row: $0, showHeader: true) }
                }
                .padding(.leading, 18)
                .transition(.opacity)
            } else {
                ReadImageStrip(rows: rows).padding(.leading, 26)
            }
        }
    }

    private var running: Bool {
        rows.contains {
            if case .toolCall(_, _, let status, _, _, _) = $0.item { return status == "running" }
            return $0.isStreaming
        }
    }

    private var failed: Bool {
        rows.contains { if case .toolCall(_, _, let s, _, _, _) = $0.item { s == "failed" } else { false } }
    }

    @ViewBuilder private var icon: some View {
        if running {
            ProgressView().controlSize(.small).scaleEffect(0.75).frame(width: 18, height: 18)
        } else {
            // 工具失败多是命令非零退出等常态（agent 会自己处理），不算会话出错：全灰，只靠图标形状区分。
            Image(systemName: failed ? "exclamationmark.circle" : "checkmark.circle").font(.ui(size: 17, weight: .light)).frame(width: 18)
                .foregroundStyle(Theme.muted)
        }
    }

    /// 标题这一步（正在跑的那步，或唯一一步）是针对某个会话的 Paseo 调用时，用可点的一句话。
    private var headerAction: PaseoAgentAction? {
        if running { return rows.last(where: { if case .toolCall(_, _, let s, _, _, _) = $0.item { s == "running" } else { $0.isStreaming } })?.item.paseoAgentAction }
        return rows.count == 1 ? rows[0].item.paseoAgentAction : nil
    }

    /// The shell command the header names (the running one, or the only step), first line only.
    private var command: String? {
        let r: TimelineRow?
        if running { r = rows.last(where: { if case .toolCall(_, _, let s, _, _, _) = $0.item { s == "running" } else { $0.isStreaming } }) }
        else { r = rows.count == 1 ? rows[0] : nil }
        guard let r, case .toolCall(_, _, _, .shell(let c, _, _, _), _, _) = r.item, PeerCommand(c) == nil else { return nil }
        let line = c.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? c
        return line.trimmingCharacters(in: .whitespaces)
    }

    /// 单条后台命令（Bash 的 run_in_background）：标成「后台运行」，它在这里立刻完成，真正的进度看输入框上方的后台任务。
    private var isBackground: Bool {
        guard rows.count == 1, case .toolCall(_, let name, _, .shell(_, _, let output?, _), _, _) = rows[0].item else { return false }
        return AgentBackgroundTask.taskId(fromOutput: output, toolName: name) != nil
    }

    /// "N 项操作" like the reference design; the running one names what it is doing.
    private var summary: String {
        if running, let r = rows.last(where: { if case .toolCall(_, _, let s, _, _, _) = $0.item { s == "running" } else { $0.isStreaming } }) {
            return r.item.toolSummary
        }
        if rows.count == 1 { return rows[0].item.toolSummary }
        let detail = detailedSummary
        return String(localized: "\(rows.count) 项操作", bundle: AppBuild.resources) + (detail.isEmpty ? "" : " · " + detail)
    }

    private var detailedSummary: String {
        rows.count == 1 ? rows[0].item.toolSummary : workSummary(rows)
    }
}

/// What a stretch of agent work did, such as "改了 2 个文件，运行 3 个命令" (official summarizeToolCalls +
/// useOverviewSummaryLabel): files count once however often they were touched; thinking is named only when
/// it is all there is. Empty when nothing is countable (only messages).
func workSummary<S: Sequence>(_ rows: S) -> String where S.Element == TimelineRow {
    var edited = Set<String>(), read = Set<String>()
    var commands = 0, searches = 0, thoughts = 0, other = 0
    for r in rows {
        switch r.item {
        case .reasoning: thoughts += 1
        case .toolCall(_, _, _, let d, _, let m):
            if m != nil || r.item.outgoingMessage != nil { continue }
            switch d {
            case .shell(let c, _, _, _): if PeerCommand(c) == nil { commands += 1 } else { other += 1 }
            case .read(let p, _): read.insert(p)
            case .edit(let p, _, _, _), .write(let p, _): edited.insert(p)
            case .search, .fetch: searches += 1
            default: other += 1
            }
        default: break
        }
    }
    var parts: [String] = []
    if !edited.isEmpty { parts.append(String(localized: "改了 \(edited.count) 个文件", bundle: AppBuild.resources)) }
    if commands > 0 { parts.append(String(localized: "运行 \(commands) 个命令", bundle: AppBuild.resources)) }
    if !read.isEmpty { parts.append(String(localized: "读了 \(read.count) 个文件", bundle: AppBuild.resources)) }
    if searches > 0 { parts.append(String(localized: "搜索 \(searches) 次", bundle: AppBuild.resources)) }
    if other > 0 { parts.append(String(localized: "\(other) 个其他操作", bundle: AppBuild.resources)) }
    if thoughts > 0 && parts.isEmpty { parts.append(String(localized: "思考", bundle: AppBuild.resources)) }
    return parts.joined(separator: String(localized: "，", bundle: AppBuild.resources, comment: "列举时的分隔符（逗号）"))
}

/// Gives its one child the child's own height for the proposed width, up to `maxHeight`. A vertical
/// scroll view asked for its size with no height proposal answers with its content's height, so a
/// preview gets its final height in the same layout pass instead of from a measurement written to
/// state, which resized the row one pass after it mounted.
struct CappedHeightLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let natural = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? natural.width, height: min(ceil(natural.height), maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

struct ToolDetailView: View {
    let row: TimelineRow
    let showHeader: Bool
    var fullContent = false
    @Environment(\.timelineRenderCache) private var renderCache

    /// Markdown in a tool preview: on the Mac, a run of text blocks draws as one native text view, as a
    /// reply does, instead of a view per block and list item.
    #if os(macOS)
    private static let continuousMarkdown = true
    #else
    private static let continuousMarkdown = false
    #endif

    /// The row's tool text, built and measured once per content in the session's render cache, so a
    /// group the lazy stack lets go and mounts again finds it there. nil outside a session timeline.
    private func toolTextCache() -> ToolTextCache? {
        renderCache?.entry(.init(rowID: row.id, slot: TimelineRenderCache.toolTextSlot), revision: row.revision).toolText
    }

    /// Where the row's Markdown preview is prepared and kept in the session's render cache. nil outside
    /// a session timeline, and on the phone, whose previews draw their blocks as views of their own.
    private var markdownRow: TimelineRenderRow? {
        #if os(macOS)
        renderCache.map {
            TimelineRenderRow(cache: $0, key: .init(rowID: row.id, slot: TimelineRenderCache.toolMarkdownSlot),
                              revision: row.revision)
        }
        #else
        nil
        #endif
    }

    @ViewBuilder var body: some View {
        if fullContent {
            if let path = row.readImagePath {
                MarkdownImage(alt: path, url: path, cacheKey: row.id)
            } else if case .toolCall(_, _, _, .edit(_, let old, let new, let unified), _, _) = row.item {
                DiffView(diff: unified ?? DiffView.fallback(old: old ?? "", new: new ?? ""), lineLimit: nil)
            } else {
                CodeBlock(code: ToolDetailsSelection.text(row))
            }
        } else { preview }
    }

    private var preview: some View {
        // Short blocks stay compact and long ones scroll inside 400 points, so they cannot draw over
        // later messages. Sized inside the layout pass, so the row has its height when it mounts.
        CappedHeightLayout(maxHeight: 400) {
            ScrollView(.vertical) {
                previewContent
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
        }
        .clipped()
    }

    private var previewContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showHeader {
                if let action = row.item.paseoAgentAction {
                    PaseoAgentActionLabel(action: action, font: .ui(size: Theme.code), color: Theme.muted)
                } else {
                    Text(row.item.toolSummary).font(.ui(size: Theme.code)).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            switch row.item {
            case .reasoning(let text):
                Text(text).font(.ui(size: Theme.base)).foregroundStyle(Theme.muted).textSelection(.enabled)
            case .toolCall(_, _, _, let detail, let error, _):
                detailView(detail)
                // daemon 有时把 error 发成 JSON null，别显示成字面量「null」。
                if let error, error != .null {
                    Text(error["message"]?.stringValue ?? error.description)
                        .font(.ui(size: Theme.code)).foregroundStyle(Theme.muted)
                }
            default:
                EmptyView()
            }
        }
    }

    @ViewBuilder private func detailView(_ d: ToolCallDetail) -> some View {
        switch d {
        case .shell(let command, _, let output, let exitCode):
            CodeBlock(code: "$ \(command)" + (output.map { "\n" + $0.suffix(6000) } ?? "") + (exitCode.map { $0 == 0 ? "" : "\n[exit \($0)]" } ?? ""))
        case .edit(_, let old, let new, let unified):
            DiffView(diff: unified ?? DiffView.fallback(old: old ?? "", new: new ?? ""), cache: toolTextCache())
        case .read(let path, _) where TimelineRow.isImagePath(path):
            // Fixed height, so the list doesn't jump when the image arrives.
            MarkdownImage(alt: (path as NSString).lastPathComponent, url: path, maxSize: CGSize(width: 520, height: 300), cacheKey: row.id)
                .frame(height: 300, alignment: .leading)
        case .write(_, let content), .read(_, let content):
            if let content { CodeBlock(code: String(content.prefix(6000))) }
        case .search(_, let content, let files):
            CodeBlock(code: content ?? files.joined(separator: "\n"))
        case .fetch:
            if let text = ToolPreview.markdown(d) {
                ToolMarkdownPreview(text: text, continuousSelection: Self.continuousMarkdown, renderRow: markdownRow)
            }
        case .subAgent(let description, let log):
            VStack(alignment: .leading, spacing: 4) {
                if let description { Text(description).font(.ui(size: Theme.base)) }
                if let log, !log.isEmpty {
                    // The log is one action per line; show the latest ones.
                    #if os(macOS)
                    ToolTextBlock(source: .log(log), cache: toolTextCache())
                    #else
                    let lines = log.split(separator: "\n").suffix(ToolPreview.logLineLimit)
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                            Text(l).font(.ui(size: Theme.code)).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                    }
                    #endif
                }
            }
        case .plainText:
            if let text = ToolPreview.markdown(d) {
                ToolMarkdownPreview(text: text, continuousSelection: Self.continuousMarkdown, renderRow: markdownRow)
            }
        case .plan(let text):
            MarkdownView(text: text)
        case .unknown(let json):
            // 标题已是「查看「…」的状态」这样的一句话时，不再重复「目标会话」。
            UnknownToolDetail(input: json["input"], output: json["output"], raw: json,
                              showsTarget: !(showHeader && row.item.paseoAgentAction != nil),
                              continuousMarkdown: Self.continuousMarkdown, cache: toolTextCache(), markdownRow: markdownRow)
        }
    }
}

/// A tool preview's Markdown. In a session timeline on the Mac it is parsed, built and measured off the
/// main actor in the session's render cache, and draws from there. Until its preparation lands it holds
/// blank space of about the text's height rather than parse on the main actor: a page of fifty previews
/// arriving together would otherwise hold it for seconds. A preview that mounts again finds its work
/// held and draws at once.
struct ToolMarkdownPreview: View {
    let text: String
    let continuousSelection: Bool
    /// The row's Markdown slot in the session's render cache; nil draws at once and parses here.
    let renderRow: TimelineRenderRow?
    /// The text whose preparation this view waited for, so it draws once the cache holds it.
    @State private var preparedText: String?
    @Environment(\.findQuery) private var findQuery
    @Environment(\.self) private var environment

    var body: some View {
        if let renderRow, preparedText != text, !renderRow.cache.holdsMarkdown(renderRow.key, text: text) {
            let _ = notePalette(renderRow.cache)
            #if DEBUG
            let _ = TimelineScrollMetrics.active?.count("toolMarkdownPlaceholder")
            #endif
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: Self.estimatedHeight(text))
                // The width the text would be laid out at, for measuring it ahead. The cache is read
                // by the preparation alone, so the write invalidates no view.
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    if width > 0, renderRow.cache.toolWidth != width { renderRow.cache.toolWidth = width }
                }
                .task(id: text) {
                    #if DEBUG
                    TimelineScrollMetrics.active?.count("toolMarkdownWait")
                    #endif
                    await renderRow.cache.prepareToolMarkdown(.init(key: renderRow.key, revision: renderRow.revision,
                                                                    text: text, reply: true))
                    #if DEBUG
                    TimelineScrollMetrics.active?.count(Task.isCancelled ? "toolMarkdownCancelled" : "toolMarkdownReady")
                    #endif
                    if !Task.isCancelled { preparedText = text }
                }
        } else {
            MarkdownView(text: text, continuousSelection: continuousSelection)
                .environment(\.timelineRenderRow, renderRow)
        }
    }

    /// The blank space held until the text draws: a line of 22 points per newline or per 100 characters,
    /// up to the preview's 400-point cap. A long result fills the cap at once, so the group keeps its
    /// height when the text arrives; only a short one, under about 18 lines, changes height then. A group
    /// that grew by thousands of points over a few passes lost its place in the lazy column.
    static func estimatedHeight(_ text: String) -> CGFloat {
        let lineHeight: CGFloat = 22, cap: CGFloat = 400
        var lines = 1, run = 0
        for byte in text.utf8 {
            if byte == 0x0A { lines += 1; run = 0 } else { run += 1; if run == 100 { lines += 1; run = 0 } }
            if CGFloat(lines) * lineHeight >= cap { return cap }
        }
        return CGFloat(lines) * lineHeight
    }

    /// The preparation builds documents in the appearance the rows draw in, which a session showing only
    /// tool previews has not learnt from a reply yet.
    private func notePalette(_ cache: TimelineRenderCache) {
        guard findQuery.isEmpty else { return }
        cache.palette = ReplyPalette.current(for: environment)
    }
}

/// Tools without a typed detail (MCP, Paseo tools…): input fields as key/value rows, output as text or JSON.
private struct UnknownToolDetail: View {
    let input: JSONValue?
    let output: JSONValue?
    let raw: JSONValue
    var showsTarget = true
    var continuousMarkdown = false
    /// The row's tool text cache, for the input fields drawn as one text on the Mac.
    var cache: ToolTextCache? = nil
    /// The row's Markdown slot in the session's render cache, for the output.
    var markdownRow: TimelineRenderRow? = nil
    @Environment(\.agentTitle) private var agentTitle

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsTarget, let id = input?["agentId"]?.stringValue ?? input?["agent_id"]?.stringValue, let title = agentTitle?.lookup(id) {
                Label("目标会话「\(title)」", systemImage: "bubble.left").font(.ui(size: Theme.base)).foregroundStyle(Theme.muted)
            }
            if let input, input != .null {
                section("输入") {
                    if let obj = input.objectValue {
                        #if os(macOS)
                        ToolTextBlock(source: .fields(obj), cache: cache)
                        #else
                        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                            ForEach(obj.keys.sorted(), id: \.self) { k in
                                GridRow {
                                    Text(k).foregroundStyle(Theme.muted)
                                    Text(ToolInputText.value(obj[k]!)).textSelection(.enabled).lineLimit(ToolPreview.fieldValueLineLimit)
                                }
                            }
                        }
                        .font(.ui(size: Theme.code))
                        #endif
                    } else {
                        CodeBlock(code: pretty(input))
                    }
                }
            }
            if let output, output != .null {
                section("输出") {
                    if let text = ToolPreview.markdownOutput(output) {
                        ToolMarkdownPreview(text: text, continuousSelection: continuousMarkdown, renderRow: markdownRow)
                    }
                    else { CodeBlock(code: String(pretty(output).prefix(6000))) }
                }
            }
            if (input == nil || input == .null) && (output == nil || output == .null) {
                CodeBlock(code: String(pretty(raw).prefix(4000)))
            }
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.ui(size: 11, weight: .semibold)).foregroundStyle(Theme.extraMuted)
            content()
        }
    }

    private func pretty(_ v: JSONValue) -> String { ToolInputText.pretty(v) }
}

struct DiffView: View {
    let diff: String
    var lineLimit: Int? = ToolPreview.diffLineLimit
    /// Cap the height (permission card): short diffs keep their size, long ones scroll inside instead of
    /// spilling over the card and its buttons.
    var maxHeight: CGFloat? = nil
    /// The row's tool text cache in a session timeline; elsewhere the view keeps its own.
    var cache: ToolTextCache? = nil
    #if os(macOS)
    @State private var localCache = ToolTextCache()
    @Environment(\.self) private var environment
    #endif

    #if os(macOS)
    /// The Mac draws the diff as one selectable text, built once per content and appearance. Its size
    /// does not depend on the width (no line wraps), so a capped diff scrolls when its known height is
    /// over the cap, without laying it out twice to find out.
    var body: some View {
        let textCache = cache ?? localCache
        let text = textCache.text(.diff(diff, lineLimit: lineLimit), style: ToolTextStyle.current(for: environment))
        if let maxHeight, Self.surfaceHeight(text) > maxHeight {
            ScrollView(.vertical) { surface(text, cache: textCache) }
                .frame(height: maxHeight)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else if maxHeight != nil {
            surface(text, cache: textCache).clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            surface(text, cache: textCache)
        }
    }

    /// The drawn height: the text's lines and the surface's vertical padding.
    private static func surfaceHeight(_ text: ToolText) -> CGFloat {
        guard case .whole(let size) = text.lines else { return 0 }
        return size.height + 12
    }

    private func surface(_ text: ToolText, cache: ToolTextCache) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            ToolTextView(text: text, cache: cache).padding(.vertical, 6)
        }
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 8))
    }
    #else
    var body: some View {
        if let maxHeight {
            ViewThatFits(in: .vertical) {
                lines
                ScrollView(.vertical) { lines }
            }
            .frame(maxHeight: maxHeight)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            lines
        }
    }

    private var lines: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diff.split(separator: "\n", omittingEmptySubsequences: false).prefix(lineLimit ?? Int.max).enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : String(line))
                        .foregroundStyle(color(line))
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(background(line))
                }
            }
            .font(.ui(size: Theme.code))
            .padding(.vertical, 6)
        }
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 8))
        .textSelection(.enabled)
    }

    private func color(_ l: Substring) -> Color {
        switch DiffLineKind(l) {
        case .added: Theme.diffAdd
        case .removed: Theme.diffRemove
        case .hunk: Theme.muted
        case .context: Theme.foreground
        }
    }

    private func background(_ l: Substring) -> Color {
        switch DiffLineKind(l) {
        case .added: Theme.diffAdd.opacity(0.08)
        case .removed: Theme.diffRemove.opacity(0.08)
        case .hunk, .context: .clear
        }
    }
    #endif

    static func fallback(old: String, new: String) -> String {
        old.split(separator: "\n", omittingEmptySubsequences: false).map { "-" + $0 }.joined(separator: "\n") + "\n"
            + new.split(separator: "\n", omittingEmptySubsequences: false).map { "+" + $0 }.joined(separator: "\n")
    }
}

// MARK: Cards

struct PlanCard: View {
    let text: String
    var status: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("计划", systemImage: "list.bullet.clipboard").font(.ui(size: Theme.base, weight: .medium)).foregroundStyle(Theme.muted)
                Spacer()
                if let (label, color) = statusLabel {
                    Text(label).font(.ui(size: 11, weight: .semibold)).foregroundStyle(color)
                        .padding(.horizontal, 7).padding(.vertical, 2).background(color.opacity(0.12), in: Capsule())
                }
            }
            MarkdownView(text: text)
        }
        .padding(14)
        .background(Theme.surface1, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.borderAccent))
    }
}

extension PlanCard {
    /// Plan tool call outcome: completed = approved, failed = rejected, canceled.
    fileprivate var statusLabel: (String, SwiftUI.Color)? {
        switch status {
        case "completed": (String(localized: "已批准", bundle: AppBuild.resources), Theme.dotSuccess)
        case "failed": (String(localized: "已拒绝", bundle: AppBuild.resources), Theme.destructive)
        case "canceled", "cancelled": (String(localized: "已取消", bundle: AppBuild.resources), Theme.muted)
        case "running": (String(localized: "等待确认", bundle: AppBuild.resources), Theme.dotWarning)
        default: nil
        }
    }
}

func formatTokens(_ n: Int) -> String {
    n >= 1000 ? String(format: "%.1fk tokens", Double(n) / 1000) : "\(n) tokens"
}

struct TodoCard: View {
    let items: [TodoItem]
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.snappy(duration: 0.2)) { expanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "checklist")
                    Text("任务 \(items.filter(\.completed).count)/\(items.count)")
                    if let current = items.first(where: { $0.status == "in_progress" }) {
                        Text("· " + current.text).lineLimit(1)
                    }
                    Image(systemName: "chevron.right").font(.ui(size: 9, weight: .semibold)).rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.ui(size: Theme.base)).foregroundStyle(Theme.muted)
            }
            .buttonStyle(.plain)
            if expanded {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Label {
                        Text(item.text).strikethrough(item.completed).foregroundStyle(item.completed ? Theme.muted : Theme.foreground)
                    } icon: {
                        Image(systemName: item.completed ? "checkmark.circle.fill" : item.status == "in_progress" ? "circle.dotted" : "circle")
                            .foregroundStyle(item.completed ? Theme.dotSuccess : Theme.muted)
                    }
                    .font(.ui(size: Theme.base))
                }
                .padding(.leading, 20)
            }
        }
    }
}

struct Banner: View {
    let level: String
    let message: String

    var body: some View {
        Label(message, systemImage: level == "error" ? "xmark.octagon" : level == "warning" ? "exclamationmark.triangle" : "info.circle")
            .font(.ui(size: Theme.base))
            .foregroundStyle(level == "error" ? Theme.destructive : level == "warning" ? Theme.dotWarning : Theme.muted)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background((level == "error" ? Theme.destructive : level == "warning" ? Theme.dotWarning : Theme.muted).opacity(0.1),
                        in: RoundedRectangle(cornerRadius: 8))
            .textSelection(.enabled)
    }
}

/// 只解析结构化会话通知中已知的官方包装；普通消息和不完整包装保持原文。
struct AgentMessageContent {
    let introduction: String
    let response: String?
    let trailing: String

    init(text: String, sender: JSONValue?, event: String) {
        let cleaned = Self.introduction(text: text, sender: sender, event: event)
        guard event != "message", cleaned != text,
              let open = cleaned.range(of: "<agent-response>\n"),
              let close = cleaned.range(of: "\n</agent-response>", options: .backwards),
              open.upperBound <= close.lowerBound else {
            introduction = cleaned.contains("<agent-response>") || cleaned.contains("</agent-response>") ? text : cleaned
            response = nil
            trailing = ""
            return
        }
        introduction = cleaned
        response = String(cleaned[open.upperBound..<close.lowerBound])
        trailing = String(cleaned[close.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var note: String {
        guard response != nil, let open = introduction.range(of: "<agent-response>\n") else { return introduction }
        return String(introduction[..<open.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func introduction(text: String, sender: JSONValue?, event: String) -> String {
        let reasons: [String: [String]] = ["finished": ["finished"], "errored": ["errored", "was canceled"],
            "permission-required": ["needs permission"], "closed": ["was closed", "is unavailable"]]
        guard let id = sender?["id"]?.stringValue, !id.isEmpty,
              let first = text.split(separator: "\n", omittingEmptySubsequences: false).first,
              first.hasPrefix("Agent \(id) ("),
              reasons[event]?.contains(where: { first.hasSuffix(") \($0).") }) == true else { return text }
        var body = String(text.dropFirst(first.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if let server = sender?["serverId"]?.stringValue,
           body == "Server: \(server)" || body.hasPrefix("Server: \(server)\n") {
            body = String(body.dropFirst("Server: \(server)".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return body
    }
}

/// 引用正文与当前会话区分；历史快照不会因来源会话继续运行而更新。
/// 标题一句话说清「谁 · 做了什么 · 几点」。主动消息和不折叠的完成通知是卡片；折叠的完成通知只是一行状态，
/// 下面带最后回复第一行的预览，点开才变成卡片。原始消息、复制在右上角「⋯」里。
struct CrossSessionMessageCard: View {
    let message: JSONValue
    let text: String
    /// 完成通知是否默认折叠（来源这一轮已主动发过消息时）；否则和主动消息一样直接显示。
    var foldable = true
    var timestamp: Date? = nil
    @State private var expanded = false
    @State private var showingAll = false
    @State private var showingOriginal = false
    @Environment(\.findQuery) private var findQuery

    private var event: String { message["event"]?.stringValue ?? "message" }
    private var canFold: Bool { event == "finished" && foldable }
    /// 直接展开的完成 / 状态通知很长时先限高，免得一条通知占满屏；主动消息和用户点开的折叠通知显示全文。
    private static let clippedHeight: CGFloat = 280
    private func clips(_ content: AgentMessageContent) -> Bool {
        guard event != "message", !(canFold && expanded), !showingAll, findQuery.isEmpty else { return false }
        let body = [content.note, content.response ?? "", content.trailing].joined(separator: "\n")
        return body.count > 600 || body.split(whereSeparator: \.isNewline).count > 12
    }

    /// 需要你处理的（需要权限、出错）用醒目的颜色。
    private var icon: (name: String, color: Color) {
        switch event {
        case "finished": ("checkmark.circle.fill", Theme.dotSuccess)
        case "errored": ("xmark.circle.fill", Theme.dotDanger)
        case "permission-required": ("exclamationmark.triangle.fill", Theme.dotWarning)
        case "closed": ("minus.circle.fill", Theme.extraMuted)
        default: ("quote.bubble.fill", Theme.accentBright)
        }
    }

    private func phrase(_ name: String) -> String {
        switch event {
        case "finished": String(localized: "「\(name)」已完成", bundle: AppBuild.resources)
        case "errored": String(localized: "「\(name)」出错或已取消", bundle: AppBuild.resources)
        case "permission-required": String(localized: "「\(name)」需要权限", bundle: AppBuild.resources)
        case "closed": String(localized: "「\(name)」已关闭", bundle: AppBuild.resources)
        default: String(localized: "「\(name)」发来消息", bundle: AppBuild.resources)
        }
    }

    var body: some View {
        let content = AgentMessageContent(text: text, sender: message["sender"], event: event)
        Group {
            if canFold && !expanded && findQuery.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    header
                    Button { withAnimation(.snappy(duration: 0.2)) { expanded = true } } label: {
                        HStack(spacing: 4) {
                            Text(Self.preview(content)).lineLimit(1)
                            Image(systemName: "chevron.right").font(.ui(size: 9, weight: .semibold))
                        }
                        .font(.ui(size: 12)).foregroundStyle(Theme.muted)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 21)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 4)
            } else {
                let clipped = clips(content)
                VStack(alignment: .leading, spacing: 12) {
                    header
                    VStack(alignment: .leading, spacing: 12) {
                        if !content.note.isEmpty { MarkdownView(text: content.note, renderMedia: false, continuousSelection: true) }
                        if let response = content.response {
                            Text("最后回复").font(.ui(size: 11)).foregroundStyle(Theme.muted)
                            MarkdownView(text: response, renderMedia: false, continuousSelection: true)
                        }
                        if !content.trailing.isEmpty { MarkdownView(text: content.trailing, renderMedia: false, continuousSelection: true) }
                    }
                    .frame(maxHeight: clipped ? Self.clippedHeight : nil, alignment: .top)
                    .clipped()
                    .mask {
                        if clipped {
                            LinearGradient(stops: [.init(color: .black, location: 0.7), .init(color: .clear, location: 1)],
                                           startPoint: .top, endPoint: .bottom)
                        } else { Rectangle() }
                    }
                    if clipped || showingAll {
                        Button(showingAll ? "收起" : "显示全部") { withAnimation(.snappy(duration: 0.2)) { showingAll.toggle() } }
                            .buttonStyle(.plain).font(.ui(size: 12)).foregroundStyle(Theme.accentBright)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(Theme.accentBright.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.accentBright.opacity(0.22), lineWidth: 1))
            }
        }
        .sheet(isPresented: $showingOriginal) { SelectTextSheet(text: text) }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon.name).font(.ui(size: 13)).foregroundStyle(icon.color)
            if let sender = message["sender"] {
                MessageSenderButton(sender: sender, textAlignment: .leading, phrase: phrase)
            } else {
                Text(phrase(String(localized: "其他会话", bundle: AppBuild.resources))).font(.ui(size: 13))
            }
            if let timestamp {
                Text(formatTimestamp(timestamp)).font(.ui(size: 12)).foregroundStyle(Theme.extraMuted)
                    .lineLimit(1).fixedSize()
            }
            Spacer(minLength: 8)
            if canFold && expanded && findQuery.isEmpty {
                Button("收起") { withAnimation(.snappy(duration: 0.2)) { expanded = false } }
                    .buttonStyle(.plain).font(.ui(size: 12)).foregroundStyle(Theme.muted)
            }
            Menu {
                Button("复制内容", systemImage: "doc.on.doc") {
                    let content = AgentMessageContent(text: text, sender: message["sender"], event: event)
                    Pasteboard.copy(content.response ?? content.note)
                }
                Button("查看原始消息", systemImage: "doc.plaintext") { showingOriginal = true }
            } label: {
                Image(systemName: "ellipsis").frame(width: 28, height: 20).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .foregroundStyle(Theme.muted)
            .accessibilityLabel("消息操作")
        }
    }

    /// 折叠时的预览：最后回复（没有就是说明）的第一行纯文本。
    static func preview(_ content: AgentMessageContent) -> String {
        let plain = MarkdownBlock.plainText(content.response ?? content.note)
        let line = plain.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        return line.map { String(localized: "最后回复：\($0)", bundle: AppBuild.resources) } ?? String(localized: "查看最后回复", bundle: AppBuild.resources)
    }
}

/// 一个目标会话：和收到的消息的 sender 同形（id + serverId + title），复用 MessageSenderButton 的名字解析和跳转。
/// serverId 依次取：调用里写明的 → 同一会话里 paseo-peer tell 打出来的（machine → serverId）→ 按主机名找。
/// paseo-peer 的机器名对不上 App 里的主机时用一个不存在的 serverId，免得短 id 碰巧匹配到本机的会话而跳错。
@MainActor func sessionTarget(agentId: String, serverId: String?, machine: String?, title: String?,
                              lookup: MessageSenderLookup?, peerServers: [String: String]) -> JSONValue {
    var t: [String: JSONValue] = ["id": .string(agentId)]
    if let title { t["title"] = .string(title) }
    if let serverId { t["serverId"] = .string(serverId) }
    else if let machine {
        if let server = peerServers[machine] ?? lookup?.hostNamed(machine)?.id { t["serverId"] = .string(server) }
        else {
            t["serverId"] = .string("peer:" + machine)
            if title == nil { t["title"] = .string("\(machine) · \(agentId.prefix(7))") }
        }
    }
    return .object(t)
}

/// 针对某个会话的 Paseo 调用（查看状态、读活动、取消、归档…），以及 paseo-peer 的同类子命令（logs、wait、permit…）：
/// 显示成一句话，会话名可点。
struct PaseoAgentAction: Equatable {
    let leaf: String
    let agentId: String
    var serverId: String? = nil
    /// paseo-peer 的机器短名。
    var machine: String? = nil

    init(leaf: String, agentId: String, serverId: String? = nil, machine: String? = nil) {
        self.leaf = leaf; self.agentId = agentId; self.serverId = serverId; self.machine = machine
    }

    init?(name: String, detail: ToolCallDetail) {
        if case .shell(let command, _, _, _) = detail {
            guard case .agent(let action)? = PeerCommand(command) else { return nil }
            self = action
            return
        }
        guard case .unknown(let json) = detail, let leaf = OutgoingAgentMessage.paseoLeafName(name),
              Self.agentTools.contains(leaf), let input = json["input"],
              let id = (input["agentId"] ?? input["agent_id"])?.stringValue, !id.isEmpty else { return nil }
        self.leaf = leaf
        agentId = id
        serverId = input["serverId"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
    }

    static let agentTools: Set<String> = ["get_agent_status", "get_agent_activity", "update_agent", "set_agent_mode",
                                          "cancel_agent", "archive_agent", "kill_agent", "respond_to_permission"]

    func phrase(_ name: String) -> String {
        switch leaf {
        case "get_agent_status": String(localized: "查看「\(name)」的状态", bundle: AppBuild.resources)
        case "get_agent_activity": String(localized: "查看「\(name)」的最近活动", bundle: AppBuild.resources)
        case "update_agent": String(localized: "修改「\(name)」的设置", bundle: AppBuild.resources)
        case "set_agent_mode": String(localized: "切换「\(name)」的模式", bundle: AppBuild.resources)
        case "cancel_agent": String(localized: "取消「\(name)」当前这一轮", bundle: AppBuild.resources)
        case "archive_agent": String(localized: "归档「\(name)」", bundle: AppBuild.resources)
        case "kill_agent": String(localized: "关闭「\(name)」", bundle: AppBuild.resources)
        case "peer_logs": String(localized: "查看「\(name)」的记录", bundle: AppBuild.resources)
        case "peer_wait": String(localized: "等「\(name)」跑完这一轮", bundle: AppBuild.resources)
        case "permit_allow": String(localized: "批准「\(name)」的权限请求", bundle: AppBuild.resources)
        case "permit_deny": String(localized: "拒绝「\(name)」的权限请求", bundle: AppBuild.resources)
        case "permit_list": String(localized: "查看「\(name)」待批准的权限", bundle: AppBuild.resources)
        default: String(localized: "回复「\(name)」的权限请求", bundle: AppBuild.resources)
        }
    }

    /// 不针对某个会话的 Paseo 调用：一句话，带上关键参数（名字、脚本名…）。
    static func label(_ leaf: String, input: JSONValue?) -> String? {
        func field(_ keys: String...) -> String? {
            for k in keys { if let v = input?[k]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return v } }
            return nil
        }
        func named(_ base: String, _ value: String?) -> String { value.map { "\(base)「\(String($0.prefix(60)))」" } ?? base }
        switch leaf {
        case "list_agents": return String(localized: "列出会话", bundle: AppBuild.resources)
        case "list_hosts": return String(localized: "列出机器", bundle: AppBuild.resources)
        case "list_workspaces": return String(localized: "列出工作区", bundle: AppBuild.resources)
        case "list_pending_permissions": return String(localized: "列出待批准的权限", bundle: AppBuild.resources)
        case "list_providers": return String(localized: "列出模型服务", bundle: AppBuild.resources)
        case "list_models": return named(String(localized: "列出模型", bundle: AppBuild.resources), field("provider"))
        case "list_profiles": return String(localized: "列出配置", bundle: AppBuild.resources)
        case "inspect_provider": return named(String(localized: "查看模型服务", bundle: AppBuild.resources), field("provider"))
        case "create_agent": return named(String(localized: "新开会话", bundle: AppBuild.resources), field("title"))
        case "create_workspace":
            return named(String(localized: "新建工作区", bundle: AppBuild.resources), field("title", "name") ?? field("path", "cwd").map { ($0 as NSString).lastPathComponent })
        case "rename_workspace": return named(String(localized: "工作区改名为", bundle: AppBuild.resources), field("title", "name"))
        case "archive_workspace": return String(localized: "归档工作区", bundle: AppBuild.resources)
        case "list_workspace_scripts": return String(localized: "列出工作区脚本", bundle: AppBuild.resources)
        case "start_workspace_script": return named(String(localized: "启动脚本", bundle: AppBuild.resources), field("scriptName"))
        case "stop_workspace_script": return named(String(localized: "停止脚本", bundle: AppBuild.resources), field("scriptName"))
        case "create_terminal": return named(String(localized: "新建终端", bundle: AppBuild.resources), field("name", "command"))
        case "list_terminals": return String(localized: "列出终端", bundle: AppBuild.resources)
        case "capture_terminal": return String(localized: "读取终端输出", bundle: AppBuild.resources)
        case "send_terminal_keys": return named(String(localized: "向终端发送按键", bundle: AppBuild.resources), field("keys"))
        case "kill_terminal": return String(localized: "关闭终端", bundle: AppBuild.resources)
        case "create_schedule": return named(String(localized: "新建定时任务", bundle: AppBuild.resources), field("name", "cron"))
        case "create_heartbeat": return named(String(localized: "新建心跳", bundle: AppBuild.resources), field("name", "cron"))
        case "update_schedule": return named(String(localized: "修改定时任务", bundle: AppBuild.resources), field("name"))
        case "list_schedules": return String(localized: "列出定时任务", bundle: AppBuild.resources)
        case "inspect_schedule": return String(localized: "查看定时任务", bundle: AppBuild.resources)
        case "schedule_logs": return String(localized: "查看定时任务日志", bundle: AppBuild.resources)
        case "run_schedule_once": return String(localized: "立即运行定时任务", bundle: AppBuild.resources)
        case "pause_schedule": return String(localized: "暂停定时任务", bundle: AppBuild.resources)
        case "resume_schedule": return String(localized: "恢复定时任务", bundle: AppBuild.resources)
        case "delete_schedule": return String(localized: "删除定时任务", bundle: AppBuild.resources)
        case "delete_heartbeat": return String(localized: "删除心跳", bundle: AppBuild.resources)
        default: return nil
        }
    }
}

/// `paseo-peer <机器> <子命令> …`（tell 和 run 见 OutgoingAgentMessage）：针对某个会话的给出 PaseoAgentAction，其余给一句话。
enum PeerCommand: Equatable {
    case agent(PaseoAgentAction)
    case plain(String)

    init?(_ command: String) {
        guard let args = PeerCommand.args(command), let first = args.first else { return nil }
        if args.count == 1 {
            switch first {
            case "ls": self = .plain(String(localized: "列出所有机器", bundle: AppBuild.resources)); return
            case "doctor": self = .plain(String(localized: "检查跨机器连接", bundle: AppBuild.resources)); return
            case "whoami": self = .plain(String(localized: "查看本会话的来源说明", bundle: AppBuild.resources)); return
            default: return nil
            }
        }
        if ["init", "invite", "join", "password", "link", "whoami"].contains(first) {
            switch first {
            case "whoami": self = .plain(String(localized: "查看本会话的来源说明", bundle: AppBuild.resources))
            case "link": self = .plain(String(localized: "登记连接主机", bundle: AppBuild.resources))
            default: return nil
            }
            return
        }
        let machine = first, sub = args[1], rest = Array(args.dropFirst(2))
        // 跳过带值的选项（--days 7、--tail 40…），剩下的是位置参数。
        let valueFlags: Set<String> = ["--days", "--tail", "--timeout", "--interval", "--start-grace", "--label", "--name", "--file"]
        var positional: [String] = []
        var skip = false
        for a in rest {
            if skip { skip = false; continue }
            if valueFlags.contains(a) { skip = true; continue }
            if !a.hasPrefix("-") { positional.append(a) }
        }
        let agent = { (leaf: String, id: String?) -> PeerCommand? in
            guard let id, !id.isEmpty else { return nil }
            return .agent(PaseoAgentAction(leaf: leaf, agentId: id, machine: machine))
        }
        // 「在本机上」/「在 studio 上」：中文和机器名之间留空格。
        let on = machine == "local" ? String(localized: "本机", bundle: AppBuild.resources) : " \(machine) "
        let result: PeerCommand?
        switch sub {
        case "who": result = .plain(positional.first.map { String(localized: "在\(on)上查看做「\($0)」的会话", bundle: AppBuild.resources) }
                                    ?? String(localized: "在\(on)上查看做本项目的会话", bundle: AppBuild.resources))
        case "find": result = .plain(String(localized: "在\(on)上找做「\(positional.joined(separator: " / "))」的会话", bundle: AppBuild.resources))
        case "mine": result = .plain(String(localized: "列出本会话在\(on)上开的配合会话", bundle: AppBuild.resources))
        case "ls": result = .plain(String(localized: "列出\(on)上的会话", bundle: AppBuild.resources))
        case "logs": result = agent("peer_logs", positional.first)
        case "wait": result = agent("peer_wait", positional.first)
        case "workspace":
            result = rest.first == "ls" ? .plain(String(localized: "列出\(on)上的工作区", bundle: AppBuild.resources))
                : rest.first == "rename" ? .plain(String(localized: "改\(on)上的工作区名", bundle: AppBuild.resources)) : nil
        case "agent":
            let id = rest.count > 1 ? rest[1] : nil
            switch rest.first {
            case "update": result = agent("update_agent", id)
            case "archive": result = agent("archive_agent", id)
            case "mode": result = agent("set_agent_mode", id)
            default: result = nil
            }
        case "permit":
            let id = rest.count > 1 ? rest[1] : nil
            switch rest.first {
            case "allow": result = agent("permit_allow", id)
            case "deny": result = agent("permit_deny", id)
            case "ls": result = id.flatMap { agent("permit_list", $0) } ?? .plain(String(localized: "查看\(on)上待批准的权限", bundle: AppBuild.resources))
            default: result = nil
            }
        case "provider": result = .plain(String(localized: "查看\(on)上的模型服务", bundle: AppBuild.resources))
        default: result = nil
        }
        guard let result else { return nil }
        self = result
    }

    /// 命令里第一处 paseo-peer 调用的参数（到 ; && | 等为止）。
    static func args(_ command: String) -> [String]? {
        guard command.contains("paseo-peer") else { return nil }
        let words = OutgoingAgentMessage.shellWords(command)
        guard let i = words.firstIndex(where: { $0.map { ($0 as NSString).lastPathComponent == "paseo-peer" } ?? false }) else { return nil }
        var args: [String] = []
        for w in words[(i + 1)...] {
            guard let w else { break }
            args.append(w)
        }
        return args.isEmpty ? nil : args
    }

    /// 时间线里一行的文字版（工具详情面板、进度提示用）：会话名用短 id。
    var summary: String {
        switch self {
        case .agent(let a): a.phrase(a.machine.map { "\($0) · \(a.agentId.prefix(7))" } ?? String(a.agentId.prefix(7)))
        case .plain(let s): s
        }
    }
}

extension TimelineItem {
    var paseoAgentAction: PaseoAgentAction? {
        guard case .toolCall(_, let name, _, let detail, _, nil) = self else { return nil }
        return PaseoAgentAction(name: name, detail: detail)
    }
}

extension EnvironmentValues {
    /// 这个会话里 paseo-peer tell 打出来的「机器名 → serverId」（DisplayItemCache.peerServers）。
    @Entry var peerServers: [String: String] = [:]
}

/// 工具步骤里的「查看「…」的状态」：会话名可点；名字没解析到时退回短 id。
struct PaseoAgentActionLabel: View {
    let action: PaseoAgentAction
    var font: Font = .ui(size: Theme.base)
    var color: Color = Theme.foreground.opacity(0.75)
    @Environment(\.messageSender) private var lookup
    @Environment(\.peerServers) private var peerServers

    var body: some View {
        MessageSenderButton(sender: sessionTarget(agentId: action.agentId, serverId: action.serverId, machine: action.machine,
                                                  title: nil, lookup: lookup, peerServers: peerServers),
                            textAlignment: .leading, phrase: action.phrase,
                            phraseFont: font, phraseColor: color, phraseLineLimit: 1)
    }
}

/// 本会话发给别的会话的消息：Paseo 工具 send_agent_prompt，或 shell 里的 `paseo-peer <机器> tell <id> …`。
struct OutgoingAgentMessage: Equatable {
    /// 新开会话（create_agent 带 initialPrompt）时为 true；会话 id 在输出里，还没返回时为空。
    var creates = false
    /// create_agent 的 title：会话还查不到时显示它。
    var title: String? = nil
    var agentId: String
    /// send_agent_prompt 的 serverId（同机时没有）。
    var serverId: String? = nil
    /// paseo-peer 的机器短名（studio、mini、local），显示时按主机名找对应的主机。
    var machine: String? = nil
    /// 发出的内容；`tell --file` 时为 nil，内容在 file 里。
    var prompt: String? = nil
    var file: String? = nil

    init(agentId: String, serverId: String? = nil, machine: String? = nil, prompt: String? = nil, file: String? = nil) {
        self.agentId = agentId; self.serverId = serverId; self.machine = machine; self.prompt = prompt; self.file = file
    }

    init?(name: String, detail: ToolCallDetail) {
        if case .shell(let command, _, let output, _) = detail {
            guard var message = Self.peerTell(command) ?? Self.peerRun(command, output: output) else { return nil }
            // paseo-peer tell 发送成功后打一行「已发送：studio（serverId srv_…）」，有它就不用按机器名猜主机。
            if let output, let m = Self.sentMarker.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
               let r = Range(m.range(at: 1), in: output) { message.serverId = String(output[r]) }
            self = message
            return
        }
        guard case .unknown(let json) = detail, let leaf = Self.paseoLeafName(name), let input = json["input"] else { return nil }
        switch leaf {
        case "send_agent_prompt":
            guard let id = input["agentId"]?.stringValue, !id.isEmpty, let prompt = input["prompt"]?.stringValue else { return nil }
            agentId = id
            self.prompt = Self.droppingSourceLine(prompt)
        case "create_agent":
            guard let prompt = input["initialPrompt"]?.stringValue,
                  !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            creates = true
            agentId = json["output"].flatMap(Self.createdAgentId) ?? ""
            title = input["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            self.prompt = Self.droppingSourceLine(prompt)
        default:
            return nil
        }
        serverId = input["serverId"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// create_agent 输出里的会话 id：可能直接在 output 里，也可能套在 structuredContent / output 里，或是文本里的 JSON。
    static func createdAgentId(_ output: JSONValue) -> String? {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? e.encode(output), let text = String(data: data, encoding: .utf8),
              let m = agentIdPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
    private static let agentIdPattern = try! NSRegularExpression(pattern: #"agentId\\*"\s*:\s*\\*"([A-Za-z0-9_-]+)"#)

    /// mcp__paseo__send_agent_prompt（Claude）或 paseo.send_agent_prompt（其他 provider）；official tool-name-normalization.ts。
    static func paseoLeafName(_ name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespaces).lowercased()
        if n.contains("__") {
            let parts = n.components(separatedBy: "__").filter { !$0.isEmpty }
            guard parts.count >= 3, parts[0] == "mcp", parts[1] == "paseo" || parts[1].hasPrefix("paseo_") else { return nil }
            return parts.dropFirst(2).joined(separator: "__")
        }
        if let dot = n.firstIndex(of: ".") {
            let ns = n[..<dot]
            guard ns == "paseo" || ns.hasPrefix("paseo_") else { return nil }
            return String(n[n.index(after: dot)...])
        }
        return nil
    }

    /// 跨机器 / 跨项目消息第一行是「来自本会话」的来源说明，在自己的时间线里是废话，去掉。
    static func droppingSourceLine(_ prompt: String) -> String {
        let prefixes = ["【跨机器消息】", "【跨项目消息】", "[Cross-machine message]", "[Cross-project message]"]
        let trimmed = prompt.drop { $0.isWhitespace }
        guard prefixes.contains(where: { trimmed.hasPrefix($0) }) else { return prompt }
        let firstLine = trimmed.prefix { !$0.isNewline }
        let after = trimmed.dropFirst(firstLine.count)
        // 来源说明以「（id 短id）」结尾，同一行后面可能还接着正文（「…（id f6ae738），Gavin 让我把这件事派给你。」），只去掉说明。
        var lineRest = ""
        if let id = firstLine.range(of: #"[（(]id [0-9A-Za-z_-]+[）)]"#, options: .regularExpression) {
            lineRest = String(firstLine[id.upperBound...]).trimmingCharacters(in: .whitespaces)
            while let c = lineRest.first, "，,。.：:".contains(c) { lineRest.removeFirst() }
        }
        let rest = (lineRest.trimmingCharacters(in: .whitespaces) + after).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? prompt : rest
    }

    static let sentMarker = try! NSRegularExpression(pattern: #"serverId ([A-Za-z0-9_-]+)[）)]"#)

    /// `…/paseo-peer <机器> tell <id> "消息"` 或 `… tell <id> --file <路径>`（前后可以接 ; && | 等）。
    static func peerTell(_ command: String) -> OutgoingAgentMessage? {
        guard command.contains("tell"), let args = PeerCommand.args(command), args.count >= 4, args[1] == "tell",
              !args[2].hasPrefix("-") else { return nil }
        let machine = args[0], id = args[2]
        if args[3] == "--file" {
            guard args.count >= 5 else { return nil }
            return OutgoingAgentMessage(agentId: id, machine: machine, file: args[4])
        }
        return OutgoingAgentMessage(agentId: id, machine: machine, prompt: heredocBody(args[3]) ?? args[3])
    }

    /// `paseo-peer <机器> run [--no-wait] [--title 名] [--workspace id] … "要做的事"`：在那台机器上新开会话并发送。
    static func peerRun(_ command: String, output: String?) -> OutgoingAgentMessage? {
        guard command.contains("run"), let args = PeerCommand.args(command), args.count >= 3, args[1] == "run" else { return nil }
        let valueFlags: Set<String> = ["--workspace", "--title", "--name", "--mode", "--label", "--cwd", "--provider",
                                       "--model", "--thinking", "--prompt-file", "--host"]
        var title: String?, prompt: String?, i = 2
        while i < args.count {
            let a = args[i]
            if valueFlags.contains(a) {
                if a == "--title" || a == "--name", i + 1 < args.count { title = args[i + 1] }
                i += 2; continue
            }
            if !a.hasPrefix("-") && !a.hasPrefix("$(") { prompt = a }
            i += 1
        }
        guard let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var message = OutgoingAgentMessage(agentId: output.flatMap(firstUUID) ?? "", machine: args[0],
                                           prompt: droppingSourceLine(heredocBody(prompt) ?? prompt))
        message.creates = true
        message.title = title
        return message
    }

    static func firstUUID(_ text: String) -> String? {
        text.range(of: #"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#, options: .regularExpression).map { String(text[$0]) }
    }

    /// `"$(cat <<'EOF' … EOF)"` 写法的消息取出正文。
    static func heredocBody(_ word: String) -> String? {
        guard word.hasPrefix("$(cat <<"),
              let m = heredoc.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)),
              let body = Range(m.range(at: 2), in: word) else { return nil }
        return String(word[body])
    }
    private static let heredoc = try! NSRegularExpression(
        pattern: #"^\$\(cat <<-?\s*['"]?(\w+)['"]?\n(.*?)\n\s*\1\s*\)$"#, options: [.dotMatchesLineSeparators])

    /// 简单的 shell 分词：单双引号、反斜杠转义；; & | 换行 和重定向是分隔（nil）。不展开变量和 $(…)（整段保留成一个词）。
    static func shellWords(_ s: String) -> [String?] {
        var out: [String?] = []
        var word = "", inWord = false
        var quote: Character? = nil
        var escaped = false
        func flush() { if inWord { out.append(word) }; word = ""; inWord = false }
        var depth = 0  // 没加引号的 $( … ) 整段算一个词（如 $(paseo-peer whoami --labels)）
        var previous: Character? = nil
        for c in s {
            defer { previous = c }
            if depth > 0 {
                word.append(c)
                if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
                continue
            }
            if escaped {
                if quote == "\"" && !"\"\\$`\n".contains(c) { word.append("\\") }
                if c != "\n" { word.append(c) }  // 反斜杠加换行是续行
                escaped = false; inWord = true; continue
            }
            if let q = quote {
                if c == q { quote = nil }
                else if c == "\\" && q == "\"" { escaped = true }
                else { word.append(c) }
                continue
            }
            if c == "(" && previous == "$" && quote == nil && !escaped {
                word.append(c); depth = 1; continue
            }
            switch c {
            case "'", "\"": quote = c; inWord = true
            case "\\": escaped = true
            case " ", "\t": flush()
            case ";", "&", "|", "\n", "<", ">", "(", ")": flush(); out.append(nil)
            default: word.append(c); inWord = true
            }
        }
        flush()
        return out
    }
}

extension TimelineItem {
    var outgoingMessage: OutgoingAgentMessage? {
        guard case .toolCall(_, let name, _, let detail, _, nil) = self else { return nil }
        return OutgoingAgentMessage(name: name, detail: detail)
    }
}

/// 「已发给「…」」卡片：目标名可点，直接跳到那个会话（带返回）；正文是发过去的内容。
struct OutgoingMessageCard: View {
    let message: OutgoingAgentMessage
    let status: String
    let error: JSONValue?
    /// paseo-peer 命令退出码非 0 时的输出末尾。
    var shellFailure: String? = nil
    var timestamp: Date? = nil
    @State private var showingAll = false
    @State private var fileText: String?
    @State private var fileMissing = false
    @Environment(\.findQuery) private var findQuery
    @Environment(\.messageSender) private var lookup
    @Environment(\.hostFileReader) private var fileReader

    private var failed: Bool { status == "failed" || (error != nil && error != .null) || shellFailure != nil }
    private var text: String? { message.prompt ?? fileText }
    private var clips: Bool {
        guard let text, !showingAll, findQuery.isEmpty else { return false }
        return text.count > 600 || text.split(whereSeparator: \.isNewline).count > 12
    }

    @Environment(\.peerServers) private var peerServers
    private var target: JSONValue {
        sessionTarget(agentId: message.agentId, serverId: message.serverId, machine: message.machine, title: message.title,
                      lookup: lookup, peerServers: peerServers)
    }

    private func phrase(_ name: String) -> String {
        if message.creates {
            if failed { return String(localized: "新开会话「\(name)」失败", bundle: AppBuild.resources) }
            if status == "running" { return String(localized: "正在新开会话「\(name)」", bundle: AppBuild.resources) }
            return String(localized: "新开会话「\(name)」并发送", bundle: AppBuild.resources)
        }
        if failed { return String(localized: "发给「\(name)」失败", bundle: AppBuild.resources) }
        if status == "running" { return String(localized: "正在发给「\(name)」", bundle: AppBuild.resources) }
        return String(localized: "已发给「\(name)」", bundle: AppBuild.resources)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: failed ? "xmark.circle.fill" : message.creates ? "plus.bubble.fill" : "paperplane.fill").font(.ui(size: 13))
                    .foregroundStyle(failed ? Theme.dotDanger : Theme.accentBright)
                MessageSenderButton(sender: target, textAlignment: .leading, phrase: phrase)
                if let timestamp {
                    Text(formatTimestamp(timestamp)).font(.ui(size: 12)).foregroundStyle(Theme.extraMuted)
                        .lineLimit(1).fixedSize()
                }
                Spacer(minLength: 8)
                if let text {
                    Menu {
                        Button("复制内容", systemImage: "doc.on.doc") { Pasteboard.copy(text) }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 28, height: 20).contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .foregroundStyle(Theme.muted)
                    .accessibilityLabel("消息操作")
                }
            }
            if let text {
                let clipped = clips
                MarkdownView(text: text, renderMedia: false, continuousSelection: true)
                    .frame(maxHeight: clipped ? 200 : nil, alignment: .top)
                    .clipped()
                    .mask {
                        if clipped {
                            LinearGradient(stops: [.init(color: .black, location: 0.7), .init(color: .clear, location: 1)],
                                           startPoint: .top, endPoint: .bottom)
                        } else { Rectangle() }
                    }
                if clipped || showingAll {
                    Button(showingAll ? "收起" : "显示全部") { withAnimation(.snappy(duration: 0.2)) { showingAll.toggle() } }
                        .buttonStyle(.plain).font(.ui(size: 12)).foregroundStyle(Theme.accentBright)
                }
            } else if let file = message.file {
                Text(fileMissing ? String(localized: "内容在文件 \(file)，已读不到", bundle: AppBuild.resources) : String(localized: "内容在文件 \(file)", bundle: AppBuild.resources))
                    .font(.ui(size: 12)).foregroundStyle(Theme.muted).textSelection(.enabled)
            }
            if failed, let reason = shellFailure ?? error.flatMap({ $0 == .null ? nil : $0["message"]?.stringValue ?? $0.stringValue ?? $0.description }) {
                Text(reason)
                    .font(.ui(size: Theme.code)).foregroundStyle(Theme.muted)
                    .lineLimit(6).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Theme.surface2.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.border, lineWidth: 1))
        .task(id: message.file) {
            // tell --file：正文在发送方机器上的文件里（发完通常还在），按需读出来。
            guard message.prompt == nil, let file = message.file, let fileReader else { return }
            if let data = await fileReader.read(file), let s = String(data: data, encoding: .utf8) { fileText = s }
            else { fileMissing = true }
        }
    }
}

extension TimelineItem {
    /// User messages and messages from other sessions open a turn (official presentation.ts).
    var startsTurn: Bool {
        switch self {
        case .userMessage: true
        case .toolCall(_, _, _, _, _, let m): m?["event"]?.stringValue == "message"
        default: false
        }
    }
}

extension ToolCallDetail {
    var isPlan: Bool { if case .plan = self { true } else { false } }
}

extension TimelineItem {
    /// One-line label (official: packages/protocol/src/tool-call-display.ts).
    var toolSummary: String {
        switch self {
        case .reasoning: return String(localized: "思考", bundle: AppBuild.resources)
        case .toolCall(_, let name, _, let d, _, _):
            switch d {
            case .shell(let c, _, _, _): return PeerCommand(c)?.summary ?? c
            case .read(let p, _): return String(localized: "读取 \((p as NSString).lastPathComponent)", bundle: AppBuild.resources)
            case .edit(let p, _, _, _): return String(localized: "编辑 \((p as NSString).lastPathComponent)", bundle: AppBuild.resources)
            case .write(let p, _): return String(localized: "写入 \((p as NSString).lastPathComponent)", bundle: AppBuild.resources)
            case .search(let q, _, _): return String(localized: "搜索 \(q)", bundle: AppBuild.resources)
            case .fetch(let u, _): return String(localized: "抓取 \(u)", bundle: AppBuild.resources)
            case .subAgent(let desc, _): return String(localized: "子任务 \(desc ?? "")", bundle: AppBuild.resources)
            case .plainText(let label, _, _): return label ?? name
            case .plan: return String(localized: "计划", bundle: AppBuild.resources)
            case .unknown(let json):
                if let action = PaseoAgentAction(name: name, detail: d) { return action.phrase(String(action.agentId.prefix(7))) }
                return OutgoingAgentMessage.paseoLeafName(name).flatMap { PaseoAgentAction.label($0, input: json["input"]) } ?? name
            }
        default: return ""
        }
    }
}
