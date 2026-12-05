import AppKit
import Darwin
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

// A Markdown table that grows by a row: what it re-runs and measures, and that a table whose cell sizes
// were kept across changes draws exactly as the same table mounted fresh. Counts come from the client's
// debug counters: `markdownTextBody` per cell text body, and a size the table looks up beyond the sizes it
// keeps: `tableCellMeasure` per cell text measured (the Mac), `tableCellSize` per size asked of a cell's view.

/// A reply's text that the test changes, as a stream does.
@MainActor @Observable private final class TableReply {
    var text: String
    init(_ text: String) { self.text = text }
}

private struct TableReplyView: View {
    let reply: TableReply
    var body: some View { MarkdownView(text: reply.text) }
}

/// One row of the study's table fixture: a short name, inline code, a sentence that wraps, bold or plain.
private func tableRow(columns: Int, row: Int) -> String {
    let cells = (0..<columns).map { column -> String in
        switch column % 4 {
        case 0: "item \(row)"
        case 1: "`Sources/Module\(row).swift`"
        case 2: "The reader keeps one cursor per file and moves it when page \(row) arrives."
        default: row.isMultiple(of: 3) ? "**done**" : "pending"
        }
    }
    return "| " + cells.joined(separator: " | ") + " |"
}

private func tableHeader(columns: Int) -> String {
    "| " + (0..<columns).map { "Column \($0)" }.joined(separator: " | ") + " |\n|" + String(repeating: " --- |", count: columns)
}

/// A header and `rows` body rows numbered from 100, so every body row's cells have the same lengths.
private func table(columns: Int, rows: Int) -> String {
    ([tableHeader(columns: columns)] + (0..<rows).map { tableRow(columns: columns, row: 100 + $0) }).joined(separator: "\n")
}

/// A hosting view in a window that never shows.
@MainActor private final class Mounted {
    let window: NSWindow
    let view: NSHostingView<AnyView>

    init<V: View>(_ content: V, width: CGFloat, height: CGFloat) {
        window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        view = NSHostingView(rootView: AnyView(content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .environment(\.colorScheme, .light).background(Color.white)))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
    }

    func resize(width: CGFloat) {
        view.frame = NSRect(x: 0, y: 0, width: width, height: view.frame.height)
    }

