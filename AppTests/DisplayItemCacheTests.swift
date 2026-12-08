import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The display-item cache updates from the row a change first touched. After every kind of change a
/// session sees, what it returns is what a full build of the same rows returns.
@Suite @MainActor struct DisplayItemCacheTests {
    private func describe(_ items: [DisplayItem]) -> [String] {
        items.flatMap { item -> [String] in
            switch item {
            case .row(let row, let footer, let turn):
                ["\(row.id)|\(row.item)|\(row.isPending)|\(row.isStreaming)|\(footer)|\(turn?.text ?? "")|\(String(describing: turn?.duration))"]
            case .group(let id, let rows): [id] + rows.map { "\($0.id)|\($0.item)|\($0.isStreaming)" }
            case .turnSummary(let id, let label, let hidden): [id, label] + describe(hidden)
            }
        }
    }

    private func history(turns: Int) -> AgentTimeline {
        var entries: [JSONValue] = []
        var seq = 0
        func add(_ item: JSONValue) {
            entries.append(["seqStart": .number(Double(seq)), "seqEnd": .number(Double(seq)), "item": item])
            seq += 1
        }
        for i in 0..<turns {
            add(["type": "user_message", "text": .string("Question \(i)"), "messageId": .string("u\(i)")])
            add(["type": "reasoning", "text": "Looking."])
            add(["type": "tool_call", "callId": .string("h\(i)"), "name": "shell", "status": "completed",
                 "detail": ["type": "shell", "command": "ls", "output": "ok", "exitCode": 0]])
            add(["type": "assistant_message", "text": .string("Answer \(i).")])
        }
        var timeline = AgentTimeline()
        timeline.applyPage(["direction": "tail", "epoch": "e", "entries": .array(entries),
                            "startCursor": ["seq": 0], "endCursor": ["seq": .number(Double(seq - 1))]])
        return timeline
    }

