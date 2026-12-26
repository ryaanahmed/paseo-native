// One connection to a daemon: transport, app hello, request/response correlation,
// server-push events and liveness pings. Reconnect policy lives a layer above.
// See docs/protocol/01-connection.md §4–§6.

import Foundation

public enum DaemonConnectionError: Error, CustomStringConvertible {
    case rejected(reason: String)
    case serverIdMismatch(expected: String, actual: String)
    case rpc(requestType: String, code: String?, message: String)
    case timeout(String)
    case closed(String)

    public var description: String {
        switch self {
        case .rejected(let r): "daemon rejected hello: \(r)"
        case .serverIdMismatch(let e, let a): "server id mismatch: expected \(e), got \(a)"
        case .rpc(let t, let c, let m): "\(t) failed\(c.map { " [\($0)]" } ?? ""): \(m)"
        case .timeout(let what): "timed out: \(what)"
        case .closed(let why): "connection closed: \(why)"
        }
    }

    /// Wrong or missing password: retrying won't help.
    public var isAuthFailure: Bool {
        if case .rejected(let r) = self { return r == "password_required" || r == "incorrect_password" }
        return false
    }
}

public struct ServerInfo: Sendable {
    public let raw: JSONValue
    public var serverId: String { raw["serverId"]?.stringValue ?? "" }
    public var hostname: String? { raw["hostname"]?.stringValue }
    public var version: String? { raw["version"]?.stringValue }
    public var features: [String: JSONValue] { raw["features"]?.objectValue ?? [:] }
    public func hasFeature(_ name: String) -> Bool { features[name]?.boolValue == true }
}

public struct HelloOptions: Sendable {
    public var clientId: String
    public var password: String?
    public var appVersion: String
    /// Only advertise what the client actually handles: the daemon gates new message shapes on these.
    public var capabilities: [String: JSONValue]

    public init(clientId: String, password: String? = nil, appVersion: String = "0.1.0",
                capabilities: [String: JSONValue] = ["hello_rejection": true]) {
        self.clientId = clientId
        self.password = password
        self.appVersion = appVersion
        self.capabilities = capabilities
    }
}

