import Foundation
import PaseoKit

// The inbox's ties to the rest of the client: which host it reads, the poll loop, the pending prompts and
// discussions the client already holds, files opened as tabs, and discussions started and archived.

/// A file named in an inbox message, split into an absolute path and an optional line ("path:42").
/// A relative path is taken from `base`, the seat session's directory.
func inboxFilePath(_ raw: String, base: String?) -> (path: String, line: Int?) {
    var path = raw.trimmingCharacters(in: .whitespaces)
    var line: Int?
    if let colon = path.lastIndex(of: ":"), let n = Int(path[path.index(after: colon)...]), n > 0 {
        line = n
        path = String(path[..<colon])
    }
    return (inboxAbsolutePath(path, base: base), line)
}

/// A path with no line, made absolute: a relative one is taken from `base`, the seat session's directory.
func inboxAbsolutePath(_ path: String, base: String?) -> String {
    guard !path.hasPrefix("/"), let base, !base.isEmpty else { return path }
    return (base.hasSuffix("/") ? base : base + "/") + (path.hasPrefix("./") ? String(path.dropFirst(2)) : path)
}

/// What ⌘N does: a new message while the inbox is in front, else a new chat as before.
enum NewItemAction: Equatable {
    case newChat
    case newMessage
}

extension AppModel {
    var newItemAction: NewItemAction { destination == .inbox && inbox.isShown ? .newMessage : .newChat }

    func performNewItem() {
        switch newItemAction {
        case .newChat: destination = .newChat
        case .newMessage: inbox.newMessage()
        }
    }

    var inboxHost: HostStore? { inbox.hostId.flatMap { host($0) } }

    func inboxClient() -> InboxClient? { inboxClientForTests ?? (try? inboxHost?.inboxClient()) }

    /// The list's groups: the plugin's conversations, plus the prompts and discussions from every host's sessions,
    /// the seat status of each conversation waiting on a seat and of the open one, and the index made from them.
    /// Walks every host's sessions.
    func makeInboxGroups() -> InboxGroups {
        let prompts = InboxGroups.prompts(in: hosts.map { ($0.id, $0.label, Array($0.agents.values)) }, workerRuns: seats.workerRuns)
        let discussions = InboxGroups.discussions(in: hosts.map { ($0.id, Array($0.agents.values)) })
        var groups = InboxGroups.make(conversations: inbox.list.conversations, prompts: prompts, discussions: discussions)
        let agents = inboxHost?.agents ?? [:]
        for conversation in groups.waitingOnSeats + (inbox.open.map { [$0] } ?? []) {
            groups.seatStatuses[conversation.id] = InboxGroups.seatStatus(of: conversation, seats: inbox.list.seats, agents: agents)
        }
        groups.index = InboxIndex.make(groups, done: inbox.showDone, filter: inbox.filter)
        return groups
    }

    /// Keeps `inboxGroups` current while the inbox is on screen; the inbox's `.task` runs it and cancels it when the
    /// inbox goes. The groups read every host's sessions, so they are derived here once per change of what they
    /// read, at most ten times a second, not in the list's `body` on every pass. An equal result assigns nothing a
    /// view sees.
    func followInboxGroups() async {
        await followDerivation(makeInboxGroups, cost: derivationCost) { self.inboxGroups = $0 }
    }

    func openInbox() {
        guard inbox.isShown else { return }
        destination = .inbox
        revealDetail += 1
        Task { await pollInbox(force: true) }
    }

    /// Opens a row of the index, as a click or Enter does: a conversation in the reader, a session in the main pane.
    func openInboxRow(_ row: InboxIndexRow) {
        switch row.item {
        case .conversation(let c):
            openInboxConversation(c.id, order: inboxGroups.index.conversationIds)
        case .prompt(let p):
            open(p.ref)
            revealDetail += 1
        case .discussion(let d):
            open(d.ref)
            revealDetail += 1
        }
    }

    /// Shows a conversation in the reader. `order` is what n and p walk from it; the highlight follows it so u
    /// returns to it.
    func openInboxConversation(_ id: String, order: [String]) {
        keyboard.pane = .main
        keyboard.inboxRow = "c:" + id
        keyboard.messageRow = nil
        keyboard.readerOrder = order
        let client = inboxClient()
        Task { await inbox.select(id, client: client) }
    }

    /// A number key or an answer button: answers the open card's option at once, with the reply box as its note.
    func answerInboxCard(_ option: Int) {
        guard let client = inboxClient() else { return }
        Task { _ = await inbox.answer(option, client: client) }
    }

    /// e, or Done: closes the open conversation with the plugin's `close`. Once the plugin has closed it the index
    /// shows, with the next conversation in its order highlighted, else the one before it. A failed close leaves the reader open with the error.
    func archiveInboxConversation() {
        guard case .conversation(let id) = inbox.selection, let client = inboxClient() else { return }
        let next = InboxIndex.neighbour(of: id, in: inboxGroups.index.conversationIds).map { "c:" + $0 }
        Task {
            guard await inbox.close(client: client) else { return }
            inbox.showIndex()
            keyboard.pane = .main
            keyboard.inboxRow = next
        }
    }

    /// Reads the list when a poll is due: every few seconds while the inbox is in front, every half minute for
    /// the sidebar count. A host without the plugin is never called.
    func pollInbox(force: Bool = false) async {
        guard force || inbox.isDue(now: Date(), frontmost: destination == .inbox) else { return }
        let target = InboxModel.pollTarget(hosts.map { ($0.id, $0.listsInboxPlugin) }, current: inbox.hostId)
        let client = target.flatMap { host($0) }.flatMap { try? $0.inboxClient() }
        let previousHost = inbox.hostId
        await inbox.refresh(target: target, client: client)
        // The seats read from the inbox's host: a host found or lost starts or clears them now.
        if inbox.hostId != previousHost { seats.wake.wake() }
    }

