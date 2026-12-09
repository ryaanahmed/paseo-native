import PaseoKit

/// The tool previews the timeline's mounted items would draw expanded. For the stall record, the
/// session view hands one over each time it notes the timeline (a copy of the items it already holds,
/// the expansion choices and two settings), and the recorder counts it only when it writes a line, on
/// its own thread. No text is kept in the record, only counts. The session view also reads the rows it
/// draws from one, to prepare their Markdown ahead.
struct ToolPreviewWindow: Sendable {
    let items: [DisplayItem]
    /// The reader's expand and collapse choices, by tool group key ("tools-" and the first row's id)
    /// and by folded turn id.
    let expanded: [String: Bool]
    /// The timeline shows tools in full detail, which expands every tool group by default.
    let fullDetail: Bool
    /// A group of only thoughts expands by default.
    let autoExpandReasoning: Bool

    struct Counts: Equatable, Sendable {
        /// Rows in the longest tool group that draws its previews.
        var longestExpandedGroup = 0
        /// Diff lines the expanded edit previews draw, each capped as the preview caps it.
        var diffLines = 0
        /// Fields the expanded unknown-tool input previews draw.
        var inputFields = 0
    }

    /// Walks the items as the timeline draws them: a tool group's previews count when it is expanded,
    /// and a folded turn's hidden items when the reader opened it.
    func counts() -> Counts {
        var counts = Counts()

        func visit(_ item: DisplayItem) {
            switch item {
            case .group(_, let rows):
                group(rows)
            case .row(let row, _, _):
                if Self.drawsAsToolGroup(row) { group([row]) }
            case .turnSummary(let id, _, let hidden):
                if expanded[id] == true { hidden.forEach(visit) }
            }
        }

        func group(_ rows: [TimelineRow]) {
            guard isExpanded(rows) else { return }
            counts.longestExpandedGroup = max(counts.longestExpandedGroup, rows.count)
            for row in rows {
                guard case .toolCall(_, _, _, let detail, _, _) = row.item else { continue }
                switch detail {
                case .edit(_, let old, let new, let unified):
                    let lines = unified.map { Self.lines(in: $0, upTo: ToolPreview.diffLineLimit) }
                        ?? Self.lines(in: old ?? "", upTo: ToolPreview.diffLineLimit)
                        + Self.lines(in: new ?? "", upTo: ToolPreview.diffLineLimit)
                    counts.diffLines += min(lines, ToolPreview.diffLineLimit)
                case .unknown(let json):
                    counts.inputFields += json["input"]?.objectValue?.count ?? 0
                default:
                    break
                }
            }
        }

        items.forEach(visit)
        return counts
    }

    /// The rows the items draw, in order: each row of its own, and each row of a tool group the
    /// timeline draws expanded, including those in a folded turn the reader opened. A collapsed group's
    /// rows draw no previews, so they are left out. What the render cache prepares ahead.
    func rowsDrawn() -> [TimelineRow] {
        var rows: [TimelineRow] = []

        func visit(_ item: DisplayItem) {
            switch item {
            case .group(_, let group):
                if isExpanded(group) { rows += group }
            case .row(let row, _, _):
                if !Self.drawsAsToolGroup(row) || isExpanded([row]) { rows.append(row) }
            case .turnSummary(let id, _, let hidden):
                if expanded[id] == true { hidden.forEach(visit) }
            }
        }

        items.forEach(visit)
        return rows
    }

    /// Whether the timeline draws this tool group's previews: the reader's choice, or by default in full
    /// detail, or for a group of only thoughts while thoughts expand by themselves.
    private func isExpanded(_ rows: [TimelineRow]) -> Bool {
        guard let first = rows.first else { return false }
        let onlyThoughts = rows.allSatisfy { if case .reasoning = $0.item { true } else { false } }
        return expanded["tools-" + first.id] ?? (fullDetail || (autoExpandReasoning && onlyThoughts))
    }

    /// A row the timeline draws as a tool group of one: a thought, or a tool call that is not a message
    /// card, a plan or a message to another session.
    static func drawsAsToolGroup(_ row: TimelineRow) -> Bool {
        switch row.item {
        case .reasoning: true
        case .toolCall(_, _, _, let detail, _, let agentMessage):
            agentMessage == nil && !detail.isPlan && row.item.outgoingMessage == nil
        default: false
        }
    }

    /// The lines in `text`, counting no further than `limit`.
    static func lines(in text: String, upTo limit: Int) -> Int {
        var lines = 1
        for byte in text.utf8 where byte == 0x0A {
            lines += 1
            if lines >= limit { break }
        }
        return lines
    }
}
