import Foundation
import Observation
import PaseoKit

/// What a worker list draws for one or more sessions on a host: their child sessions as an indented tree and their
/// provider subagents. While a list is on screen it follows the rows, derived once per change of the hosts'
/// sessions, the children they read, the parents' provider subagents or the worker names.
@MainActor @Observable final class SessionWorkerList {
    /// A descendant session, on the host that owns it: archive and detach go to that host.
    struct Child: Equatable, Identifiable {
        let serverId: String
        /// The host's label when the child lives on another host than the list's sessions.
        let hostTag: String?
        let agent: Agent
        /// 0 for a direct child, 1 for a grandchild, and so on.
        let depth: Int
        let name: WorkerName?
        /// The worker's provider and model, "running" while it runs, then its plan line: "Copilot · gpt-5 · 运行中".
        let detail: String
        var id: String { serverId + "|" + agent.id }

        /// Finished direct children are the ones `Archive finished` archives.
        var isFinished: Bool { depth == 0 && (agent.status == .idle || agent.status == .error) }
    }

    struct ProviderRow: Equatable, Identifiable {
        let parentId: String
        let sub: ProviderSubagent
        /// The subagent's context line with the parent session's provider first: "Claude · Explore · Opus 5.5".
        let detail: String?
        var id: String { parentId + "/" + sub.id }
    }

    struct Rows: Equatable {
        /// The sessions these rows list the workers of.
        let parentIds: [String]
        var children: [Child] = []
        var providerSubagents: [ProviderRow] = []

        var finishedChildren: [Child] { children.filter(\.isFinished) }
        var finishedCount: Int { providerSubagents.filter(\.sub.isFinished).count + finishedChildren.count }
    }

    /// The rows the list's task last derived; nil until it first runs and after it stops.
    private(set) var followed: Rows?

    /// The rows for `parentIds`: the followed ones, or, before the task first derives them for these sessions,
    /// the rows as they are now.
    func rows(model: AppModel, serverId: String, parentIds: [String]) -> Rows {
        if let followed, followed.parentIds == parentIds { return followed }
        return Self.make(model: model, serverId: serverId, parentIds: parentIds)
    }

    /// Keeps `followed` current until the calling task is cancelled.
    func follow(model: AppModel, serverId: String, parentIds: [String]) async {
        await followDerivation({ Self.make(model: model, serverId: serverId, parentIds: parentIds) },
                               cost: model.derivationCost) { rows in
            if self.followed != rows { self.followed = rows }
        }
        followed = nil
    }

    /// Every descendant of the sessions, depth first, on any host; then the sessions' provider subagents. Children
    /// come from each host's directory and from the children the list reads, which include the workers in
    /// background workspaces that the directory leaves out.
    static func make(model: AppModel, serverId: String, parentIds: [String]) -> Rows {
        let hosts = model.hosts.map { h in
            SessionChildren.HostSessions(serverId: h.id, agents: Array(h.agents.values) + h.childSessions.values.flatMap(\.values),
                                         pendingArchive: h.pendingArchive)
        }
        let byId = Dictionary(model.hosts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var rows = Rows(parentIds: parentIds)

        // Child sessions, each with the worker name the seats readout gives it and its provider in the detail line.
        for parentId in parentIds {
            for child in SessionChildren.descendants(of: parentId, on: serverId, hosts: hosts) {
                guard let owner = byId[child.serverId] else { continue }
                let name = model.workerName(child.agent)
                rows.children.append(Child(serverId: child.serverId, hostTag: child.serverId == serverId ? nil : owner.label,
                                           agent: child.agent, depth: child.depth, name: name,
                                           detail: childDetail(child.agent, name: name, entries: owner.providers)))
            }
        }

        // Provider subagents of the sessions themselves, named by the provider their parent session runs on.
        if let host = model.host(serverId) {
            for parentId in parentIds {
                let provider = host.agents[parentId]?.provider
                rows.providerSubagents += host.providerSubagents(of: parentId).map { sub in
                    var detail = sub.detail
                    if let provider { detail = ProviderName.subagentDetail(sub, provider: provider, entries: host.providers) }
                    return ProviderRow(parentId: parentId, sub: sub, detail: detail)
                }
            }
        }
        return rows
    }

    /// A child worker's detail line: its provider and model, "running" while it runs, and a named worker's plan line.
    static func childDetail(_ agent: Agent, name: WorkerName?, entries: [JSONValue]) -> String {
        let provider = ProviderName.withModel(agent.model, provider: agent.provider, entries: entries)
        let running = agent.status == .running ? String(localized: "运行中", bundle: AppBuild.resources) : nil
        return [provider, running, name?.detail].compactMap { $0 }.joined(separator: " · ")
    }
}
