import AppKit
import Darwin
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// A fixture with unique file, name and sentence cells and repeated status cells. Rows include the header.
func studyTable(columns: Int, rows: Int) -> String {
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
private func threadCPU() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
private func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
}

@Suite(.serialized) @MainActor struct TableMountCostTests {
    @Test(arguments: [false, true]) func widthSweep(leadingProse: Bool) async throws {
        let prose = String(repeating: "The reader keeps one cursor per file and moves it when each page arrives. ", count: 24)
        let text = (leadingProse ? prose + "\n\n" : "") + studyTable(columns: 8, rows: 60)
        let mount = TableTestMount(width: 812, height: 700)
        defer { mount.close() }
        mount.show(MarkdownView(text: text, continuousSelection: true))
        await mount.layout()

        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        let start = threadCPU()
        for step in 1...20 {
            let width = 812 - CGFloat(step * 5)
            mount.view.setFrameSize(CGSize(width: width, height: 700))
            await mount.layout(passes: 1)
            let table = try #require(tableViews(in: mount.view).first)
            #expect(table.geometry?.width == width)
            #expect(table.frame.width == width)
        }
        let elapsed = Double(threadCPU() - start) / 1e6
        print("TABLESWEEP prose=\(leadingProse) cpu=\(elapsed)ms \(metrics.summary)")
        #expect(metrics.count(of: "tableCellShape") == 0)
        #expect(metrics.count(of: "tableCellPlacement") == 0)
        #expect(metrics.count(of: "tableGeometry") == 20)
    }

    @Test func largestTableReplyLayout() async throws {
        let text = "Before the table.\n\n" + studyTable(columns: 8, rows: 200) + "\n\nAfter the table."
        for round in 0...5 {
            let mount = TableTestMount(width: 812, height: 700)
            defer { mount.close() }
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            defer { TimelineScrollMetrics.active = nil }
            let start = threadCPU()
            mount.show(MarkdownView(text: text, continuousSelection: true))
            await mount.layout()
            let cpu = Double(threadCPU() - start) / 1e6
            let table = try #require(tableViews(in: mount.view).first)
            #expect(table.geometry?.rowEdges.count == 201)
            print("TABLELARGEST round=\(round) cpu=\(cpu)ms views=\(viewCount(mount.view)) \(metrics.summary)")
        }
    }

    @Test func resizedTableMatchesFreshLayout() async throws {
        let text = tableFrameFixture()
        let resized = TableTestMount(width: 812, height: 1500)
        defer { resized.close() }
        resized.show(MarkdownView(text: text))
        await resized.layout()
        resized.view.setFrameSize(CGSize(width: 480, height: 1500))
        await resized.layout(passes: 2)

        let fresh = TableTestMount(width: 480, height: 1500)
        defer { fresh.close() }
        fresh.show(MarkdownView(text: text))
        await fresh.layout()
        let same = try resized.png() == fresh.png()
        #expect(same, "Live reflow gives the same pixels as a fresh table at 480 points")
    }

    @Test func streamedRowAppearsAtLiveWidth() async throws {
        let text = TableText(studyTable(columns: 4, rows: 4))
        let mount = TableTestMount(width: 812, height: 700)
        defer { mount.close() }
        mount.show(TableTextView(table: text))
        await mount.layout()
        mount.view.setFrameSize(CGSize(width: 680, height: 700))
        text.text += "\n| streamed | `Sources/New.swift` | A newly streamed row. | **done** |"
        await mount.layout(passes: 1)
        let table = try #require(tableViews(in: mount.view).first)
        #expect(table.geometry?.width == 680)
        #expect(table.geometry?.rowEdges.count == 6)
    }

    @Test func growingAttachmentReplacesFromTheTableAndReusesShapedCells() async throws {
        let prefix = "Before the table.\n\n"
        let source = TableText(prefix + studyTable(columns: 4, rows: 4))
        let mount = TableTestMount(width: 700, height: 900)
        defer { mount.close() }
        mount.show(TableTextView(table: source, continuousSelection: true))
        await mount.layout()
        let table = try #require(tableViews(in: mount.view).first)
        let reply = try #require(table.superview as? ReplyNativeTextView)
        let before = NSAttributedString(attributedString: reply.replyStorage)
        let geometry = try #require(table.geometry)

        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        source.text += "\n| streamed | new file | New text | **done** |"
        await mount.layout()
        #expect(tableViews(in: mount.view).first === table)
        #expect(ReplyTextEdit.commonPrefix(before, reply.replyStorage) == prefix.utf16.count)
        #expect(reply.replyStorage.string == prefix + "\u{FFFC}")
        let grown = try #require(table.geometry)
        #expect(grown.rowEdges.count == geometry.rowEdges.count + 1)
        #expect(grown.cells[0] === geometry.cells[0])
        #expect(metrics.count(of: "tableCellShape") == 3)
        print("TABLESTREAM \(metrics.summary)")
    }

