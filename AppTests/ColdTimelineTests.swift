import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Each whole-turn response has a single user message, interspersed shell calls and distinct
/// Markdown replies. Both arms keep the encoded history on the fake daemon before the baseline.
private func orchestrationPage(_ range: Range<Int>, _: Bool) throws -> String {
    let paragraph = String(repeating: "The test measures **rows** before it compares the timings. ", count: 20)
    let table = "| Phase | Count | Result |\n| --- | --- | --- |\n| Receive | 40 | Ready |\n| Reduce | 40 | Done |"
    let entries: [JSONValue] = range.map { i in
        let item: JSONValue
        if i == 0 {
            item = ["type": "user_message", "text": "Check this run.", "messageId": .string("u-\(i)")]
        } else if i % 3 == 2 {
            item = ["type": "assistant_message", "text": .string("Run \(i)\n\n" + paragraph + "\n\n" + table)]
        } else {
            item = ["type": "tool_call", "callId": .string("tool-\(i)"), "name": "shell", "status": "completed",
                    "detail": ["type": "shell", "command": "make test", "output": "All checks passed."]]
        }
        let seq = JSONValue.number(Double(i + 1))
        return ["seqStart": seq, "seqEnd": seq, "turnId": "one",
                "timestamp": "2026-12-03T15:00:00Z", "item": item]
    }
    return try JSONValue.object([
        "direction": "tail", "epoch": "open-probe", "entries": .array(entries),
        "startCursor": ["seq": .number(Double(range.lowerBound + 1))],
        "endCursor": ["seq": .number(Double(range.upperBound))],
        "hasOlder": .bool(range.lowerBound > 0), "hasNewer": false,
    ]).serialized()
}

/// Puts cross-session events on opposite sides of the cut and a tool run across it.
private func seamPage(_ range: Range<Int>, _ whole: Bool) throws -> String {
    var page = try JSONValue.parse(orchestrationPage(range, whole)).objectValue ?? [:]
    let sender: JSONValue = ["id": "helper", "serverId": "srv_studio"]
    let entries = zip(range, page["entries"]?.arrayValue ?? []).map { index, original -> JSONValue in
        var entry = original.objectValue ?? [:]
        if index >= 7 { entry["turnId"] = "last" }
        else if index >= 4 { entry["turnId"] = "peer" }
        switch index {
        case 4, 124:
            let finished = index == 124
            let call = finished ? "peer-finished" : "peer-message"
            entry["item"] = ["type": "tool_call", "callId": .string(call), "status": "completed",
                             "agentMessage": ["event": finished ? "finished" : "message", "sender": sender, "text": "Peer reply"]]
        case 7:
            entry["item"] = ["type": "user_message", "messageId": "last-prompt", "text": "Continue the run."]
            entry["timestamp"] = "2026-12-03T14:57:00Z"
        case 83:
            entry["item"] = ["type": "tool_call", "callId": "peer-tell", "name": "shell", "status": "completed",
                             "detail": ["type": "shell", "command": "paseo-peer studio tell helper 'Hello'",
                                        "output": "已发送：studio（serverId srv_studio）"]]
        default: break
        }
        return .object(entry)
    }
    page["entries"] = .array(entries)
    return try JSONValue.object(page).serialized()
}

