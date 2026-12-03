import Foundation

/// Child sessions of a watched session: every agent whose `paseo.parent-agent-id` label names it, background
/// workspaces included. The foreground directory leaves those workspaces out, so a session's dispatched
/// workers would never reach the subagent pill; this reads them with the daemon's label filter instead and
/// keeps them in `childSessions`, apart from `agents` and the sidebar.
extension HostStore {
    static let parentAgentLabel = "paseo.parent-agent-id"

    /// Called while a session's composer is on screen (`.task(id: host.state == .connected)`): reads the
    /// children once, then follows them through the subscription until the view goes away.
    public func watchChildSessions(_ parentAgentId: String) async {
        guard state == .connected, let c = connection else { return }
        childSessionWatchers[parentAgentId, default: 0] += 1
        defer {
            let remaining = (childSessionWatchers[parentAgentId] ?? 1) - 1
            childSessionWatchers[parentAgentId] = remaining > 0 ? remaining : nil
            if remaining <= 0 { releaseChildSessions(parentAgentId) }
        }
        if childSessionWatchers[parentAgentId] == 1 { await loadChildSessions(parentAgentId, connection: c) }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
    }

    private func loadChildSessions(_ parentAgentId: String, connection c: DaemonConnection) async {
        var params: [String: JSONValue] = [
            "scope": "active",
            "filter": [
                "labels": .object([Self.parentAgentLabel: .string(parentAgentId)]),
                "includeArchived": false,
                "includeBackground": true,
            ],
            "sort": [["key": "created_at", "direction": "desc"]],
            "page": ["limit": 200],
            "subscribe": [:],
        ]
        var children: [String: Agent] = [:]
        var cursors: Set<String> = []
        while true {
            guard let response = try? await c.request("fetch_agents_request", params), (try? check(response)) != nil,
                  connection === c, childSessionWatchers[parentAgentId] != nil else { return }
            let payload = response["payload"] ?? [:]
            // Register and route the subscription in one step, so none of its pushes reaches `agents`.
            if let id = payload["subscriptionId"]?.stringValue {
                childSessionSubscriptions[parentAgentId] = id
                subscriptionIds.insert(id)
            }
            for entry in payload["entries"]?.arrayValue ?? [] {
                if let agent = Agent(entry["agent"] ?? entry), Self.isListedChild(agent, of: parentAgentId) {
                    children[agent.id] = agent
                }
            }
            let pageInfo = payload["pageInfo"]
            guard pageInfo?["hasMore"]?.boolValue == true, let cursor = pageInfo?["nextCursor"]?.stringValue,
                  !cursor.isEmpty, cursors.insert(cursor).inserted else { break }
            params["page"] = ["limit": 200, "cursor": .string(cursor)]
            params["subscribe"] = nil
        }
        childSessions[parentAgentId] = children
    }

    private func releaseChildSessions(_ parentAgentId: String) {
        childSessions[parentAgentId] = nil
        guard let id = childSessionSubscriptions.removeValue(forKey: parentAgentId) else { return }
        subscriptionIds.remove(id)
        if let c = connection {
            Task { _ = try? await c.request("subscription.release.request", ["subscriptionId": .string(id)]) }
        }
    }

    /// The watched parent a child-session subscription belongs to.
    func childSessionParent(forSubscription subscriptionId: String?) -> String? {
        guard let subscriptionId else { return nil }
        return childSessionSubscriptions.first { $0.value == subscriptionId }?.key
    }

    /// `agent_update` on a child-session subscription.
    func applyChildSessionUpdate(_ p: JSONValue) {
        guard let parent = childSessionParent(forSubscription: p["subscriptionId"]?.stringValue) else { return }
        if p["kind"]?.stringValue == "remove" {
            if let id = p["agentId"]?.stringValue {
                childSessions[parent]?[id] = nil
                pendingArchive.remove(id)
            }
            return
        }
        guard let agent = p["agent"].flatMap(Agent.init) else { return }
        if agent.archivedAt != nil { pendingArchive.remove(agent.id) }
        childSessions[parent, default: [:]][agent.id] = Self.isListedChild(agent, of: parent) ? agent : nil
    }

    /// What the stock pill lists: a child of this parent that is neither archived nor a background agent.
    static func isListedChild(_ agent: Agent, of parentAgentId: String) -> Bool {
        agent.parentAgentId == parentAgentId && agent.archivedAt == nil && !agent.isBackground
    }
}
