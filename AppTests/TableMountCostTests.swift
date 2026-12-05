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
    var continuousSelection = false
    var body: some View { MarkdownView(text: table.text, continuousSelection: continuousSelection) }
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
    @Test(arguments: [false, true]) func widthSweep(leadingProse: Bool) async {
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        // In a runbook the prose above a table can wrap and move the grid while its width is held.
        let prose = String(repeating: "The reader keeps one cursor per file and moves it when each page arrives. ", count: 24)
        let text = (leadingProse ? prose + "\n\n" : "") + studyTable(columns: 8, rows: 60)
        let table = ResizeTable(text: text, width: 812)
        defer { table.window.close() }
        await table.layout(passes: 25)

        let mounted = metrics.count(of: "tableCellPlacement")
        let beforeProseHeight = table.proseHeight
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for step in 1...20 {
            table.resize(to: 812 - CGFloat(step * 5))
            await table.layout()
        }
        let elapsed = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
        let moving = metrics.count(of: "tableCellPlacement") - mounted
        if leadingProse {
            #expect(beforeProseHeight != nil && table.proseHeight != beforeProseHeight,
                    "the prose should already have wrapped at the narrower width")
        }
        await table.layout(passes: 25)
        let settled = metrics.count(of: "tableCellPlacement") - mounted - moving
        print("TABLESWEEP prose=\(leadingProse) mounted=\(mounted) moving=\(moving) settled=\(settled) cpu=\(Double(elapsed) / 1e6)ms")
        #expect(mounted >= 8 * 60)
        #expect(moving == 0)
        #expect(settled == 8 * 60)
    }

    @Test func settledTableMatchesFreshLayout() async throws {
        let text = tableFrameFixture()
        let resized = ResizeTable(text: text, width: 812)
        defer { resized.window.close() }
        await resized.layout(passes: 8)
        resized.resize(to: 480)
        await resized.layout(passes: 25)

        let fresh = ResizeTable(text: text, width: 480)
        defer { fresh.window.close() }
        await fresh.layout(passes: 8)
        let same = try resized.png() == fresh.png()
        #expect(same, "settled and fresh tables drew differently at 480 points")
    }

    @Test func streamedRowAppearsAtHeldWidth() async {
        let text = studyTable(columns: 4, rows: 4)
        let resized = ResizeTable(text: text, width: 812)
        defer { resized.window.close() }
        await resized.layout(passes: 8)

        resized.resize(to: 680)
        await resized.layout()
        var appendedAt: CGFloat?
        TableLayout.didPlace = { width, rows in
            if rows == 5, appendedAt == nil { appendedAt = width }
        }
        defer { TableLayout.didPlace = nil }

        resized.table.text += "\n| streamed | `Sources/New.swift` | A newly streamed row. | **done** |"
        await resized.layout()

        #expect(appendedAt == 812, "the grid should place the new row immediately at the held width")
    }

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

        func step(passes: Int = 6, _ change: () -> Void) async -> MountWork {
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            defer { TimelineScrollMetrics.active = nil }
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            change()
            for _ in 0..<passes {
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
        let width = await step(passes: 25) { view.frame = NSRect(x: 0, y: 0, width: 720, height: 700) }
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

@MainActor private final class ResizeTable {
    let window: NSWindow
    let view: NSHostingView<AnyView>
    let table: TableText

    init(text: String, width: CGFloat) {
        table = TableText(text)
        let rect = NSRect(x: 0, y: 0, width: width, height: 700)
        window = offscreenWindow(contentRect: rect, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        view = NSHostingView(rootView: AnyView(TableTextView(table: table, continuousSelection: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .environment(\.colorScheme, .light).background(Color.white)))
        view.sizingOptions = []
        window.contentView = view
        view.frame = rect
    }

    func resize(to width: CGFloat) { view.setFrameSize(NSSize(width: width, height: view.frame.height)) }

    var proseHeight: CGFloat? {
        func findProse(in view: NSView) -> CGFloat? {
            if let prose = view as? ReplyNativeTextView { return prose.frame.height }
            for subview in view.subviews {
                if let height = findProse(in: subview) { return height }
            }
            return nil
        }
        return findProse(in: view)
    }

    func png() throws -> Data {
        let rect = view.bounds
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: bitmap)
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    func layout(passes: Int = 1) async {
        for _ in 0..<passes {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
