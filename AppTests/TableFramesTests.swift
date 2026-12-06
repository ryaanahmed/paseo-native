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

    @Test func selectionAcrossTableInSharedMarkdownViewCopiesTextAndTable() async throws {
        // This is the rendering entry point shared by a reply and the rendered file preview.
        let text = """
        Before the table.

        | Name | Count |
        | --- | --- |
        | **alpha** | 42 |

        After the table.
        """
        let mount = TableTestMount(width: 500, height: 400)
        defer { mount.close() }
        mount.show(ScrollView { MarkdownView(text: text, continuousSelection: true) })
        await mount.layout()
        let table = try #require(tableViews(in: mount.view).first)
        let reply = try #require(table.superview as? ReplyNativeTextView)
        let storage = reply.replyStorage.string as NSString
        let start = storage.range(of: "the table.").location
        let after = storage.range(of: "After the table")
        try #require(start != NSNotFound && after.location != NSNotFound)
        let end = NSMaxRange(after)
        reply.setSelectedRange(NSRange(location: start, length: end - start))
        #expect(table.coveredByTextSelection)
        #expect(reply.writablePasteboardTypes == [.string])
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(reply.writeSelection(to: pasteboard, types: reply.writablePasteboardTypes))
        #expect(pasteboard.string(forType: .string) == """
        the table.

        | Name | Count |
        | --- | --- |
        | alpha | 42 |

        After the table
        """)
        try #require(mount.window.makeFirstResponder(reply))
        try #require(mount.window.makeFirstResponder(table))
        #expect(!table.coveredByTextSelection)
        #expect(reply.selectedRange().length == 0)
    }

    @Test func horizontalRuleDrawsAcrossTheReadingWidth() async throws {
        let mount = TableTestMount(width: 500, height: 300)
        defer { mount.close() }
        let text = "Before.\n\n---\n\nAfter.\n\n| Head |\n| --- |"
        mount.show(MarkdownView(text: text, continuousSelection: true))
        await mount.layout()
        let table = try #require(tableViews(in: mount.view).first)
        let reply = try #require(table.superview as? ReplyNativeTextView)
        let layout = try #require(reply.layoutManager)
        let ruleIndex = "Before.\n\n".utf16.count
        let glyph = layout.glyphIndexForCharacter(at: ruleIndex)
        let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let rect = CGRect(x: 0, y: floor(line.midY + reply.textContainerOrigin.y), width: reply.bounds.width, height: 1)
        let bitmap = try #require(reply.bitmapImageRepForCachingDisplay(in: reply.bounds))
        reply.cacheDisplay(in: reply.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / reply.bounds.width
        let x = Int(rect.midX * scale)
        let y = Int(rect.minY * scale)
        let rule = try #require(bitmap.colorAt(x: x, y: y))
        let nextLine = try #require(bitmap.colorAt(x: x, y: y + Int(ceil(scale))))
        #expect(rule != nextLine)
    }

    @Test(arguments: [340.0, 500.0, 812.0]) func preparedHeightEqualsMountedHeight(width: CGFloat) async throws {
        let text = "Before the table.\n\n" + studyTable(columns: 8, rows: 60) + "\n\nAfter the table."
        let cache = TimelineRenderCache()
        let key = TimelineRenderCache.Key(rowID: "reply", slot: 0)
        let palette = ReplyPalette.current(for: EnvironmentValues())
        let pending = [TimelineRenderCache.Pending(key: key, revision: 1, text: text, reply: true)]
        let prepared = await Task.detached { TimelineRenderPreparation.prepare(pending, palette: palette, width: width) }.value
        let section = try #require(prepared.first?.sections.first)
        let size = try #require(section.size)
        let geometry = try #require(prepared.first?.tables.geometries[1])
        cache.install(prepared)

        let row = TimelineRenderRow(cache: cache, key: key, revision: 1)
        let mount = TableTestMount(width: width, height: size.height + 20)
        defer { mount.close() }
        mount.show(MarkdownView(text: text, continuousSelection: true).environment(\.timelineRenderRow, row))
        await mount.layout()
        let table = try #require(tableViews(in: mount.view).first)
        let reply = try #require(table.superview as? ReplyNativeTextView)
        let layout = try #require(reply.layoutManager)
        let container = try #require(reply.textContainer)
        #expect(reply.frame.size == size)
        #expect(reply.frame.height == ceil(layout.usedRect(for: container).height))
        #expect(table.frame.size == TableView.size(of: geometry))
        let after = (reply.replyStorage.string as NSString).range(of: "After the table.")
        try #require(after.location != NSNotFound)
        let glyphs = layout.glyphRange(forCharacterRange: after, actualCharacterRange: nil)
        #expect(layout.boundingRect(forGlyphRange: glyphs, in: container).minY >= table.frame.maxY)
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
