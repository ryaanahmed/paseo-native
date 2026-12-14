import Foundation
@testable import PaseoKit

// A deterministic wire peer. DaemonConnection still performs the real handshake, JSON
// decoding and request routing. Large response bodies are encoded before the stopwatch.
actor DailyUseDaemon: FrameTransport {
    let id: String
    private let workspaces: [String]
    private let agents: [String]
    private let children: [String]
    private let timeline: String
    private let tail: String
    private let wholeTurns: Bool
    private let history: @Sendable (Range<Int>, Bool) throws -> String
    private let epoch: String
    private var fileText: String?
    private var fileModifiedAt = "2026-12-03T15:00:00.000Z"
    private var pendingFileList: JSONValue?
    private var holdingFileList = false
    private(set) var fileReads = 0
    private(set) var fileLists = 0
    private(set) var timelineRequests: [JSONValue] = []
    private(set) var archivedAgentIds: [String] = []
    private(set) var timelineBytesServed = 0
    private var incoming: [WireFrame] = []
    private var receiver: CheckedContinuation<WireFrame, Error>?
    private var closed = false
    private(set) var counts: [String: Int] = [:]
    private(set) var timelineEntriesServed = 0
    private(set) var helloAt: ContinuousClock.Instant?
    private let historySize: Int

    init(id: String, historySize: Int, wholeTurns: Bool = false, epoch: String = "fixture", fileText: String? = nil,
         history: @escaping @Sendable (Range<Int>, Bool) throws -> String = DailyUseDaemon.history) throws {
        self.id = id
        self.historySize = historySize
        self.wholeTurns = wholeTurns
        self.history = history
        self.epoch = epoch
        self.fileText = fileText
        // The fork asks the daemon to exclude background work at the source.
        let allWorkspaces = (0..<620).map { Self.workspace($0, pool: id) }
        let allAgents = (0..<213).map { Self.agent($0, pool: id) }
        workspaces = try Self.directory(allWorkspaces, subscription: "workspaces")
        agents = try Self.directory(allAgents.map { ["agent": $0] }, subscription: "agents")
        // The host-wide child read includes background workspaces: the 13 sessions and 200 workers dispatched from
        // them, mostly closed, as on a seat's host.
        let workers = (0..<200).map { Self.worker($0, pool: id) }
        children = try Self.directory((allAgents.prefix(13) + workers).map { ["agent": $0] }, subscription: "children")
        timeline = try history(0..<historySize, wholeTurns)
        tail = try history(max(0, historySize - 40)..<historySize, wholeTurns)
    }

    static func agent(_ index: Int, pool: String, status: String = "running") -> JSONValue {
        let workspaceIndex = index < 2 ? 0 : index
        return ["id": .string("agent-\(index)"), "workspaceId": .string("workspace-\(workspaceIndex)"),
                "provider": "codex", "status": .string(status), "title": .string("Session \(index)"),
                "cwd": .string("/fixture/\(pool)/\(workspaceIndex)"),
                "createdAt": "2026-12-03T14:30:00Z", "updatedAt": "2026-12-03T15:00:00Z",
                "background": .bool(index >= 13)]
    }

    static func worker(_ index: Int, pool: String) -> JSONValue {
        ["id": .string("worker-\(index)"), "workspaceId": .string("workspace-\(420 + index)"), "provider": "claude",
         "status": .string(index < 8 ? "running" : index == 8 ? "error" : "closed"), "title": .string("Worker \(index)"),
         "cwd": .string("/fixture/\(pool)/worker-\(index)"), "createdAt": "2026-12-03T14:30:00Z", "updatedAt": "2026-12-03T15:00:00Z",
         "requiresAttention": .bool(index >= 8), "attentionReason": index == 8 ? "error" : index > 8 ? "finished" : .null,
         "labels": ["paseo.parent-agent-id": .string("agent-\(index % 13)")]]
    }

    static func workspace(_ index: Int, pool: String, title: String? = nil) -> JSONValue {
        let root = "/fixture/\(pool)/project-\(index % 12)"
        return ["id": .string("workspace-\(index)"), "title": .string(title ?? "Workspace \(index)"),
                "projectId": .string("project-\(index % 12)"), "projectDisplayName": .string("Project \(index % 12)"),
                "projectRootPath": .string(root), "workspaceDirectory": .string("/fixture/\(pool)/\(index)"),
                "name": .string("Workspace \(index)"), "activityAt": "2026-12-03T15:00:00Z",
                "background": .bool(index >= 420)]
    }

    private static func directory(_ entries: [JSONValue], subscription: String) throws -> [String] {
        let filtered = entries.filter { ($0["agent"] ?? $0)["background"]?.boolValue != true }
        return try stride(from: 0, to: filtered.count, by: 200).map { start in
            let end = min(start + 200, filtered.count)
            return try JSONValue.object([
                "entries": .array(Array(filtered[start..<end])),
                "subscriptionId": start == 0 ? .string(subscription) : .null,
                "pageInfo": ["hasMore": .bool(end < filtered.count),
                             "nextCursor": end < filtered.count ? .string(String(end / 200)) : .null],
            ]).serialized()
        }
    }

    static func history(_ range: Range<Int>, wholeTurn: Bool) throws -> String {
        let entries: [JSONValue] = range.map { i in
            let item: JSONValue
            if i == 0 || (!wholeTurn && i.isMultiple(of: 2)) {
                item = ["type": "user_message", "text": "Inspect the workspace.", "messageId": .string("user-\(i)")]
            } else if i.isMultiple(of: 2) {
                item = ["type": "reasoning", "text": "Check the **implementation** before changing the tests."]
            } else {
                item = ["type": "assistant_message", "text": "The workspace contains **the implementation** and its tests."]
            }
            let seq = JSONValue.number(Double(i + 1))
            return ["seqStart": seq, "seqEnd": seq, "timestamp": "2026-12-03T15:00:00Z",
                    "turnId": .string(wholeTurn ? "long-turn" : "turn-\(i / 2)"), "item": item]
        }
        return try JSONValue.object([
            "direction": "tail", "epoch": "fixture", "entries": .array(entries),
            "startCursor": ["seq": .number(Double(range.lowerBound + 1))],
            "endCursor": ["seq": .number(Double(range.upperBound))],
            "hasOlder": .bool(range.lowerBound > 0), "hasNewer": false,
        ]).serialized()
    }

    static func push(_ type: String, _ payload: JSONValue) throws -> WireFrame {
        .text(try JSONValue.object(["type": "session", "message": ["type": .string(type), "payload": payload]]).serialized())
    }

    func changeFile(_ text: String, modifiedAt: String? = nil) {
        fileText = text
        if let modifiedAt { fileModifiedAt = modifiedAt }
    }

    func holdFileList() { holdingFileList = true }

    func releaseFileList() throws {
        holdingFileList = false
        if let pendingFileList {
            deliver(try Self.push("file_explorer_response", pendingFileList))
            self.pendingFileList = nil
        }
    }

    func send(_ frame: WireFrame) throws {
        guard !closed else { throw TransportClosed(code: 1001, reason: "fixture closed") }
        guard case .text(let text) = frame else { return }
        let value = try JSONValue.parse(text)
        if value["type"]?.stringValue == "hello" {
            helloAt = .now
            let features: JSONValue = ["wholeTurnTimeline": .bool(wholeTurns)]
            deliver(try Self.push("status", ["status": "server_info", "serverId": .string(id), "features": features]))
            return
        }
        if value["type"]?.stringValue == "ping" {
            counts["wirePing", default: 0] += 1
            deliver(try Self.push("pong", [:]))
            return
        }
        guard let request = value["message"], let type = request["type"]?.stringValue else { return }
        counts[type, default: 0] += 1
        guard let requestID = request["requestId"]?.stringValue else { return }
        if type == "file_explorer_request", let fileText {
            let size = JSONValue.number(Double(fileText.utf8.count))
            let modifiedAt = JSONValue.string(fileModifiedAt)
            if request["mode"]?.stringValue == "list" {
                fileLists += 1
                let response: JSONValue = [
                    "requestId": .string(requestID), "mode": "list",
                    "directory": ["entries": [["name": "plan.md", "path": "plan.md", "kind": "file",
                                               "size": size, "modifiedAt": modifiedAt]]],
                ]
                if holdingFileList { pendingFileList = response }
                else { deliver(try Self.push("file_explorer_response", response)) }
            } else {
                fileReads += 1
                deliver(try Self.push("file_explorer_response", [
                    "requestId": .string(requestID), "mode": "file",
                    "file": ["kind": "text", "content": .string(fileText), "size": size, "modifiedAt": modifiedAt],
                ]))
            }
            return
        }
        if type == "archive_agent_request", let id = request["agentId"]?.stringValue {
            archivedAgentIds.append(id)
            deliver(try Self.push("agent_archived", ["requestId": .string(requestID), "agentId": .string(id)]))
            return
        }
        let page = Int(request["page"]?["cursor"]?.stringValue ?? "0") ?? -1
        let body: String
        switch type {
        case "fetch_workspaces_request":
            guard workspaces.indices.contains(page), request["filter"]?["includeBackground"]?.boolValue == false
            else { throw FixtureError.unexpectedRequest }
            body = workspaces[page]
        case "fetch_agents_request" where request["filter"]?["includeBackground"]?.boolValue == true:
            guard children.indices.contains(page) else { throw FixtureError.unexpectedRequest }
            body = children[page]
        case "fetch_agents_request":
            guard agents.indices.contains(page), request["filter"]?["includeBackground"]?.boolValue == false
            else { throw FixtureError.unexpectedRequest }
            body = agents[page]
        case "fetch_agent_timeline_request":
            timelineRequests.append(request)
            switch request["direction"]?.stringValue {
            case "after":
                body = try JSONValue.object(["entries": [], "direction": "after", "epoch": .string(epoch),
                                             "hasNewer": false]).serialized()
            case "before":
                guard let cursor = request["cursor"]?["seq"]?.doubleValue.map(Int.init),
                      let limit = request["limit"]?.doubleValue.map(Int.init),
                      (2...historySize).contains(cursor), limit > 0
                else { throw FixtureError.unexpectedRequest }
                let end = cursor - 1
                let start = max(0, end - limit)
                let entries = try JSONValue.parse(history(start..<end, wholeTurns))
                var payload = entries.objectValue ?? [:]
                payload["direction"] = "before"
                payload["hasNewer"] = true
                body = try JSONValue.object(payload).serialized()
                timelineEntriesServed += end - start
            default:
                let full = request["limit"]?.doubleValue == 0 || request["wholeTurns"]?.boolValue == true
                timelineEntriesServed += full ? historySize : min(40, historySize)
                body = full ? timeline : tail
            }
        case "agent.timeline.set_subscription.request":
            body = #"{"subscriptionId":"timeline"}"#
        default:
            body = #"{"fixture":true}"#
        }
        let response = type == "ping" ? "pong" : type + ".response"
        let responseType = try JSONValue.string(response).serialized()
        let encodedID = try JSONValue.string(requestID).serialized()
        // Reuse the encoded payload and prepend the request ID without encoding the history again.
        let responseText = #"{"type":"session","message":{"type":\#(responseType),"payload":{"requestId":\#(encodedID),\#(body.dropFirst())}}"#
        if type == "fetch_agent_timeline_request" { timelineBytesServed += responseText.utf8.count }
        deliver(.text(responseText))
    }

    func receive() async throws -> WireFrame {
        if !incoming.isEmpty { return incoming.removeFirst() }
        if closed { throw TransportClosed(code: 1001, reason: "fixture closed") }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }

    func deliver(_ frame: WireFrame) {
        guard !closed else { return }
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: frame)
        } else {
            incoming.append(frame)
        }
    }

    func deliver(_ frames: [WireFrame]) {
        for frame in frames { deliver(frame) }
    }

    func close(code: Int, reason: String) {
        closed = true
        incoming.removeAll()
        receiver?.resume(throwing: TransportClosed(code: code, reason: reason))
        receiver = nil
    }

    private enum FixtureError: Error { case unexpectedRequest }
}
