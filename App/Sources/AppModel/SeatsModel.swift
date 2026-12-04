import Foundation
import Observation
import PaseoKit

// The Seats page's state: the `seat_state` readout from the `sa-inbox` plugin, read every minute while the page
// is in front and every two minutes otherwise, the worker lookup built from it, and each seat's plan check. The
// page itself is one finished value per seat, derived by `SeatsPage.content` from the readout and what the client
// already holds (the seat's session, its workers, its inbox conversations), so its views only draw.

/// A seat's live state, from its session.
enum SeatActivity: Equatable {
    case running(turnStartedAt: Date?)
    /// Stopped on a permission prompt or a question.
    case waitingOnPermission
    case failed
    case idle(since: Date?)
}

/// What the plan check button shows for one seat.
enum SeatCheckButton: Equatable {
    /// "Run plan check now".
    case ready
    /// The question before a check starts is on screen.
    case confirming
    /// Disabled, "running since 09:42".
    case running(since: String)
}

/// One seat's block on the Seats page, top to bottom: the seat and what it is doing, its open conversations, its
/// plans. Every string is final; the view formats nothing.
struct SeatCard: Identifiable, Equatable {
    var id: String { name }
    let name: String
    /// The seat's session, which its name opens; nil when no connected host has it.
    let session: AgentRef?
    /// The seat's agent id from the readout or the inbox, which relative plan paths are resolved against.
    let agentId: String?
    /// The session's status mark; nil without a session.
    let bucket: StatusBucket?
    /// "mid-turn since 09:42", "idle since 08:10", "no session".
    let status: String
    let runningWorkers: Int
    /// "2 workers running"; nil when none run.
    let workers: String?
    let conversations: [SeatConversationLine]
    let plans: [SeatPlanLine]
    let check: SeatCheckButton
    /// The plugin's answer when the last check did not start.
    let checkError: String?
}

/// An open inbox conversation with the seat.
struct SeatConversationLine: Identifiable, Equatable {
    let id: String
    let subject: String
    let waitingOnYou: Bool
    /// "waiting on you", "waiting on Engine".
    let waitingOn: String
}

/// One bound plan: its name and the files a click opens, and the results not yet written into it.
struct SeatPlanLine: Identifiable, Equatable {
    var id: String { root }
    let root: String
    /// "engine-command-calls/" for a folder, "engine-small-work.md" for a file.
    let name: String
    /// The file the name opens: the plan itself for a file plan; nil for a folder, which offers `links`.
    let namePath: String?
    /// A folder's STATUS.md and README.md.
    let links: [SeatPlanLink]
    /// "Results not yet written into the plan", or "… in the published plan" for a product plan.
    let staleHeading: String
    /// Empty when the plan has none or the readout has no `staleRows`; the view then shows nothing extra.
    let stale: [SeatStaleLine]
}

struct SeatPlanLink: Identifiable, Equatable {
    var id: String { path }
    let title: String
    /// Relative to the workspace root, as the readout gives roots.
    let path: String
}

struct SeatStaleLine: Identifiable, Equatable {
    var id: String { runDirectory + "|" + row }
    let row: String
    /// "returned 09:12".
    let returned: String
    let runDirectory: String
}

/// The whole page: the blocks, the time of the readout and the last read's error.
struct SeatsPageContent: Equatable {
    var cards: [SeatCard] = []
    /// "read 09:42:10"; nil before a readout arrives.
    var readAt: String?
    var error: String?
}

/// The seat's open conversations by state. Closed ones are left out.
struct SeatMail: Equatable {
    var waitingOnYou: [InboxConversation] = []
    var waitingOnSeat: [InboxConversation] = []

    var isEmpty: Bool { waitingOnYou.isEmpty && waitingOnSeat.isEmpty }
    var conversations: [InboxConversation] { waitingOnYou + waitingOnSeat }
}

/// A seat's plan check: started from the button and counted as running until the bound passes, or failed to start.
enum SeatCheck: Equatable {
    case running(since: Date)
    case failed(String)
}

enum SeatsPage {
    /// A seat in the readout's order: its name, its agent id and its record. Without a readout, the seats the
    /// inbox's `list` returned, so the page still shows each seat's session, workers and mail.
    struct Seat: Equatable {
        let name: String
        let agentId: String?
        let record: SeatRecord?
    }

