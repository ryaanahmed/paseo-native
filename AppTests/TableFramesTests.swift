import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

// A table's cell sizes come from measuring each cell's text, not from asking its view. These tests check that
// the measured sizes are the ones the cells' views give, over text whose fonts fall back (Chinese, emoji), inline
// code, links, bold, italic and line breaks, at two widths and two font size settings; that the table draws the
// same either way; that a drag finds the cell the layout placed; and that cells measured off the main actor are
// the ones a mounted table uses.

/// Cells whose sizes are easy to get wrong: fallback fonts, emoji sequences, inline code, links, styles, `<br>`,
/// a word longer than its column, and an empty cell.
let tableFrameFixtureCells = [
    "item 104",
    "`Sources/Module104.swift`",
    "The reader keeps one cursor per file and moves it when page 104 arrives.",
    "**done**",
    "*pending review*",
    "读取器为每个文件保留一个游标，第 104 页到达时移动它。",
    "在 `Sources/App.swift` 中修改 **读取器** 的逻辑，然后运行测试。",
    "完成 ✅ 发布 🚀 家庭 👨‍👩‍👧 旗帜 🇨🇳",
    "See [the guide](https://example.com/guide) and https://example.com/a/very/long/path/that/wraps",
    "first line<br>second line<br>第三行",
    "averyveryverylongidentifierwithoutanyspaces_and_more_text_here_to_force_breaking",
    "~~old~~ new",
    "",
    "混合 mixed 文字 text 和 `code` 与 emoji 😀 在一起",
    "Ünïcödé àccents — “quotes” … and ½ fractions",
    "`/compact` and _emphasis_ with ***both***",
]

