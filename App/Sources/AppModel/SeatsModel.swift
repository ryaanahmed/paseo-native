import Foundation
import Observation
import PaseoKit

// The Seats page's state: the `seat_state` readout from the `sa-inbox` plugin, read every minute while the page
// is in front and every two minutes otherwise, the worker lookup built from it, and each seat's plan check. The
// page itself is one finished value per seat, derived by `SeatsPage.content` from the readout and what the client
// already holds (the seat's session, its workers, its inbox conversations), so its views only draw. Each plan's
// progress lines depend on the readout alone and are derived once per readout, in `SeatsModel.refresh`.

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
    let primarySession: SeatSessionLine
    let coordinatorSession: SeatSessionLine?
    /// The seat's agent id from the readout or the inbox, which relative plan paths are resolved against.
    let agentId: String?
    let workerParents: [SeatWorkerParents]
    let runningWorkers: Int
    /// "2 workers running"; nil when none run.
    let workers: String?
    let conversations: [SeatConversationLine]
    let plans: [SeatPlanLine]
    let check: SeatCheckButton
    /// The plugin's answer when the last check did not start.
    let checkError: String?
}

/// The text, mark and destination for one session line on a seat card.
struct SeatSessionLine: Equatable {
    let title: String
    let session: AgentRef?
    let bucket: StatusBucket?
    let status: String
    let model: String?
    let context: String?
}

/// The parent sessions whose workers appear together in a host's worker list.
struct SeatWorkerParents: Identifiable, Equatable {
    var id: String { serverId }
    let serverId: String
    var agentIds: [String]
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
    /// Nil when the readout has no progress for the plan or the plan has no rows; the view then shows nothing.
    let progress: SeatPlanProgress?
}

/// A bound plan's progress as the page draws it: the whole plan's bar and counts, the rows whose work landed while
/// the plan does not say so, and for a plan of several files each file's line behind a disclosure.
struct SeatPlanProgress: Equatable, Sendable {
    let total: SeatProgressLine
    /// "3 rows landed, plan not updated"; nil when every row the records put on main is marked so.
    let unmarked: String?
    /// The warning's hover text: the unmarked row IDs, one line per file for a plan of several files.
    let unmarkedRows: String
    /// "8 files", the disclosure's label; nil for a plan of one file, which has no per-file lines.
    let filesLabel: String?
    /// Empty for a plan of one file.
    let files: [SeatFileProgressLine]
}

/// One count line: the bar's widths and the counts in words.
struct SeatProgressLine: Equatable, Sendable {
    let bar: SeatProgressBar
    /// "108 of 169 on main · 2 at the gate · 40 built · 8 running"; a state with no rows is left out, and not
    /// started is what remains.
    let text: String
}

/// The bar's five segments in points, left to right. A state with rows is at least `SeatsPage.barMinimum` wide so
/// two rows at the gate show; the five add up to `SeatsPage.barWidth`.
struct SeatProgressBar: Equatable, Sendable {
    var onMain: CGFloat = 0
    var atGate: CGFloat = 0
    var built: CGFloat = 0
    var running: CGFloat = 0
    var notStarted: CGFloat = 0
}

/// One plan file under the disclosure, with its parents still being built.
struct SeatFileProgressLine: Identifiable, Equatable, Sendable {
    var id: String { file }
    /// As the readout names it.
    let file: String
    /// The file's path under the plan folder: "step5-reply-runbook.md", "designs/c5-design.md".
    let name: String
    /// The file a click opens, relative to the workspace root as plan roots are; nil when the file does not sit
    /// under the plan's folder.
    let path: String?
    let line: SeatProgressLine
    /// Its rows built in pieces that are neither all on main nor all not started, in the readout's order.
    let parents: [SeatParentProgressLine]
}

struct SeatParentProgressLine: Identifiable, Equatable, Sendable {
    var id: String { row }
    let row: String
    let line: SeatProgressLine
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
    struct Seat: Equatable {
        let name: String
        let agentId: String?
        let coordinatorAgentId: String?
        let record: SeatRecord?
    }

