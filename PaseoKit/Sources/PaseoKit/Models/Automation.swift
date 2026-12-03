// Schedules and heartbeats. See docs/protocol/04-schedules-usage-workspaces.md.

import Foundation

public struct ScheduleRun: Sendable, Identifiable {
    public let id: String
    public let startedAt: Date?
    public let endedAt: Date?
    public let status: String
    public let agentId: String?
    public let output: String?
    public let error: String?

    init?(_ v: JSONValue) {
        guard let id = v["id"]?.stringValue else { return nil }
        self.id = id
        startedAt = v["startedAt"]?.dateValue
        endedAt = v["endedAt"]?.dateValue
        status = v["status"]?.stringValue ?? "running"
        agentId = v["agentId"]?.stringValue
        output = v["output"]?.stringValue
        error = v["error"]?.stringValue
    }
}

public struct Schedule: Sendable, Identifiable {
    public let id: String
    public let name: String?
    public let prompt: String
    public let cronExpression: String?
    public let timezone: String?
    public let everyMs: Double?
    /// "agent" (heartbeat) or "new-agent".
    public let targetType: String
    public let targetAgentId: String?
    public let config: JSONValue?
    public let status: String
    public let createdAt: Date?
    public let nextRunAt: Date?
    public let lastRunAt: Date?
    public let expiresAt: Date?
    public let maxRuns: Int?
    public let runs: [ScheduleRun]

    public init?(_ v: JSONValue) {
        guard let id = v["id"]?.stringValue else { return nil }
        self.id = id
        name = v["name"]?.stringValue
        prompt = v["prompt"]?.stringValue ?? ""
        cronExpression = v["cadence"]?["expression"]?.stringValue
        timezone = v["cadence"]?["timezone"]?.stringValue
        everyMs = v["cadence"]?["everyMs"]?.doubleValue
        targetType = v["target"]?["type"]?.stringValue ?? "new-agent"
        targetAgentId = v["target"]?["agentId"]?.stringValue
        config = v["target"]?["config"]
        status = v["status"]?.stringValue ?? "active"
        createdAt = v["createdAt"]?.dateValue
        nextRunAt = v["nextRunAt"]?.dateValue
        lastRunAt = v["lastRunAt"]?.dateValue
        expiresAt = v["expiresAt"]?.dateValue
        maxRuns = v["maxRuns"]?.doubleValue.map(Int.init)
        runs = (v["runs"]?.arrayValue ?? []).compactMap(ScheduleRun.init)
    }

    public var isHeartbeat: Bool { targetType == "agent" }
    public var cwd: String? { config?["cwd"]?.stringValue }

    /// Official title order: name → config.title → first prompt line.
    public var title: String {
        if let name, !name.isEmpty { return name }
        if let t = config?["title"]?.stringValue, !t.isEmpty { return t }
        let first = prompt.split(separator: "\n").first.map(String.init) ?? ""
        return first.isEmpty ? (isHeartbeat ? String(localized: "未命名心跳", bundle: .module) : String(localized: "未命名计划任务", bundle: .module)) : first
    }

    public var isExpired: Bool { expiresAt.map { $0 < Date() } ?? false }
}