    static func seats(state: SeatState?, inboxSeats: [InboxSeat]) -> [Seat] {
        if let state {
            return state.seats.map { record in
                let agentId = record.agentId ?? inboxSeats.first { $0.name == record.seat }?.agentId
                return Seat(name: record.seat, agentId: agentId, record: record)
            }
        }
        return inboxSeats.map { Seat(name: $0.name, agentId: $0.agentId, record: nil) }
    }

    /// The page from its inputs. `session` finds a seat's session by agent id; `runningWorkers` counts a session's
    /// running workers. Runs once per change of what it reads, never in a view's `body`.
    static func content(state: SeatState?, stateError: String?, readAt: Date?, inboxSeats: [InboxSeat],
                        conversations: [InboxConversation], checks: [String: SeatCheck], confirming: String?,
                        session: (String?) -> (serverId: String, agent: Agent)?, runningWorkers: (AgentRef) -> Int,
                        now: Date) -> SeatsPageContent {
        let cards = seats(state: state, inboxSeats: inboxSeats).map { seat in
            let found = session(seat.agentId)
            let ref = found.map { AgentRef(serverId: $0.serverId, agentId: $0.agent.id) }
            let running = ref.map(runningWorkers) ?? 0
            return SeatCard(
                name: seat.name, session: ref, agentId: seat.agentId, bucket: found?.agent.bucket,
                status: found.map { statusText(activity(of: $0.agent), now: now) }
                    ?? String(localized: "no session", bundle: AppBuild.resources),
                runningWorkers: running, workers: workersText(running),
                conversations: conversationLines(seat: seat.name, conversations: conversations),
                plans: (seat.record?.plans ?? []).map { planLine($0, now: now) },
                check: checkButton(checks[seat.name], confirming: confirming == seat.name, now: now),
                checkError: checkError(checks[seat.name]))
        }
        return SeatsPageContent(cards: cards,
                                readAt: readAt.map { String(localized: "read \(clock($0, now: now, seconds: true))", bundle: AppBuild.resources) },
                                error: stateError)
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
        return .idle(since: agent.updatedAt)
    }

    static func statusText(_ activity: SeatActivity, now: Date) -> String {
        switch activity {
        case .running(let start?):
            return String(localized: "mid-turn since \(clock(start, now: now))", bundle: AppBuild.resources)
        case .running(nil):
            return String(localized: "mid-turn", bundle: AppBuild.resources)
        case .waitingOnPermission:
            return String(localized: "stopped on a permission prompt", bundle: AppBuild.resources)
        case .failed:
            return String(localized: "stopped on an error", bundle: AppBuild.resources)
        case .idle(let since?):
            return String(localized: "idle since \(clock(since, now: now))", bundle: AppBuild.resources)
        case .idle(nil):
            return String(localized: "idle", bundle: AppBuild.resources)
        }
    }

