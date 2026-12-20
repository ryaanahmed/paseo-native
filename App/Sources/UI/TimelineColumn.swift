import PaseoKit
import SwiftUI

/// Positions in the mounted slice, excluding the controls above and below it.
struct TimelineExtent {
    struct Row: Identifiable, Equatable {
        let id: String
        let index: Int
        let top: CGFloat
        let height: CGFloat
        var bottom: CGFloat { top + height }
    }

    static let spacing: CGFloat = 14
    let rows: [Row]
    let height: CGFloat
    private let indices: [String: Int]

    func row(_ id: String) -> Row? { indices[id].map { rows[$0] } }

    init<Item: Identifiable>(_ items: [Item], height: (Item) -> CGFloat) where Item.ID == String {
        var indices: [String: Int] = [:]
        var rows: [Row] = []
        rows.reserveCapacity(items.count)
        indices.reserveCapacity(items.count)
        var end: CGFloat = 0
        for item in items {
            let row = Row(id: item.id, index: rows.count, top: rows.isEmpty ? 0 : end + Self.spacing, height: height(item))
            indices[row.id] = row.index
            rows.append(row)
            end = row.bottom
        }
        self.indices = indices
        self.rows = rows
        self.height = end
    }

    /// Find the first intersecting row, then visit just the rows that fit.
    func visible(in range: Range<CGFloat>) -> ArraySlice<Row> {
        var first = 0
        var end = rows.count
        while first < end {
            let middle = (first + end) / 2
            if rows[middle].bottom <= range.lowerBound { first = middle + 1 }
            else { end = middle }
        }
        end = first
        while end < rows.count, rows[end].top < range.upperBound { end += 1 }
        return rows[first..<end]
    }
}

/// Only the overlay depends on the scroll offset. Placing or removing a row cannot resize the document.
struct TimelineColumn<Content: View>: View {
    let extent: TimelineExtent
    let viewportHeight: CGFloat
    let viewport: TimelineViewport
    @ViewBuilder let row: (TimelineExtent.Row) -> Content

    var body: some View {
        // The first screen uses the same hierarchy as a long session. A streaming reply
        // that outgrows the viewport must keep its text view and its already laid out lines.
        Color.clear.frame(height: extent.height).overlay {
            GeometryReader { proxy in
                let top = -proxy.frame(in: .scrollView(axis: .vertical)).minY
                let visible = extent.visible(in: (top - 160)..<(top + viewportHeight * 1.5 + 160))
                TimelinePlacement(rows: visible, offset: top, end: extent.height, viewport: viewportHeight) {
                    ForEach(visible) { item in row(item) }
                }
            }
        }
        // These reports belong to the scroller's event tasks. No view observes the viewport.
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(LightboxGallery.coordinateSpace)).minY } action: {
            viewport.columnTop = $0
        }
        .onChange(of: extent.rows, initial: true) { _, _ in viewport.extent = extent }
    }
}

/// The scroll range belongs to the slice. Controls with no prepared size still need their natural
/// height. Place neighbours against one another, keeping the same fraction of the top row in view.
private struct TimelinePlacement: Layout {
    let rows: ArraySlice<TimelineExtent.Row>
    let offset: CGFloat
    let end: CGFloat
    let viewport: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: end)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard rows.count == subviews.count, let first = rows.first else { return }
        let width = ProposedViewSize(width: bounds.width, height: nil)
        let heights = subviews.map { $0.sizeThatFits(width).height }
        let gap = TimelineExtent.spacing

        // Pass through the reserved span at the rate needed to show the whole control.
        var y = first.top
        for (row, height) in zip(rows, heights) {
            if row.top >= offset { break }
            let fraction = min(1, (offset - row.top) / max(1, row.height))
            y += (row.height - height) * fraction
        }

        // At the end the last row meets the bottom margin, even for an unmeasured footer.
        if rows.last?.bottom == end {
            let bottom = end - heights.reduce(0, +) - CGFloat(heights.count - 1) * gap
            let remaining = end - offset - viewport
            let weight = max(0, min(1, 1 - remaining / max(1, viewport * 0.5)))
            y += (bottom - y) * weight
        }

        for (view, height) in zip(subviews, heights) {
            view.place(at: CGPoint(x: bounds.minX, y: bounds.minY + y), anchor: .topLeading, proposal: width)
            y += height + gap
        }
    }
}

/// Reserve one height per mounted ID, revision and reading width. A prepared text size is used
/// on entry to the window. Preparing later or drawing a row never changes that reservation.
@MainActor final class TimelineHeights {
    private struct Key: Equatable {
        let revision: Int
        let footer: Bool
        let expanded: Bool
        let width: CGFloat
        let font: CGFloat
    }

