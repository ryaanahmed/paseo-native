import Foundation
import PaseoKit

// Worker sessions are titled `sa-worker:<attempt id>` or `bl-worker:<attempt id>`, and the title cannot change,
// so they cannot be told apart by title. The seat readout knows each worker's run by its agent id: its name, the
// plan line its dispatch recorded and what it was asked for. The client shows those instead, and the title as
// it is for every session the readout does not know.

/// How the client names a worker session the readout knows.
struct WorkerName: Equatable {
    /// The run's name, e.g. "cc-d2-readers-accessory-finish-04".
    let title: String
    /// The plan file and row, then what the worker was asked for; nil when the run records neither.
    let detail: String?
    /// What the worker was asked for, else its plan line.
    let tooltip: String?
}

enum WorkerNaming {
    static let titlePrefixes = ["sa-worker:", "bl-worker:"]

    static func isWorkerTitle(_ title: String?) -> Bool {
        guard let title else { return false }
        return titlePrefixes.contains { title.hasPrefix($0) }
    }

    /// Every seat's open and settled runs by agent id. An open run wins over a settled one with the same agent,
    /// and within a kind the first seat in the readout's order wins.
    static func runs(_ state: SeatState?) -> [String: SeatRun] {
        guard let state else { return [:] }
        var out: [String: SeatRun] = [:]
        for seat in state.seats {
            for run in seat.openRuns where out[run.agentId] == nil { out[run.agentId] = run }
        }
        for seat in state.seats {
            for run in seat.settledRuns24h where out[run.agentId] == nil { out[run.agentId] = run }
        }
        return out
    }

    /// The plan file and row a run's dispatch recorded: "step2-plans-runbook.md · D2". Nil without a plan.
    static func planLine(_ run: SeatRun) -> String? {
        guard !run.plan.isEmpty else { return nil }
        let file = (run.plan as NSString).lastPathComponent
        return run.row.isEmpty ? file : file + " · " + run.row
    }

    /// The name to show for a session, or nil to show its title as it is: only a worker-titled session whose
    /// agent id the readout knows is renamed. A run without a name is named by its run directory's last part.
    static func name(agentId: String, title: String?, runs: [String: SeatRun]) -> WorkerName? {
        guard isWorkerTitle(title), let run = runs[agentId] else { return nil }
        let directoryName = (run.runDirectory as NSString).lastPathComponent
        guard let name = run.name ?? (directoryName.isEmpty ? nil : directoryName) else { return nil }
        let plan = planLine(run)
        let detailParts = [plan, run.outcome].compactMap { $0 }
        return WorkerName(title: name, detail: detailParts.isEmpty ? nil : detailParts.joined(separator: " · "),
                          tooltip: run.outcome ?? plan)
    }

    /// The title to show for a session: the worker's name when the readout knows it, else its title as today.
    static func title(of agent: Agent, runs: [String: SeatRun]) -> String {
        name(agentId: agent.id, title: agent.title, runs: runs)?.title ?? agent.displayTitle
    }

    /// Worker-titled sessions the readout does not know, by agent id.
    static func unknownWorkers(_ agents: [Agent], runs: [String: SeatRun]) -> Set<String> {
        var out: Set<String> = []
        for agent in agents where agent.archivedAt == nil && runs[agent.id] == nil && isWorkerTitle(agent.title) {
            out.insert(agent.id)
        }
        return out
    }
}