    /// The main window's `.task` holds this for the window's life. Every main window shares one loop.
    func runInboxPolling() async {
        await inboxLoop.hold { [weak self] in await self?.pollInboxUntilCancelled() }
    }

    /// Sleeps until the next poll is due, or until the inbox comes to the front or leaves it; while no host lists
    /// the plugin, until one does.
    private func pollInboxUntilCancelled() async {
        while !Task.isCancelled {
            await pollInbox()
            let next = inbox.nextPoll(frontmost: destination == .inbox)
            if next == nil { wakeInboxWhenAHostListsThePlugin() }
            await inbox.wake.sleep(until: next)
        }
    }

    /// Wakes the inbox loop once any host's connection or plugin list changes. Armed only while no host lists the
    /// plugin, and once until it fires, so registrations do not pile up.
    private func wakeInboxWhenAHostListsThePlugin() {
        guard !watchingInboxPlugins else { return }
        watchingInboxPlugins = true
        withObservationTracking {
            for host in hosts { _ = host.listsInboxPlugin }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.watchingInboxPlugins = false
                self.inbox.wake.wake()
            }
        }
    }

    /// Opens a file attached to the open conversation ("path" or "path:42") as a file tab.
    func openInboxFile(_ raw: String) {
        let (path, line) = inboxFilePath(raw, base: nil)
        openInboxFile(path: path, line: line)
    }

    /// A link in a message of the open conversation: a `paseo-file:` link opens its file as a tab; any other link
    /// goes to the system.
    func openInboxLink(_ url: URL) -> Bool {
        guard let (path, line) = FileLink.parse(url) else { return false }
        openInboxFile(path: path, line: line)
        return true
    }

    /// Opens a file named in the open conversation as a file tab on the inbox's host, as a session's file link does:
    /// `~/` is the host's home and a relative path is taken from the seat session's directory. The tab opens in the
    /// seat's workspace, else in the workspace whose directory holds the file, else in the first seat's workspace
    /// on the host. A file that is not there opens the file tab's own failure. Only a host with no workspace to
    /// open it in shows a failure here.
    func openInboxFile(path raw: String, line: Int?) {
        guard let host = inboxHost, let conversation = inbox.open else { return }
        let seatId = conversation.seatAgentId ?? inbox.list.seats.first { $0.name == conversation.seat }?.agentId
        let seat = seatId.flatMap { host.agents[$0] }
        var path = raw
        if path.hasPrefix("~/"), let home = host.homeDirectory { path = home + path.dropFirst(1) }
        path = (inboxAbsolutePath(path, base: seat?.cwd) as NSString).standardizingPath
        let anySeat = inbox.list.seats.lazy.compactMap { $0.agentId.flatMap { host.agents[$0]?.workspaceId } }.first
        let workspaceId = seat?.workspaceId ?? host.workspaces.values
            .filter { path.hasPrefix($0.directory.hasSuffix("/") ? $0.directory : $0.directory + "/") }
            .max { $0.directory.count < $1.directory.count }?.id ?? anySeat
        guard path.hasPrefix("/"), let workspaceId else {
            inbox.report(String(localized: "No workspace on \(host.label) to open \(raw) in", bundle: AppBuild.resources))
            return
        }
        openFile(path, line: line, in: WorkspaceRef(serverId: host.id, workspaceId: workspaceId))
    }

    /// Asks the plugin for the discussion's opening, creates an ordinary top-level session with it and the text he
    /// typed on the chosen model, and opens that session.
    func startDiscussion(_ source: DiscussSource, choice: DiscussChoice) async throws {
        guard let host = inboxHost else { throw HostStore.ActionError.notConnected }
        let client = try host.inboxClient()
        let mode = discussionMode(providers: host.providers, provider: choice.provider)
        let id = try await inbox.startDiscussion(source, client: client) { opening, prompt in
            // No workspace is named, so the daemon places the session in its workspace for that directory.
            try await host.createAgent(directory: opening.cwd, workspaceId: nil, provider: choice.provider,
                                       model: choice.model, modeId: mode, thinkingOptionId: choice.thinking,
                                       title: opening.title, labels: opening.labels, prompt: prompt)
        }
        open(AgentRef(serverId: host.id, agentId: id))
        revealDetail += 1
    }

    /// Closing a discussion ends it and every worker it has out: its running child sessions and theirs, on any
    /// host, are archived first, deepest first, then the discussion itself with the sidebar's undo offer. The undo
    /// brings back only the discussion.
    func closeDiscussion(_ discussion: InboxDiscussion) {
        guard let host = host(discussion.ref.serverId) else { return }
        let summaries = hosts.map {
            SessionChildren.HostSummaries(serverId: $0.id, summaries: Array($0.childSummaries.values), pendingArchive: $0.pendingArchive)
        }
        let workers = runningDescendants(of: discussion.ref, in: summaries)
        Task {
            for worker in workers {
                // One worker the daemon refuses does not keep the rest, or the discussion, open.
                try? await self.host(worker.serverId)?.archive(worker.agentId)
            }
            if (try? await host.archive(discussion.ref.agentId)) != nil {
                offerUndoArchive(discussion.ref, title: discussion.title, open: false)
            }
        }
    }
}