    @Test(arguments: [[5, 10], [8, 60]]) func tableMountWork(size: [Int]) async throws {
        let columns = size[0], rows = size[1]
        let text = TableText(studyTable(columns: columns, rows: rows))
        let mount = TableTestMount(width: 812, height: 700)
        defer { mount.close() }
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        let start = threadCPU()
        mount.show(TableTextView(table: text))
        await mount.layout()
        let cpu = Double(threadCPU() - start) / 1e6
        let views = viewCount(mount.view)
        print("TABLEMOUNT \(columns)x\(rows) views=\(views) cpu=\(cpu)ms \(metrics.summary)")
        #expect(metrics.count(of: "markdownTextBody") == 0)
        #expect(metrics.count(of: "tableCellMeasure") == 0)
        #expect(views <= 10)
        let table = try #require(tableViews(in: mount.view).first)
        #expect(table.geometry?.rowEdges.count == rows + 1)
        #expect(table.geometry?.columns == columns)
    }

    @Test func sessionOpensWithATableWithin15MillisecondsOfProse() async throws {
        try await withFullTimelineDetail {
            let noTable = "Before the table.\n\nAfter the table."
            let withTable = "Before the table.\n\n" + studyTable(columns: 8, rows: 60) + "\n\nAfter the table."
            var holds: [Double] = []
            for round in 1...3 {
                let plain = try await sessionOpening(reply: noTable, table: false)
                let drawn = try await sessionOpening(reply: withTable, table: true)
                holds.append(milliseconds(drawn - plain))
                print("TABLEOPEN round=\(round) addedHold=\(holds.last ?? 0)ms")
            }
            #expect(holds.sorted()[1] <= 15, "paired longest-hold deltas in ms: \(holds)")
        }
    }

    private func sessionOpening(reply: String, table: Bool) async throws -> Duration {
        // Leave a short reply in the viewport below the fixture. The offscreen lazy stack can otherwise
        // discard the representable when its only reply is taller than the viewport.
        let timeline = tableSession([reply, "The latest reply."])
        let fixture = try TimelineScrollFixture(timeline: timeline, mountImmediately: false)
        defer { fixture.close() }
        // The reading column's default cap is 820. The timeline item supplies four points of padding per side.
        fixture.display.renders.replyWidth = min(Theme.chatMaxWidth, fixture.view.bounds.width - 32) - 8
        await fixture.display.renders.prepare(timeline.rows, streaming: nil)

        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        let start = threadCPU()
        let mountStart = ContinuousClock.now
        fixture.mount()
        let mountHold = mountStart.duration(to: .now)
        var mountedTable: TableView?
        _ = await fixture.settle(passes: 30) {
            if table, mountedTable == nil {
                mountedTable = tableViews(in: fixture.view).first { $0.geometry != nil }
            }
            return false
        }
        let cpu = Double(threadCPU() - start) / 1e6
        let hold = max(mountHold, fixture.longestHold)
        // Ask the offscreen window to display its visible rows before checking the mounted native view.
        let bitmap = try #require(fixture.view.bitmapImageRepForCachingDisplay(in: fixture.view.bounds))
        fixture.view.cacheDisplay(in: fixture.view.bounds, to: bitmap)
        let tables = tableViews(in: fixture.view)
        print("TABLEOPEN table=\(table) hold=\(milliseconds(hold))ms cpu=\(cpu)ms mountedTables=\(tables.count) \(metrics.summary)")
        if table {
            let geometry = try #require(mountedTable?.geometry)
            #expect(geometry.rowEdges.count == 61)
            #expect(metrics.count(of: "tableCellShape") == 0)
            #expect(metrics.count(of: "tableCellBreak") == 0)
            #expect(metrics.count(of: "markdownTextBody") == 0)
        }
        return hold
    }

