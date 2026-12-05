import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

// A table's geometry is built off the main actor when a reply is prepared. These tests check that a mounted
// table uses the prepared geometry without laying anything out again, and that a session's table is offered
// the reply's width. The fixture cells here are shared with the geometry and view tests.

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

@Suite(.serialized) @MainActor struct TableFramesTests {
    /// Mounting at the prepared width uses the very lines that were built by the preparation task.
    @Test func preparedTableMeasuresNothingWhenMounted() async throws {
        let width: CGFloat = 760
        let text = "A reply with a table.\n\n" + tableFrameFixture()
        let cache = TimelineRenderCache()
        cache.replyWidth = width
        let key = TimelineRenderCache.Key(rowID: "reply", slot: 0)
        let pending = [TimelineRenderCache.Pending(key: key, revision: 1, text: text, reply: true)]
        let prepared = await Task.detached { TimelineRenderPreparation.prepare(pending, palette: nil, width: width) }.value
        let expected = try #require(prepared.first?.tables.geometries[1])
        cache.install(prepared)

        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        let row = TimelineRenderRow(cache: cache, key: key, revision: 1)
        let mounted = Mounted(MarkdownView(text: text, continuousSelection: true).environment(\.timelineRenderRow, row),
                              width: width, height: 2400)
        defer { mounted.close() }
        await mounted.settle()
        let table = try #require(tableViews(in: mounted.view).first)
        let drawn = try #require(table.geometry)
        #expect(table.frame.size == TableView.size(of: expected))
        #expect(drawn.lines[0][0].line === expected.lines[0][0].line)
        print("TABLEFRAMES prepared mount \(metrics.summary)")
        #expect(metrics.count(of: "tableGeometry") == 0)
        #expect(metrics.count(of: "tableCellShape") == 0)
        #expect(metrics.count(of: "tableCellBreak") == 0)
        #expect(metrics.count(of: "tableCellMeasure") == 0)
    }

    @Test func sessionTableIsOfferedTheReplyWidth() async throws {
        try await withFullTimelineDetail {
            let reply = "Before the table.\n\n" + tableFrameFixture()
            let fixture = try TimelineScrollFixture(timeline: tableSession([reply, "Short reply."]))
            defer { fixture.close() }
            _ = await fixture.settle(passes: 30) { false }
            let width = try #require(fixture.display.renders.replyWidth)
            let tables = tableViews(in: fixture.view)
            #expect(tables.count == 2)
            for table in tables {
                let geometry = try #require(table.geometry)
                #expect(abs(table.frame.width - width) <= 1)
                #expect(table.frame.size == TableView.size(of: geometry))
            }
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
