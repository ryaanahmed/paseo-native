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
    if !path.hasPrefix("/"), let base, !base.isEmpty {
        path = (base.hasSuffix("/") ? base : base + "/") + (path.hasPrefix("./") ? String(path.dropFirst(2)) : path)
    }
    return (path, line)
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

    func inboxClient() -> InboxClient? { try? inboxHost?.inboxClient() }

    /// The list's groups: the plugin's conversations, plus the prompts and discussions from every host's sessions.
    var inboxGroups: InboxGroups {
        let prompts = InboxGroups.prompts(in: hosts.map { ($0.id, $0.label, Array($0.agents.values)) }, workerRuns: seats.workerRuns)
        let discussions = InboxGroups.discussions(in: hosts.map { ($0.id, Array($0.agents.values)) })
        return InboxGroups.make(conversations: inbox.list.conversations, prompts: prompts, discussions: discussions)
    }

    func inboxSeatStatus(_ conversation: InboxConversation) -> InboxSeatStatus? {
        InboxGroups.seatStatus(of: conversation, seats: inbox.list.seats, agents: inboxHost?.agents ?? [:])
    }

    func openInbox() {
        guard inbox.isShown else { return }
        destination = .inbox
        revealDetail += 1
        Task { await pollInbox(force: true) }
    }

    /// Reads the list when a poll is due: every few seconds while the inbox is in front, every half minute for
    /// the sidebar count. A host without the plugin is never called.
    func pollInbox(force: Bool = false) async {
        guard force || inbox.isDue(now: Date(), frontmost: destination == .inbox) else { return }
        let target = InboxModel.pollTarget(hosts.map { ($0.id, $0.listsInboxPlugin) }, current: inbox.hostId)
        let client = target.flatMap { host($0) }.flatMap { try? $0.inboxClient() }
        await inbox.refresh(target: target, client: client)
    }

    /// Runs for the life of the main window.
    func runInboxPolling() async {
        while !Task.isCancelled {
            await pollInbox()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Opens a message's file as a file tab in the seat session's workspace.
    func openInboxFile(_ raw: String, in conversation: InboxConversation) {
        guard let host = inboxHost else { return }
        let seatId = conversation.seatAgentId ?? inbox.list.seats.first { $0.name == conversation.seat }?.agentId
        let seat = seatId.flatMap { host.agents[$0] }
        let (path, line) = inboxFilePath(raw, base: seat?.cwd)
        // The seat's own workspace, else the workspace whose directory holds the file.
        let workspaceId = seat?.workspaceId ?? host.workspaces.values
            .filter { path.hasPrefix($0.directory.hasSuffix("/") ? $0.directory : $0.directory + "/") }
            .max { $0.directory.count < $1.directory.count }?.id
        guard let workspaceId else { return }
        openFile(path, line: line, in: WorkspaceRef(serverId: host.id, workspaceId: workspaceId))
    }

    /// Asks the plugin for the discussion's opening, creates an ordinary top-level session with it on the chosen
    /// model, and opens that session.
    func startDiscussion(_ source: DiscussSource, choice: DiscussChoice) async throws {
        guard let host = inboxHost else { throw HostStore.ActionError.notConnected }
        let client = try host.inboxClient()
        let opening: InboxDiscussPrompt
        switch source {
        case .conversation(let id, _): opening = try await client.discussPrompt(conversation: id)
        case .subject(let subject, let seat): opening = try await client.discussPrompt(subject: subject, seat: seat)
        }
        // No workspace is named, so the daemon places the session in its workspace for that directory.
        let mode = discussionMode(providers: host.providers, provider: choice.provider)
        let id = try await host.createAgent(directory: opening.cwd, workspaceId: nil, provider: choice.provider,
                                            model: choice.model, modeId: mode, thinkingOptionId: choice.thinking,
                                            title: opening.title, labels: opening.labels, prompt: opening.prompt)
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