    private struct Entry {
        let key: Key
        let height: CGFloat
    }

    private var entries: [String: Entry] = [:]

    /// The container can change height repeatedly as the composer grows. Only the reading width
    /// affects row sizes. The generation belongs to the display cache that owns this store.
    private struct Inputs: Equatable {
        let generation: Int
        let range: Range<Int>
        let expanded: [String: Bool]
        let full: Bool
        let reasoning: Bool
        let width: CGFloat
        let font: CGFloat
    }

    private var last: (inputs: Inputs, extent: TimelineExtent)?

    func mounted(_ window: ToolPreviewWindow, generation: Int, range: Range<Int>,
                 width: CGFloat, renders: TimelineRenderCache) -> TimelineExtent {
        let inputs = Inputs(generation: generation, range: range, expanded: window.expanded, full: window.fullDetail,
                            reasoning: window.autoExpandReasoning, width: min(width - 32, Theme.chatMaxWidth),
                            font: Theme.content)
        if let last, last.inputs == inputs { return last.extent }
        let result = extent(window, width: width, renders: renders)
        last = (inputs, result)
        return result
    }

    func extent(_ window: ToolPreviewWindow, width: CGFloat, renders: TimelineRenderCache) -> TimelineExtent {
        let font = Theme.content
        let textWidth = max(1, min(width - 32, Theme.chatMaxWidth) - 8)
        let previous = entries
        var next: [String: Entry] = [:]
        next.reserveCapacity(window.items.count)
        let extent = TimelineExtent(window.items) { item in
            func reserve(_ revision: Int, footer: Bool = false, open: Bool = false,
                         _ measure: () -> CGFloat) -> CGFloat {
                let key = Key(revision: revision, footer: footer, expanded: open, width: textWidth, font: font)
                if let entry = previous[item.id], entry.key == key {
                    next[item.id] = entry
                    return entry.height
                }
                let height = measure() + 8
                next[item.id] = Entry(key: key, height: height)
                return height
            }

            // A tool group's first or middle call can finish while the last stays unchanged.
            // Only an open group draws its previews and needs their individual heights.
            func tools(_ rows: [TimelineRow]) -> CGFloat {
                let open = window.isExpanded(rows)
                let revision = open ? rows.lazy.map(\.revision).max() ?? 0 : 0
                return reserve(revision, open: open) {
                    guard open else { return 36 }
                    var total = font + 8
                    for row in rows {
                        switch row.item {
                        case .reasoning(let text):
                            total += Self.prose(text, width: textWidth - 70, font: font)
                        case .toolCall(_, _, _, .shell(_, _, let output, _), _, _):
                            // ToolDetailView caps a preview at 400 points.
                            let lines = ToolPreviewWindow.lines(in: output ?? "", upTo: 32)
                            total += min(400, 42 + CGFloat(lines + 1) * (font - 1))
                        default: total += 160
                        }
                    }
                    return max(36, total + CGFloat(max(0, rows.count - 1)) * 10)
                }
            }

            switch item {
            case .row(let row, let footer, _):
                if ToolPreviewWindow.drawsAsToolGroup(row) { return tools([row]) }
                switch row.item {
                case .assistantMessage(let text, _):
                    return reserve(row.revision, footer: footer) {
                        if let prepared = renders.replyHeight(row, width: textWidth) {
                            return prepared + (footer ? 32 : 0)
                        }
                        return Self.prose(text, width: textWidth, font: font) + (footer ? 32 : 0)
                    }
                case .userMessage(let text, _):
                    return reserve(row.revision) {
                        70 + min(14 * (font + 8), Self.prose(text, width: textWidth - 96, font: font))
                    }
                default:
                    return reserve(row.revision) { 64 }
                }
            case .group(_, let rows):
                return tools(rows)
            case .turnSummary(let id, _, let hidden):
                let open = window.expanded[id] == true
                return reserve(hidden.count, open: open) { font + 2 + (open ? CGFloat(hidden.count) * 80 : 0) }
            }
        }
        entries = next
        return extent
    }

    nonisolated private static func prose(_ text: String, width: CGFloat, font: CGFloat) -> CGFloat {
        let columns = max(1, Int(width / (font * 0.56)))
        // Bound the work on a streamed revision. Sample line breaks only in the last 4 KiB.
        let bytes = text.utf8
        let sample = bytes.suffix(4096)
        var lines = (bytes.count - sample.count) / columns + 1
        var used = 0
        for byte in sample {
            if byte == 10 {
                lines += 1
                used = 0
            } else {
                if used == columns {
                    lines += 1
                    used = 0
                }
                used += 1
            }
        }
        return CGFloat(lines) * (font + 8) - 5
    }
}