    /// Layout passes 10 ms apart, so a preference or task the first pass queues runs and is counted.
    func settle(passes: Int = 6) async {
        for _ in 0..<passes {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func png() throws -> Data {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    func close() { window.close() }
}

/// The work one change did on the main thread.
private struct TableWork {
    var cellBodies = 0
    var sizeRequests = 0
    var cpu = Duration.zero
}

@MainActor private func counted(_ mounted: Mounted, passes: Int = 4, _ change: () -> Void) async -> TableWork {
    let metrics = TimelineScrollMetrics()
    TimelineScrollMetrics.active = metrics
    defer { TimelineScrollMetrics.active = nil }
    let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    change()
    await mounted.settle(passes: passes)
    let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart
    return TableWork(cellBodies: metrics.count(of: "markdownTextBody"),
                     sizeRequests: metrics.count(of: "tableCellSize") + metrics.count(of: "tableCellMeasure"),
                     cpu: .nanoseconds(Int64(cpu)))
}

/// The distinct cell texts of one Markdown table line. Cells with equal text and weight share one kept size.
private func distinctCells(_ line: String) -> Set<String> {
    Set(line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
}

private func milliseconds(_ duration: Duration) -> String {
    String(format: "%.1f", Double(duration.components.seconds) * 1e3 + Double(duration.components.attoseconds) / 1e15)
}

@Suite(.serialized) @MainActor struct TableSizeCacheTests {
    /// An 8-column table streamed from 1 to 59 body rows: each appended row runs the bodies of its own
    /// cells and no others, and the sizes asked per row stay the same at row 59 as at row 5.
    @Test func appendedRowRunsAndMeasuresOnlyItsCells() async throws {
        MarkdownView.useTableGrid = true
        defer { MarkdownView.useTableGrid = false }
        let columns = 8
        let reply = TableReply(table(columns: columns, rows: 1))
        let mounted = Mounted(TableReplyView(reply: reply), width: 812, height: 700)
        defer { mounted.close() }
        await mounted.settle(passes: 8)

        var requests: [Int: Int] = [:]
        var window = TableWork()
        for rows in 2...59 {
            let work = await counted(mounted) { reply.text = table(columns: columns, rows: rows) }
            #expect(work.cellBodies == columns, "rows=\(rows): \(work.cellBodies) cell bodies ran for one new row of \(columns) cells")
            requests[rows] = work.sizeRequests
            window.sizeRequests += work.sizeRequests
            window.cpu += work.cpu
            if rows.isMultiple(of: 10) || rows == 59 {
                print("TABLESIZE rows=\(rows) last=\(work.sizeRequests) sizeRequests cellBodies=\(work.cellBodies) "
                      + "window: sizeRequests=\(window.sizeRequests) cpu=\(milliseconds(window.cpu))ms")
                window = TableWork()
            }
        }

        // The new row's cells each give a one-line width and a height at their column's width; the
        // table's columns stop changing once the second body row of equal lengths is in.
        let early = (5...15).map { requests[$0]! }.max()!
        let late = (49...59).map { requests[$0]! }.max()!
        #expect(late <= early, "size requests per row grew with the table: \(early) at rows 5 to 15, \(late) at 49 to 59")
        #expect(late <= 3 * columns, "\(late) size requests for one row of \(columns) cells")
    }

    /// A table whose sizes were kept through appends, a new width, an edited cell, a swap between the
    /// header and a body row, and a new font size draws exactly as that table mounted fresh. Each of those
    /// changes asks for new sizes; a size kept under an incomplete key would clip or pad a cell.
    @Test func keptSizesDrawAsAFreshTable() async throws {
        MarkdownView.useTableGrid = true
        defer { MarkdownView.useTableGrid = false }
        let columns = 5
        let width: CGFloat = 760, height: CGFloat = 2400
        let reply = TableReply(table(columns: columns, rows: 2))
        let streamed = Mounted(TableReplyView(reply: reply), width: width, height: height)
        defer { streamed.close() }
        await streamed.settle(passes: 8)

        func expectDrawsAsFresh(_ step: String, width: CGFloat) async throws {
            let fresh = Mounted(MarkdownView(text: reply.text), width: width, height: height)
            defer { fresh.close() }
            await fresh.settle(passes: 8)
            await streamed.settle(passes: 2)
            let kept = try streamed.png(), mountedFresh = try fresh.png()
            // A Bool, so a failure does not diff two images byte by byte.
            let same = kept == mountedFresh
            if !same {
                let directory = FileManager.default.temporaryDirectory
                try kept.write(to: directory.appendingPathComponent("paseo-tablesize-\(step)-kept.png"))
                try mountedFresh.write(to: directory.appendingPathComponent("paseo-tablesize-\(step)-fresh.png"))
            }
            #expect(same, "\(step): the table drew differently from a fresh mount; images in \(FileManager.default.temporaryDirectory.path)")
        }

        // Rows streamed in one at a time.
        for rows in 3...10 {
            _ = await counted(streamed) { reply.text = table(columns: columns, rows: rows) }
        }
        try await expectDrawsAsFresh("streamed", width: width)

        // After the width settles, the table keeps one-line widths and measures heights at the new column widths.
        let narrower = await counted(streamed, passes: 25) { streamed.resize(width: 600) }
        #expect(narrower.sizeRequests > 0, "a new width kept the heights of the old one")
        try await expectDrawsAsFresh("width", width: 600)

        // One body cell's text grows.
        var lines = reply.text.components(separatedBy: "\n")
        lines[6] = lines[6].replacingOccurrences(of: "item 104", with: "item 104, renamed to a much longer name that wraps")
        let edited = await counted(streamed) { reply.text = lines.joined(separator: "\n") }
        #expect(edited.sizeRequests > 0, "an edited cell kept its old size")
        try await expectDrawsAsFresh("edited", width: 600)

        // The header and the first body row trade texts: the same strings, the other weight.
        lines = reply.text.components(separatedBy: "\n")
        let header = lines[0]
        lines[0] = lines[2]
        lines[2] = header
        let swapped = await counted(streamed) { reply.text = lines.joined(separator: "\n") }
        let reweighted = distinctCells(lines[0]).count + distinctCells(lines[2]).count
        #expect(swapped.sizeRequests >= reweighted, "header weight: \(swapped.sizeRequests) sizes asked for \(reweighted) cell texts that changed weight")
        try await expectDrawsAsFresh("header", width: 600)

        // The font size setting changes; a further row makes the reply draw again, as RootView's `.id` would.
        let fontKey = "fontStep"
        let oldStep = AppDefaults.store.object(forKey: fontKey)
        defer { AppDefaults.store.set(oldStep, forKey: fontKey) }
        AppDefaults.store.set(2, forKey: fontKey)
        let larger = await counted(streamed) { reply.text += "\n" + tableRow(columns: columns, row: 200) }
        lines = reply.text.components(separatedBy: "\n")
        let resized = distinctCells(lines[0]).count + Set(lines.dropFirst(2).flatMap(distinctCells)).count
        #expect(larger.sizeRequests >= resized, "a new font size asked \(larger.sizeRequests) sizes for \(resized) cell texts")
        try await expectDrawsAsFresh("font", width: 600)
    }
}
