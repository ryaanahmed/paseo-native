import AppKit
import Darwin
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

// What a Markdown table costs to put on screen, counted: the sizes its layout asks of cells' views
// (`tableCellSize`), the cell texts it measures instead (`tableCellMeasure`), cell bodies (`markdownTextBody`),
// and the views and layers the table makes. Main-thread time is printed beside the counts and gates nothing.

/// The study's table fixture: a short name, inline code, a sentence that wraps, bold or plain; `rows` counts
/// the header.
private func studyTable(columns: Int, rows: Int) -> String {
    func row(_ index: Int) -> String {
        let cells = (0..<columns).map { column -> String in
            switch column % 4 {
            case 0: "item 0-\(index)"
            case 1: "`Sources/Module\(index).swift`"
            case 2: "The reader keeps one cursor per file and moves it when page \(index) arrives."
            default: index.isMultiple(of: 3) ? "**done**" : "pending"
            }
        }
        return "| " + cells.joined(separator: " | ") + " |"
    }
    let header = "| " + (0..<columns).map { "Column \($0)" }.joined(separator: " | ") + " |"
    let rule = "|" + String(repeating: " --- |", count: columns)
    return ([header, rule] + (1..<rows).map(row)).joined(separator: "\n")
}

@MainActor @Observable private final class TableText {
    var text: String
    init(_ text: String) { self.text = text }
}

private struct TableTextView: View {
    let table: TableText
    var body: some View { MarkdownView(text: table.text) }
}

@MainActor private func viewCount(_ view: NSView) -> Int { 1 + view.subviews.map(viewCount).reduce(0, +) }
@MainActor private func layerCount(_ layer: CALayer?) -> Int {
    guard let layer else { return 0 }
    return 1 + (layer.sublayers ?? []).map(layerCount).reduce(0, +)
}

private struct MountWork: CustomStringConvertible {
    var sizeRequests = 0
    var measures = 0
    var cellBodies = 0
    var cpu = Duration.zero
    var description: String {
        let ms = Double(cpu.components.seconds) * 1e3 + Double(cpu.components.attoseconds) / 1e15
        return "sizeRequests=\(sizeRequests) measures=\(measures) cellBodies=\(cellBodies) cpu=\(String(format: "%.1f", ms))ms"
    }
}

@Suite(.serialized) @MainActor struct TableMountCostTests {
    /// First display, a new width and one more row of a 5 by 10 and an 8 by 60 table, standalone. On the Mac no
    /// step asks a cell's view for its size: each cell's text is measured once for its one-line width and once
    /// per column width it is laid out at.
    @Test(arguments: [[5, 10], [8, 60]]) func tableMountWork(size: [Int]) async throws {
        let columns = size[0], rows = size[1]
        let table = TableText(studyTable(columns: columns, rows: rows))
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 812, height: 700), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: AnyView(EmptyView()))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 812, height: 700)

        func step(_ change: () -> Void) async -> MountWork {
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            defer { TimelineScrollMetrics.active = nil }
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            change()
            for _ in 0..<6 {
                view.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(10))
            }
            let cpu = Duration.nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start))
            return MountWork(sizeRequests: metrics.count(of: "tableCellSize"), measures: metrics.count(of: "tableCellMeasure"),
                             cellBodies: metrics.count(of: "markdownTextBody"), cpu: cpu)
        }

        let first = await step {
            view.rootView = AnyView(TableTextView(table: table).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
        }
        let structure = "views=\(viewCount(view)) layers=\(layerCount(view.layer))"
        let width = await step { view.frame = NSRect(x: 0, y: 0, width: 720, height: 700) }
        let row = await step { table.text += "\n| " + (0..<columns).map { "added \($0)" }.joined(separator: " | ") + " |" }
        let cells = columns * rows
        print("TABLEMOUNT \(columns)x\(rows) cells=\(cells) first \(first) \(structure)")
        print("TABLEMOUNT \(columns)x\(rows) cells=\(cells) widthNew \(width)")
        print("TABLEMOUNT \(columns)x\(rows) cells=\(cells) oneMoreRow \(row)")

        #expect(first.cellBodies >= cells, "the table's cells drew")
        #expect(first.sizeRequests == 0, "first display asked \(first.sizeRequests) sizes of cells' views")
        #expect(width.sizeRequests == 0, "a new width asked \(width.sizeRequests) sizes of cells' views")
        #expect(row.sizeRequests == 0, "one more row asked \(row.sizeRequests) sizes of cells' views")
        // Each distinct cell text once for its one-line width, once for its height: at most two per cell.
        #expect(first.measures <= 2 * cells)
        #expect(row.measures <= 2 * columns + columns, "one more row measured \(row.measures) cell texts")
    }
}
