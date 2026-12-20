import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

@Suite(.serialized) @MainActor struct TimelineRenderCacheTests {
    private static let reply = """
        ## Inspection

        The **workspace** holds a *module* and its `tests`. See [the guide](https://example.com/guide).

        1. Read the package.
        2. Compare the `read` callers.

        > Quoted note.

        ```swift
        let value = try reader.read("File.swift") // read it
        ```
        """

    private var environment: EnvironmentValues {
        var environment = EnvironmentValues()
        environment.colorScheme = .light
        return environment
    }

    private func counting(_ body: () -> Void) -> TimelineScrollMetrics {
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer { TimelineScrollMetrics.active = nil }
        body()
        return metrics
    }

    private func timeline(_ texts: [String]) -> AgentTimeline {
        let entries: [JSONValue] = texts.enumerated().map { i, text in
            ["seqStart": .number(Double(i)), "seqEnd": .number(Double(i)),
             "item": ["type": "assistant_message", "messageId": .string("reply-\(i)"), "text": .string(text)]]
        }
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": .array(entries),
                            "endCursor": ["seq": .number(Double(texts.count - 1))]])
        return timeline
    }

    /// A row that mounts again at the same revision finds its blocks and its document.
    @Test func sameRevisionHitsAndANewRevisionRebuilds() {
        let cache = TimelineRenderCache()
        let key = TimelineRenderCache.Key(rowID: "reply", slot: 0)
        let first = counting {
            let entry = cache.entry(key, revision: 1)
            _ = entry.documents(section: 0).document(entry.markdown.blocks(Self.reply), query: "", environment: environment)
        }
        #expect(first.count(of: "markdown") == 1)
        #expect(first.count(of: "document") == 1)

        let again = counting {
            let entry = cache.entry(key, revision: 1)
            _ = entry.documents(section: 0).document(entry.markdown.blocks(Self.reply), query: "", environment: environment)
        }
        #expect(again.count(of: "markdown") == 0)
        #expect(again.count(of: "document") == 0)
        #expect(cache.holds(key, revision: 1))

        let edited = Self.reply + "\n\nOne more paragraph."
        let changed = counting {
            let entry = cache.entry(key, revision: 2)
            _ = entry.documents(section: 0).document(entry.markdown.blocks(edited), query: "", environment: environment)
        }
        #expect(changed.count(of: "markdown") == 1)
        #expect(changed.count(of: "document") == 1)
        #expect(!cache.holds(key, revision: 1))
        #expect(cache.holds(key, revision: 2))
    }

    /// Sizes belong to one document and are kept per width.
    @Test func sizesMissOnAnotherWidthOrDocument() {
        let sizes = ReplyTextSizes()
        let text = NSAttributedString(string: "A reply.")
        sizes.store(CGSize(width: 600, height: 40), of: text, width: 600)
        #expect(sizes.size(of: text, width: 600) == CGSize(width: 600, height: 40))
        #expect(sizes.size(of: text, width: 520) == nil)
        sizes.store(CGSize(width: 520, height: 60), of: text, width: 520)
        #expect(sizes.size(of: text, width: 600) == CGSize(width: 600, height: 40))
        #expect(sizes.size(of: text, width: 520) == CGSize(width: 520, height: 60))
        let rebuilt = NSAttributedString(string: "A reply.")
        #expect(sizes.size(of: rebuilt, width: 600) == nil)
    }

    /// Past the limit, the least recently used quarter goes; an entry read since stays.
    @Test func evictsTheLeastRecentlyUsedAtTheLimit() {
        let cache = TimelineRenderCache(limit: 8)
        let keys = (0..<9).map { TimelineRenderCache.Key(rowID: "row-\($0)", slot: 0) }
        for key in keys.prefix(8) { _ = cache.entry(key, revision: 1) }
        #expect(cache.count == 8)
        _ = cache.entry(keys[0], revision: 1)
        _ = cache.entry(keys[8], revision: 1)
        #expect(cache.count == 6)
        #expect(cache.holds(keys[0], revision: 1))
        #expect(cache.holds(keys[8], revision: 1))
        #expect(!cache.holds(keys[1], revision: 1))
        #expect(!cache.holds(keys[2], revision: 1))
        #expect(!cache.holds(keys[3], revision: 1))
    }

    /// A document built off the main actor from a palette is the one a row builds when drawn.
    @Test func preparedDocumentMatchesTheOneARowBuilds() async throws {
        let blocks = MarkdownBlock.parse(Self.reply)
        let palette = ReplyPalette.current(for: environment)
        let prepared = try #require(await Task.detached { ReplyDocumentBuilder.prepared(blocks, palette: palette) }.value)
        let drawn = ReplyDocumentCache().document(blocks, query: "", environment: environment)
        #expect(prepared.text.isEqual(to: drawn.text))
        #expect(prepared.codes == drawn.codes)

        let layout = ReplyTextLayout()
        layout.setText(prepared.text)
        let size = layout.size(width: 600)
        #expect(size.height > 100)
    }

    @Test func windowReservesAReplyOnceAtItsRevisionAndWidth() async throws {
        let renders = TimelineRenderCache()
        renders.palette = ReplyPalette.current(for: environment)
        let width = min(600, Theme.chatMaxWidth - 8)
        renders.replyWidth = width
        var row = try #require(timeline([Self.reply]).rows.first)
        let heights = TimelineHeights()
        func extent(_ cache: TimelineHeights, at width: CGFloat) -> TimelineExtent {
            let window = ToolPreviewWindow(items: [.row(row, footer: true)], expanded: [:],
                                           fullDetail: false, autoExpandReasoning: false)
            return cache.extent(window, width: width + 40, renders: renders)
        }

        // A late preparation can help a new window without resizing the mounted one.
        let cold = extent(heights, at: width)
        await renders.prepare([row], streaming: nil)
        let measured = try #require(renders.replyHeight(row, width: width))
        #expect(extent(heights, at: width).rows == cold.rows)
        let prepared = TimelineHeights()
        #expect(extent(prepared, at: width).height == measured + 40)
        #expect(renders.replyHeight(row, width: width / 2) == nil)
        #expect(extent(prepared, at: width / 2).height == extent(TimelineHeights(), at: width / 2).height)

        // A streamed edit keeps its ID and replaces its reservation.
        row.item = .assistantMessage(text: "Edited", messageId: nil)
        #expect(renders.replyHeight(row, width: width) == nil)
        #expect(extent(heights, at: width).height < cold.height)
    }

    /// Rows a window is about to add are walked whole: eight held replies at their end say nothing
    /// of those before them.
    @Test func pendingWalksEveryRowWhenAsked() async throws {
        let cache = TimelineRenderCache()
        cache.palette = ReplyPalette.current(for: environment)
        cache.replyWidth = 600
        let rows = timeline((0..<40).map { "Reply \($0) with **bold** text." }).rows
        await cache.prepare(Array(rows.suffix(10)), streaming: nil)
        #expect(cache.pending(rows, streaming: nil).isEmpty, "the end is held, so the walk stops there")
        #expect(cache.pending(rows, streaming: nil, whole: true).count == 30)
    }

    /// While the agent runs, the rows a window adds above the mounted ones are prepared to their last
    /// row: only the session's newest row is left to its view, and a slice above it does not hold it.
    /// The last added row sits right above the row the reader holds in place, so it is drawn at once.
    @Test func aSliceAboveTheStreamingRowIsPreparedToItsEnd() {
        let cache = TimelineRenderCache()
        let rows = timeline((0..<40).map { "Reply \($0) with **bold** text." }).rows
        let streaming = rows.last?.id
        let added = Array(rows[10..<20])
        #expect(cache.pending(added, streaming: streaming, whole: true).map(\.key.rowID) == added.reversed().map(\.id))
        #expect(cache.pending(rows, streaming: streaming).allSatisfy { $0.key.rowID != streaming })
    }

    @Test func preparationCannotReplaceANewerRevision() async {
        let cache = TimelineRenderCache()
        let key = TimelineRenderCache.Key(rowID: "changing-reply", slot: 0)
        let old = TimelineRenderCache.Pending(key: key, revision: 1, text: "| Old |\n| --- |", reply: true)
        let prepared = await Task.detached {
            TimelineRenderPreparation.prepare([old], palette: nil, width: 400)
        }.value

        let entry = cache.entry(key, revision: 2)
        let current = "| New |\n| --- |"
        _ = entry.markdown.blocks(current)
        cache.install(prepared)
        #expect(cache.holds(key, revision: 2))
        #expect(entry.markdown.holds(current))
    }

    /// The replies to prepare are found from the end: all of them the first time (up to the limit),
    /// then only what arrived, after a few lookups of replies already held.
    @Test func pendingRepliesAreTheNewOnesFromTheEnd() async throws {
        let cache = TimelineRenderCache(preparedLimit: 50)
        cache.palette = ReplyPalette.current(for: environment)
        cache.replyWidth = 600
        var rows = timeline((0..<80).map { "Reply \($0) with **bold** text." })
        let first = cache.pending(rows.rows, streaming: nil)
        #expect(first.count == 50)
        #expect(first.first?.key.rowID == rows.rows.last?.id)

        await cache.prepare(rows.rows, streaming: nil)
        #expect(cache.pending(rows.rows, streaming: nil).isEmpty)
        let last = try #require(rows.rows.last)
        guard case .assistantMessage(let text, _) = last.item else { Issue.record("Expected a reply"); return }
        let entry = cache.entry(.init(rowID: last.id, slot: 0), revision: last.revision)
        let hit = counting {
            let blocks = entry.markdown.blocks(text)
            let document = entry.documents(section: 0).document(blocks, query: "", environment: environment)
            #expect(entry.sizes(section: 0).size(of: document.text, width: 600) != nil)
        }
        #expect(hit.count(of: "markdown") == 0)
        #expect(hit.count(of: "document") == 0)

        _ = rows.applyStream(["epoch": "fixture", "seq": 80, "event": ["type": "timeline", "item":
            ["type": "assistant_message", "messageId": "reply-80", "text": "An arrived reply."]]])
        let arrived = cache.pending(rows.rows, streaming: nil)
        #expect(arrived.map(\.key.rowID) == [rows.rows.last?.id])
        // A reply still streaming at the end is left to its view.
        let streaming = rows.rows.last?.id
        #expect(cache.pending(rows.rows, streaming: streaming).isEmpty)
    }

    // MARK: Markdown tool previews

    private static func toolRow(_ id: String, _ detail: ToolCallDetail) -> TimelineRow {
        TimelineRow(id: id, turnId: nil, timestamp: nil,
                    item: .toolCall(callId: id, name: "tool", status: "completed", detail: detail, error: nil, agentMessage: nil),
                    isStreaming: false, isPending: false)
    }

    private static func toolKey(_ id: String) -> TimelineRenderCache.Key {
        .init(rowID: id, slot: TimelineRenderCache.toolMarkdownSlot)
    }

    /// Fetch, plain-text and unknown-tool output rows are prepared in the tool preview slot, with the text the
    /// preview draws; tool rows that draw no Markdown are passed over.
    @Test func pendingCoversMarkdownToolPreviewsInTheirOwnSlot() {
        let cache = TimelineRenderCache()
        let long = String(repeating: "word ", count: 2_000)
        let rows = [
            Self.toolRow("fetch", .fetch(url: "https://example.com", result: long)),
            Self.toolRow("shell", .shell(command: "ls", cwd: nil, output: "a\nb", exitCode: 0)),
            Self.toolRow("plain", .plainText(label: "Report", text: Self.reply, icon: nil)),
            Self.toolRow("output", .unknown(["output": ["content": [["type": "text", "text": "**done**"]]]])),
            Self.toolRow("no-output", .unknown(["input": ["a": "1"], "output": .null])),
        ]
        let pending = cache.pending(rows, streaming: nil)
        let rowIDs = pending.map { $0.key.rowID }
        #expect(rowIDs == ["output", "plain", "fetch"])
        let toolSlots = pending.allSatisfy { $0.key.slot == TimelineRenderCache.toolMarkdownSlot && $0.reply }
        #expect(toolSlots)
        #expect(pending.map(\.text) == ["**done**", Self.reply, String(long.prefix(ToolPreview.fetchCharacterLimit))])
    }

    /// A preview's work is found by its text: the row's status changing its revision does not prepare it again.
    @Test func aToolPreviewIsHeldByItsText() async throws {
        let cache = TimelineRenderCache()
        func call(_ status: String) -> JSONValue {
            ["type": "tool_call", "callId": "call", "name": "fetch", "status": .string(status),
             "detail": ["type": "fetch", "url": "https://example.com", "result": "Fetched **page**."]]
        }
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "fixture", "entries": [["seqStart": 0, "seqEnd": 0, "item": call("running")]],
                            "endCursor": ["seq": 0]])
        let running = try #require(timeline.rows.first)
        await cache.prepare(timeline.rows, streaming: nil)
        #expect(cache.holdsMarkdown(Self.toolKey(running.id), text: "Fetched **page**."))

        _ = timeline.applyStream(["epoch": "fixture", "seq": 1, "event": ["type": "timeline", "item": call("completed")]])
        let completed = try #require(timeline.rows.first)
        try #require(timeline.rows.count == 1 && completed.id == running.id && completed.revision != running.revision)
        #expect(cache.pending(timeline.rows, streaming: nil).isEmpty)
    }

    /// A tool preview is built in the rows' appearance and measured at the tool column's width, a reply at the
    /// reply column's, and the preview found mounting again parses, builds and measures nothing.
    @Test func toolPreviewsAreMeasuredAtTheToolWidth() async throws {
        let cache = TimelineRenderCache()
        cache.palette = ReplyPalette.current(for: environment)
        cache.replyWidth = 700
        cache.toolWidth = 420
        let tool = Self.toolRow("tool", .plainText(label: nil, text: Self.reply, icon: nil))
        let reply = timeline([Self.reply]).rows[0]
        await cache.prepare([reply, tool], streaming: nil)

        let entry = cache.entry(Self.toolKey("tool"), revision: tool.revision)
        let hit = counting {
            let blocks = entry.markdown.blocks(Self.reply)
            let document = entry.documents(section: 0).document(blocks, query: "", environment: environment)
            #expect(entry.sizes(section: 0).size(of: document.text, width: 420) != nil)
            #expect(entry.sizes(section: 0).size(of: document.text, width: 700) == nil)
        }
        #expect(hit.count(of: "markdown") == 0)
        #expect(hit.count(of: "document") == 0)

        let replyEntry = cache.entry(.init(rowID: reply.id, slot: 0), revision: reply.revision)
        let replyDocument = replyEntry.documents(section: 0).document(replyEntry.markdown.blocks(Self.reply), query: "",
                                                                      environment: environment)
        #expect(replyEntry.sizes(section: 0).size(of: replyDocument.text, width: 700) != nil)

        // A preview measured where it draws teaches the cache the tool width, and leaves the reply width alone.
        entry.sizes(section: 0).store(CGSize(width: 380, height: 90), of: entry.documents(section: 0).document(
            entry.markdown.blocks(Self.reply), query: "", environment: environment).text, width: 380)
        #expect(cache.toolWidth == 380)
        #expect(cache.replyWidth == 700)
    }

    /// Previews that ask in the same pass are prepared off the main actor and each returns once its slot holds it;
    /// one already being prepared waits for that preparation.
    @Test func previewsThatAskArePreparedTogether() async {
        let cache = TimelineRenderCache()
        cache.palette = ReplyPalette.current(for: environment)
        cache.toolWidth = 420
        let texts = (0..<6).map { "Preview \($0) with **bold** text and `code`." }
        let rows = texts.enumerated().map { Self.toolRow("ask-\($0.offset)", .plainText(label: nil, text: $0.element, icon: nil)) }
        let asks = rows.enumerated().map { index, row in
            TimelineRenderCache.Pending(key: Self.toolKey(row.id), revision: row.revision, text: texts[index], reply: true)
        }
        // The session view's walk takes the first three in hand; the previews then ask for all six.
        let walk = Task { await cache.prepare(Array(rows.prefix(3)), streaming: nil) }
        await withTaskGroup(of: Void.self) { group in
            for ask in asks { group.addTask { await cache.prepareToolMarkdown(ask) } }
        }
        await walk.value
        for ask in asks {
            #expect(cache.holdsMarkdown(ask.key, text: ask.text))
            let entry = cache.entry(ask.key, revision: ask.revision)
            let sizes = counting {
                let document = entry.documents(section: 0).document(entry.markdown.blocks(ask.text), query: "",
                                                                    environment: environment)
                #expect(entry.sizes(section: 0).size(of: document.text, width: 420) != nil)
            }
            #expect(sizes.count(of: "markdown") == 0)
            #expect(sizes.count(of: "document") == 0)
        }
    }
}
