import CoreText
import PaseoKit
import Testing
@testable import PaseoUI

@Suite(.serialized) @MainActor struct TableGeometryTests {
    @Test func sizesAgreeWithTodaysMeasure() {
        let extra = ["item 0-17", "`Sources/Module17.swift`",
                     "The reader keeps one cursor per file and moves it when page 17 arrives.",
                     "**done**", "pending", "Column 3"]
        var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
        for size: CGFloat in [14, 16] {
            for header in [false, true] {
                for text in tableFrameFixtureCells + extra {
                    let key = TableCellText.Key(text: text, header: header, fontSize: size)
                    let today = TableCellText.sizes(key, parsed: InlineMarkdown.parse(TableCellText.markdown(text)))
                    let rows = header ? [[text]] : [[""], [text]]
                    for width: CGFloat in [64, 88, 120, 160, 220, 300, 420] {
                        let geometry = TableGeometry.build(rows: rows, width: width, fontSize: size, shaped: &shaped)
                        #expect(geometry.cells.last?.idealWidth == today.idealWidth, "\(key)")
                        let height = geometry.rect(of: .init(row: rows.count - 1, column: 0)).height
                        let expected = text.isEmpty
                            ? ceil(geometry.lineHeight) + TableCellText.padding.height
                            : TableCellText.height(today.text, cellWidth: width)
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

    private func count<T>(_ body: () -> T) -> (T, TimelineScrollMetrics) {
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        return (body(), metrics)
    }
}