    @Test func coldSessionOpeningRecordsWhichWorkReachedTheMainThread() async throws {
        try await withFullTimelineDetail {
            let reply = "Before the table.\n\n" + studyTable(columns: 8, rows: 60) + "\n\nAfter the table."
            // Keep the table outside the live tail so the session's preparation task can reach it.
            let timeline = tableSession([reply, "The latest reply."])
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            defer { TimelineScrollMetrics.active = nil }
            let started = threadCPU()
            let fixture = try TimelineScrollFixture(timeline: timeline)
            defer { fixture.close() }
            _ = await fixture.settle(passes: 30) { false }
            let cpu = Double(threadCPU() - started) / 1e6
            print("TABLECOLD hold=\(milliseconds(fixture.longestHold))ms cpu=\(cpu)ms \(metrics.summary)")
            #expect(tableViews(in: fixture.view).first?.geometry?.rowEdges.count == 61)
            #expect(metrics.count(of: "tableCellPlacement") == 0)
        }
    }

    @Test func firstTallTableDrawInTheTimelineScrollView() async throws {
        try await withFullTimelineDetail {
            let timeline = tableSession(["A tall table.\n\n" + studyTable(columns: 8, rows: 200), "The latest reply."])
            let fixture = try TimelineScrollFixture(timeline: timeline)
            defer { fixture.close() }
            var visibleTable: TableView?
            _ = await fixture.settle(passes: 60) {
                visibleTable = tableViews(in: fixture.view).first { $0.geometry != nil && !$0.visibleRect.isEmpty }
                return visibleTable != nil
            }
            let table = try #require(visibleTable)
            let clip = try #require(fixture.scroll?.contentView)
            let bitmap = try #require(fixture.view.bitmapImageRepForCachingDisplay(in: fixture.view.bounds))
            fixture.view.cacheDisplay(in: fixture.view.bounds, to: bitmap)
            let dirty = try #require(table.firstDirtyRect)
            let rows = try #require(table.firstDrawnRows)
            let geometry = try #require(table.geometry)
            print("TABLECLIP firstDirty=\(dirty) firstRows=\(rows) clip=\(clip.bounds.height) table=\(geometry.size.height)")
            #expect(geometry.rowEdges.count == 201)
            #expect(!rows.isEmpty && rows.count < 30)
            #expect(dirty.height <= clip.bounds.height + 2)
        }
    }

    enum TableOpening: CaseIterable {
        case prepared, cold, tall
    }

    @Test(arguments: TableOpening.allCases)
    func latestReplyIsVisibleAfterOpeningAndReturning(_ opening: TableOpening) async throws {
        try await withFullTimelineDetail {
            let latest = "The latest reply."
            let reply = opening == .tall
                ? "A tall table.\n\n" + studyTable(columns: 8, rows: 200)
                : "Before the table.\n\n" + studyTable(columns: 8, rows: 60) + "\n\nAfter the table."
            let timeline = tableSession([reply, latest])
            let fixture = try TimelineScrollFixture(timeline: timeline, mountImmediately: false)
            defer { fixture.close() }
            if opening == .prepared {
                fixture.display.renders.replyWidth = min(Theme.chatMaxWidth, fixture.view.bounds.width - 32) - 8
                await fixture.display.renders.prepare(timeline.rows, streaming: nil)
            }

            @MainActor func expectLatestVisible(_ action: String) throws {
                let scroll = try #require(fixture.scroll)
                let clip = scroll.contentView
                var viewport = clip.bounds
                viewport.size.height -= scroll.contentInsets.top + scroll.contentInsets.bottom
                viewport.origin.y += scroll.contentInsets.top
                let context = "\(action): \(fixture.geometrySummary) \(TimelineFollowCounters.log.suffix(20))"
                let replyView = try #require(fixture.visibleReply(latest), "\(context)")
                #expect(replyView.convert(replyView.bounds, to: clip).intersects(viewport), "\(context)")
            }

            fixture.mount()
            // Let the bounded follow task finish before testing the native view.
            await fixture.pump(.milliseconds(600))
            try expectLatestVisible("open")

            fixture.jump(to: "prompt-0")
            #expect(await fixture.settle { fixture.visibleReply(latest) == nil })
            fixture.returnToLatest()
            await fixture.pump(.milliseconds(600))
            try expectLatestVisible("return to latest")
        }
    }
}
