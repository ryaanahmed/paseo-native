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

    /// What the pill says, by state, about a session's direct children and provider subagents.
    struct Counts: Equatable {
        var working = 0
        var failed = 0
        var needsInput = 0
        var total = 0

        /// A child is working while its latest turn runs and failed when it errored. A child waiting on a
        /// permission needs input. Read state is not counted: the stock pill reports what a child is doing,
        /// not whether anyone has looked at it, so it never shows children ready to review.
        init(children: [Agent], providerSubagents: [ProviderSubagent]) {
            for child in children {
                if child.status == .error { failed += 1 }
                else if child.bucket == .needsInput { needsInput += 1 }
                else if child.status == .running { working += 1 }
            }
            for sub in providerSubagents {
                if sub.status == "failed" { failed += 1 }
                else if !sub.isFinished { working += 1 }
            }
            total = children.count + providerSubagents.count
        }

        init(working: Int, failed: Int, needsInput: Int, total: Int) {
            self.working = working
            self.failed = failed
            self.needsInput = needsInput
            self.total = total
        }
    }
}
