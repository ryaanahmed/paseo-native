#if os(macOS)
import AppKit
import CoreText
import PaseoKit
import SwiftUI

extension TableCellText {
    /// A cell's attributed text and typesetter are immutable after preparation.
    final class Shaped: @unchecked Sendable {
        let text: NSAttributedString
        let typesetter: CTTypesetter
        let idealWidth: CGFloat
        let hasLink: Bool
        let hasMarks: Bool

        fileprivate init(_ key: Key) {
            #if DEBUG
            let start = TimelineScrollMetrics.mainThreadStart()
            defer { TimelineScrollMetrics.mainThreadRecord("tableCellShape", since: start) }
            #endif
            var parsed = InlineMarkdown.parse(TableCellText.markdown(key.text))
            FileLink.annotate(&parsed)
            let text = NSMutableAttributedString()
            var hasLink = false
            var hasMarks = false
            for run in parsed.runs {
                let intent = run.inlinePresentationIntent ?? []
                let weight: NSFont.Weight = intent.contains(.stronglyEmphasized) ? .bold : key.header ? .semibold : .regular
                var font = AppFont.platform(size: key.fontSize, weight: weight)
                if intent.contains(.emphasized),
                   let italic = CTFontCreateCopyWithSymbolicTraits(font as CTFont, 0, nil, .traitItalic, .traitItalic) {
                    font = italic as NSFont
                }
                var attributes: [NSAttributedString.Key: Any] = [
                    .font: font,
                    NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                ]
                if let link = run.link {
                    attributes[.link] = link
                    hasLink = true
                    hasMarks = true
                }
                if intent.contains(.strikethrough) {
                    attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                    hasMarks = true
                }
                text.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
            }
            self.text = NSAttributedString(attributedString: text)
            let typesetter = CTTypesetterCreateWithAttributedString(self.text as CFAttributedString)
            self.typesetter = typesetter
            self.idealWidth = ceil(TableLine.make(typesetter, text: text, width: nil).map(\.width).max() ?? 0)
                + padding.width
            self.hasLink = hasLink
            self.hasMarks = hasMarks
        }
    }
}

struct TableLine: @unchecked Sendable {
    let line: CTLine
    let range: NSRange
    let width: CGFloat

    /// A nil width takes only the explicit line breaks.
    fileprivate static func make(_ typesetter: CTTypesetter, text: NSAttributedString, width: CGFloat?) -> [Self] {
        var lines: [Self] = []
        let string = width == nil ? text.string as NSString : nil
        var start = 0
        while start < text.length {
            let end: Int
            if let width {
                end = start + max(1, CTTypesetterSuggestLineBreak(typesetter, start, Double(max(1, width))))
            } else {
                var lineEnd = text.length
                string?.getLineStart(nil, end: &lineEnd, contentsEnd: nil, for: NSRange(location: start, length: 0))
                end = lineEnd
            }
            let range = NSRange(location: start, length: end - start)
            let line = CTTypesetterCreateLine(typesetter, CFRangeMake(range.location, range.length))
            let width = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
            lines.append(Self(line: line, range: range, width: width))
            start = end
        }
        return lines
    }
}

struct TableTextPosition: Equatable {
    let cell: TableCellPosition
    let index: Int
}

/// The same immutable geometry answers size, drawing and hit testing. The builder finishes before a
/// geometry crosses threads. A view uses its Core Text objects on the main thread from then on.
struct TableGeometry: @unchecked Sendable {
    let width: CGFloat
    let fontSize: CGFloat
    let columns: Int
    let columnEdges: [CGFloat]
    let rowEdges: [CGFloat]
    let cells: [TableCellText.Shaped]
    let lines: [[TableLine]]
    let lineHeight: CGFloat
    let ascent: CGFloat
    let hasLinks: Bool

    var size: CGSize { CGSize(width: width, height: rowEdges.last ?? 0) }

    private struct LineKey: Hashable {
        let cell: ObjectIdentifier
        let width: CGFloat
    }

