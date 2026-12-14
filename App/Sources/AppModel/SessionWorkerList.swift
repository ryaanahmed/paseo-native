import Foundation
import Observation
import PaseoKit

/// The child sessions and provider subagents of one or more sessions on a host.
@MainActor @Observable final class SessionWorkerList {
    /// A descendant session, on the host that owns it: archive and detach go to that host.
    struct Child: Equatable, Identifiable, Sendable {
        let serverId: String
        /// The host's label when the child lives on another host than the list's sessions.
        let hostTag: String?
        let agent: Agent
        /// The number of ancestors in the same section.
        let depth: Int
        let name: WorkerName?
        let detail: String
        var id: String { serverId + "|" + agent.id }
    }

    struct ProviderRow: Equatable, Identifiable, Sendable {
        let parentId: String
        let sub: ProviderSubagent
        /// The subagent's context line with the parent session's provider first.
        let detail: String?
        var id: String { parentId + "/" + sub.id }
    }

    struct Section: Equatable, Sendable {
        var children: [Child] = []
        var providerSubagents: [ProviderRow] = []
    }

    struct Rows: Equatable, Sendable {
        let parentIds: [String]
        var active = Section()
        var finished = Section()
        /// Bulk archive targets only direct children, even when the list shows their descendants.
        var finishedChildren: [Child] = []

        var finishedCount: Int { finished.children.count + finished.providerSubagents.count }
        var canArchiveFinished: Bool { !finishedChildren.isEmpty || !finished.providerSubagents.isEmpty }
    }

    /// The rows the list's task last derived; nil until it first runs and after it stops.
    private(set) var followed: Rows?
    @ObservationIgnored private var followId: UUID?

    /// Captures changes on the main actor and prepares rows off it. Keep only the latest pending snapshot.
    func follow(model: AppModel, serverId: String, parentIds: [String]) async {
        let id = UUID()
        followId = id
        let (inputs, continuation) = AsyncStream<Inputs>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = Task {
            await followDerivation({
                Inputs(model: model, serverId: serverId, parentIds: parentIds)
            }, cost: model.derivationCost) { continuation.yield($0) }
        }

        var previous: Rows?
        for await input in inputs {
            let result = await Self.prepare(input, previous: previous)
            guard !Task.isCancelled, followId == id else { break }
            if result.changed {
                followed = result.rows
                previous = result.rows
            }
        }

        observer.cancel()
        continuation.finish()
        await observer.value
        if followId == id {
            followId = nil
            followed = nil
        }
    }

    static func make(model: AppModel, serverId: String, parentIds: [String]) async -> Rows {
        let input = Inputs(model: model, serverId: serverId, parentIds: parentIds)
        return await prepare(input).rows
    }

    /// Clears finished provider subagents and sends each archive to the child session's host.
    static func archiveFinished(_ rows: Rows, model: AppModel, host: HostStore) async {
        host.hideProviderSubagents(rows.finished.providerSubagents.map(\.sub.id))
        for child in rows.finishedChildren {
            try? await model.host(child.serverId)?.archive(child.agent.id)
        }
    }

    private struct HostInput: Sendable {
        let id: String
        let label: String
        let agents: [String: Agent]
        let childSessions: [String: [String: Agent]]
        let pendingArchive: Set<String>
        let providers: [JSONValue]
    }

    private struct Inputs: Sendable {
        let serverId: String
        let parentIds: [String]
        let hosts: [HostInput]
        let providerSubagents: [(parentId: String, provider: String?, subagents: [ProviderSubagent])]
        let workerRuns: [String: SeatRun]

        @MainActor init(model: AppModel, serverId: String, parentIds: [String]) {
            self.serverId = serverId
            self.parentIds = parentIds
            hosts = model.hosts.map {
                HostInput(id: $0.id, label: $0.label, agents: $0.agents, childSessions: $0.childSessions,
                          pendingArchive: $0.pendingArchive, providers: $0.providers)
            }
            if let host = model.host(serverId) {
                providerSubagents = parentIds.map { ($0, host.agents[$0]?.provider, host.providerSubagents(of: $0)) }
            } else {
                providerSubagents = []
            }
            workerRuns = model.seats.workerRuns
        }
    }

    @concurrent private static func prepare(_ input: Inputs, previous: Rows? = nil) async -> (rows: Rows, changed: Bool) {
        let rows = buildRows(input)
        return (rows, rows != previous)
    }

    nonisolated private static func buildRows(_ input: Inputs) -> Rows {
        // Include watched children in background workspaces the directory leaves out.
        let hosts = input.hosts.map {
            SessionChildren.HostSessions(serverId: $0.id, agents: Array($0.agents.values) + $0.childSessions.values.flatMap(\.values),
                                         pendingArchive: $0.pendingArchive)
        }
        let byId = Dictionary(input.hosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var rows = Rows(parentIds: input.parentIds)

        // Count ancestors within each section so splitting the tree leaves no row under an unrelated worker.
        for parentId in input.parentIds {
            var ancestorDepths = [(active: 0, finished: 0)]
            for child in SessionChildren.descendants(of: parentId, on: input.serverId, hosts: hosts) {
                guard let owner = byId[child.serverId] else { continue }
                let agent = child.agent
                let finished = isFinished(agent)
                var depths = ancestorDepths[child.depth]
                let name = WorkerNaming.name(agentId: agent.id, title: agent.title, runs: input.workerRuns)
                let row = Child(serverId: child.serverId, hostTag: child.serverId == input.serverId ? nil : owner.label,
                                agent: agent, depth: finished ? depths.finished : depths.active, name: name,
                                detail: childDetail(agent, name: name, entries: owner.providers))
                if finished {
                    rows.finished.children.append(row)
                    if child.depth == 0 { rows.finishedChildren.append(row) }
                    depths.finished += 1
                } else {
                    rows.active.children.append(row)
                    depths.active += 1
                }
                if ancestorDepths.count == child.depth + 1 {
                    ancestorDepths.append(depths)
                } else {
                    ancestorDepths[child.depth + 1] = depths
                }
            }
        }

        let entries = byId[input.serverId]?.providers ?? []
        for (parentId, provider, subagents) in input.providerSubagents {
            for sub in subagents {
                let detail = provider.map { ProviderName.subagentDetail(sub, provider: $0, entries: entries) } ?? sub.detail
                let row = ProviderRow(parentId: parentId, sub: sub, detail: detail)
                if sub.isFinished {
                    rows.finished.providerSubagents.append(row)
                } else {
                    rows.active.providerSubagents.append(row)
                }
            }
        }
        return rows
    }

    nonisolated private static func isFinished(_ agent: Agent) -> Bool {
        switch agent.status {
        case .idle, .error, .closed: return agent.bucket != .needsInput
        case .running, .initializing, .unknown: return false
        }
    }

    /// A child worker's detail line: its provider and model, "running" while it runs, and the worker's context.
    nonisolated private static func childDetail(_ agent: Agent, name: WorkerName?, entries: [JSONValue]) -> String {
        let provider = ProviderName.withModel(agent.model, provider: agent.provider, entries: entries)
        let running = agent.status == .running ? String(localized: "运行中", bundle: AppBuild.resources) : nil
        return [provider, running, name?.detail].compactMap { $0 }.joined(separator: " · ")
    }
}