    static func workersText(_ running: Int) -> String? {
        switch running {
        case 0: nil
        case 1: String(localized: "1 worker running", bundle: AppBuild.resources)
        default: String(localized: "\(running) workers running", bundle: AppBuild.resources)
        }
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

    /// The open conversations, those waiting on him first, each in the plugin's order (newest first).
    static func conversationLines(seat: String, conversations: [InboxConversation]) -> [SeatConversationLine] {
        let mail = mail(seat: seat, conversations: conversations)
        let you = String(localized: "waiting on you", bundle: AppBuild.resources)
        let them = String(localized: "waiting on \(seat)", bundle: AppBuild.resources)
        return mail.waitingOnYou.map { SeatConversationLine(id: $0.id, subject: $0.subject, waitingOnYou: true, waitingOn: you) }
            + mail.waitingOnSeat.map { SeatConversationLine(id: $0.id, subject: $0.subject, waitingOnYou: false, waitingOn: them) }
    }

    /// A plan's line: a file opens itself; a folder offers its STATUS.md and README.md.
    static func planLine(_ plan: SeatPlan, now: Date) -> SeatPlanLine {
        let folder = plan.root.hasSuffix("/") ? String(plan.root.dropLast()) : plan.root
        let links = plan.kind == .directory
            ? ["STATUS.md", "README.md"].map { SeatPlanLink(title: $0, path: folder + "/" + $0) }
            : []
        let heading = plan.root.hasPrefix("StrengthArchitect-/")
            ? String(localized: "Results not yet in the published plan", bundle: AppBuild.resources)
            : String(localized: "Results not yet written into the plan", bundle: AppBuild.resources)
        let stale = (plan.staleRows ?? []).map { row in
            SeatStaleLine(row: row.row.isEmpty ? "—" : row.row,
                          returned: row.returnedAt.map { String(localized: "returned \(clock($0, now: now))", bundle: AppBuild.resources) } ?? "",
                          runDirectory: row.runDirectory)
        }
        return SeatPlanLine(root: plan.root, name: rootName(plan), namePath: plan.kind == .file ? plan.root : nil,
                            links: links, staleHeading: heading, stale: stale)
    }

    /// A root as the page names it: the directory's name with a slash, or the file's name.
    static func rootName(_ plan: SeatPlan) -> String {
        let name = (plan.root as NSString).lastPathComponent
        return plan.kind == .directory ? name + "/" : name
    }

    /// The plugin's answer when the seat's last check did not start.
    static func checkError(_ check: SeatCheck?) -> String? {
        guard case .failed(let message) = check else { return nil }
        return message
    }

    static func checkButton(_ check: SeatCheck?, confirming: Bool, now: Date) -> SeatCheckButton {
        if case .running(let since) = check { return .running(since: clock(since, now: now)) }
        return confirming ? .confirming : .ready
    }

    /// A time as the page shows it: "09:42" today, "3 Dec 09:42" on another day.
    static func clock(_ date: Date, now: Date, seconds: Bool = false) -> String {
        let time: Date.FormatStyle = seconds ? .dateTime.hour().minute().second() : .dateTime.hour().minute()
        if Calendar.current.isDate(date, inSameDayAs: now) { return date.formatted(time) }
        return date.formatted(time.day().month(.abbreviated))
    }
}

/// A plugin error in its own words; any other error as Swift prints it.
func seatErrorText(_ error: Error) -> String {
    if case InboxError.plugin(let message) = error { return message }
    return "\(error)"
}

@MainActor @Observable
final class SeatsModel {
    /// The last readout that decoded. A later failure keeps it on the page with the error above the blocks.
    private(set) var state: SeatState?
    /// The last call's error, or nil when it succeeded.
    private(set) var stateError: String?
    private(set) var reading = false
    /// When the shown readout arrived.
    private(set) var readAt: Date?
    /// Each seat's plan check, by seat name.
    private(set) var checks: [String: SeatCheck] = [:]
    /// The seat whose "Run plan check now" question is on screen.
    private(set) var confirmingCheck: String?
    /// Every seat's open and settled runs by agent id, which name worker sessions across the client.
    private(set) var workerRuns: [String: SeatRun] = [:]

    @ObservationIgnored private var lastPoll: Date?
    /// Worker sessions the lookup lacks that no read has been made for yet, noted as each session arrives.
    @ObservationIgnored private(set) var unknownWorkers: Set<String> = []
    /// Worker sessions a read has already been made for because the lookup lacked them.
    @ObservationIgnored private var askedForWorkers: Set<String> = []
    @ObservationIgnored private var lastWorkerRead: Date?
    /// When the earliest running check passes its bound; nil while none runs.
    @ObservationIgnored private var nextCheckExpiry: Date?
    /// Wakes the poll loop before its due time: the page came to the front or left it, a worker the lookup lacks
    /// arrived, a check started, or the inbox found its host.
    @ObservationIgnored let wake = LoopWake()

    /// Seconds between `seat_state` calls: a minute while the page is in front, two minutes otherwise, so the
    /// worker names stay fresh while a host has the plugin.
    static func pollInterval(frontmost: Bool) -> TimeInterval { frontmost ? 60 : 120 }
    /// The least time between two reads made because a worker appeared that the lookup lacks.
    static let newWorkerInterval: TimeInterval = 15
    /// How long a started check counts as running. Neither the readout nor the plugin says when a check ends, so
    /// the button stays disabled for this long after the click. Checks on 4 December took one to three minutes;
    /// the helper itself refuses a second check of a seat while one runs.
    static let checkBound: TimeInterval = 15 * 60