    static func build(rows: [[String]], width: CGFloat?, fontSize: CGFloat,
                      shaped: inout [TableCellText.Key: TableCellText.Shaped], reusing previous: Self? = nil) -> Self {
        #if DEBUG
        let start = TimelineScrollMetrics.mainThreadStart()
        defer { TimelineScrollMetrics.mainThreadRecord("tableGeometry", since: start) }
        #endif
        let columns = rows.map(\.count).max() ?? 0
        let font = AppFont.platform(size: fontSize)
        // String drawing's line height without font leading: every line as tall as the table font's, also where
        // Chinese or emoji fall back to a taller font.
        let lineHeight = NSAttributedString(string: "Xg", attributes: [.font: font])
            .boundingRect(with: CGSize(width: 10_000_000, height: 10_000_000), options: [.usesLineFragmentOrigin], context: nil)
            .height
        var cells: [TableCellText.Shaped] = []
        cells.reserveCapacity(rows.count * columns)
        var ideals = [CGFloat](repeating: 0, count: columns)
        var hasLinks = false

        // The widest cell in each column determines its share of the available width.
        for (rowIndex, row) in rows.enumerated() {
            for column in 0..<columns {
                let key = TableCellText.Key(text: column < row.count ? row[column] : "", header: rowIndex == 0, fontSize: fontSize)
                let cell: TableCellText.Shaped
                if let held = shaped[key] {
                    cell = held
                } else {
                    cell = TableCellText.Shaped(key)
                    shaped[key] = cell
                }
                cells.append(cell)
                ideals[column] = max(ideals[column], cell.idealWidth)
                hasLinks = hasLinks || cell.hasLink
            }
        }
        let widths = TableColumns.widths(ideal: ideals, available: width, minColumn: TableColumns.minColumn)
        var columnEdges: [CGFloat] = [0]
        var edge: CGFloat = 0
        for columnWidth in widths {
            edge += columnWidth
            columnEdges.append(edge.rounded())
        }
        let textWidths = (0..<columns).map {
            columnEdges[$0 + 1] - columnEdges[$0] - TableCellText.padding.width
        }

        // Keep line arrays for repeated cells and for cells whose column kept its width.
        var broken: [LineKey: [TableLine]] = [:]
        if let previous, previous.fontSize == fontSize, previous.columns > 0 {
            for (index, cell) in previous.cells.enumerated() {
                let column = index % previous.columns
                let room = previous.columnEdges[column + 1] - previous.columnEdges[column] - TableCellText.padding.width
                let key = LineKey(cell: ObjectIdentifier(cell), width: room)
                broken[key] = previous.lines[index]
            }
        }

        var lines: [[TableLine]] = []
        lines.reserveCapacity(cells.count)
        var rowEdges: [CGFloat] = [0]
        if columns > 0 {
            for row in rows.indices {
                var tallest = 1
                for column in 0..<columns {
                    let cell = cells[row * columns + column]
                    let room = textWidths[column]
                    let key = LineKey(cell: ObjectIdentifier(cell), width: room)
                    let cellLines: [TableLine]
                    if let held = broken[key] {
                        cellLines = held
                    } else {
                        #if DEBUG
                        let start = TimelineScrollMetrics.mainThreadStart()
                        defer {
                            if width != nil { TimelineScrollMetrics.mainThreadRecord("tableCellBreak", since: start) }
                        }
                        #endif
                        cellLines = TableLine.make(cell.typesetter, text: cell.text, width: width == nil ? nil : room)
                        broken[key] = cellLines
                    }
                    lines.append(cellLines)
                    tallest = max(tallest, cellLines.count)
                }
                rowEdges.append(rowEdges[row] + ceil(CGFloat(tallest) * lineHeight) + TableCellText.padding.height)
            }
        }
        return Self(width: width?.rounded() ?? columnEdges.last ?? 0, fontSize: fontSize, columns: columns, columnEdges: columnEdges,
                    rowEdges: rowEdges, cells: cells, lines: lines, lineHeight: lineHeight,
                    ascent: CTFontGetAscent(font as CTFont), hasLinks: hasLinks)
    }

    func cell(at point: CGPoint) -> TableCellPosition? {
        guard point.x < width, let row = Self.index(at: point.y, in: rowEdges),
              let column = Self.index(at: point.x, in: columnEdges) else { return nil }
        return TableCellPosition(row: row, column: column)
    }

    func rect(of cell: TableCellPosition) -> CGRect {
        CGRect(x: columnEdges[cell.column], y: rowEdges[cell.row],
               width: columnEdges[cell.column + 1] - columnEdges[cell.column],
               height: rowEdges[cell.row + 1] - rowEdges[cell.row])
    }

    func rows(in rect: CGRect) -> Range<Int> {
        let visible = CGRect(origin: .zero, size: size).intersection(rect)
        guard !visible.isNull, !visible.isEmpty,
              let first = Self.index(at: visible.minY, in: rowEdges),
              let last = Self.index(at: visible.maxY.nextDown, in: rowEdges) else { return 0..<0 }
        return first..<(last + 1)
    }

