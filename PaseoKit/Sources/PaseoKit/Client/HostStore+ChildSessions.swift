import Foundation

/// Child sessions: every agent whose `paseo.parent-agent-id` label names a parent, background workspaces included.
/// The foreground directory leaves those workspaces out, so a session's dispatched workers would never reach the
/// sidebar or the worker list. Two reads bring them in, both kept apart from `agents` so worker projects stay out
/// of the sidebar: `childSummaries` for every child on the host, and `childSessions` with full snapshots for a
/// session whose worker list is open.
extension HostStore {
    static let parentAgentLabel = "paseo.parent-agent-id"

    /// Called while a session's worker list is on screen: reads the children once, then follows them through the
    /// subscription until the list goes away.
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
        let filter: JSONValue = [
            "labels": .object([Self.parentAgentLabel: .string(parentAgentId)]),
            "includeArchived": false,
            "includeBackground": true,
        ]
        let read = await readChildPages(c, filter: filter) { id in
            childSessionSubscriptions[parentAgentId] = id
        } stillWanted: {
            childSessionWatchers[parentAgentId] != nil
        }
        guard let read else { return }
        var children: [String: Agent] = [:]
        for agent in read where Self.isListedChild(agent, of: parentAgentId) { children[agent.id] = agent }
        let previous = childSessions[parentAgentId] ?? [:]
        childSessions[parentAgentId] = children
        for agent in children.values { noteSessionArrived(agent, previous: previous[agent.id]) }
    }

    /// Reads every page of a child-session query and subscribes to it. The subscription is registered and routed in
    /// the same step as its first page, so none of its pushes reaches `agents`. Nil when the read failed or is no
    /// longer wanted.
    private func readChildPages(_ c: DaemonConnection, filter: JSONValue, register: (String) -> Void,
                                stillWanted: () -> Bool) async -> [Agent]? {
        var params: [String: JSONValue] = [
            "scope": "active",
            "filter": filter,
            "sort": [["key": "created_at", "direction": "desc"]],
            "page": ["limit": 200],
            "subscribe": [:],
        ]
        var agents: [Agent] = []
        var cursors: Set<String> = []
        while true {
            guard let response = try? await c.request("fetch_agents_request", params), (try? check(response)) != nil,
                  connection === c, stillWanted() else { return nil }
            let payload = response["payload"] ?? [:]
            if let id = payload["subscriptionId"]?.stringValue {
                register(id)
                subscriptionIds.insert(id)
            }
            for entry in payload["entries"]?.arrayValue ?? [] {
                if let agent = Agent(entry["agent"] ?? entry) { agents.append(agent) }
            }
            let pageInfo = payload["pageInfo"]
            guard pageInfo?["hasMore"]?.boolValue == true, let cursor = pageInfo?["nextCursor"]?.stringValue,
                  !cursor.isEmpty, cursors.insert(cursor).inserted else { return agents }
            params["page"] = ["limit": 200, "cursor": .string(cursor)]
            params["subscribe"] = nil
        }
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
        let listed = Self.isListedChild(agent, of: parent)
        let previous = childSessions[parent]?[agent.id]
        childSessions[parent, default: [:]][agent.id] = listed ? agent : nil
        if listed { noteSessionArrived(agent, previous: previous) }
    }

    /// What the stock pill lists: a child of this parent that is neither archived nor a background agent.
    static func isListedChild(_ agent: Agent, of parentAgentId: String) -> Bool {
        agent.parentAgentId == parentAgentId && agent.archivedAt == nil && !agent.isBackground
    }

    // MARK: Child summaries for the sidebar

    /// Reads every child session on the host once per connection and follows them through one subscription. The
    /// daemon's label filter matches values only, so the query cannot ask for "has a parent label": it reads every
    /// agent in active workspaces, background ones included, and keeps a summary of those with a parent.
    func loadChildSummaries(_ c: DaemonConnection) async {
        let filter: JSONValue = ["includeArchived": false, "includeBackground": true]
        let read = await readChildPages(c, filter: filter) { id in
            childSummarySubscriptionId = id
        } stillWanted: { true }
        guard let read else { return }
        var summaries: [String: ChildSessionSummary] = [:]
        for agent in read { if let summary = ChildSessionSummary(agent) { summaries[agent.id] = summary } }
        childSummaries = summaries
    }

    /// `agent_update` on the child-summary subscription. A summary is written only when one of its fields changed,
    /// so a running worker's frequent updates (usage, activity) do not redraw the sidebar.
    func applyChildSummaryUpdate(_ p: JSONValue) {
        if p["kind"]?.stringValue == "remove" {
            if let id = p["agentId"]?.stringValue {
                if childSummaries[id] != nil { childSummaries[id] = nil }
                pendingArchive.remove(id)
            }
            return
        }
        guard let agent = p["agent"].flatMap(Agent.init) else { return }
        if agent.archivedAt != nil { pendingArchive.remove(agent.id) }
        let summary = ChildSessionSummary(agent)
        if childSummaries[agent.id] != summary { childSummaries[agent.id] = summary }
    }
}

/// A child session in the fields the sidebar counts it by: whose child it is and what its latest turn left it in.
/// Closed children are kept only as this, never as full snapshots.
public struct ChildSessionSummary: Sendable, Equatable {
    public let id: String
    public let parentAgentId: String
    /// Host of the parent; nil means this host.
    public let parentServerId: String?
    public let status: AgentStatus
    public let bucket: StatusBucket

    /// Nil for a session with no parent, an archived one, or a daemon background agent: the stock client lists none of those.
    public init?(_ agent: Agent) {
        guard let parent = agent.parentAgentId, agent.archivedAt == nil, !agent.isBackground else { return nil }
        id = agent.id
        parentAgentId = parent
        parentServerId = agent.parentServerId
        status = agent.status
        bucket = agent.bucket
    }

    public init(id: String, parentAgentId: String, parentServerId: String? = nil, status: AgentStatus, bucket: StatusBucket) {
        self.id = id
        self.parentAgentId = parentAgentId
        self.parentServerId = parentServerId
        self.status = status
        self.bucket = bucket
    }
}