public actor DaemonConnection {
    public nonisolated let events: AsyncStream<JSONValue>
    public private(set) var serverInfo: ServerInfo?
    /// Whether the relay channel negotiated binary ciphertext frames (always false for direct hosts).
    public nonisolated let binaryCiphertext: Bool
    /// Whether a relay-paired host answered the direct handshake on loopback.
    public nonisolated let isLocal: Bool

    /// The E2EE relay channel, or the bare socket for direct hosts.
    private let channel: any FrameTransport
    private let eventSink: AsyncStream<JSONValue>.Continuation
    private var batchesTimelineEvents = false
    private var timelineEvents: [JSONValue] = []
    private var timelineEventTimer: Task<Void, Never>?
    private var timelineBarriers: [String: CheckedContinuation<Void, Never>] = [:]
    private struct PendingRequest {
        let type: String
        let continuation: CheckedContinuation<JSONValue, Error>
        let open: SessionOpenPhases.Request?
    }
    private var pending: [String: PendingRequest] = [:]
    private var pendingOpenResponses = 0
    // Only callers persisting a reply retain its original frame, through request completion.
    private var responseFrames: [String: Data] = [:]

    func requestWithFrame(_ type: String, _ params: [String: JSONValue], timeout: Duration) async throws -> (JSONValue, Data?) {
        let id = UUID().uuidString.lowercased()
        responseFrames[id] = Data()
        defer { responseFrames[id] = nil }
        let response = try await request(type, params, timeout: timeout, requestId: id)
        return (response, responseFrames[id])
    }

    /// Streaming RPCs: `….update` messages sharing the request id before the final response.
    private var updateHandlers: [String: @Sendable (JSONValue) -> Void] = [:]
    private func isResponse(_ type: String, status: String?, to request: String) -> Bool {
        if type == "rpc_error" { return true }
        // These acknowledgements share message types with pushed events.
        switch request {
        case "archive_agent_request":
            return type == "agent_archived"
        case "agent_permission_response":
            return type == "agent_permission_resolved"
        case "refresh_agent_request":
            return type == "status" && status == "agent_refreshed"
        case "import_agent_request":
            return type == "status" && (status == "agent_resumed" || status == "agent_create_failed")
        default:
            return type == "pong" || type.hasSuffix("_response") || type.hasSuffix(".response") || type.hasSuffix("/response")
        }
    }

    /// App-level binary frames (file transfer 0x10–0x12, terminal 0x01–0x05).
    private var binaryHandler: (@Sendable (Data) -> Void)?

    public func setBinaryHandler(_ handler: @escaping @Sendable (Data) -> Void) { binaryHandler = handler }

    public func sendBinary(_ data: Data) async throws {
        if let closedReason { throw DaemonConnectionError.closed(closedReason) }
        try await channel.send(.binary(data))
    }
    private var pongWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var inboundRevision = 0
    private var closedReason: String?
    private var readLoop: Task<Void, Never>?
    private var pingLoop: Task<Void, Never>?

    /// Put in `events` after the stream dropped pushes because its reader fell behind. Wire pushes are objects with
    /// a daemon message type; this type is the client's own. The reader acknowledges it with
    /// `acknowledgeDroppedPushes()`.
    public static let droppedPushesMarker: JSONValue = ["type": "client.pushes_dropped"]
    /// A marker is in the stream and not yet acknowledged, so a further drop adds no second one.
    private var droppedPushesMarkerQueued = false

    /// `eventBufferLimit` is how many pushes `events` holds for a reader that has fallen behind; beyond it the
    /// oldest are dropped.
    init(channel: any FrameTransport, binaryCiphertext: Bool = false, isLocal: Bool = false, eventBufferLimit: Int = 10_000) {
        self.binaryCiphertext = binaryCiphertext
        self.isLocal = isLocal
        // Reassembles `binary_chunking_v1` messages; plain frames pass straight through.
        self.channel = ChunkedReceiver(channel)
        (events, eventSink) = AsyncStream.makeStream(of: JSONValue.self, bufferingPolicy: .bufferingNewest(eventBufferLimit))
    }

    // HostStore opts in. Direct connection readers still receive individual pushes.
    func batchTimelineEvents() { batchesTimelineEvents = true }

    /// Keep already received output ahead of a local optimistic user row.
    func drainTimelineEvents() async {
        guard batchesTimelineEvents, closedReason == nil else { return }
        flushTimelineEvents()
        let id = UUID().uuidString
        await withCheckedContinuation { continuation in
            timelineBarriers[id] = continuation
            yieldEvent(.string(id))
        }
    }

    func acknowledgeTimelineBarrier(_ id: String) {
        timelineBarriers.removeValue(forKey: id)?.resume()
    }

    /// After a drop, one marker goes in at the newest end, so the reader learns of the loss once it has caught up
    /// with what is still queued. A flood of drops queues one marker until the reader acknowledges it.
    private func queueDroppedPushesMarker() {
        guard !droppedPushesMarkerQueued else { return }
        droppedPushesMarkerQueued = true
        yieldEvent(Self.droppedPushesMarker)
    }

    /// The reader has taken the marker: a later drop queues a new one.
    func acknowledgeDroppedPushes() {
        droppedPushesMarkerQueued = false
    }

    private func yieldEvent(_ value: JSONValue) {
        switch eventSink.yield(value) {
        case .dropped(let dropped):
            if let id = dropped.stringValue { acknowledgeTimelineBarrier(id) }
            if dropped == Self.droppedPushesMarker { droppedPushesMarkerQueued = false }
            queueDroppedPushesMarker()
        case .terminated:
            if let id = value.stringValue { acknowledgeTimelineBarrier(id) }
        default: break
        }
    }

    private func emitEvent(_ message: JSONValue, type: String) {
        guard batchesTimelineEvents, type == "agent_stream" else {
            flushTimelineEvents()
            yieldEvent(message)
            return
        }
        timelineEvents.append(message["payload"] ?? .null)
        if timelineEventTimer == nil {
            timelineEventTimer = Task {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard !Task.isCancelled else { return }
                flushTimelineEvents()
            }
        }
    }

    private func flushTimelineEvents() {
        guard !timelineEvents.isEmpty else { return }
        timelineEventTimer?.cancel()
        timelineEventTimer = nil
        // Wire pushes are objects. Arrays and strings mark local batches and barriers.
        yieldEvent(.array(timelineEvents))
        timelineEvents = []
    }

    /// Opens a connection and returns once `server_info` arrives. On macOS a relay-paired
    /// host can answer on loopback before the client opens the relay socket.
    /// `transport` overrides the relay socket (paseo-probe wraps it to count bytes); `offerBinaryCiphertext: false`
    /// keeps every record as base64 text, the pre-1.1 behaviour.
    public static func connect(
        offer: PairingOffer, hello: HelloOptions, timeout: Duration = .seconds(15),
        transport customTransport: (any FrameTransport)? = nil, offerBinaryCiphertext: Bool = true
    ) async throws -> DaemonConnection {
        #if os(macOS)
        let loopback: LoopbackDaemon? = .shared
        #else
        let loopback: LoopbackDaemon? = nil
        #endif
        return try await connect(offer: offer, hello: hello, timeout: timeout, transport: customTransport,
                                 offerBinaryCiphertext: offerBinaryCiphertext, loopback: loopback)
    }

    typealias DirectConnector = @Sendable (URL, HelloOptions, String, Duration, Bool) async throws -> DaemonConnection
    typealias RelayConnector = @Sendable (PairingOffer, HelloOptions, Duration, (any FrameTransport)?, Bool) async throws -> DaemonConnection

    static func connect(
        offer: PairingOffer, hello: HelloOptions, timeout: Duration = .seconds(15),
        transport customTransport: (any FrameTransport)? = nil, offerBinaryCiphertext: Bool = true,
        loopback: LoopbackDaemon?, direct: DirectConnector = openDirect, relay: RelayConnector = connectRelay
    ) async throws -> DaemonConnection {
        if offer.isDirect {
            return try await direct(offer.directWebSocketURL(), hello, offer.serverId, timeout, false)
        }

        let local = customTransport == nil ? loopback : nil
        if let local, let connection = try await local.connect(hello: hello, expectedServerId: offer.serverId, direct: direct) {
            return connection
        }
        do {
            return try await relay(offer, hello, timeout, customTransport, offerBinaryCiphertext)
        } catch {
            if !Task.isCancelled { await local?.relayFailed() }
            throw error
        }
    }

    private static func connectRelay(
        offer: PairingOffer, hello: HelloOptions, timeout: Duration,
        transport customTransport: (any FrameTransport)?, offerBinaryCiphertext: Bool
    ) async throws -> DaemonConnection {
        let transport = try customTransport ?? WebSocketTransport(url: offer.relayWebSocketURL())
        return try await withTimeout(timeout, "connect") {
            let channel = try await SecureChannel.open(transport: transport, daemonPublicKey: offer.daemonPublicKey,
                                                       offerBinaryCiphertext: offerBinaryCiphertext)
            let connection = DaemonConnection(channel: channel, binaryCiphertext: channel.binaryCiphertext)
            try await connection.handshake(hello: hello, expectedServerId: offer.serverId)
            return connection
        } onTimeout: {
            await transport.close(code: 1001, reason: "Connect timed out")
        }
    }

    /// Direct WebSocket without a relay or E2EE; `expectedServerId` empty accepts whichever daemon answers (adding a host).
    public static func connectDirect(url: URL, hello: HelloOptions, expectedServerId: String, timeout: Duration = .seconds(15)) async throws -> DaemonConnection {
        try await openDirect(url: url, hello: hello, expectedServerId: expectedServerId, timeout: timeout, isLocal: false)
    }

    private static func openDirect(
        url: URL, hello: HelloOptions, expectedServerId: String, timeout: Duration, isLocal: Bool
    ) async throws -> DaemonConnection {
        try Task.checkCancellation()
        return try await connectDirect(transport: WebSocketTransport(url: url), hello: hello,
                                       expectedServerId: expectedServerId, timeout: timeout, isLocal: isLocal)
    }

    static func connectDirect(
        transport: any FrameTransport, hello: HelloOptions, expectedServerId: String, timeout: Duration, isLocal: Bool
    ) async throws -> DaemonConnection {
        do {
            return try await withTimeout(timeout, "connect") {
                let connection = DaemonConnection(channel: transport, isLocal: isLocal)
                try await connection.handshake(hello: hello, expectedServerId: expectedServerId)
                return connection
            } onTimeout: {
                await transport.close(code: 1001, reason: "Connect timed out")
            }
        } catch {
            await transport.close(code: 1001, reason: "")
            throw error
        }
    }

    func handshake(hello: HelloOptions, expectedServerId: String) async throws {
        var msg: [String: JSONValue] = [
            "type": "hello",
            "clientId": .string(hello.clientId),
            "clientType": "mobile",
            "protocolVersion": 1,
            "appVersion": .string(hello.appVersion),
            "capabilities": .object(hello.capabilities),
        ]
        if let pw = hello.password, !pw.isEmpty {
            msg["auth"] = ["kind": "password", "password": .string(pw)]
        }
        try await channel.send(.text(JSONValue.object(msg).serialized()))

        while true {
            guard case .text(let text) = try await channel.receive(), let m = try? JSONValue.parse(text) else { continue }
            if m["type"]?.stringValue == "hello.rejected" {
                await channel.close(code: 1000, reason: "")
                throw DaemonConnectionError.rejected(reason: m["reason"]?.stringValue ?? "unknown")
            }
            if m["type"]?.stringValue == "session", let inner = m["message"], inner["type"]?.stringValue == "status",
               let payload = inner["payload"], payload["status"]?.stringValue == "server_info" {
                let info = ServerInfo(raw: payload)
                guard expectedServerId.isEmpty || info.serverId == expectedServerId else {
                    await channel.close(code: 1000, reason: "")
                    throw DaemonConnectionError.serverIdMismatch(expected: expectedServerId, actual: info.serverId)
                }
                serverInfo = info
                break
            }
        }
        readLoop = Task { await self.runReadLoop() }
        pingLoop = Task { await self.runPingLoop() }
    }

    // MARK: Requests

    /// Sends `{"type":"session","message":{type, requestId, ...params}}` and waits for the response whose
    /// `payload.requestId` matches, or an `rpc_error`. Returns the response `message` (type + payload).
    /// `afterSend` sends a streaming request body only after its JSON header has finished sending.
    public func request(_ type: String, _ params: [String: JSONValue] = [:], timeout: Duration = .seconds(60),
                        onUpdate: (@Sendable (JSONValue) -> Void)? = nil, requestId: String? = nil,
                        afterSend: (@Sendable () async throws -> Void)? = nil) async throws -> JSONValue {
        try await request(type, params, timeout: timeout, open: nil, onUpdate: onUpdate,
                          requestId: requestId, afterSend: afterSend)
    }

    func request(_ type: String, _ params: [String: JSONValue], timeout: Duration, open: SessionOpenPhases.Request?,
                 onUpdate: (@Sendable (JSONValue) -> Void)? = nil, requestId: String? = nil,
                 afterSend: (@Sendable () async throws -> Void)? = nil) async throws -> JSONValue {
        try Task.checkCancellation()
        if let closedReason { throw DaemonConnectionError.closed(closedReason) }
        if open != nil { pendingOpenResponses += 1 }
        defer { if open != nil { pendingOpenResponses -= 1 } }
        let requestId = requestId ?? UUID().uuidString.lowercased()
        if let onUpdate { updateHandlers[requestId] = onUpdate }
        var message = params
        message["type"] = .string(type)
        message["requestId"] = .string(requestId)
        let text = try JSONValue.object(["type": "session", "message": .object(message)]).serialized()

        let timeoutTask = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            self.resolve(requestId, .failure(DaemonConnectionError.timeout(type)))
        }
        var sendTask: Task<Void, Never>?
        defer { timeoutTask.cancel(); sendTask?.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                pending[requestId] = PendingRequest(type: type, continuation: cont, open: open)
                sendTask = Task {
                    do {
                        try Task.checkCancellation()
                        try await channel.send(.text(text))
                        try Task.checkCancellation()
                        if pending[requestId] != nil { try await afterSend?() }
                    } catch { self.resolve(requestId, .failure(error)) }
                }
            }
        } onCancel: {
            Task { await self.resolve(requestId, .failure(CancellationError())) }
        }
    }

    /// Sends a session message that has no response.
    public func send(_ type: String, _ params: [String: JSONValue] = [:]) async throws {
        var message = params
        message["type"] = .string(type)
        try await channel.send(.text(JSONValue.object(["type": "session", "message": .object(message)]).serialized()))
    }

    /// Sends an already-serialized top-level message.
    public func sendRaw(_ text: String) async throws {
        if let closedReason { throw DaemonConnectionError.closed(closedReason) }
        try await channel.send(.text(text))
    }

    public func close() async {
        await shutdown("closed by client")
        await channel.close(code: 1000, reason: "")
    }

    public var isClosed: Bool { closedReason != nil }

    private func resolve(_ requestId: String, _ result: Result<JSONValue, Error>) {
        updateHandlers[requestId] = nil
        pending.removeValue(forKey: requestId)?.continuation.resume(with: result)
    }

    // MARK: Loops

    private func runReadLoop() async {
        while true {
            let frame: WireFrame
            do { frame = try await channel.receive() } catch {
                await shutdown("\(error)")
                return
            }
            // Any valid inbound message proves liveness.
            inboundRevision += 1
            pongWaiters.values.forEach { $0.resume(returning: true) }
            pongWaiters.removeAll()
            if case .binary(let data) = frame {
                binaryHandler?(data)
                continue
            }
            guard case .text(let text) = frame else { continue }
            // Time decode only while an open request is waiting. Reuse the decoder's UTF-8
            // buffer size for the wire count once the response ID identifies its request.
            let decodeStart = pendingOpenResponses > 0 ? SuspendingClock.now : nil
            let data = Data(text.utf8)
            guard let m = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
            let decodeTime = decodeStart.map { $0.duration(to: .now) }
            guard m["type"]?.stringValue == "session", let inner = m["message"], let type = inner["type"]?.stringValue else { continue }
            if type.hasSuffix(".update"), let requestId = inner["payload"]?["requestId"]?.stringValue, let handler = updateHandlers[requestId] {
                handler(inner)
                continue
            }
            if let requestId = inner["payload"]?["requestId"]?.stringValue, let request = pending[requestId],
               isResponse(type, status: inner["payload"]?["status"]?.stringValue, to: request.type) {
                if type == "rpc_error" {
                    let p = inner["payload"]
                    resolve(requestId, .failure(DaemonConnectionError.rpc(
                        requestType: p?["requestType"]?.stringValue ?? "request",
                        code: p?["code"]?.stringValue,
                        message: p?["error"]?.stringValue ?? "unknown error")))
                } else {
                    if let open = request.open {
                        SessionOpenPhases.decoded(open, bytes: data.count,
                                                  entries: inner["payload"]?["entries"]?.arrayValue?.count ?? 0,
                                                  duration: decodeTime ?? .zero)
                    }
                    if !responseFrames.isEmpty, responseFrames[requestId] != nil { responseFrames[requestId] = data }
                    resolve(requestId, .success(inner))
                }
                continue
            }
            emitEvent(inner, type: type)
        }
    }

    /// App-level `{"type":"ping"}` every 10 s after server_info; two missed 15 s windows close the connection.
    private func runPingLoop() async {
        var failures = 0
        while !Task.isCancelled, closedReason == nil {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, closedReason == nil else { return }
            let alive = await probeLiveness()
            failures = alive ? 0 : failures + 1
            if failures >= 2 {
                await channel.close(code: 1001, reason: "Liveness check timed out")
                await shutdown("liveness check timed out")
                return
            }
        }
    }

    /// 超时取消必须唤醒 continuation，否则 task group 无法退出，自动重连也不会发生。
    func probeLiveness(timeout: Duration = .seconds(15)) async -> Bool {
        let revision = inboundRevision
        do { try await channel.send(.text(#"{"type":"ping"}"#)) }
        catch { return false }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.waitForInbound(since: revision) }
            group.addTask { try? await Task.sleep(for: timeout); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func waitForInbound(since revision: Int) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || closedReason != nil { continuation.resume(returning: false) }
                else if inboundRevision != revision { continuation.resume(returning: true) }
                else { pongWaiters[id] = continuation }
            }
        } onCancel: {
            Task { await self.cancelPongWaiter(id) }
        }
    }

    private func cancelPongWaiter(_ id: UUID) {
        pongWaiters.removeValue(forKey: id)?.resume(returning: false)
    }

    /// 前台恢复时确认旧连接仍可用：发带 requestId 的 ping，超时内收到它的回复或任何别的帧都算活着。
    /// 只认 ping 回复的话，正在传大响应（分块帧）时回复排在后面，好好的连接会被误断。
    /// 失败后交给 HostStore 原有循环重连。
    func validateOnForeground(timeout: Duration = .seconds(3)) async {
        let revision = inboundRevision
        // ping 只负责让 daemon 回一帧；它的回复本身也是入站帧，所以只等「任何入站帧或超时」。
        // 不在等待里 await 这个请求：请求不响应取消，等它会把已经确认活着的检测拖到超时。
        let ping = Task {
            let sent = (Date().timeIntervalSince1970 * 1000).rounded()
            _ = try? await self.request("ping", ["clientSentAt": .number(sent)], timeout: timeout)
        }
        let alive = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.waitForInbound(since: revision) }
            group.addTask { try? await Task.sleep(for: timeout); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if alive { ping.cancel() }
        guard !alive, !Task.isCancelled else { return }
        await close()
    }

    private func shutdown(_ reason: String) async {
        guard closedReason == nil else { return }
        closedReason = reason
        pingLoop?.cancel()
        let waiting = pending
        pending.removeAll()
        waiting.values.forEach { $0.continuation.resume(throwing: DaemonConnectionError.closed(reason)) }
        pongWaiters.values.forEach { $0.resume(returning: false) }
        pongWaiters.removeAll()
        flushTimelineEvents()
        eventSink.finish()
        let barriers = timelineBarriers
        timelineBarriers.removeAll()
        for continuation in barriers.values { continuation.resume() }
    }
}

