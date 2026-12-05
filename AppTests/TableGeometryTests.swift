import AppKit
import CoreText
import PaseoKit
import Testing
@testable import PaseoUI

@Suite(.serialized) @MainActor struct TableGeometryTests {
    /// The grid's measure, kept here as the reference the geometry's sizes were matched to: string drawing
    /// without font leading, over the cell's characters in the fonts its runs draw in.
    private func referenceSize(_ key: TableCellText.Key, width: CGFloat?) -> CGSize {
        let parsed = InlineMarkdown.parse(TableCellText.markdown(key.text))
        let text = NSMutableAttributedString()
        for run in parsed.runs {
            let intent = run.inlinePresentationIntent ?? []
            let weight: NSFont.Weight = intent.contains(.stronglyEmphasized) ? .bold : key.header ? .semibold : .regular
            var font = AppFont.platform(size: key.fontSize, weight: weight)
            if intent.contains(.emphasized),
               let italic = CTFontCreateCopyWithSymbolicTraits(font as CTFont, 0, nil, .traitItalic, .traitItalic) {
                font = italic as NSFont
            }
            text.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: [.font: font]))
        }
        return text.boundingRect(with: CGSize(width: width ?? 10_000_000, height: 10_000_000),
                                 options: [.usesLineFragmentOrigin], context: nil).size
    }

    @Test func sizesAgreeWithTodaysMeasure() {
        let extra = ["item 0-17", "`Sources/Module17.swift`",
                     "The reader keeps one cursor per file and moves it when page 17 arrives.",
                     "**done**", "pending", "Column 3"]
        var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
        for size: CGFloat in [14, 16] {
            for header in [false, true] {
                for text in tableFrameFixtureCells + extra {
                    let key = TableCellText.Key(text: text, header: header, fontSize: size)
                    let idealWidth = ceil(referenceSize(key, width: nil).width) + TableCellText.padding.width
                    let rows = header ? [[text]] : [[""], [text]]
                    for width: CGFloat in [64, 88, 120, 160, 220, 300, 420] {
                        let geometry = TableGeometry.build(rows: rows, width: width, fontSize: size, shaped: &shaped)
                        #expect(geometry.cells.last?.idealWidth == idealWidth, "\(key)")
                        let height = geometry.rect(of: .init(row: rows.count - 1, column: 0)).height
                        let expected = text.isEmpty
                            ? ceil(geometry.lineHeight) + TableCellText.padding.height
                            : ceil(referenceSize(key, width: max(0, width - TableCellText.padding.width)).height)
                                + TableCellText.padding.height
                        #expect(height == expected, "\(key) at \(width)")
                    }
                }
            }
        }
    }

    @Test func newWidthShapesNothing() {
        let rows = [["Status", "Long header"], ["Complete", String(repeating: "wrap this text ", count: 10)]]
        var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
        let first = TableGeometry.build(rows: rows, width: 400, fontSize: 14, shaped: &shaped)
        let (second, metrics) = count {
            TableGeometry.build(rows: rows, width: 200, fontSize: 14, shaped: &shaped, reusing: first)
        }
        #expect(metrics.count(of: "tableCellShape") == 0)
        #expect(metrics.count(of: "tableCellBreak") > 0)
        #expect(second.size.height > first.size.height)
    }

    @Test func appendedRowShapesAndBreaksOnlyItsCells() {
        let rows = [["Status", "Long header"], ["Completed", "In progress"]]
        var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
        let first = TableGeometry.build(rows: rows, width: 360, fontSize: 14, shaped: &shaped)
        let (second, metrics) = count {
            TableGeometry.build(rows: rows + [["New", "Done"]], width: 360, fontSize: 14,
                                shaped: &shaped, reusing: first)
        }
        #expect(metrics.count(of: "tableCellShape") == 2)
        #expect(metrics.count(of: "tableCellBreak") == 2)
        #expect(second.rowEdges.dropLast() == first.rowEdges[...])
    }

    @Test func widerCellBreaksOnlyItsColumn() {
        let rows = [["ID", "B"], ["1", "b"]]
        var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
        let first = TableGeometry.build(rows: rows, width: nil, fontSize: 14, shaped: &shaped)
        let (second, metrics) = count {
            TableGeometry.build(rows: rows + [["1", String(repeating: "wider ", count: 10)]], width: first.width, fontSize: 14,
                                shaped: &shaped, reusing: first)
        }
        #expect(metrics.count(of: "tableCellShape") == 1)
        #expect(metrics.count(of: "tableCellBreak") == 3)
        #expect(second.columnEdges[1] == first.columnEdges[1])
        #expect(second.columnEdges[2] > first.columnEdges[2])
    }

    @Test func changedCellShapesOnlyItself() {
        let rows = [["Status", "Description"], ["New", "Ready"]]
        var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
        let first = TableGeometry.build(rows: rows, width: 360, fontSize: 14, shaped: &shaped)
        let (second, metrics) = count {
            TableGeometry.build(rows: [rows[0], ["OK", "Ready"]], width: 360, fontSize: 14,
                                shaped: &shaped, reusing: first)
        }
        #expect(metrics.count(of: "tableCellShape") == 1)
        #expect(metrics.count(of: "tableCellBreak") == 1)
        #expect(second.cells[2].text.string == "OK")
    }

    @Test func cellAndCharacterUnderAPoint() throws {
        var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
        let geometry = TableGeometry.build(rows: [["Name", "Count"], ["alpha", "42"]], width: 240, fontSize: 14, shaped: &shaped)
        let body = TableCellPosition(row: 1, column: 0)
        let frame = geometry.rect(of: body)
        let line = try #require(geometry.lines[2].first)
        let x = frame.minX + 12 + CTLineGetOffsetForStringIndex(line.line, 3, nil)
        #expect(geometry.position(at: CGPoint(x: x, y: frame.midY)) == TableTextPosition(cell: body, index: 3))
        #expect(geometry.cell(at: CGPoint(x: frame.maxX, y: frame.minY)) == .init(row: 1, column: 1))
        #expect(geometry.cell(at: CGPoint(x: geometry.width, y: frame.midY)) == nil)
        #expect(geometry.rows(in: frame) == 1..<2)
    }

    @Test func linkUnderAPoint() throws {
        var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
        let geometry = TableGeometry.build(rows: [["See [guide](https://example.com) then continue"]], width: 300,
                                           fontSize: 14, shaped: &shaped)
        let line = try #require(geometry.lines[0].first)
        let x = 12 + CTLineGetOffsetForStringIndex(line.line, 5, nil)
        let y = geometry.size.height / 2
        #expect(geometry.link(at: CGPoint(x: x, y: y))?.absoluteString == "https://example.com")
        #expect(geometry.link(at: CGPoint(x: x, y: 2)) == nil)
        #expect(geometry.link(at: CGPoint(x: 13, y: y)) == nil)
    }

    @Test func builtOffTheMainThreadEqualsBuiltOnIt() async {
        let rows = [["Heading", "Count"]] + tableFrameFixtureCells.map { [$0, "42"] }
        let worker = await Task.detached {
            var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
            return TableGeometry.build(rows: rows, width: 380, fontSize: 14, shaped: &shaped)
        }.value
        var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
        let main = TableGeometry.build(rows: rows, width: 380, fontSize: 14, shaped: &shaped)
        #expect(worker.columnEdges == main.columnEdges)
        #expect(worker.rowEdges == main.rowEdges)
        #expect(worker.cells.map(\.text) == main.cells.map(\.text))
        #expect(worker.lines.map { $0.map(\.range) } == main.lines.map { $0.map(\.range) })
        #expect(worker.lines.map { $0.map(\.width) } == main.lines.map { $0.map(\.width) })
    }

    @Test func preparedReplyBuildsNothingOnTheMainThread() async throws {
        let text = "Before the table.\n\n| Name | Count |\n| --- | --- |\n| first | 42 |"
        let cache = TimelineRenderCache()
        let width: CGFloat = 500
        let key = TimelineRenderCache.Key(rowID: "prepared", slot: 0)
        let pending = TimelineRenderCache.Pending(key: key, revision: 1, text: text, reply: true)
        let prepared = await Task.detached {
            TimelineRenderPreparation.prepare([pending], palette: nil, width: width)
        }.value
        let offMain = try #require(prepared.first?.tables.geometries[1])
        cache.install(prepared)
        let markdown = cache.entry(key, revision: 1).markdown

        let (geometry, metrics) = count {
            markdown.tableGeometry(section: 1, rows: [["Name", "Count"], ["first", "42"]], width: width)
        }
        #expect(geometry.lines[0][0].line === offMain.lines[0][0].line)
        #expect(metrics.count(of: "tableGeometry") == 0)
        #expect(metrics.count(of: "tableCellShape") == 0)
        #expect(metrics.count(of: "tableCellBreak") == 0)
    }

    @Test func secondWidthIsKeptAndThirdReplacesTheOldest() {
        let cache = MarkdownRenderCache()
        let rows = [["Name", "Description"], ["First", "A sentence long enough to wrap at the narrow end."]]
        _ = cache.tableGeometry(section: 0, rows: rows, width: 500)
        _ = cache.tableGeometry(section: 0, rows: rows, width: 300)
        let (_, back) = count { cache.tableGeometry(section: 0, rows: rows, width: 500) }
        #expect(back.count(of: "tableGeometry") == 0)
        _ = cache.tableGeometry(section: 0, rows: rows, width: 400)
        let (_, kept) = count { cache.tableGeometry(section: 0, rows: rows, width: 500) }
        #expect(kept.count(of: "tableGeometry") == 0)
        let (_, evicted) = count { cache.tableGeometry(section: 0, rows: rows, width: 300) }
        #expect(evicted.count(of: "tableGeometry") == 1)
        #expect(evicted.count(of: "tableCellShape") == 0)
    }

    @Test func shapedCellsNoLongerHeldAreDropped() {
        let cache = MarkdownRenderCache()
        for revision in 0..<8 {
            _ = cache.tableGeometry(section: 0, rows: [["Header"], ["Cell \(revision)"]], width: 300)
        }
        let (_, pruned) = count {
            cache.tableGeometry(section: 0, rows: [["Header"], ["Cell 0"]], width: 300)
        }
        #expect(pruned.count(of: "tableCellShape") == 1)
    }

    private func count<T>(_ body: () -> T) -> (T, TimelineScrollMetrics) {
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        return (body(), metrics)
    }
}
