import Foundation
import Observation
import PaseoKit

// The Seats page's state: the `seat_state` readout from the `sa-inbox` plugin, read every minute while the page
// is in front and every two minutes otherwise, the worker lookup built from it, and each seat's last Health read.
// The joins with what the client already holds (the seat's session, its workers, its inbox conversations) are
// plain functions so they are tested without a daemon.

/// One seat's block, in the record's order. `record` is nil while the readout is missing or failed; the block
/// then shows the seat from the inbox's `list` with its session, workers and mail.
struct SeatBlock: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let agentId: String?
    let record: SeatRecord?
}

/// A seat's live state, from its session.
enum SeatActivity: Equatable {
    case running(turnStartedAt: Date?)
    /// Stopped on a permission prompt or a question.
    case waitingOnPermission
    case failed
    case idle
}

/// The seat's inbox conversations that are still open, in the plugin's order (newest first).
struct SeatMail: Equatable {
    var waitingOnYou: [InboxConversation] = []
    var waitingOnSeat: [InboxConversation] = []

    var isEmpty: Bool { waitingOnYou.isEmpty && waitingOnSeat.isEmpty }
    var conversations: [InboxConversation] { waitingOnYou + waitingOnSeat }
}

enum SeatsPage {
    /// The seats in the readout's order with their records. Without a readout, the seats the inbox's `list`
    /// returned, so the page still shows each seat's session, workers and mail.
    static func blocks(state: SeatState?, inboxSeats: [InboxSeat]) -> [SeatBlock] {
        if let state {
            return state.seats.map { record in
                let agentId = record.agentId ?? inboxSeats.first { $0.name == record.seat }?.agentId
                return SeatBlock(name: record.seat, agentId: agentId, record: record)
            }
        }
        return inboxSeats.map { SeatBlock(name: $0.name, agentId: $0.agentId, record: nil) }
    }

    /// The seat's session by its agent id: on the preferred host (the one with the plugin) first, then any other.
    /// An archived session counts as none.
    static func session(agentId: String?, hosts: [(serverId: String, agents: [String: Agent])],
                        preferred: String?) -> (serverId: String, agent: Agent)? {
        guard let agentId else { return nil }
        let ordered = hosts.filter { $0.serverId == preferred } + hosts.filter { $0.serverId != preferred }
        for host in ordered {
            if let agent = host.agents[agentId], agent.archivedAt == nil { return (host.serverId, agent) }
        }
        return nil
    }

    static func activity(of agent: Agent) -> SeatActivity {
        if agent.bucket == .needsInput { return .waitingOnPermission }
        if agent.status == .running { return .running(turnStartedAt: agent.activeTurnStartedAt) }
        if agent.status == .error { return .failed }
        return .idle
    }

    /// How long the running turn has run: "14m", "1h 05m"; under a minute is "<1m".
    static func turnLength(since start: Date, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(start) / 60))
        if minutes < 1 { return "<1m" }
        if minutes < 60 { return "\(minutes)m" }
        return String(format: "%dh %02dm", minutes / 60, minutes % 60)
    }

    /// The share of the context window the session's last turn used, when the client already has it.
    static func contextPercent(_ agent: Agent) -> Int? {
        guard let usage = agent.lastUsage, let max = usage.contextWindowMaxTokens, max > 0,
              let used = usage.contextWindowUsedTokens else { return nil }
        return Int((used / max * 100).rounded())
    }

    /// The model's label from the host's providers snapshot ("Fable 5.2"), else its id.
    static func modelLabel(model: String?, provider: String, providers: [JSONValue]) -> String? {
        guard let model, !model.isEmpty else { return nil }
        let entry = providers.first { $0["provider"]?.stringValue == provider }
        let listed = (entry?["models"]?.arrayValue ?? []).first { $0["id"]?.stringValue == model }
        return listed?["label"]?.stringValue ?? model
    }


    /// The seat's open conversations by state. Closed ones are left out.
    static func mail(seat: String, conversations: [InboxConversation]) -> SeatMail {
        var mail = SeatMail()
        for c in conversations where c.seat == seat {
            switch c.state {
            case .waitingOnYou: mail.waitingOnYou.append(c)
            case .waitingOnSeat: mail.waitingOnSeat.append(c)
            case .closed: break
            }
        }
        return mail
    }

    /// A root as the page names it: the directory's name with a slash, or the file's name.
    static func rootName(_ plan: SeatPlan) -> String {
        let name = (plan.root as NSString).lastPathComponent
        return plan.kind == .directory ? name + "/" : name
    }
}

