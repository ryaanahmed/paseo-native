import PaseoKit

/// The child sessions a session's subagent pill counts and lists, selected as the stock client selects them
/// (`subagents/select.ts`): every session whose parent label names this one, on any host, leaving out
/// archived sessions, sessions whose archive is pending and sessions the daemon marks as background agents.
enum SessionChildren {
    struct Child: Equatable {
        let serverId: String
        let agent: Agent
        /// 0 for a direct child, 1 for a grandchild, and so on.
        let depth: Int

        static func == (a: Child, b: Child) -> Bool { a.serverId == b.serverId && a.agent.id == b.agent.id && a.depth == b.depth }
    }

    /// One host's sessions: its directory, the children it read for watched sessions, and pending archives.
    struct HostSessions {
        let serverId: String
        let agents: [Agent]
        let pendingArchive: Set<String>
    }

    /// Every descendant of a session, depth first, newest sibling first. A child on another host names its
    /// parent's host with `paseo.parent-server-id`.
    static func descendants(of agentId: String, on serverId: String, hosts: [HostSessions]) -> [Child] {
        var children: [String: [(agent: Agent, serverId: String)]] = [:]
        var seenAgents: Set<String> = []
        for host in hosts {
            for agent in host.agents where seenAgents.insert(host.serverId + "|" + agent.id).inserted {
                guard let parent = agent.parentAgentId, agent.archivedAt == nil, !agent.isBackground,
                      !host.pendingArchive.contains(agent.id) else { continue }
                children[(agent.parentServerId ?? host.serverId) + "|" + parent, default: []].append((agent, host.serverId))
            }
        }
        var out: [Child] = []
        var visited: Set<String> = [serverId + "|" + agentId]
        func walk(_ serverId: String, _ id: String, _ depth: Int) {
            let siblings = (children[serverId + "|" + id] ?? []).sorted { ($0.agent.createdAt ?? .distantPast) > ($1.agent.createdAt ?? .distantPast) }
            for c in siblings where visited.insert(c.serverId + "|" + c.agent.id).inserted {
                out.append(Child(serverId: c.serverId, agent: c.agent, depth: depth))
                walk(c.serverId, c.agent.id, depth + 1)
            }
        }
        walk(serverId, agentId, 0)
        return out
    }

    /// What a session's workers are doing, by state: its direct children and its provider subagents. A finished
    /// worker counts only in the total.
    struct Counts: Equatable {
        var working = 0
        var failed = 0
        var needsInput = 0
        var total = 0

        /// A child is working while its latest turn runs and failed when it errored. A child waiting on a permission
        /// needs input.
        mutating func add(status: AgentStatus, bucket: StatusBucket) {
            total += 1
            if status == .error { failed += 1 }
            else if bucket == .needsInput { needsInput += 1 }
            else if status == .running { working += 1 }
        }

        mutating func add(_ sub: ProviderSubagent) {
            total += 1
            if sub.status == "failed" { failed += 1 }
            else if !sub.isFinished { working += 1 }
        }

        /// Only the running and waiting workers, as the sidebar row counts them.
        var runningAndWaiting: Counts { Counts(working: working, needsInput: needsInput, total: working + needsInput) }

        init(children: [Agent] = [], providerSubagents: [ProviderSubagent] = []) {
            for child in children { add(status: child.status, bucket: child.bucket) }
            for sub in providerSubagents { add(sub) }
        }

        init(working: Int = 0, failed: Int = 0, needsInput: Int = 0, total: Int) {
            self.working = working
            self.failed = failed
            self.needsInput = needsInput
            self.total = total
        }

        static func + (a: Counts, b: Counts) -> Counts {
            Counts(working: a.working + b.working, failed: a.failed + b.failed, needsInput: a.needsInput + b.needsInput,
                   total: a.total + b.total)
        }
    }

    /// One host's child summaries and the children it is archiving.
    struct HostSummaries {
        let serverId: String
        let summaries: [ChildSessionSummary]
        let pendingArchive: Set<String>
    }

    /// Direct-child counts for every parent, keyed `parentServerId|parentAgentId`; built once per sidebar update.
    static func countsByParent(_ hosts: [HostSummaries]) -> [String: Counts] {
        var out: [String: Counts] = [:]
        for host in hosts {
            for child in host.summaries where !host.pendingArchive.contains(child.id) {
                out[(child.parentServerId ?? host.serverId) + "|" + child.parentAgentId, default: Counts()]
                    .add(status: child.status, bucket: child.bucket)
            }
        }
        return out
    }
}

/// What runs underneath a session, shown on the sidebar row's second line: its running and waiting workers, its
/// background tasks, and the question or permission it is waiting on.
struct SessionActivity: Equatable {
    /// Only the running and waiting workers; the row leaves finished and failed ones out.
    var workers = SessionChildren.Counts()
    var backgroundTasks = 0
    /// What the session is waiting on the owner for; nil while it is not waiting.
    var question: String?

    /// No running or waiting workers, no background tasks and no question: the row has no second line.
    var isEmpty: Bool { workers.total == 0 && backgroundTasks == 0 && question == nil }

    /// One session's activity. `workerCounts` is the sidebar's index from `SessionChildren.countsByParent`. An inbox
    /// seat's workers and tasks are the seat's business, so its line carries only its own question.
    static func of(_ session: Agent, serverId: String, workerCounts: [String: SessionChildren.Counts],
                   providerSubagents: [ProviderSubagent], backgroundTasks: Int, isInboxSeat: Bool = false) -> SessionActivity {
        if isInboxSeat { return SessionActivity(question: question(of: session)) }
        var workers = workerCounts[serverId + "|" + session.id] ?? SessionChildren.Counts()
        for sub in providerSubagents { workers.add(sub) }
        return SessionActivity(workers: workers.runningAndWaiting, backgroundTasks: backgroundTasks, question: question(of: session))
    }

    /// A collapsed workspace's line: its sessions' workers and tasks summed, and the first question waiting.
    static func sum(_ sessions: [SessionActivity]) -> SessionActivity {
        var out = SessionActivity()
        for s in sessions {
            out.workers = out.workers + s.workers
            out.backgroundTasks += s.backgroundTasks
            if out.question == nil { out.question = s.question }
        }
        return out
    }

    /// The pending permission or question in the session's own words, or a plain "needs input" when the daemon
    /// reports the wait without the request.
    static func question(of session: Agent) -> String? {
        guard session.bucket == .needsInput else { return nil }
        let request = session.pendingPermissions.first
        let text = [request?.title, request?.description, request?.name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        return text ?? ""
    }
}