    /// A small deterministic generator, so a failure replays.
    private struct Generator {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    /// A jump's target is a row; the list scrolls to the item that draws it. A tool row merged into a
    /// group resolves to the group, a row drawn on its own to itself, and a row inside a folded turn
    /// to nothing, so the jump opens the history window instead.
    @Test func aRowResolvesToTheItemThatDrawsIt() throws {
        let timeline = history(turns: 4)
        let cache = DisplayItemCache()
        let expanded = cache.items(timeline, lastTurnActive: false, collapse: false, separateReasoning: false)
        let group = try #require(expanded.first { if case .group = $0 { true } else { false } })
        guard case .group(_, let rows) = group else { return }
        for row in rows { #expect(cache.itemID(drawing: row.id) == group.id) }
        #expect(cache.itemID(drawing: "u2") == "u2")
        #expect(cache.itemID(drawing: "no-such-row") == nil)

        let folded = DisplayItemCache()
        _ = folded.items(timeline, lastTurnActive: false, collapse: true, separateReasoning: false)
        #expect(folded.itemID(drawing: rows[0].id) == nil)
    }

    /// What a wider window adds, above or below the mounted one, without mounting either.
    @Test func aWiderWindowsAddedRowsAreTheItemsOutsideTheMountedOne() {
        let timeline = history(turns: 40)
        let cache = DisplayItemCache()
        let items = cache.items(timeline, lastTurnActive: false, collapse: false, separateReasoning: false)
        #expect(items.count >= 70)
        let list = cache.list()
        func rowIDs(_ range: Range<Int>) -> [String] {
            items[range].compactMap { item -> String? in if case .row(let row, _, _) = item { row.id } else { nil } }
        }
        let mounted = TimelineWindow(firstID: list.id(30), count: 20)
        let earlier = TimelineWindow(firstID: list.id(10), count: 40)
        let later = TimelineWindow(firstID: list.id(30), count: 40)
        #expect(cache.rows(addedBy: earlier, to: mounted).map(\.id) == rowIDs(10..<30))
        #expect(cache.rows(addedBy: later, to: mounted).map(\.id) == rowIDs(50..<70))
        // Sharing nothing: every row of the new window.
        let apart = TimelineWindow(firstID: list.id(0), count: 10)
        #expect(cache.rows(addedBy: apart, to: mounted).map(\.id) == rowIDs(0..<10))
        #expect(cache.mountedRange == 0..<0, "nothing is mounted by asking")
    }

    @Test func incrementalUpdateMatchesTheFullBuild() {
        var timeline = history(turns: 20)
        var seq = 80
        var generator = Generator(state: 7)
        var callIDs: [String] = []
        var pending: [String] = []
        var active = true
        var collapse = true
        var separateReasoning = false
        let cache = DisplayItemCache()
        var checks = 0

        func stream(_ item: JSONValue) {
            _ = timeline.applyStream(["epoch": "e", "seq": .number(Double(seq)), "event": ["type": "timeline", "item": item]])
            seq += 1
        }

        // Three windows kept across changes, as a session view keeps its own: the tail, one attached
        // from the middle, and one detached around an item. Each is moved now and then.
        var windows: [TimelineWindow] = []
        var windowGenerator = Generator(state: 13)
        func checkMounted(_ items: [DisplayItem], _ step: Int) {
            let list = cache.list()
            if windows.isEmpty || windowGenerator.next(40) == 0 {
                windows = [.tail(in: list),
                           TimelineWindow(firstID: items.isEmpty ? nil : items[items.count / 2].id, count: nil),
                           .around(items.count / 3, in: list)]
            }
            for window in windows {
                let expected = Array(items[window.range(in: list)])
                #expect(describe(cache.mounted(window)) == describe(expected), "step \(step), window \(window)")
                #expect(cache.mountedRange == window.range(in: list), "step \(step)")
            }
            // A second read of the same window and items makes no new slice.
            #if DEBUG
            let remakes = cache.mountedRemakes
            _ = cache.mounted(windows[2])
            #expect(cache.mountedRemakes == remakes, "step \(step)")
            #endif
            // The index agrees with a linear search, for the ends, the middle, one random id and one absent.
            var probes = ["absent-\(step)"]
            if !items.isEmpty {
                probes += [items[0].id, items[items.count - 1].id, items[items.count / 2].id,
                           items[windowGenerator.next(items.count)].id]
            }
            for id in probes {
                let index = cache.index(of: id)
                let linear = items.firstIndex { $0.id == id }
                #expect((index == nil) == (linear == nil), "step \(step), \(id)")
                if let index { #expect(items[index].id == id, "step \(step), \(id)") }
            }
        }

        func check(_ step: Int, _ operation: Int) {
            checks += 1
            let actual = cache.items(timeline, lastTurnActive: active, collapse: collapse, separateReasoning: separateReasoning)
            let expected = DisplayItem.build(timeline.rows, lastTurnActive: active, collapse: collapse,
                                             separateReasoning: separateReasoning, hasOlder: timeline.hasOlder)
            #expect(describe(actual) == describe(expected), "step \(step), operation \(operation)")
            #expect(cache.foldedCompletions == DisplayItemCache.foldedCompletions(timeline.rows), "step \(step)")
            #expect(cache.peerServers == DisplayItemCache.peerServers(timeline.rows), "step \(step)")
            checkMounted(actual, step)
        }

        // Pages, as a session meets them: older history above the loaded rows, a catch-up after them,
        // and a fresh tail. Older entries take sequence numbers below every loaded one.
        var olderSeq = 0
        func olderPage(_ step: Int, moving movedCallID: String?, hasOlder: Bool) {
            var entries: [JSONValue] = []
            for i in 0..<10 {
                entries.append(["type": "user_message", "text": .string("Earlier \(step).\(i)"), "messageId": .string("o\(step).\(i)")])
                entries.append(["type": "reasoning", "text": "Earlier thought."])
                let callID = i == 7 ? movedCallID ?? "oc\(step).\(i)" : "oc\(step).\(i)"
                entries.append(["type": "tool_call", "callId": .string(callID), "name": "shell", "status": "completed",
                                "detail": ["type": "shell", "command": "ls", "output": "ok", "exitCode": 0]])
                entries.append(["type": "assistant_message", "text": .string("Earlier answer \(step).\(i).")])
            }
            let start = olderSeq - entries.count
            olderSeq = start
            let page: JSONValue = ["direction": "before", "epoch": "e", "hasOlder": .bool(hasOlder),
                                   "startCursor": ["seq": .number(Double(start))],
                                   "entries": .array(entries.enumerated().map { offset, item -> JSONValue in
                                       ["seqStart": .number(Double(start + offset)), "seqEnd": .number(Double(start + offset)), "item": item]
                                   })]
            if movedCallID == nil { timeline.applyPage(page) } else { timeline.applyProjectedOlderPage(page) }
        }
        func newerPage(_ step: Int, direction: String, count: Int) {
            var entries: [JSONValue] = []
            let start = direction == "tail" ? seq + 1_000 : seq
            for i in 0..<count {
                let item: JSONValue
                switch i % 7 {
                case 0: item = ["type": "user_message", "text": .string("Caught up \(step).\(i)"), "messageId": .string("a\(step).\(i)")]
                case 1, 4:
                    item = ["type": "tool_call", "callId": .string("ac\(step).\(i)"), "name": "shell", "status": "completed",
                            "detail": ["type": "shell", "command": "make", "output": "ok", "exitCode": 0]]
                case 2: item = ["type": "reasoning", "text": .string("Catching up \(i).")]
                case 3 where !callIDs.isEmpty:
                    // A tool call from earlier in the session finishes inside the page.
                    item = ["type": "tool_call", "callId": .string(callIDs[generator.next(callIDs.count)]), "name": "shell",
                            "status": "completed", "detail": ["type": "shell", "command": "make", "output": "late", "exitCode": 0]]
                default: item = ["type": "assistant_message", "text": .string("Reply \(step).\(i).")]
                }
                entries.append(["seqStart": .number(Double(start + i)), "seqEnd": .number(Double(start + i)), "item": item])
            }
            // A tail page says older history sits above it; an after page leaves that as it was.
            timeline.applyPage(["direction": .string(direction), "epoch": "e", "entries": .array(entries), "hasOlder": true,
                                "startCursor": ["seq": .number(Double(start))],
                                "endCursor": ["seq": .number(Double(start + count - 1))]])
            seq = start + count
        }

        func operate(_ step: Int) -> Int {
            let operation = generator.next(16)
            switch operation {
            case 0, 1:
                stream(["type": "assistant_message", "text": .string("chunk \(step) ")])
            case 2:
                stream(["type": "reasoning", "text": .string("thought \(step) ")])
            case 3:
                let id = "c\(step)"
                callIDs.append(id)
                stream(["type": "tool_call", "callId": .string(id), "name": "shell", "status": "running",
                        "detail": ["type": "shell", "command": .string("make \(step)")]])
            case 4 where !callIDs.isEmpty:
                // A tool call earlier in the session finishes.
                let id = callIDs[generator.next(callIDs.count)]
                stream(["type": "tool_call", "callId": .string(id), "name": "shell", "status": "completed",
                        "detail": ["type": "shell", "command": "make", "output": .string("done \(step)"), "exitCode": 0]])
            case 5:
                stream(["type": "user_message", "text": .string("Next \(step)"), "messageId": .string("n\(step)")])
            case 6:
                stream(["type": "tool_call", "callId": .string("img\(step)"), "name": "Read", "status": "completed",
                        "detail": ["type": "read", "filePath": .string("/tmp/shot-\(step).png")]])
            case 7:
                // The image a read returns, echoed as a reply; replies that follow may join it.
                stream(["type": "assistant_message",
                        "text": .string("![Image](file:///tmp/paseo-attachments-\(step)/a.png)")])
            case 8:
                let event = generator.next(3) == 0 ? "finished" : "message"
                stream(["type": "tool_call", "callId": .string("m\(step)"), "name": "paseo", "status": "completed",
                        "detail": .null,
                        "agentMessage": ["event": .string(event), "sender": ["id": .string("helper\(generator.next(2))"), "serverId": "studio"],
                                         "text": "Result"]])
            case 9:
                stream(["type": "tool_call", "callId": .string("t\(step)"), "name": "Bash", "status": "completed",
                        "detail": ["type": "shell", "command": "paseo-peer studio tell cfcc721 \"ok\"",
                                   "output": .string("Queued\n已发送：studio（serverId srv_\(step)）"), "exitCode": 0]])
            case 10:
                let id = "p\(step)"
                pending.append(id)
                timeline.appendPendingUserMessage(text: "Sent \(step)", messageId: id, timestamp: Date())
            case 11 where !pending.isEmpty:
                timeline.dropPendingUserMessage(pending.removeLast())
            case 12 where !pending.isEmpty:
                // The daemon confirms a sent message in place.
                let id = pending.removeFirst()
                stream(["type": "user_message", "text": "Sent", "messageId": .string(id)])
            case 13:
                active.toggle()
            case 14 where generator.next(8) == 0:
                if generator.next(2) == 0 { collapse.toggle() } else { separateReasoning.toggle() }
            default:
                stream(["type": "compaction", "status": "completed"])
            }
            return operation
        }

        check(-1, -1)
        for step in 0..<1_500 {
            // Every 50 steps, one of the changes the change record cannot place in the last turn.
            if step % 50 == 25 {
                let kind = (step / 50) % 6
                switch kind {
                case 0:
                    olderPage(step, moving: nil, hasOlder: true)
                case 1:
                    // The page holds a tool call a live row already drew; the row moves up into the page.
                    let tools = timeline.rows.compactMap { row -> String? in
                        if case .toolCall(let callID, _, _, _, _, _) = row.item { callID } else { nil }
                    }
                    olderPage(step, moving: tools.isEmpty ? nil : tools[generator.next(tools.count)], hasOlder: true)
                case 2:
                    newerPage(step, direction: "after", count: 200)
                case 3:
                    // More stream events than the change record keeps, with no read between.
                    for burst in 0..<200 { _ = operate(step * 1_000 + burst) }
                case 4:
                    newerPage(step, direction: "tail", count: 60)
                default:
                    // The page reaches the start of history.
                    olderPage(step, moving: nil, hasOlder: false)
                }
                check(step, 100 + kind)
                continue
            }
            let operation = operate(step)
            // The view does not read every revision.
            if generator.next(3) != 0 { check(step, operation) }
        }
        #expect(checks > 900)
    }

    /// Once a session is drawn, a streamed chunk or an appended row walks the rows of its own group
    /// and the events after the change, not the session.
    @Test func appendingWalksTheTailOnly() {
        var timeline = history(turns: 1_000)
        let cache = DisplayItemCache()
        _ = cache.items(timeline, lastTurnActive: true, collapse: true, separateReasoning: false)
        var seq = 4_000
        func countRows(_ item: JSONValue) -> Int {
            _ = timeline.applyStream(["epoch": "e", "seq": .number(Double(seq)), "event": ["type": "timeline", "item": item]])
            seq += 1
            let metrics = TimelineScrollMetrics()
            TimelineScrollMetrics.active = metrics
            defer { TimelineScrollMetrics.active = nil }
            _ = cache.items(timeline, lastTurnActive: true, collapse: true, separateReasoning: false)
            #expect(metrics.count(of: "revisionsCompared") == 0, "an append compares no row revisions")
            return metrics.count(of: "displayRows")
        }
        let counts = [
            countRows(["type": "assistant_message", "text": " more"]),
            countRows(["type": "tool_call", "callId": "new", "name": "shell", "status": "running",
                       "detail": ["type": "shell", "command": "ls"]]),
            countRows(["type": "assistant_message", "text": "A reply."]),
            countRows(["type": "user_message", "text": "Another question", "messageId": "next"]),
        ]
        #expect(timeline.rows.count > 4_000)
        #expect(counts.allSatisfy { $0 <= 12 }, "rows walked per change \(counts)")
    }
}