    func isDue(now: Date, frontmost: Bool) -> Bool {
        guard let lastPoll else { return true }
        return now.timeIntervalSince(lastPoll) >= Self.pollInterval(frontmost: frontmost)
    }

    /// When the poll loop next has work: the earliest of the next regular read, the next read for an unknown
    /// worker, and the end of a running check. With no host to read (`reachable` false) only the check's end
    /// remains, and a wake starts reading again. `.distantPast` means now. Compares dates; scans nothing.
    func nextDue(frontmost: Bool, reachable: Bool) -> Date? {
        var next = nextCheckExpiry
        guard reachable else { return next }
        let poll = lastPoll.map { $0.addingTimeInterval(Self.pollInterval(frontmost: frontmost)) } ?? .distantPast
        next = min(next ?? poll, poll)
        if !unknownWorkers.isEmpty {
            let workerRead = lastWorkerRead.map { $0.addingTimeInterval(Self.newWorkerInterval) } ?? .distantPast
            next = min(next ?? workerRead, workerRead)
        }
        return next
    }

    /// Notes a worker session the lookup lacks. A worker a read was already made for is not noted again.
    func noteUnknownWorker(_ agentId: String) {
        guard workerRuns[agentId] == nil, !askedForWorkers.contains(agentId) else { return }
        if unknownWorkers.insert(agentId).inserted { wake.wake() }
    }

    /// Whether to read now for the workers noted as unknown: once per worker, at most once every 15 seconds. A
    /// worker held back by the 15 seconds is read for on a later call. Compares one date; scans nothing.
    func readsForUnknownWorkers(now: Date) -> Bool {
        guard !unknownWorkers.isEmpty else { return false }
        if let lastWorkerRead, now.timeIntervalSince(lastWorkerRead) < Self.newWorkerInterval { return false }
        askedForWorkers.formUnion(unknownWorkers)
        unknownWorkers.removeAll()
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
            // A worker the readout now names needs no read of its own.
            if !unknownWorkers.isEmpty { unknownWorkers = unknownWorkers.filter { runs[$0] == nil } }
            stateError = nil
            readAt = now
        } catch {
            stateError = seatErrorText(error)
        }
    }

    // MARK: The plan check

    func isChecking(_ seat: String) -> Bool {
        if case .running = checks[seat] { return true }
        return false
    }

    /// The button's click: asks once before a check starts. A seat whose check runs is not asked.
    func askToCheck(_ seat: String) {
        guard !isChecking(seat) else { return }
        confirmingCheck = seat
    }

    func cancelCheck() {
        if confirmingCheck != nil { confirmingCheck = nil }
    }

    /// The question's "Run" answer: marks the check running from now, then asks the plugin to start it. A failure
    /// to start shows the plugin's answer and enables the button again. A check already running is not doubled.
    func startCheck(seat: String, client: InboxClient?, now: Date = Date()) async {
        if confirmingCheck == seat { confirmingCheck = nil }
        guard let client, !isChecking(seat) else { return }
        checks[seat] = .running(since: now)
        nextCheckExpiry = min(nextCheckExpiry ?? .distantFuture, now.addingTimeInterval(Self.checkBound))
        // The loop may be asleep past the new bound.
        wake.wake()
        do {
            _ = try await client.seatHealth(seat: seat)
        } catch {
            checks[seat] = .failed(seatErrorText(error))
        }
    }

    /// Ends every check that has passed its bound. Runs on each wake of the poll loop, which wakes at the earliest
    /// bound; until a bound passes it compares one date and touches nothing else.
    func expireChecks(now: Date) {
        guard let next = nextCheckExpiry, now >= next else { return }
        var earliest: Date?
        for (seat, check) in checks {
            guard case .running(let since) = check else { continue }
            let end = since.addingTimeInterval(Self.checkBound)
            if now >= end { checks[seat] = nil } else { earliest = min(earliest ?? end, end) }
        }
        nextCheckExpiry = earliest
    }
}
