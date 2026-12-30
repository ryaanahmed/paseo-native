import Foundation
import PaseoKit

// The Seats page's ties to the rest of the client: it reads from the inbox's host, joins each seat to its session
// and workers on the daemon and its conversations in the inbox, and opens plans as file tabs on that host. The
// same readout names worker sessions wherever the client shows them.

extension AppModel {
    /// The page from the readout, the seats' sessions and workers, the inbox's conversations and the plan checks.
    /// Walks every host's child summaries once.
    func makeSeatsPage(now: Date = Date()) -> SeatsPageContent {
        let hostAgents = hosts.map { (serverId: $0.id, agents: $0.agents) }
        let workers = SessionChildren.countsByParent(hosts.map {
            SessionChildren.HostSummaries(serverId: $0.id, summaries: Array($0.childSummaries.values), pendingArchive: $0.pendingArchive)
        })
        let preferred = inbox.hostId
        return SeatsPage.content(
            state: seats.state, progress: seats.planProgress, stateError: seats.stateError, readAt: seats.readAt,
            inboxSeats: inbox.list.seats, conversations: inbox.list.conversations, checks: seats.checks, confirming: seats.confirmingCheck,
            session: { SeatsPage.session(agentId: $0, hosts: hostAgents, preferred: preferred) },
            runningWorkers: { ref in
                var counts = workers[ref.serverId + "|" + ref.agentId] ?? SessionChildren.Counts()
                for sub in self.host(ref.serverId)?.providerSubagents(of: ref.agentId) ?? [] { counts.add(sub) }
                return counts.working
            },
            now: now)
    }

    /// Keeps `seatsPage` current while the Seats page is on screen; the page's `.task` runs it and cancels it when
    /// the page goes. It is derived once per change of what it reads, not in the page's `body`. An equal result
    /// assigns nothing a view sees, so an agent update that changes no seat's line redraws nothing.
    func followSeatsPage() async {
        var previousState: SeatState?
        var previousThreads: [InboxConversation]?
        await followDerivation({ self.makeSeatsPage() }, cost: derivationCost) { page in
            // A session elsewhere on the host can wake this derivation.
            // Only rebuild the directory when a project or its mail changed.
            let state = self.seats.state
            let threads = self.inbox.list.conversations
            guard page != self.seatsPage || state != previousState || threads != previousThreads else { return }
            previousState = state
            previousThreads = threads
            self.seatsPage = page
            self.seats.workshop.update(page: page, state: state, conversations: threads)
        }
    }

    func openSeats() {
        guard inbox.isShown else { return }
        sidebarTab = .karkhana
        if inbox.selection != nil { inbox.showIndex() }
        destination = .seats
        inbox.wake.wake()
        revealDetail += 1
        Task { await pollSeats(force: true) }
    }

    /// Reads the readout when a poll is due: once a minute while the page is in front, every two minutes while
    /// a host has the plugin, and once when a worker session appears that the lookup lacks, at most once every
    /// 15 seconds. With no host the page and the lookup are cleared and nothing is called. Plan checks past their
    /// bound end here.
    func pollSeats(force: Bool = false) async {
        let now = Date()
        seats.expireChecks(now: now)
        seats.workshop.reconcileStarts(nil, now: now)
        if seatsHostReachable, !force, !seats.isDue(now: now, frontmost: destination == .seats) {
            guard seats.readsForUnknownWorkers(now: now) else { return }
        }
        await seats.refresh(client: inboxClient(), now: now)
    }

    /// Whether a `seat_state` call can be made: exactly when `inboxClient()` would return a client, so a poll that
    /// finds the host reachable always records a read and the loop never comes round due at once again. A lookup
    /// in the host list; no client is built.
    private var seatsHostReachable: Bool { !inbox.showingSavedList && inboxHost?.canMakeInboxClient == true }

    /// A session a host did not hold before, or whose title changed, in its directory or a parent's child list:
    /// a worker the readout does not name is noted for the next poll. One title check per session that arrives.
    func noteSessionArrived(_ agent: Agent) {
        guard agent.archivedAt == nil, WorkerNaming.isWorkerTitle(agent.title) else { return }
        seats.noteUnknownWorker(agent.id)
    }

    /// How a worker session is named, or nil to show its title as it is.
    func workerName(_ agent: Agent) -> WorkerName? {
        WorkerNaming.name(agentId: agent.id, title: agent.title, runs: seats.workerRuns)
    }

    /// A session's title as the client shows it: a worker's name when the readout knows it, else its title.
    func sessionTitle(_ agent: Agent) -> String {
        WorkerNaming.title(of: agent, runs: seats.workerRuns)
    }

    /// The main window's `.task` holds this for the window's life. Every main window shares one loop.
    func runSeatsPolling() async {
        await seatsLoop.hold { [weak self] in await self?.pollSeatsUntilCancelled() }
    }