@Suite(.serialized) @MainActor struct ColdTimelineTests {
    @Test func firstContentInOneLongTurn() async throws {
        try #require(AppDefaults.isTesting)
        let total = 40_000
        let peer = try await Task.detached {
            try DailyUseDaemon(id: "session-open", historySize: total, wholeTurns: true,
                               epoch: "open-probe", history: orchestrationPage)
        }.value
        let host = makeHost(peer)
        let model = AppModel(testHosts: [host])
        model.destination = .inbox
        let frame = NSRect(x: 0, y: 0, width: 1320, height: 880)
        let window = offscreenWindow(contentRect: frame, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: RootView().environment(model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = frame
        defer {
            window.contentView = nil
            window.close()
            host.stop()
        }

        host.start()
        try await wait { host.state == .connected && host.childSummaries.count == 200 }
        view.layoutSubtreeIfNeeded()
        #expect(host.serverInfo?.hasFeature("wholeTurnTimeline") == true)
        let ref = AgentRef(serverId: host.id, agentId: "agent-0")
        let metrics = TimelineScrollMetrics()
        TimelineScrollMetrics.active = metrics
        defer {
            TimelineScrollMetrics.active = nil
            SessionSwitchTrace.testObserver = nil
        }

        let reduce = host.reduceTimelinePage
        var reducedEntries = 0
        var reduction = Duration.zero
        host.reduceTimelinePage = { base, page, edits, open in
            let start = ContinuousClock.now
            let timeline = await reduce(base, page, edits, open)
            reduction += start.duration(to: .now)
            reducedEntries += page["entries"]?.arrayValue?.count ?? 0
            return timeline
        }
        let start = ContinuousClock.now
        var firstContent: ContinuousClock.Instant?
        SessionSwitchTrace.testObserver = { stage in
            if stage == "contentGeometry" { firstContent = .now }
        }
        model.openRow(ref)
        try await wait {
            view.layoutSubtreeIfNeeded()
            return firstContent != nil && metrics.rows > 0
        }
        let elapsed = start.duration(to: try #require(firstContent))
        let request = try #require(await peer.timelineRequests.first)
        let rows = try #require(host.timelines[ref.agentId]).rows.count
        let bytes = await peer.timelineBytesServed
        print("COLD-OPEN total=\(total) wholeTurns=\(request["wholeTurns"]?.boolValue == true) rows=\(rows) reduced=\(reducedEntries) historyFrameBytes=\(bytes) displayVisits=\(metrics.count(of: "displayRows")) firstContent=\(elapsed) reduction=\(reduction)")
        #expect(await peer.timelineRequests.count == 1)
        #expect(request["direction"]?.stringValue == "tail")
        #expect(request["limit"]?.doubleValue == 40)
        #expect(request["projection"]?.stringValue == "projected")
        let served = await peer.timelineEntriesServed
        #expect(request["wholeTurns"] == nil)
        #expect(rows == 40 && reducedEntries == 40 && served == 40)
        #expect(metrics.count(of: "displayRows") == 80)
    }

    @Test func everyPageOfTheOpeningFixtureMatchesTheWholeTurn() async throws {
        let total = 40_000
        let (paged, whole) = try await Task.detached {
            let payload = try JSONValue.parse(orchestrationPage(0..<total, true))
            let entries = payload["entries"]?.arrayValue ?? []
            var whole = AgentTimeline()
            whole.applyPage(payload)
            var paged = AgentTimeline()
            for end in stride(from: entries.count, to: 0, by: -40) {
                let start = max(0, end - 40)
                paged.applyProjectedOlderPage([
                    "direction": end == entries.count ? "tail" : "before",
                    "epoch": "open-probe", "entries": .array(Array(entries[start..<end])),
                    "startCursor": ["seq": .number(Double(start + 1))], "endCursor": ["seq": .number(Double(end))],
                    "hasOlder": .bool(start > 0),
                ])
            }
            return (paged, whole)
        }.value
        let ids = paged.rows.map(\.id)
        #expect(ids.count == total && Set(ids).count == total)
        let ordered = ids == whole.rows.map(\.id)
        #expect(ordered)
        #expect(paged.startSeq == 1 && paged.endSeq == total && !paged.hasOlder)

        let display = DisplayItemCache()
        let pagedItems = display.items(paged, lastTurnActive: true, collapse: true, separateReasoning: false)
        let wholeItems = display.items(whole, lastTurnActive: true, collapse: true, separateReasoning: false)
        let groupedInOrder = itemIDs(pagedItems) == itemIDs(wholeItems)
        #expect(groupedInOrder)
        print("COLD-PAGING pages=\(total / 40) rows=\(ids.count) displayItems=\(pagedItems.count)")
    }

    @Test func olderPagesRestoreGroupingAndCompletedTurnFooter() async throws {
        let total = 125
        let peer = try DailyUseDaemon(id: "page-seam", historySize: total, wholeTurns: true,
                                      epoch: "open-probe", history: seamPage)
        let host = makeHost(peer)
        let agent = "agent-0"
        host.start()
        defer { host.stop() }
        try await wait { host.state == .connected }
        host.openTimeline(agent)
        defer { host.closeTimeline(agent) }
        try await wait { host.timelines[agent]?.isLoaded == true && !host.timelines.isLoading(agent) }
        let tail = try #require(host.timelines[agent])
        #expect(tail.rows.count == 40 && tail.startSeq == 86 && tail.hasOlder)
        #expect(host.agents[agent]?.status == .running)

        let display = DisplayItemCache()
        let running = display.items(tail, lastTurnActive: true, collapse: true, separateReasoning: false)
        #expect(turnFooter(in: running, for: "seq-123")?.turn == nil)
        #expect(display.itemID(drawing: "tool-tool-85") == "g-tool-tool-85")
        #expect(display.foldedCompletions.isEmpty)
        #expect(display.peerServers.isEmpty)

        let update = try DailyUseDaemon.push("agent_update", ["agent": DailyUseDaemon.agent(0, pool: peer.id, status: "idle")])
        await peer.deliver(update)
        try await wait { host.agents[agent]?.status == .idle }
        let completedTail = display.items(host.timelines[agent], lastTurnActive: false, collapse: true, separateReasoning: false)
        let footer = try #require(turnFooter(in: completedTail, for: "seq-123"))
        #expect(footer.visible && footer.turn == nil)
        #expect(completedTail.first?.id == "turn-tool-tool-85")

        // The first page crosses a tool group. The second brings in the newest prompt.
        await host.loadOlder(agent)
        let firstPage = try #require(host.timelines[agent])
        #expect(firstPage.startSeq == 46 && firstPage.rows.count == 80)
        let firstItems = display.items(firstPage, lastTurnActive: false, collapse: true, separateReasoning: false)
        #expect(turnFooter(in: firstItems, for: "seq-123")?.turn == nil)
        #expect(display.regroupedItemID("turn-tool-tool-85") == "turn-tool-tool-84")
        #expect(display.itemID(drawing: "tool-tool-85") == nil)
        #expect(display.peerServers == ["studio": "srv_studio"])
        #expect(display.foldedCompletions.isEmpty)

        await host.loadOlder(agent)
        let withPrompt = try #require(host.timelines[agent])
        #expect(withPrompt.hasOlder && withPrompt.startSeq == 6)
        let withPromptItems = display.items(withPrompt, lastTurnActive: false, collapse: true, separateReasoning: false)
        #expect(turnFooter(in: withPromptItems, for: "seq-123")?.turn?.duration == 180)
        #expect(display.foldedCompletions.isEmpty)

        await host.loadOlder(agent)
        let paged = try #require(host.timelines[agent])
        #expect(paged.rows.count == total && paged.startSeq == 1 && paged.endSeq == total && !paged.hasOlder)
        #expect(Set(paged.rows.map(\.id)).count == total)
        let requests = await peer.timelineRequests
        #expect(requests.map { $0["direction"]?.stringValue } == ["tail", "before", "before", "before"])
        #expect(requests.dropFirst().compactMap { $0["cursor"]?["seq"]?.doubleValue } == [86, 46, 6])
        #expect(requests.allSatisfy { $0["limit"]?.doubleValue == 40 && $0["wholeTurns"] == nil })
        #expect(await peer.timelineEntriesServed == total)

        // The explicit history request is the whole-turn reference and leaves the live store alone.
        let whole = try await host.fetchTimelineHistory(agent)
        #expect(await peer.timelineRequests.last?["limit"]?.doubleValue == 0)
        #expect(host.timelines[agent]?.revision == paged.revision)
        #expect(paged.rows.map(\.id) == whole.rows.map(\.id))
        #expect(paged.rows.map(\.timestamp) == whole.rows.map(\.timestamp))
        let reference = DisplayItemCache()
        for collapse in [true, false] {
            let final = display.items(paged, lastTurnActive: false, collapse: collapse, separateReasoning: false)
            let expected = reference.items(whole, lastTurnActive: false, collapse: collapse, separateReasoning: false)
            #expect(itemIDs(final) == itemIDs(expected))
            let completeFooter = try #require(turnFooter(in: final, for: "seq-123")?.turn)
            let expectedFooter = try #require(turnFooter(in: expected, for: "seq-123")?.turn)
            #expect(completeFooter.duration == 180)
            #expect(completeFooter.duration == expectedFooter.duration)
            #expect(completeFooter.text == expectedFooter.text)
            #expect(completeFooter.text.hasPrefix("Run 8\n\n"))
            #expect(completeFooter.text.contains("Run 122\n\n"))
        }
        #expect(display.foldedCompletions == ["tool-peer-finished"])
        #expect(display.peerServers == reference.peerServers)

        host.closeTimeline(agent)
        host.openTimeline(agent)
        try await wait { await peer.timelineRequests.last?["direction"]?.stringValue == "after" }
        try await wait { !host.timelines.isLoading(agent) }
        let after = try #require(await peer.timelineRequests.last)
        #expect(after["direction"]?.stringValue == "after")
        #expect(after["cursor"]?["seq"]?.doubleValue == Double(total))
        #expect(after["wholeTurns"] == nil && after["limit"] == nil)

        await host.loadFullTimeline(agent)
        let explicitLoad = try #require(await peer.timelineRequests.last)
        #expect(explicitLoad["direction"]?.stringValue == "tail")
        #expect(explicitLoad["limit"]?.doubleValue == 0 && explicitLoad["wholeTurns"] == nil)
        #expect(host.timelines[agent]?.rows.map(\.id) == whole.rows.map(\.id))
    }

    private func itemIDs(_ items: [DisplayItem]) -> [String] {
        items.flatMap { item in
            switch item {
            case .row: [item.id]
            case .group(_, let rows): [item.id] + rows.map(\.id)
            case .turnSummary(_, _, let hidden): [item.id] + itemIDs(hidden)
            }
        }
    }

    private func turnFooter(in items: [DisplayItem], for id: String) -> (visible: Bool, turn: TurnInfo?)? {
        for item in items {
            if case .row(let row, let visible, let turn) = item, row.id == id { return (visible, turn) }
        }
        return nil
    }

    private func makeHost(_ peer: DailyUseDaemon) -> HostStore {
        let host = HostStore(offer: .direct(serverId: peer.id, endpoint: "localhost:1", useTls: false, password: nil),
                             label: peer.id, clientId: "session-open", appVersion: "test")
        host.openConnection = { _, hello in
            let connection = DaemonConnection(channel: peer)
            try await connection.handshake(hello: hello, expectedServerId: peer.id)
            return connection
        }
        return host
    }

    private func wait(until ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(45)
        while !(await ready()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await ready())
    }
}
