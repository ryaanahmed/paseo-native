import Foundation
import Observation
import Synchronization
import Testing
@testable import PaseoKit

@Suite(.timeLimit(.minutes(1))) struct ConnectionRecoveryTests {
    @Test func silentTransportProbeTimesOutWithoutWaitingForAnotherFrame() async {
        let transport = RecoveryTransport()
        let connection = DaemonConnection(channel: transport)
        // 失败时主动关闭以释放旧实现悬挂的 waiter；正常超时必须在此之前自行返回。
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { await connection.close() }
        }
        let alive = await connection.probeLiveness(timeout: .milliseconds(10))
        watchdog.cancel()
        #expect(!alive)
        #expect(await !connection.isClosed)
        await connection.close()
    }

    @Test func cancelledProbeReturnsWithoutClosingHealthyConnection() async {
        let transport = RecoveryTransport()
        let connection = DaemonConnection(channel: transport)
        let probe = Task { await connection.probeLiveness(timeout: .seconds(30)) }
        _ = await transport.nextSent("ping")
        probe.cancel()
        #expect(await !probe.value)
        #expect(await !connection.isClosed)
        await connection.close()
    }

    @Test func receivedPongKeepsConnectionAlive() async throws {
        let transport = RecoveryTransport()
        let connection = try await connected(transport)
        let probe = Task { await connection.probeLiveness() }
        _ = await transport.nextSent("ping")
        await transport.deliver(["type": "pong"])
        #expect(await probe.value)
        #expect(await !connection.isClosed)
        await connection.close()
    }

    @Test(arguments: [
        ["archive_agent_request", "agent_archived"],
        ["agent_permission_response", "agent_permission_resolved"],
        ["refresh_agent_request", "status", "agent_refreshed"],
        ["import_agent_request", "status", "agent_resumed"],
        ["import_agent_request", "status", "agent_create_failed"],
    ])
    func legacyAcknowledgementsCompleteTheirRequests(fixture: [String]) async throws {
        let transport = RecoveryTransport()
        let connection = try await connected(transport)
        let request = Task { try await connection.request(fixture[0], timeout: .seconds(2)) }
        let sent = try #require(await transport.nextSent(fixture[0]))
        await transport.reply(to: sent, type: "status", payload: ["status": "daemon_config_changed"])
        let payload: [String: JSONValue] = fixture.count == 3 ? ["status": .string(fixture[2])] : [:]
        await transport.reply(to: sent, type: fixture[1], payload: payload)

        let reply = try await request.value
        #expect(reply["type"]?.stringValue == fixture[1])
        if fixture.count == 3 { #expect(reply["payload"]?["status"]?.stringValue == fixture[2]) }
        var events = connection.events.makeAsyncIterator()
        #expect(await events.next()?["payload"]?["status"]?.stringValue == "daemon_config_changed")
        await connection.close()
    }

    @Test func foregroundTimeoutClosesStaleConnectionAndFinishesEvents() async {
        let transport = RecoveryTransport()
        let connection = DaemonConnection(channel: transport)
        await connection.validateOnForeground(timeout: .milliseconds(10))
        #expect(await connection.isClosed)
        var events = connection.events.makeAsyncIterator()
        #expect(await events.next() == nil)
    }

    @Test func foregroundPongPreservesWorkingConnection() async throws {
        let transport = RecoveryTransport()
        let connection = try await connected(transport)
        let check = Task { await connection.validateOnForeground() }
        let request = try #require(await transport.nextSent("ping"))
        #expect(request["clientSentAt"]?.doubleValue?.rounded() == request["clientSentAt"]?.doubleValue)
        await transport.reply(to: request, type: "pong")
        await check.value
        #expect(await !connection.isClosed)
        await connection.close()
    }

    /// 回归：回到前台时正在收大响应，ping 回复排在后面；期间收到别的帧就说明连接活着，不能误断。
    @Test func foregroundCheckTreatsOtherInboundFramesAsAlive() async throws {
        let transport = RecoveryTransport()
        let connection = try await connected(transport)
        let check = Task { await connection.validateOnForeground(timeout: .seconds(20)) }
        _ = try #require(await transport.nextSent("ping"))
        await transport.deliver(["type": "session", "message": ["type": "agent_update", "payload": [:]]])
        await check.value
        #expect(await !connection.isClosed)
        await connection.close()
    }

    @Test @MainActor func disconnectedHistoryDoesNotBecomePermanentLoadError() async throws {
        let transport = RecoveryTransport()
        let connection = try await connected(transport)
        let host = makeHost()
        host.connection = connection
        let load = Task { await host.catchUp("agent", connection) }
        _ = await transport.nextSent("fetch_agent_timeline_request")
        await transport.abort()
        await load.value
        #expect(await connection.isClosed)
        #expect(host.timelines.loadError("agent") == nil)
        #expect(!host.timelines.isLoading("agent"))
        #expect(host.timelines["agent"] == nil)
    }

    @Test @MainActor func newConnectionLoadsWhileOldRequestIsStillFinishing() async throws {
        let oldTransport = RecoveryTransport()
        let old = try await connected(oldTransport)
        let host = makeHost()
        host.connection = old
        let oldLoad = Task { await host.catchUp("agent", old) }
        let oldRequest = try #require(await oldTransport.nextSent("fetch_agent_timeline_request"))

        let transport = RecoveryTransport()
        let current = try await connected(transport)
        host.connection = current
        let load = Task { await host.catchUp("agent", current) }
        let request = try #require(await transport.nextSent("fetch_agent_timeline_request"))
        await oldTransport.reply(to: oldRequest, type: "rpc_error", payload: ["error": "旧连接请求失败"])
        await oldLoad.value
        #expect(host.timelines.loadError("agent") == nil)
        await transport.reply(to: request, type: "fetch_agent_timeline_response", payload: [
            "direction": "tail", "epoch": "new", "entries": [], "hasOlder": false, "hasNewer": false,
        ])
        await load.value
        #expect(host.timelines["agent"]?.epoch == "new")
        #expect(host.timelines.loadError("agent") == nil)
        await old.close()
        await current.close()
    }

    @Test @MainActor func realHistoryErrorRemainsVisibleAndSuccessfulRetryClearsIt() async throws {
        let transport = RecoveryTransport()
        let connection = try await connected(transport)
        let host = makeHost()
        host.connection = connection
        let load = Task { await host.catchUp("agent", connection) }
        let request = try #require(await transport.nextSent("fetch_agent_timeline_request"))
        await transport.reply(to: request, type: "rpc_error", payload: ["error": "历史读取失败"])
        await load.value
        #expect(host.timelines.loadError("agent")?.contains("历史读取失败") == true)

        let retry = Task { await host.catchUp("agent", connection) }
        let retryRequest = try #require(await transport.nextSent("fetch_agent_timeline_request"))
        await transport.reply(to: retryRequest, type: "fetch_agent_timeline_response", payload: ["epoch": "ok", "entries": []])
        await retry.value
        #expect(host.timelines.loadError("agent") == nil)
        #expect(host.timelines["agent"]?.isLoaded == true)
        await connection.close()
    }

    @Test @MainActor func newerOpenWinsOverAnUnpublishedHistoryBuild() async throws {
        let transport = RecoveryTransport()
        let connection = try await connected(transport)
        let host = makeHost()
        host.connection = connection
        host.openTimeline("agent")
        let build = pauseFirstHistoryBuild(on: host)
        defer { build.release.finish() }

        let oldLoad = Task { await host.catchUp("agent", connection) }
        let oldRequest = try #require(await transport.nextSent("fetch_agent_timeline_request"))
        await transport.reply(to: oldRequest, type: "fetch_agent_timeline_response", payload: ["epoch": "old", "entries": []])
        for await _ in build.started {}

        host.closeTimeline("agent")
        host.openTimeline("agent")
        let newLoad = Task { await host.catchUp("agent", connection) }
        let newRequest = try #require(await transport.nextSent("fetch_agent_timeline_request"))
        await transport.reply(to: newRequest, type: "fetch_agent_timeline_response", payload: ["epoch": "new", "entries": []])
        await newLoad.value
        #expect(host.timelines["agent"]?.epoch == "new")

        build.release.finish()
        await oldLoad.value
        #expect(host.timelines["agent"]?.epoch == "new")
        #expect(!host.timelines.isLoading("agent"))
        await connection.close()
    }

    @Test @MainActor func framesAndLocalEditsDuringHistoryBuildSurvivePublication() async throws {
        let transport = RecoveryTransport()
        let connection = try await connected(transport)
        let host = makeHost()
        host.connection = connection
        host.openTimeline("agent")
        let build = pauseFirstHistoryBuild(on: host)
        defer { build.release.finish() }

        let load = Task { await host.catchUp("agent", connection) }
        let request = try #require(await transport.nextSent("fetch_agent_timeline_request"))
        await transport.reply(to: request, type: "fetch_agent_timeline_response", payload: [
            "epoch": "open", "startCursor": ["seq": 1], "endCursor": ["seq": 2], "entries": [
                ["seqStart": 1, "seqEnd": 1, "item": ["type": "user_message", "messageId": "first", "text": "prompt"]],
                ["seqStart": 2, "seqEnd": 2, "item": ["type": "assistant_message", "text": "answer"]],
            ],
        ])
        for await _ in build.started {}

        let send = Task { try await host.send("next", to: "agent", steer: true, messageID: "next") }
        let sendRequest = try #require(await transport.nextSent("send_agent_message_request"))
        await transport.reply(to: sendRequest, type: "send_agent_message_response", payload: ["accepted": true])
        try await send.value
        let tool: JSONValue = ["type": "tool_call", "callId": "lookup", "status": "completed"]
        await host.handleTimelineEvents([historyFrame(2, ["type": "assistant_message", "text": "duplicate"]),
                                         historyFrame(3, ["type": "user_message", "messageId": "next", "text": "next"])])
        await host.handleTimelineEvents([historyFrame(4, tool), historyFrame(5, ["type": "assistant_message", "text": "done"])])
        #expect(host.timelines["agent"]?.rows.map(\.id) == ["next"])
        #expect(host.timelines["agent"]?.rows.first?.isPending == true)
        let sentAt = try #require(host.timelines["agent"]?.rows.first?.timestamp)

        build.release.finish()
        await load.value
        let timeline = try #require(host.timelines["agent"])
        #expect(timeline.endSeq == 5)
        #expect(timeline.rows.map(\.id) == ["first", "seq-2", "next", "tool-lookup", "seq-5"])
        #expect(timeline.rows.allSatisfy { !$0.isPending })
        #expect(timeline.rows.first(where: { $0.id == "next" })?.timestamp == sentAt)
        if case .assistantMessage(let text, _) = timeline.rows.first(where: { $0.id == "seq-2" })?.item { #expect(text == "answer") }
        else { Issue.record("Expected the projected answer") }
        await connection.close()
    }

    @Test @MainActor func epochChangeDuringHistoryBuildSkipsObsoletePublication() async throws {
        let transport = RecoveryTransport()
        let connection = try await connected(transport)
        let host = makeHost()
        host.connection = connection
        host.openTimeline("agent")
        let build = pauseFirstHistoryBuild(on: host)
        defer { build.release.finish() }

        let load = Task { await host.catchUp("agent", connection) }
        let request = try #require(await transport.nextSent("fetch_agent_timeline_request"))
        await transport.reply(to: request, type: "fetch_agent_timeline_response", payload: [
            "epoch": "old", "endCursor": ["seq": 10], "entries": [],
        ])
        for await _ in build.started {}
        let published = Atomic(false)
        withObservationTracking {
            _ = host.timelines["agent"]
        } onChange: {
            published.store(true, ordering: .relaxed)
        }
        await host.handleTimelineEvents([historyFrame(1, ["type": "assistant_message", "text": "new"]),
                                         historyFrame(2, ["type": "assistant_message", "text": " reply"])])
        build.release.finish()
        await load.value

        let tail = try #require(await transport.nextSent("fetch_agent_timeline_request"))
        #expect(tail["direction"] == "tail")
        let publishedObsoleteHistory = published.load(ordering: .relaxed)
        #expect(!publishedObsoleteHistory)
        await transport.reply(to: tail, type: "fetch_agent_timeline_response", payload: [
            "epoch": "open", "startCursor": ["seq": 1], "endCursor": ["seq": 1], "entries": [
                ["seqStart": 1, "seqEnd": 1, "item": ["type": "assistant_message", "text": "new"]],
            ],
        ])
        try await waitForTimeline(host, epoch: "open", seq: 2)
        let row = try #require(host.timelines["agent"]?.rows.first)
        if case .assistantMessage(let text, _) = row.item { #expect(text == "new reply") }
        else { Issue.record("Expected the replayed reply") }
        await connection.close()
    }

    private func historyFrame(_ seq: Int, _ item: JSONValue) -> JSONValue {
        ["agentId": "agent", "seq": .number(Double(seq)), "epoch": "open",
         "event": ["type": "timeline", "item": item]]
    }

    // Park a completed build before it returns to catch-up, with no timing dependency.
    @MainActor private func pauseFirstHistoryBuild(on host: HostStore)
        -> (started: AsyncStream<Void>, release: AsyncStream<Void>.Continuation) {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let reduce = host.reduceTimelinePage
        host.reduceTimelinePage = { [weak host] timeline, page, edits, open in
            host?.reduceTimelinePage = reduce
            let result = await reduce(timeline, page, edits, open)
            signal.finish()
            for await _ in resume {}
            return result
        }
        return (started, release)
    }

    @Test @MainActor func timelineBatchesMatchSingleFramesAcrossRecovery() async throws {
        let single = try await timelineThroughRecovery(batched: false)
        let batched = try await timelineThroughRecovery(batched: true)
        try #require(batched.count == single.count)
        for (batch, reference) in zip(batched, single) {
            #expect(batch.startCursor == reference.startCursor)
            #expect(batch.endCursor == reference.endCursor)
            #expect(batch.hasOlder == reference.hasOlder)
            #expect(batch.backgroundTaskEnds == reference.backgroundTaskEnds)
            #expect(batch.rows.map(\.id) == reference.rows.map(\.id))
            #expect(batch.rows.map(\.turnId) == reference.rows.map(\.turnId))
            #expect(batch.rows.map(\.isStreaming) == reference.rows.map(\.isStreaming))
            #expect(batch.rows.map(\.isPending) == reference.rows.map(\.isPending))
            #expect(batch.rows.map { String(reflecting: $0.item) } == reference.rows.map { String(reflecting: $0.item) })
        }
    }

    @Test func timelineBarrierDeliversReceivedFramesBeforeOptimisticEdit() async throws {
        let transport = RecoveryTransport()
        let connection = try await connected(transport)
        await connection.batchTimelineEvents()
        let ping = Task { try await connection.request("ping", timeout: .seconds(2)) }
        let request = try #require(await transport.nextSent("ping"))
        await transport.deliver(["type": "session", "message": [
            "type": "agent_stream", "payload": ["agentId": "agent", "seq": 1],
        ]])
        await transport.reply(to: request, type: "pong")
        _ = try await ping.value

        let drain = Task { await connection.drainTimelineEvents() }
        var events = connection.events.makeAsyncIterator()
        let batch = try #require(await events.next()?.arrayValue)
        #expect(batch.map { $0["seq"] } == [1])
        let barrier = try #require(await events.next()?.stringValue)
        await connection.acknowledgeTimelineBarrier(barrier)
        await drain.value
        await connection.close()
    }

    @MainActor private func timelineThroughRecovery(batched: Bool) async throws -> [AgentTimeline] {
        let transport = RecoveryTransport()
        let connection = try await connected(transport)
        let host = makeHost()
        host.connection = connection
        host.openTimeline("agent")
        let user: JSONValue = ["type": "user_message", "messageId": "first", "text": "prompt"]
        let tool: JSONValue = ["type": "tool_call", "callId": "lookup", "status": "completed"]
        func text(_ body: String) -> JSONValue { ["type": "assistant_message", "text": .string(body)] }
        func frame(_ seq: Int, _ item: JSONValue, epoch: String = "old") -> JSONValue {
            ["agentId": "agent", "seq": .number(Double(seq)), "epoch": .string(epoch),
             "event": ["type": "timeline", "turnId": "turn", "item": item]]
        }
        func entry(_ seq: Int, _ item: JSONValue) -> JSONValue {
            ["seqStart": .number(Double(seq)), "seqEnd": .number(Double(seq)), "turnId": "turn", "item": item]
        }
        func page(_ epoch: String, _ direction: String, _ end: Int, _ entries: [JSONValue]) -> [String: JSONValue] {
            ["direction": .string(direction), "epoch": .string(epoch), "startCursor": ["seq": 1],
             "endCursor": ["seq": .number(Double(end))], "entries": .array(entries)]
        }
        var initial = AgentTimeline()
        initial.applyPage(.object(page("old", "tail", 1, [entry(1, user)])))
        host.timelines["agent"] = initial
        func deliver(_ frames: [JSONValue]) async {
            if batched { await host.handleTimelineEvents(frames) }
            else { for frame in frames { await host.handleTimelineEvents([frame]) } }
        }
        await deliver([frame(2, text("before ")), frame(3, text("gap")), frame(5, tool), frame(6, text("after tool"))])
        let gap = try #require(await transport.nextSent("fetch_agent_timeline_request"))
        #expect(gap["cursor"]?["seq"] == 3)
        await transport.reply(to: gap, type: "fetch_agent_timeline_response", payload: page("old", "after", 4, [entry(4, text("missing"))]))
        try await waitForTimeline(host, epoch: "old", seq: 6)
        let gapRecovered = try #require(host.timelines["agent"])
        #expect(gapRecovered.rows.map(\.id) == ["first", "seq-2", "seq-4", "tool-lookup", "seq-6"])

        // A rewind invalidates the old history. A send while its tail request is blocked
        // must retain its optimistic row until the streamed echo confirms it.
        host.reloadTimeline("agent")
        let replacement = try #require(await transport.nextSent("fetch_agent_timeline_request"))
        #expect(replacement["direction"] == "tail")
        let send = Task { try await host.send("pending", to: "agent", steer: true, messageID: "pending") }
        let request = try #require(await transport.nextSent("send_agent_message_request"))
        await transport.reply(to: request, type: "send_agent_message_response", payload: ["accepted": true])
        try await send.value
        let echo: JSONValue = ["type": "user_message", "messageId": "pending", "text": "pending"]
        await deliver([frame(2, echo, epoch: "replacement"), frame(3, text("new "), epoch: "replacement")])
        await transport.reply(to: replacement, type: "fetch_agent_timeline_response",
                              payload: page("replacement", "tail", 1, [entry(1, user)]))
        try await waitForTimeline(host, epoch: "replacement", seq: 3)
        let replaced = try #require(host.timelines["agent"])
        #expect(replaced.rows.map(\.isPending) == [false, false, false])

        // The old socket ends with stream frames queued, before another push can flush them.
        // The reconnect response overlaps them, then appends the missed tool update.
        if batched { await connection.batchTimelineEvents() }
        await transport.deliverThenAbort([
            frame(4, text("reply"), epoch: "replacement"),
            frame(5, tool, epoch: "replacement"),
        ])
        for await message in connection.events {
            await host.handleTimelineEvents(message.arrayValue ?? message["payload"].map { [$0] } ?? [])
        }
        let disconnected = try #require(host.timelines["agent"])
        #expect(disconnected.endSeq == 5)
        let nextTransport = RecoveryTransport()
        let next = try await connected(nextTransport)
        host.connection = next
        let reconnect = Task { await host.catchUp("agent", next) }
        let resume = try #require(await nextTransport.nextSent("fetch_agent_timeline_request"))
        #expect(resume["cursor"]?["seq"] == 5)
        let updatedTool: JSONValue = ["type": "tool_call", "callId": "lookup", "status": "failed"]
        await deliver([frame(5, tool, epoch: "replacement"), frame(7, text(" final"), epoch: "replacement")])
        await nextTransport.reply(to: resume, type: "fetch_agent_timeline_response",
                                  payload: page("replacement", "after", 6, [entry(5, tool), entry(6, updatedTool)]))
        await reconnect.value
        try await waitForTimeline(host, epoch: "replacement", seq: 7)
        let reconnected = try #require(host.timelines["agent"])

        // A new epoch also forces recovery inside a batch. The frame that detected
        // the changed epoch is superseded by the fresh tail, and the suffix replays.
        await deliver([frame(8, text(" obsolete"), epoch: "replacement"),
                       frame(2, text("reset "), epoch: "new"), frame(3, text("reply"), epoch: "new")])
        let epochChange = try #require(await nextTransport.nextSent("fetch_agent_timeline_request"))
        #expect(epochChange["direction"] == "tail")
        await nextTransport.reply(to: epochChange, type: "fetch_agent_timeline_response",
                                  payload: page("new", "tail", 2, [entry(1, user), entry(2, text("reset "))]))
        try await waitForTimeline(host, epoch: "new", seq: 3)
        let final = try #require(host.timelines["agent"])
        #expect(final.rows.map(\.id) == ["first", "seq-2"])
        if case .assistantMessage(let reply, _) = final.rows.last?.item { #expect(reply == "reset reply") }
        else { Issue.record("Expected the replayed assistant row") }
        await next.close()
        return [gapRecovered, replaced, disconnected, reconnected, final]
    }

    @MainActor private func waitForTimeline(_ host: HostStore, epoch: String, seq: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while host.timelines["agent"]?.epoch != epoch || host.timelines["agent"]?.endSeq != seq {
            try #require(.now < deadline)
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func connected(_ transport: RecoveryTransport) async throws -> DaemonConnection {
        let connection = DaemonConnection(channel: transport)
        try await connection.handshake(hello: HelloOptions(clientId: "test"), expectedServerId: "test")
        return connection
    }

    @MainActor private func makeHost() -> HostStore {
        HostStore(offer: .direct(serverId: "test", endpoint: "localhost:1", useTls: false, password: nil),
                  label: "测试", clientId: "test", appVersion: "test")
    }
}

/// 用请求到达作为同步点，测试不依赖真实 daemon、网络或业务数据。
private actor RecoveryTransport: FrameTransport {
    private var incoming: [WireFrame] = []
    private var receiver: CheckedContinuation<WireFrame, Error>?
    private var closed = false
    private let sent: AsyncStream<JSONValue>
    private let sentSink: AsyncStream<JSONValue>.Continuation

    init() { (sent, sentSink) = AsyncStream.makeStream(of: JSONValue.self) }

    func send(_ frame: WireFrame) async throws {
        guard !closed else { throw TransportClosed(code: 1000, reason: "test closed") }
        guard case .text(let text) = frame else { return }
        let message = try JSONValue.parse(text)
        if message["type"]?.stringValue == "hello" {
            deliver(["type": "session", "message": ["type": "status", "payload": ["status": "server_info", "serverId": "test"]]])
        } else {
            sentSink.yield(message["message"] ?? message)
        }
    }

    func receive() async throws -> WireFrame {
        if !incoming.isEmpty { return incoming.removeFirst() }
        if closed { throw TransportClosed(code: 1000, reason: "test closed") }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }

    func close(code: Int, reason: String) async {
        closed = true
        receiver?.resume(throwing: TransportClosed(code: code, reason: reason))
        receiver = nil
        sentSink.finish()
    }

    func abort() {
        closed = true
        receiver?.resume(throwing: NSError(domain: NSPOSIXErrorDomain, code: 53))
        receiver = nil
        sentSink.finish()
    }

    func deliverThenAbort(_ payloads: [JSONValue]) {
        for payload in payloads {
            deliver(["type": "session", "message": ["type": "agent_stream", "payload": payload]])
        }
        abort()
    }

    func deliver(_ message: JSONValue) {
        let frame = WireFrame.text(try! message.serialized())
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: frame)
        } else { incoming.append(frame) }
    }

    func reply(to request: JSONValue, type: String, payload: [String: JSONValue] = [:]) {
        var payload = payload
        payload["requestId"] = request["requestId"]
        deliver(["type": "session", "message": ["type": .string(type), "payload": .object(payload)]])
    }

    func nextSent(_ type: String) async -> JSONValue? {
        for await message in sent where message["type"]?.stringValue == type { return message }
        return nil
    }
}