    static func seats(state: SeatState?, inboxSeats: [InboxSeat]) -> [Seat] {
        guard let state else {
            return inboxSeats.map {
                Seat(name: $0.name, agentId: $0.agentId, coordinatorAgentId: $0.coordinatorAgentId, record: nil)
            }
        }

        // Keep the readout's order and plans. The inbox names the coordinator the sidebar hides.
        let inboxByName = Dictionary(inboxSeats.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let names = Set(state.seats.map(\.seat))
        return state.seats.map { record in
            let inbox = inboxByName[record.seat]
            return Seat(name: record.seat, agentId: record.agentId ?? inbox?.agentId,
                        coordinatorAgentId: inbox?.coordinatorAgentId ?? record.coordinatorAgentId, record: record)
        } + inboxSeats.compactMap { seat in
            // A newer inbox list can name a split seat the last readout does not have yet.
            guard let coordinatorId = seat.coordinatorAgentId, !names.contains(seat.name) else { return nil }
            return Seat(name: seat.name, agentId: seat.agentId, coordinatorAgentId: coordinatorId, record: nil)
        }
    }

    /// The page from its inputs. `session` finds a seat's session by agent id; `runningWorkers` counts a session's
    /// running workers. Runs once per change of what it reads, never in a view's `body`.
    /// `progress` is `SeatsPage.progress(state)`, derived once per readout.
    static func content(state: SeatState?, progress: [String: SeatPlanProgress], stateError: String?, readAt: Date?,
                        inboxSeats: [InboxSeat], conversations: [InboxConversation], checks: [String: SeatCheck],
                        confirming: String?,
                        session: (String?) -> (serverId: String, agent: Agent)?, runningWorkers: (AgentRef) -> Int,
                        now: Date) -> SeatsPageContent {
        // Join each thread once, even when there are hundreds of projects.
        let bySeat = projectMail(state, conversations)
        let cards = seats(state: state, inboxSeats: inboxSeats).map { seat in
            let split = seat.coordinatorAgentId != nil
            let primary = sessionLine(title: split ? String(localized: "Decider", bundle: AppBuild.resources) : seat.name,
                                      found: session(seat.agentId), showDetails: split, now: now)
            let coordinator = seat.coordinatorAgentId.map { id in
                sessionLine(title: String(localized: "Coordinator", bundle: AppBuild.resources),
                            found: session(id), showDetails: true, now: now)
            }

            // Deduplicate parents before counting, and pass the same parents to the worker list.
            var parents: [SeatWorkerParents] = []
            var running = 0
            for ref in [primary.session, coordinator?.session].compactMap({ $0 }) {
                if let index = parents.firstIndex(where: { $0.serverId == ref.serverId }) {
                    guard !parents[index].agentIds.contains(ref.agentId) else { continue }
                    parents[index].agentIds.append(ref.agentId)
                } else {
                    parents.append(SeatWorkerParents(serverId: ref.serverId, agentIds: [ref.agentId]))
                }
                running += runningWorkers(ref)
            }

            return SeatCard(
                name: seat.name, primarySession: primary, coordinatorSession: coordinator,
                agentId: seat.agentId, workerParents: parents,
                runningWorkers: running, workers: workersText(running),
                conversations: conversationLines(seat: seat.name, conversations: bySeat[seat.name] ?? []),
                plans: (seat.record?.plans ?? []).map {
                    planLine($0, progress: progress[progressKey(seat: seat.name, root: $0.root)], now: now)
                },
                check: checkButton(checks[seat.name], confirming: confirming == seat.name, now: now),
                checkError: checkError(checks[seat.name]))
        }
        return SeatsPageContent(cards: cards,
                                readAt: readAt.map { String(localized: "read \(clock($0, now: now, seconds: true))", bundle: AppBuild.resources) },
                                error: stateError)
    }

    private static func sessionLine(title: String, found: (serverId: String, agent: Agent)?,
                                    showDetails: Bool, now: Date) -> SeatSessionLine {
        guard let (serverId, agent) = found else {
            return SeatSessionLine(title: title, session: nil, bucket: nil,
                                   status: String(localized: "no session", bundle: AppBuild.resources),
                                   model: nil, context: nil)
        }
        let model = showDetails ? (agent.model ?? String(localized: "默认模型", bundle: AppBuild.resources)) : nil
        return SeatSessionLine(title: title, session: AgentRef(serverId: serverId, agentId: agent.id),
                               bucket: agent.bucket, status: statusText(activity(of: agent), now: now),
                               model: model, context: showDetails ? contextText(agent.lastUsage) : nil)
    }

    private static func contextText(_ usage: Usage?) -> String? {
        guard let used = usage?.contextWindowUsedTokens, let capacity = usage?.contextWindowMaxTokens,
              used.isFinite, used >= 0, capacity.isFinite, capacity > 0 else { return nil }
        let fraction = used / capacity
        guard fraction.isFinite else { return nil }
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
        return String(localized: "Context \(percent)", bundle: AppBuild.resources)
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

    /// The owner's unanswered questions and the conversations waiting on the seat.
    static func mail(seat: String? = nil, conversations: [InboxConversation]) -> SeatMail {
        var mail = SeatMail()
        for c in conversations where seat == nil || c.seat == seat {
            switch c.state {
            case .waitingOnYou where c.needsAnswer: mail.waitingOnYou.append(c)
            case .waitingOnSeat: mail.waitingOnSeat.append(c)
            case .waitingOnYou, .closed: break
            }
        }
        return mail
    }

    /// The open conversations, those waiting on him first, each in the plugin's order (newest first).
    static func conversationLines(seat: String, conversations: [InboxConversation]) -> [SeatConversationLine] {
        let mail = mail(conversations: conversations)
        let you = String(localized: "waiting on you", bundle: AppBuild.resources)
        let them = String(localized: "waiting on \(seat)", bundle: AppBuild.resources)
        return mail.waitingOnYou.map { SeatConversationLine(id: $0.id, subject: $0.subject, waitingOnYou: true, waitingOn: you) }
            + mail.waitingOnSeat.map { SeatConversationLine(id: $0.id, subject: $0.subject, waitingOnYou: false, waitingOn: them) }
    }

    /// A plan's line: a file opens itself; a folder offers its STATUS.md and README.md.
    static func planLine(_ plan: SeatPlan, progress: SeatPlanProgress?, now: Date) -> SeatPlanLine {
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
                            links: links, staleHeading: heading, stale: stale, progress: progress)
    }

    // MARK: Progress

    /// The bar's width in points.
    static let barWidth: CGFloat = 120
    /// The least width of a state that has rows.
    static let barMinimum: CGFloat = 2

    static func progressKey(seat: String, root: String) -> String { seat + "|" + root }

    /// Every bound plan's progress by `progressKey`. Runs once per readout that differs from the last; a plan the
    /// readout gives no progress for, or no rows, has no entry.
    static func progress(_ state: SeatState?) -> [String: SeatPlanProgress] {
        var result: [String: SeatPlanProgress] = [:]
        for seat in state?.seats ?? [] {
            for plan in seat.plans {
                if let progress = planProgress(plan) { result[progressKey(seat: seat.seat, root: plan.root)] = progress }
            }
        }
        return result
    }

    /// The whole plan's counts: `progressTotal` when the readout has it; else the one file's counts; else the sum of
    /// the files but STATUS.md, whose rows summarise the runbooks' and would count them twice. Nil without either.
    static func totalCounts(_ plan: SeatPlan) -> SeatProgressCounts? {
        if let total = plan.progressTotal { return total }
        guard let files = plan.progress, !files.isEmpty else { return nil }
        if files.count == 1 { return files[0].counts }
        return files.filter { ($0.file as NSString).lastPathComponent != "STATUS.md" }
            .reduce(SeatProgressCounts()) { $0 + $1.counts }
    }

    /// The plan's progress lines, or nil when the readout has no progress for it or it has no rows.
    static func planProgress(_ plan: SeatPlan) -> SeatPlanProgress? {
        guard let total = totalCounts(plan), total.total > 0 else { return nil }
        let files = plan.progress ?? []

        // The rows the records put on main that the plan does not mark, counted per file. A file's list is
        // deduplicated; the same ID in two files is two rows.
        let unmarkedByFile = files.map { file in
            var seen = Set<String>()
            return (name: fileName(file.file, plan: plan), rows: file.onMainUnmarked.filter { seen.insert($0).inserted })
        }.filter { !$0.rows.isEmpty }
        let unmarkedCount = unmarkedByFile.reduce(0) { $0 + $1.rows.count }
        let unmarkedRows = files.count > 1
            ? unmarkedByFile.map { $0.name + ": " + $0.rows.joined(separator: ", ") }.joined(separator: "\n")
            : unmarkedByFile.flatMap(\.rows).joined(separator: ", ")

        let several = files.count > 1
        return SeatPlanProgress(
            total: progressLine(total),
            unmarked: unmarkedText(unmarkedCount),
            unmarkedRows: unmarkedRows,
            filesLabel: several ? String(localized: "\(files.count) files", bundle: AppBuild.resources) : nil,
            files: several ? files.map { fileLine($0, plan: plan) } : [])
    }

    static func fileLine(_ file: SeatFileProgress, plan: SeatPlan) -> SeatFileProgressLine {
        let parents = file.rows.filter { row in
            let pieces = row.pieces
            return pieces.total > 0 && pieces.onMain != pieces.total && pieces.notStarted != pieces.total
        }
        let name = fileName(file.file, plan: plan)
        let folder = plan.root.hasSuffix("/") ? String(plan.root.dropLast()) : plan.root
        return SeatFileProgressLine(
            file: file.file, name: name, path: name == file.file ? nil : folder + "/" + name,
            line: progressLine(file.counts),
            parents: parents.map { SeatParentProgressLine(row: $0.row, line: progressLine($0.pieces)) })
    }

    /// A file's path under the plan's folder. The readout names files from their repository's root
    /// ("docs/plans/engine-command-calls/x.md") and roots from the workspace's ("StrengthArchitect-/docs/plans/
    /// engine-command-calls"), so the folder's own name is what they share. A file plan's file is its name; a
    /// file outside the folder keeps its whole path.
    static func fileName(_ file: String, plan: SeatPlan) -> String {
        if plan.kind == .file { return (file as NSString).lastPathComponent }
        let folder = ((plan.root.hasSuffix("/") ? String(plan.root.dropLast()) : plan.root) as NSString).lastPathComponent
        guard let range = ("/" + file).range(of: "/" + folder + "/") else { return file }
        return String(("/" + file)[range.upperBound...])
    }

    static func progressLine(_ counts: SeatProgressCounts) -> SeatProgressLine {
        SeatProgressLine(bar: progressBar(counts), text: progressText(counts))
    }

    /// "108 of 169 on main · 2 at the gate · 40 built · 8 running". At the gate, built and running appear only when
    /// they have rows.
    static func progressText(_ counts: SeatProgressCounts) -> String {
        var parts = [String(localized: "\(counts.onMain) of \(counts.total) on main", bundle: AppBuild.resources)]
        if counts.atGate > 0 { parts.append(String(localized: "\(counts.atGate) at the gate", bundle: AppBuild.resources)) }
        if counts.built > 0 { parts.append(String(localized: "\(counts.built) built", bundle: AppBuild.resources)) }
        if counts.running > 0 { parts.append(String(localized: "\(counts.running) running", bundle: AppBuild.resources)) }
        return parts.joined(separator: " · ")
    }

    /// Each state's share of `barWidth`, a state with rows at least `barMinimum`. What the minimum adds comes off
    /// the widest segment, so the five always fill the bar exactly.
    static func progressBar(_ counts: SeatProgressCounts) -> SeatProgressBar {
        let total = counts.total
        guard total > 0 else { return SeatProgressBar() }
        func share(_ n: Int) -> CGFloat { n == 0 ? 0 : max(barMinimum, barWidth * CGFloat(n) / CGFloat(total)) }
        var widths = [share(counts.onMain), share(counts.atGate), share(counts.built), share(counts.running),
                      share(counts.notStarted)]
        let excess = widths.reduce(0, +) - barWidth
        if let widest = widths.indices.max(by: { widths[$0] < widths[$1] }) { widths[widest] -= excess }
        return SeatProgressBar(onMain: widths[0], atGate: widths[1], built: widths[2], running: widths[3],
                               notStarted: widths[4])
    }

    /// "3 rows landed, plan not updated"; nil for none.
    static func unmarkedText(_ count: Int) -> String? {
        switch count {
        case 0: nil
        case 1: String(localized: "1 row landed, plan not updated", bundle: AppBuild.resources)
        default: String(localized: "\(count) rows landed, plan not updated", bundle: AppBuild.resources)
        }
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
    let workshop = Workshop()

    private struct Readout: Sendable {
        var state: SeatState?
        var planProgress: [String: SeatPlanProgress] = [:]
        var workerRuns: [String: SeatRun] = [:]
        var readAt: Date?

        func updated(with fresh: SeatState, at now: Date) -> ReadoutUpdate {
            var next = self
            next.readAt = now
            guard fresh != state else { return ReadoutUpdate(readout: next) }

            next.state = fresh
            let progress = SeatsPage.progress(fresh)
            let runs = WorkerNaming.runs(fresh)
            let progressChanged = progress != planProgress
            let workersChanged = runs != workerRuns
            if progressChanged { next.planProgress = progress }
            if workersChanged { next.workerRuns = runs }
            return ReadoutUpdate(readout: next, stateChanged: true,
                                 progressChanged: progressChanged, workersChanged: workersChanged)
        }
    }

    private struct ReadoutUpdate: Sendable {
        let readout: Readout
        var stateChanged = false
        var progressChanged = false
        var workersChanged = false
    }

    @ObservationIgnored private var readout = Readout()
    @ObservationIgnored private let readoutObservation = ObservationRegistrar()
    @ObservationIgnored private var readoutGeneration = 0

    /// The last readout that decoded. A later failure keeps it on the page with the error above the blocks.
    var state: SeatState? {
        readoutObservation.access(self, keyPath: \.state)
        return readout.state
    }
    /// Each bound plan's progress lines from `state`, by `SeatsPage.progressKey`, derived when `state` changes.
    var planProgress: [String: SeatPlanProgress] {
        readoutObservation.access(self, keyPath: \.planProgress)
        return readout.planProgress
    }
    /// The last call's error, or nil when it succeeded.
    private(set) var stateError: String?
    private(set) var reading = false
    /// When the shown readout arrived.
    var readAt: Date? {
        readoutObservation.access(self, keyPath: \.readAt)
        return readout.readAt
    }
    /// Each seat's plan check, by seat name.
    private(set) var checks: [String: SeatCheck] = [:]
    /// The seat whose "Run plan check now" question is on screen.
    private(set) var confirmingCheck: String?
    /// Every seat's open and settled runs by agent id, which name worker sessions across the client.
    var workerRuns: [String: SeatRun] {
        readoutObservation.access(self, keyPath: \.workerRuns)
        return readout.workerRuns
    }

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

    // Share one short poll across all starts, even while the new chat is in front.
    private func readInterval(frontmost: Bool) -> TimeInterval {
        workshop.hasStarts ? 10 : Self.pollInterval(frontmost: frontmost)
    }

    func isDue(now: Date, frontmost: Bool) -> Bool {
        guard let lastPoll else { return true }
        return now.timeIntervalSince(lastPoll) >= readInterval(frontmost: frontmost)
    }

    /// When the poll loop next has work: the earliest of the next regular read, the next read for an unknown
    /// worker, and the end of a running check. With no host to read (`reachable` false) only the check's end
    /// remains, and a wake starts reading again. `.distantPast` means now. Compares dates; scans nothing.
    func nextDue(frontmost: Bool, reachable: Bool) -> Date? {
        var next = nextCheckExpiry
        guard reachable else { return next }
        let poll = lastPoll.map { $0.addingTimeInterval(readInterval(frontmost: frontmost)) } ?? .distantPast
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
    /// no call. A read stays in flight until derivation and publication are done.
    /// `measureMainWork` measures the synchronous work after the RPC, excluding the wait for derivation.
    func refresh(client: InboxClient?, now: Date = Date(), measureMainWork: ((Duration) -> Void)? = nil) async {
        guard let client else {
            // Invalidate any pending response or derivation from the host that went away.
            readoutGeneration += 1
            apply(ReadoutUpdate(readout: Readout(), stateChanged: readout.state != nil,
                                progressChanged: !readout.planProgress.isEmpty, workersChanged: !readout.workerRuns.isEmpty))
            if stateError != nil { stateError = nil }
            lastPoll = nil
            return
        }
        guard !reading else { return }
        reading = true
        lastPoll = now
        let generation = readoutGeneration
        defer { reading = false }
        do {
            let fresh = try await client.seatState()
            let started = measureMainWork.map { _ in ContinuousClock.now }
            guard generation == readoutGeneration else { return }

            // Compare and derive from the captured readout while the main actor is free.
            let derivation = Task.detached(priority: .userInitiated) { [previous = readout] in
                previous.updated(with: fresh, at: now)
            }
            let preparationTime = started.map { ContinuousClock.now - $0 }
            let update = await withTaskCancellationHandler {
                await derivation.value
            } onCancel: {
                derivation.cancel()
            }
            let resumed = measureMainWork.map { _ in ContinuousClock.now }
            defer {
                if let preparationTime, let resumed {
                    measureMainWork?(preparationTime + (ContinuousClock.now - resumed))
                }
            }
            guard generation == readoutGeneration else { return }

            workshop.reconcileStarts(fresh, now: now)
            apply(update)
            // A worker the readout now names needs no read of its own.
            if !unknownWorkers.isEmpty { unknownWorkers = unknownWorkers.filter { update.readout.workerRuns[$0] == nil } }
            stateError = nil
        } catch {
            guard generation == readoutGeneration else { return }
            stateError = seatErrorText(error)
        }
    }

    /// Publish the whole readout at once and notify only the projections whose values changed.
    private func apply(_ update: ReadoutUpdate) {
        let timeChanged = update.readout.readAt != readout.readAt
        guard update.stateChanged || update.progressChanged || update.workersChanged || timeChanged else { return }

        if update.stateChanged { readoutObservation.willSet(self, keyPath: \.state) }
        if update.progressChanged { readoutObservation.willSet(self, keyPath: \.planProgress) }
        if update.workersChanged { readoutObservation.willSet(self, keyPath: \.workerRuns) }
        if timeChanged { readoutObservation.willSet(self, keyPath: \.readAt) }
        readout = update.readout
        if timeChanged { readoutObservation.didSet(self, keyPath: \.readAt) }
        if update.workersChanged { readoutObservation.didSet(self, keyPath: \.workerRuns) }
        if update.progressChanged { readoutObservation.didSet(self, keyPath: \.planProgress) }
        if update.stateChanged { readoutObservation.didSet(self, keyPath: \.state) }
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

/// Resolve the current project label before grouping. A stale assignment
/// must never inherit a different project's history through a reused name.
private func projectMail(_ state: SeatState?, _ conversations: [InboxConversation]) -> [String: [InboxConversation]] {
    let names = Dictionary((state?.seats ?? []).compactMap { record in
        record.assignmentId.map { ($0, record.seat) }
    }, uniquingKeysWith: { first, _ in first })
    var grouped: [String: [InboxConversation]] = [:]
    for conversation in conversations {
        if let id = conversation.assignmentId, state != nil {
            if let name = names[id] { grouped[name, default: []].append(conversation) }
        } else {
            grouped[conversation.seat, default: []].append(conversation)
        }
    }
    return grouped
}

struct WorkshopProject: Identifiable, Equatable {
    var id: String { card.id }
    let card: SeatCard
    let working: Bool
    let waiting: Bool
    let parked: Bool
    let activity: String
    let step: String?
    let decisions: Int
}

/// The same session can return more than one attempt.
extension SeatRun {
    var workshopID: String { attemptId ?? (runDirectory.isEmpty ? agentId : runDirectory) }
}

/// Only the selected project needs its history and individual attempts.
struct WorkshopDetail: Equatable {
    var startablePlan: SeatRecord? {
        guard let record, WorkshopStart(record) != nil else { return nil }
        return record
    }

    let record: SeatRecord?
    let modelLabel: String?
    let card: SeatCard
    let followUps: [InboxConversation]
    let withJohn: [InboxConversation]
    let history: [InboxConversation]
    let attempts: [SeatRun]
}

@MainActor @Observable
final class Workshop {
    enum Filter: Hashable { case current, working, waiting, parked, all }

    var filter = Filter.current {
        didSet { if filter != oldValue { applyFilter() } }
    }
    var search = "" {
        didSet { if search != oldValue { applyFilter() } }
    }
    private(set) var needsYou: [InboxConversation] = []
    private(set) var unread: [InboxConversation] = []
    private(set) var standing: [WorkshopProject] = []
    private(set) var projects: [WorkshopProject] = []
    private(set) var assignments: [String: SeatRecord] = [:]
    private(set) var detail: WorkshopDetail?
    private(set) var rowIDs: [String] = []

    @ObservationIgnored private var directory: [WorkshopProject] = []
    @ObservationIgnored private var records: [String: SeatRecord] = [:]
    @ObservationIgnored private var threads: [String: [InboxConversation]] = [:]
    @ObservationIgnored private var selected: String?

    // A chat can be opened before it owns the plan. Keep its link separate from assignment authority.
    private struct Launch: Equatable {
        let start: WorkshopStart
        let session: AgentRef
        let until: Date
    }
    private var launches: [String: Launch] = [:]
    var hasStarts: Bool { !launches.isEmpty }
    @ObservationIgnored private var creating: Set<String> = []

    func reserve(_ start: WorkshopStart) -> Bool {
        launches[start.id] == nil && creating.insert(start.id).inserted
    }

    func release(_ start: WorkshopStart) {
        creating.remove(start.id)
    }

    func starting(_ start: WorkshopStart, session: AgentRef, now: Date = Date()) {
        launches[start.id] = Launch(start: start, session: session, until: now.addingTimeInterval(120))
        if filter == .parked { filter = .current }
        rebuild(directory.map(\.card))
        select(start.name)
    }

    func openingSession(for record: SeatRecord?) -> AgentRef? {
        guard let record, let id = record.assignmentId, let launch = launches[id],
              WorkshopStart(record) == launch.start else { return nil }
        return launch.session
    }

    // A timeout restores the server's state. It never sends a second start.
    func reconcileStarts(_ state: SeatState?, now: Date) {
        guard hasStarts else { return }
        let remaining = launches.filter { id, launch in
            guard now < launch.until else { return false }
            guard let state else { return true }
            return state.seats.first { $0.assignmentId == id }.flatMap(WorkshopStart.init) == launch.start
        }
        guard remaining.count != launches.count else { return }
        launches = remaining
        rebuild(directory.map(\.card))
    }

    func update(page: SeatsPageContent, state: SeatState?, conversations: [InboxConversation]) {
        // Inbox owns the audience and badge rule. A thread can outlive its assignment.
        needsYou = conversations.filter(\.needsAnswer)
        // An unread decision stays in Needs you with an unread label on its row.
        unread = conversations.filter { !$0.needsAnswer && $0.unreadMessageId != nil }
        threads = projectMail(state, conversations)
        assignments = Dictionary((state?.seats ?? []).compactMap { record in
            record.assignmentId.map { ($0, record) }
        }, uniquingKeysWith: { first, _ in first })
        records = Dictionary((state?.seats ?? []).map { ($0.seat, $0) }, uniquingKeysWith: { first, _ in first })

        rebuild(page.cards)
    }

    private func rebuild(_ cards: [SeatCard]) {
        directory = cards.map { card in
            let mail = threads[card.name] ?? []
            let decisions = mail.count(where: \.needsAnswer)
            let john = mail.contains { $0.isForCoFounderOnly && $0.state == .waitingOnYou }
            let record = records[card.id]
            let starting = hasStarts && openingSession(for: record) != nil
            let parked = !starting && record?.assignmentState == "paused" && record?.hasHolder == false
            let paused = !starting && record?.assignmentState == "paused" && !parked
            let blocked = (record?.blockedRows ?? 0) > 0
            let held = (record?.heldRows ?? 0) > 0
            let working = !parked && !paused && (card.runningWorkers > 0 || card.primarySession.bucket == .running
                || card.coordinatorSession?.bucket == .running)
            let waiting = !starting && !working && !parked && (paused || blocked || held || decisions > 0 || john || card.primarySession.bucket == .needsInput
                || card.coordinatorSession?.bucket == .needsInput)
            let activity: String
            if starting {
                activity = String(localized: "Starting Karigar…", bundle: AppBuild.resources)
            } else if record?.assignmentState == "closed" {
                activity = String(localized: "Closed", bundle: AppBuild.resources)
            } else if parked {
                activity = String(localized: "Parked", bundle: AppBuild.resources)
            } else if paused {
                activity = String(localized: "Paused", bundle: AppBuild.resources)
            } else if working {
                activity = String(localized: "Working", bundle: AppBuild.resources)
            } else if decisions > 0 {
                activity = String(localized: "Waiting on you", bundle: AppBuild.resources)
            } else if john {
                activity = String(localized: "Waiting on John", bundle: AppBuild.resources)
            } else if blocked {
                activity = String(localized: "Waiting on dependencies", bundle: AppBuild.resources)
            } else if held {
                activity = String(localized: "On hold", bundle: AppBuild.resources)
            } else if let coordinator = card.coordinatorSession, coordinator.bucket == .needsInput {
                activity = coordinator.status
            } else if card.primarySession.session == nil {
                activity = String(localized: "Unknown", bundle: AppBuild.resources)
            } else {
                activity = card.primarySession.status
            }
            let run = records[card.id]?.openRuns.first
            let step = run?.outcome ?? run.flatMap(WorkerNaming.planLine) ?? card.plans.first?.name
            return WorkshopProject(card: card, working: working, waiting: waiting, parked: parked,
                                   activity: activity, step: step, decisions: decisions)
        }
        applyFilter()
    }

    private func applyFilter() {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep duties together even when a project also works on tooling.
        let matching = directory.filter { project in
            if records[project.id]?.assignmentState == "closed" && filter != .all { return false }
            if filter == .current && project.parked { return false }
            if filter == .parked && !project.parked { return false }
            if filter == .working && !project.working { return false }
            if filter == .waiting && !project.waiting { return false }
            return query.isEmpty || project.id.localizedCaseInsensitiveContains(query)
                || records[project.id]?.assignmentId?.localizedCaseInsensitiveContains(query) == true
                || project.card.agentId?.localizedCaseInsensitiveContains(query) == true
                || project.step?.localizedCaseInsensitiveContains(query) == true
        }
        func isStanding(_ project: WorkshopProject) -> Bool {
            let role = records[project.id]?.assignmentRole
            return role == "tooling" || role == "ustad"
        }
        standing = matching.filter { isStanding($0) }
        projects = matching.filter { !isStanding($0) }
        rowIDs = threadOrder(in: nil).map { "c:" + $0 } + standing.map(\.id) + projects.map(\.id)
        select(selected)
    }

    func select(_ name: String?) {
        selected = name
        #if os(macOS)
        let project = standing.first { $0.id == name } ?? projects.first { $0.id == name } ?? standing.first ?? projects.first
        #else
        // Answering the last question can remove a project from Waiting.
        // Keep its detail open until the person goes back to the directory.
        let project = directory.first { $0.id == name }
        #endif
        guard let project else {
            detail = nil
            return
        }
        let mail = threads[project.id] ?? []
        let record = records[project.id]
        var seen = Set<String>()
        let runs = (record?.openRuns ?? []) + (record?.settledRuns24h ?? [])
        let attempts = runs.filter { seen.insert($0.workshopID).inserted }
        let label = [record?.provider, record?.model, record?.thinking].compactMap { $0 }.joined(separator: " · ")
        detail = WorkshopDetail(record: record, modelLabel: label.isEmpty ? nil : label, card: project.card,
                                followUps: mail.filter { $0.state == .waitingOnYou && !$0.needsAnswer && !$0.isForCoFounderOnly },
                                withJohn: mail.filter { $0.isForCoFounderOnly && $0.state == .waitingOnYou },
                                history: mail.filter { $0.state == .closed },
                                attempts: attempts)
    }

    func threadOrder(in project: String?) -> [String] {
        if let project { return threads[project]?.map(\.id) ?? [] }
        return needsYou.map(\.id) + unread.map(\.id)
    }
}