/// Two tables of the fixture cells: four columns that the width squeezes, and two that leave room.
func tableFrameFixture() -> String {
    func table(columns: Int, header: [String]) -> String {
        var lines = ["| " + header.joined(separator: " | ") + " |", "|" + String(repeating: " --- |", count: columns)]
        var cells = tableFrameFixtureCells
        while !cells.isEmpty {
            let row = cells.prefix(columns)
            cells.removeFirst(row.count)
            lines.append("| " + (Array(row) + Array(repeating: "", count: columns - row.count)).joined(separator: " | ") + " |")
        }
        return lines.joined(separator: "\n")
    }
    return table(columns: 4, header: ["Name", "说明 ✅", "**Bold header**", "`code`"])
        + "\n\nBetween the tables.\n\n"
        + table(columns: 2, header: ["Column 0", "第二列"])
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

    /// Layout passes 10 ms apart, so a task the first pass queues runs.
    func settle(passes: Int = 8) async {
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

/// One size a cell's view gave, beside the size measured from its text.
struct TableSizeCheck {
    let key: TableCellSize
    /// The width the cell was offered; nil for its one-line width.
    let width: CGFloat?
    let asked: CGSize
    let measured: CGFloat

    /// The view's answer as the layout rounds it, in the dimension that was measured.
    var askedRounded: CGFloat { width == nil ? ceil(asked.width) : ceil(asked.height) }
    var agrees: Bool { askedRounded == measured }
    var description: String {
        "\(key.header ? "header " : "")\(String(reflecting: key.text)) font=\(key.fontSize) "
            + (width.map { "height at \($0): " } ?? "one-line width: ") + "view \(asked) measured \(measured)"
    }
}

/// Mounts `content` with every cell's view asked as well as measured, and returns what was compared.
@MainActor func checkingTableSizes(_ body: () async throws -> Void) async rethrows -> [TableSizeCheck] {
    final class Records: @unchecked Sendable { var checks: [TableSizeCheck] = [] }
    let records = Records()
    TableLayout.check = { key, width, asked, measured in
        records.checks.append(TableSizeCheck(key: key, width: width, asked: asked, measured: measured))
    }
    defer { TableLayout.check = nil }
    try await body()
    return records.checks
}

/// Runs `body` with the font size setting at `step`, then restores it.
@MainActor func withFontStep<T>(_ step: Int, _ body: () async throws -> T) async rethrows -> T {
    let key = "fontStep"
    let old = AppDefaults.store.object(forKey: key)
    AppDefaults.store.set(step, forKey: key)
    defer { AppDefaults.store.set(old, forKey: key) }
    return try await body()
}

@Suite(.serialized) @MainActor struct TableFramesTests {
    /// Every cell's one-line width and its height at its column's width, measured from its text, equal what its
    /// view gives, at two table widths and two font size settings. Each table then draws pixel for pixel as it
    /// does when every view is asked, so no cell is clipped or padded.
    @Test(arguments: [0, 2]) func measuredSizesAreTheDrawnSizes(fontStep: Int) async throws {
        try await withFontStep(fontStep) {
            let text = tableFrameFixture()
            for width in [CGFloat(812), 480] {
                var asked: Data?
                let checks = try await checkingTableSizes {
                    let mounted = Mounted(MarkdownView(text: text), width: width, height: 2000)
                    defer { mounted.close() }
                    await mounted.settle()
                    asked = try mounted.png()
                }
                let measured = Mounted(MarkdownView(text: text), width: width, height: 2000)
                defer { measured.close() }
                await measured.settle()
                let drawn = try measured.png()

                let cells = Set(checks.map(\.key))
                let disagreements = checks.filter { !$0.agrees }
                for check in disagreements { print("TABLEFRAMES disagree width=\(width) \(check.description)") }
                print("TABLEFRAMES fontStep=\(fontStep) width=\(width) cells=\(cells.count) compared=\(checks.count) disagree=\(disagreements.count)")
                #expect(cells.count >= tableFrameFixtureCells.count, "width \(width): only \(cells.count) cells were compared")
                #expect(checks.contains { $0.width != nil }, "width \(width): no height was compared")
                #expect(disagreements.isEmpty, "width \(width): \(disagreements.count) of \(checks.count) sizes disagree")

                // A Bool, so a failure does not diff two images byte by byte.
                let same = asked == drawn
                if !same {
                    let directory = FileManager.default.temporaryDirectory
                    try asked?.write(to: directory.appendingPathComponent("paseo-tableframes-\(fontStep)-\(Int(width))-asked.png"))
                    try drawn.write(to: directory.appendingPathComponent("paseo-tableframes-\(fontStep)-\(Int(width))-measured.png"))
                }
                #expect(same, "width \(width): the table drew differently from measured sizes; images in \(FileManager.default.temporaryDirectory.path)")
            }
        }
    }

    /// A point finds the cell it falls in; a point on the line between two cells belongs to the later one, and a
    /// point outside the table to none.
    @Test func placementFindsTheCellUnderAPoint() {
        let placement = TablePlacement()
        #expect(placement.cell(at: CGPoint(x: 1, y: 1)) == nil)
        placement.record(widths: [100, 50.5, 80], heights: [30, 44])
        #expect(placement.cell(at: CGPoint(x: 0, y: 0)) == TableCellPosition(row: 0, column: 0))
        #expect(placement.cell(at: CGPoint(x: 99.9, y: 29.9)) == TableCellPosition(row: 0, column: 0))
        #expect(placement.cell(at: CGPoint(x: 100, y: 30)) == TableCellPosition(row: 1, column: 1))
        #expect(placement.cell(at: CGPoint(x: 150.4, y: 50)) == TableCellPosition(row: 1, column: 1))
        #expect(placement.cell(at: CGPoint(x: 150.5, y: 50)) == TableCellPosition(row: 1, column: 2))
        #expect(placement.cell(at: CGPoint(x: 230.5, y: 10)) == nil)
        #expect(placement.cell(at: CGPoint(x: 10, y: 74)) == nil)
        #expect(placement.cell(at: CGPoint(x: -1, y: 10)) == nil)
    }

    /// The layout records the column widths and row heights it placed the cells with, which add up to the
    /// table's size: the frames a drag hit-tests are the frames the cells were placed in.
    @Test func layoutRecordsWhereItPlacesCells() async throws {
        let placement = TablePlacement()
        let sizes: [CGSize] = [.init(width: 60, height: 20), .init(width: 90, height: 24), .init(width: 40, height: 50),
                               .init(width: 30, height: 18), .init(width: 70, height: 20), .init(width: 20, height: 22)]
        let grid = TableLayout(columns: 3, placement: placement) {
            ForEach(sizes.indices, id: \.self) { i in
                Color.clear.frame(idealWidth: sizes[i].width, maxWidth: .infinity, idealHeight: sizes[i].height)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        let mounted = Mounted(grid.frame(width: 400, alignment: .topLeading), width: 400, height: 300)
        defer { mounted.close() }
        await mounted.settle()
        #expect(placement.heights == [50, 22])
        #expect(placement.widths.count == 3)
        #expect(abs(placement.widths.reduce(0, +) - 400) < 0.001, "columns \(placement.widths) do not fill the table")
        // The extra width goes to the columns in proportion to their one-line widths (60, 90, 40).
        #expect(placement.widths[1] > placement.widths[0] && placement.widths[0] > placement.widths[2])
        #expect(placement.cell(at: CGPoint(x: placement.widths[0] + 1, y: 51)) == TableCellPosition(row: 1, column: 1))
    }

    /// Cells measured off the main actor at a reply's width are the cells a reply mounted at that width uses: it
    /// measures no cell on the main thread and asks no cell's view.
    @Test func preparedTableMeasuresNothingWhenMounted() async throws {
        let width: CGFloat = 760
        let text = "A reply with a table.\n\n" + tableFrameFixture()
        let cache = TimelineRenderCache()
        cache.replyWidth = width
        let key = TimelineRenderCache.Key(rowID: "reply", slot: 0)
        let pending = [TimelineRenderCache.Pending(key: key, revision: 1, text: text, reply: true)]
        let prepared = await Task.detached { TimelineRenderPreparation.prepare(pending, palette: nil, width: width) }.value
        #expect(prepared.first?.tableCells.isEmpty == false)
        cache.install(prepared)

        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        let row = TimelineRenderRow(cache: cache, key: key, revision: 1)
        let mounted = Mounted(MarkdownView(text: text, continuousSelection: true).environment(\.timelineRenderRow, row),
                              width: width, height: 2400)
        defer { mounted.close() }
        await mounted.settle()
        print("TABLEFRAMES prepared mount: \(metrics.summary)")
        #expect(metrics.count(of: "markdownTextBody") > 0, "the table's cells drew")
        #expect(metrics.count(of: "tableCellMeasure") == 0)
        #expect(metrics.count(of: "tableCellSize") == 0)
    }

    /// In a session, a table is offered the width replies are measured at, so the heights prepared off the main
    /// actor at that width are the heights its layout looks up.
    @Test func sessionTableIsOfferedTheReplyWidth() async throws {
        try await withFullTimelineDetail {
            let reply = "Before the table.\n\n" + tableFrameFixture()
            let fixture = try TimelineScrollFixture(timeline: tableSession([reply, "Short reply."]))
            defer { fixture.close() }
            _ = await fixture.settle(passes: 30) { false }
            let width = try #require(fixture.display.renders.replyWidth)
            let row = try #require(fixture.host.timelines[fixture.agent.id]?.rows.first {
                if case .assistantMessage(let text, _) = $0.item { text == reply } else { false }
            })
            let entry = fixture.display.renders.entry(.init(rowID: row.id, slot: 0), revision: row.revision)

            var prepared: [TableCellText.Key: TableCellText.Sizes] = [:]
            for case .table(let rows, _) in MarkdownBlock.parse(reply) {
                TableCellText.prepare(rows, width: width, into: &prepared)
            }
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            defer { TimelineScrollMetrics.active = nil }
            var looked = 0
            for (key, sizes) in prepared {
                #expect(entry.markdown.tableCellIdealWidth(key) == sizes.idealWidth, "\(key.text)")
                for (cellWidth, height) in sizes.heights {
                    #expect(entry.markdown.tableCellHeight(key, width: cellWidth) == height, "\(key.text) at \(cellWidth)")
                    looked += 1
                }
            }
            #expect(looked >= tableFrameFixtureCells.count)
            #expect(metrics.count(of: "tableCellMeasure") == 0, "the session's table was laid out at other column widths than width \(width) gives")
        }
    }
}

/// A session of question and reply turns, one reply per text.
@MainActor func tableSession(_ replies: [String]) -> AgentTimeline {
    var entries: [JSONValue] = []
    func add(_ item: JSONValue) {
        let seq = JSONValue.number(Double(entries.count))
        entries.append(["seqStart": seq, "seqEnd": seq, "item": item])
    }
    for (index, reply) in replies.enumerated() {
        add(["type": "user_message", "messageId": .string("prompt-\(index)"), "text": .string("Question \(index)")])
        add(["type": "assistant_message", "text": .string(reply)])
    }
    var timeline = AgentTimeline()
    timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries),
                        "startCursor": ["seq": 0], "endCursor": ["seq": .number(Double(entries.count - 1))]])
    return timeline
}