    private static func index(at offset: CGFloat, in edges: [CGFloat]) -> Int? {
        guard edges.count > 1, offset >= edges[0], offset < edges[edges.count - 1] else { return nil }
        var low = 0
        var high = edges.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if offset < edges[middle] { high = middle } else { low = middle }
        }
        return low
    }

    func position(at point: CGPoint, aligns: [TextAlignment] = [], in cell: TableCellPosition? = nil) -> TableTextPosition? {
        guard let cell = cell ?? self.cell(at: point) else { return nil }
        let placed = lines[cell.row * columns + cell.column]
        guard !placed.isEmpty else { return TableTextPosition(cell: cell, index: 0) }
        let top = textTop(cell, lineCount: placed.count)
        let number = Int(min(CGFloat(placed.count - 1), max(0, (point.y - top) / lineHeight)))
        let line = placed[number]
        let x = point.x - lineX(line, cell: cell, aligns: aligns)
        let index = CTLineGetStringIndexForPosition(line.line, CGPoint(x: x, y: 0))
        return TableTextPosition(cell: cell, index: index == kCFNotFound ? NSMaxRange(line.range) : index)
    }

    func link(at point: CGPoint, aligns: [TextAlignment] = []) -> URL? {
        guard hasLinks, let cell = cell(at: point) else { return nil }
        let index = cell.row * columns + cell.column
        guard cells[index].hasLink else { return nil }
        let placed = lines[index]
        let offsetY = point.y - textTop(cell, lineCount: placed.count)
        guard offsetY >= 0, offsetY < CGFloat(placed.count) * lineHeight else { return nil }
        let line = placed[Int(offsetY / lineHeight)]
        let x = point.x - lineX(line, cell: cell, aligns: aligns)
        guard x >= 0, x < line.width else { return nil }
        for run in CTLineGetGlyphRuns(line.line) as! [CTRun] {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let link = attributes[NSAttributedString.Key.link.rawValue] as? URL,
                  let span = Self.span(of: run), x >= span.lowerBound, x < span.upperBound else { continue }
            return link
        }
        return nil
    }

    /// Where `query` occurs in a cell's displayed text, found as `highlight` finds it in reply text: trimmed and
    /// case-insensitive. One rectangle per match on each line it covers, in the table's coordinates.
    func matches(of query: String, in cell: TableCellPosition, aligns: [TextAlignment] = []) -> [CGRect] {
        let query = query.trimmingCharacters(in: .whitespaces)
        let index = cell.row * columns + cell.column
        guard !query.isEmpty, cells.indices.contains(index) else { return [] }
        let string = cells[index].text.string as NSString
        let placed = lines[index]
        let top = textTop(cell, lineCount: placed.count)
        var rects: [CGRect] = []
        var start = 0
        while start < string.length {
            let found = string.range(of: query, options: .caseInsensitive,
                                     range: NSRange(location: start, length: string.length - start))
            guard found.location != NSNotFound, found.length > 0 else { break }
            for (number, line) in placed.enumerated() {
                let range = NSIntersectionRange(found, line.range)
                guard range.length > 0 else { continue }
                rects.append(span(of: range, in: line, x: lineX(line, cell: cell, aligns: aligns),
                                  y: top + CGFloat(number) * lineHeight))
            }
            start = NSMaxRange(found)
        }
        return rects
    }

    /// The rectangle a range of a line's characters covers, one line tall.
    private func span(of range: NSRange, in line: TableLine, x: CGFloat, y: CGFloat) -> CGRect {
        let start = CTLineGetOffsetForStringIndex(line.line, range.location, nil)
        let end = CTLineGetOffsetForStringIndex(line.line, NSMaxRange(range), nil)
        return CGRect(x: x + min(start, end), y: y, width: abs(end - start), height: lineHeight)
    }

    private func textTop(_ cell: TableCellPosition, lineCount: Int) -> CGFloat {
        let frame = rect(of: cell)
        return frame.midY - ceil(CGFloat(max(1, lineCount)) * lineHeight) / 2
    }

    private func lineX(_ line: TableLine, cell: TableCellPosition, aligns: [TextAlignment]) -> CGFloat {
        let frame = rect(of: cell).insetBy(dx: TableCellText.padding.width / 2, dy: 0)
        switch cell.column < aligns.count ? aligns[cell.column] : .leading {
        case .center: return frame.midX - line.width / 2
        case .trailing: return frame.maxX - line.width
        default: return frame.minX
        }
    }

    /// Draws only the rows intersecting the caller's clip, in flipped view coordinates. A non-empty `query` fills
    /// its matches in the drawn cells before their text.
    func draw(in context: CGContext, rows visible: Range<Int>, aligns: [TextAlignment], palette: ReplyPalette,
              scale: CGFloat, selectedCell: TableCellPosition? = nil, selection: NSRange? = nil,
              selectedCells: TableCellRange? = nil, query: String = "") {
        guard !visible.isEmpty,
              let text = palette.color(Theme.foreground)?.cgColor,
              let link = palette.color(Theme.accentBright)?.cgColor,
              let header = palette.color(Theme.surface2)?.cgColor,
              let border = palette.color(Theme.border)?.cgColor,
              let selected = palette.color(Theme.textSelection)?.cgColor else { return }
        let frame = CGRect(origin: .zero, size: size)
        context.saveGState()
        context.addPath(CGPath(roundedRect: frame, cornerWidth: 8, cornerHeight: 8, transform: nil))
        context.clip()

        // Draw the fill and rules before the text, limited to the visible rows.
        if visible.contains(0) {
            context.setFillColor(header)
            context.fill(CGRect(x: 0, y: 0, width: width, height: rowEdges[1]))
        }
        if let selectedCells, let fill = palette.color(Theme.accent)?.withAlphaComponent(0.22).cgColor {
            let top = max(selectedCells.rows.lowerBound, visible.lowerBound)
            let bottom = min(selectedCells.rows.upperBound + 1, visible.upperBound)
            let left = columnEdges[min(selectedCells.columns.lowerBound, columns)]
            let right = columnEdges[min(selectedCells.columns.upperBound + 1, columns)]
            if top < bottom {
                context.setFillColor(fill)
                context.fill(CGRect(x: left, y: rowEdges[top], width: right - left, height: rowEdges[bottom] - rowEdges[top]))
            }
        }
        context.setFillColor(border)
        for row in visible where row < rowEdges.count - 2 {
            context.fill(CGRect(x: 0, y: rowEdges[row + 1] - 1, width: width, height: 1))
        }
        let top = rowEdges[visible.lowerBound]
        let bottom = rowEdges[visible.upperBound]
        for column in 1..<columns {
            context.fill(CGRect(x: columnEdges[column] - 1, y: top, width: 1, height: bottom - top))
        }

        let found = query.isEmpty ? nil : palette.color(Theme.dotWarning)?.withAlphaComponent(0.35).cgColor
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for row in visible {
            for column in 0..<columns {
                let cell = TableCellPosition(row: row, column: column)
                let index = row * columns + column
                let placed = lines[index]
                guard !placed.isEmpty else { continue }
                let top = textTop(cell, lineCount: placed.count)
                // Fallback glyphs can overhang the font's line metrics or advance width.
                context.saveGState()
                context.clip(to: rect(of: cell).insetBy(dx: TableCellText.padding.width / 2,
                                                        dy: TableCellText.padding.height / 2))
                if let found {
                    context.setFillColor(found)
                    for match in matches(of: query, in: cell, aligns: aligns) { context.fill(match) }
                }
                for (number, line) in placed.enumerated() {
                    let x = lineX(line, cell: cell, aligns: aligns)
                    let y = top + CGFloat(number) * lineHeight
                    if cell == selectedCell, let selection {
                        let range = NSIntersectionRange(selection, line.range)
                        if range.length > 0 {
                            context.setFillColor(selected)
                            context.fill(span(of: range, in: line, x: x, y: y))
                        }
                    }
                    let origin = CGPoint(x: x, y: ((y + ascent) * scale).rounded() / scale)
                    if cells[index].hasMarks {
                        drawMarked(line, at: origin, text: text, link: link, in: context)
                    } else {
                        context.setFillColor(text)
                        context.textPosition = origin
                        CTLineDraw(line.line, context)
                    }
                }
                context.restoreGState()
            }
        }
        context.restoreGState()

        context.addPath(CGPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 7.5, cornerHeight: 7.5, transform: nil))
        context.setStrokeColor(border)
        context.setLineWidth(1)
        context.strokePath()
    }

    private func drawMarked(_ line: TableLine, at origin: CGPoint, text: CGColor, link: CGColor, in context: CGContext) {
        for run in CTLineGetGlyphRuns(line.line) as! [CTRun] {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let isLink = attributes[NSAttributedString.Key.link.rawValue] != nil
            let isStruck = attributes[NSAttributedString.Key.strikethroughStyle.rawValue] != nil
            context.setFillColor(isLink ? link : text)
            context.textPosition = origin
            CTRunDraw(run, context, CFRangeMake(0, 0))
            guard isLink || isStruck, let span = Self.span(of: run) else { continue }
            if isLink {
                context.fill(CGRect(x: origin.x + span.lowerBound, y: origin.y + 1, width: span.upperBound - span.lowerBound, height: 1))
            }
            if isStruck {
                context.fill(CGRect(x: origin.x + span.lowerBound, y: origin.y - ascent / 3, width: span.upperBound - span.lowerBound, height: 1))
            }
        }
    }

    private static func span(of run: CTRun) -> Range<CGFloat>? {
        guard CTRunGetGlyphCount(run) > 0 else { return nil }
        var first = CGPoint.zero
        CTRunGetPositions(run, CFRangeMake(0, 1), &first)
        let width = CTRunGetTypographicBounds(run, CFRangeMake(0, 0), nil, nil, nil)
        return first.x..<(first.x + max(0, width))
    }
}
#endif