    /// Sleeps until the next read or check bound is due, or until the page comes to the front or leaves it, a
    /// worker the lookup lacks arrives, a check starts, or the inbox finds or loses its host.
    private func pollSeatsUntilCancelled() async {
        while !Task.isCancelled {
            await pollSeats()
            await seats.wake.sleep(until: seats.nextDue(frontmost: destination == .seats, reachable: seatsHostReachable))
        }
    }

    func openSeatSession(_ session: AgentRef?) {
        guard let session else { return }
        open(session)
        revealDetail += 1
    }

    /// Opens a file on the inbox's host as a file tab: a relative path, as the readout gives plans, is taken from
    /// the directory of the seat session `seatAgentId`. The tab opens in the seat's workspace, else in the host
    /// workspace whose directory holds it.
    func openSeatFile(_ raw: String, seatAgentId: String?) {
        guard let host = inboxHost else { return }
        let seat = seatAgentId.flatMap { host.agents[$0] }
        let root = seat == nil ? discussionWorkspace(on: host)?.directory : nil
        let (path, line) = seatFilePath(raw, session: seat?.cwd, workspace: root)
        guard path.hasPrefix("/") else { return }
        let workspaceId = seat?.workspaceId ?? host.workspaces.values
            .filter { path.hasPrefix($0.directory.hasSuffix("/") ? $0.directory : $0.directory + "/") }
            .max { $0.directory.count < $1.directory.count }?.id
        guard let workspaceId else { return }
        openFile(path, line: line, in: WorkspaceRef(serverId: host.id, workspaceId: workspaceId))
    }

    /// Keep Workshop mounted behind the shared reader. Back and archiving
    /// sends clear the Inbox selection and reveal the same project.
    func openSeatConversation(_ id: String, project: String? = nil) {
        guard !inbox.busy else { return }
        openInboxConversation(id, order: seats.workshop.threadOrder(in: project))
    }

    func prepareWorkshopMessage(project: String?) {
        guard let project, inbox.drafts.newMessage.isEmpty,
              inbox.recipients.contains(where: { $0.name == project }) else { return }
        var draft = InboxNewMessageDraft()
        draft.seat = project
        inbox.drafts.setNewMessage(draft)
    }

    /// The question's "Run" answer.
    func startSeatCheck(_ seat: String) {
        Task { await seats.startCheck(seat: seat, client: inboxClient()) }
    }
}

/// A parked plan has no session directory. Its paths still belong to the inbox host.
func seatFilePath(_ raw: String, session: String?, workspace: String?) -> (path: String, line: Int?) {
    inboxFilePath(raw, base: session ?? workspace)
}

struct ParkedPlanPreview: Equatable, Sendable {
    let purpose: String
    let status: String

    // Read only the selected project. Cancelled selections must never publish into another project.
    @MainActor static func load(_ plan: SeatPlan, app: AppModel) async -> Self? {
        guard let host = app.inboxHost, let base = app.discussionWorkspace(on: host)?.directory else { return nil }
        let folder = plan.kind == .directory
        let root = plan.root.hasSuffix("/") ? String(plan.root.dropLast()) : plan.root
        let readme = folder ? root + "/README.md" : root
        let first = try? await host.readFile(cwd: base, path: readme, maxBytes: 1024 * 1024)
        guard !Task.isCancelled else { return nil }
        var second: FileContent?
        if folder {
            second = try? await host.readFile(cwd: base, path: root + "/STATUS.md", maxBytes: 1024 * 1024)
        }
        guard !Task.isCancelled, host === app.inboxHost else { return nil }
        return await extract(first, second)
    }

    private static func extract(_ first: FileContent?, _ second: FileContent?) async -> Self {
        let text = first?.text ?? ""
        return Self(purpose: paragraph(text, current: false), status: paragraph(second?.text ?? text, current: true))
    }

    // Quote plan prose. Ignore front matter, owner labels, tables and code samples.
    static func paragraph(_ text: String, current: Bool) -> String {
        var metadata = text.hasPrefix("---\n")
        var code = false
        var lines: [String] = []
        var section = ""

        let headings = ["resume here", "start now", "current status", "status", "building now", "next step", "sequence for", "where we are", "now"]
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst(metadata ? 1 : 0) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if metadata {
                if line == "---" { metadata = false }
                continue
            }
            if line.hasPrefix("```") { code.toggle(); continue }
            if code || line.hasPrefix("|") || line.hasPrefix("Owner:") || line.hasPrefix("<!--") { continue }
            if line.hasPrefix("#") {
                if !lines.isEmpty { break }
                section = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces).lowercased()
                continue
            }
            if line.isEmpty {
                if !lines.isEmpty { break }
                continue
            }
            if current && !headings.contains(where: { section.hasPrefix($0) }) {
                continue
            }
            lines.append(line)
            if lines.count == 10 { break }
        }
        let result = lines.joined(separator: " ")
        return result.count > 420 ? String(result.prefix(419)) + "…" : result
    }
}