/// The line under a seat after its Health read button was pressed.
enum SeatHealthLine: Equatable {
    case starting
    case started(SeatHealthStart)
    case failed(String)
}

/// A plugin error in its own words; any other error as Swift prints it.
func seatErrorText(_ error: Error) -> String {
    if case InboxError.plugin(let message) = error { return message }
    return "\(error)"
}

@MainActor @Observable
final class SeatsModel {
    /// The last readout that decoded. A later failure keeps it on the page with the error above the plans.
    private(set) var state: SeatState?
    /// The last call's error, or nil when it succeeded.
    private(set) var stateError: String?
    private(set) var reading = false
    /// When the shown readout arrived.
    private(set) var readAt: Date?
    private(set) var health: [String: SeatHealthLine] = [:]
    /// Every seat's open and settled runs by agent id, which name worker sessions across the client.
    private(set) var workerRuns: [String: SeatRun] = [:]

    @ObservationIgnored private var lastPoll: Date?
    /// Worker sessions a read has already been made for because the lookup lacked them.
    @ObservationIgnored private var askedForWorkers: Set<String> = []
    @ObservationIgnored private var lastWorkerRead: Date?

    /// Seconds between `seat_state` calls: a minute while the page is in front, two minutes otherwise, so the
    /// worker names stay fresh while a host has the plugin.
    static func pollInterval(frontmost: Bool) -> TimeInterval { frontmost ? 60 : 120 }
    /// The least time between two reads made because a worker appeared that the lookup lacks.
    static let newWorkerInterval: TimeInterval = 15

    func isDue(now: Date, frontmost: Bool) -> Bool {
        guard let lastPoll else { return true }
        return now.timeIntervalSince(lastPoll) >= Self.pollInterval(frontmost: frontmost)
    }

    /// Whether to read now for workers the lookup lacks: once per worker, at most once every 15 seconds. A worker
    /// held back by the 15 seconds is read for on a later call.
    func readsForUnknownWorkers(_ unknown: Set<String>, now: Date) -> Bool {
        let fresh = unknown.subtracting(askedForWorkers)
        guard !fresh.isEmpty else { return false }
        if let lastWorkerRead, now.timeIntervalSince(lastWorkerRead) < Self.newWorkerInterval { return false }
        askedForWorkers.formUnion(fresh)
        lastWorkerRead = now
        return true
    }

    /// Reads every seat's readout. No client (no host with the plugin) clears the page and the lookup and makes
    /// no call. A call already in flight is not doubled.
    func refresh(client: InboxClient?, now: Date = Date()) async {
        guard let client else {
            // Assigned only when they change: this runs every second while no host has the plugin.
            if state != nil { state = nil }
            if !workerRuns.isEmpty { workerRuns = [:] }
            if stateError != nil { stateError = nil }
            if readAt != nil { readAt = nil }
            lastPoll = nil
            return
        }
        guard !reading else { return }
        reading = true
        lastPoll = now
        defer { reading = false }
        do {
            let fresh = try await client.seatState()
            if fresh != state { state = fresh }
            let runs = WorkerNaming.runs(fresh)
            if runs != workerRuns { workerRuns = runs }
            stateError = nil
            readAt = now
        } catch {
            stateError = seatErrorText(error)
        }
    }

    /// Starts the seat's health read and shows its run directory or the error.
    func readHealth(seat: String, client: InboxClient?) async {
        guard let client else { return }
        health[seat] = .starting
        do {
            let started = try await client.seatHealth(seat: seat)
            health[seat] = .started(started)
        } catch {
            health[seat] = .failed(seatErrorText(error))
        }
    }
}