actor LoopbackDaemon {
    #if os(macOS)
    static let shared = LoopbackDaemon(url: URL(string: "ws://127.0.0.1:6767/ws")!)
    #endif

    private let url: URL
    private var serverId: String?

    init(url: URL) { self.url = url }

    func connect(
        hello: HelloOptions, expectedServerId: String, direct: DaemonConnection.DirectConnector
    ) async throws -> DaemonConnection? {
        // An empty expected id would let the direct handshake accept any daemon.
        guard !expectedServerId.isEmpty, serverId == nil || serverId == expectedServerId else { return nil }
        do {
            let connection = try await direct(url, hello, expectedServerId, .seconds(2), true)
            serverId = expectedServerId
            return connection
        } catch DaemonConnectionError.serverIdMismatch(_, let actual) {
            serverId = actual.isEmpty ? nil : actual
        } catch {
            try Task.checkCancellation()
        }
        return nil
    }

    // Let the next connect check loopback again in case the daemon moved or restarted.
    func relayFailed() { serverId = nil }
}

func withTimeout<T: Sendable>(
    _ timeout: Duration, _ what: String,
    _ body: @escaping @Sendable () async throws -> T,
    onTimeout: @escaping @Sendable () async -> Void
) async throws -> T {
    try await withTaskCancellationHandler {
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            defer { group.cancelAll() }
            while let result = try await group.next() {
                if let value = result { return value }
                await onTimeout()
                throw DaemonConnectionError.timeout(what)
            }
            throw DaemonConnectionError.timeout(what)
        }
    } onCancel: {
        // receive() may be waiting in a transport continuation that ignores task
        // cancellation. Close it so pausing cannot leave a handshake running.
        Task { await onTimeout() }
    }
}
