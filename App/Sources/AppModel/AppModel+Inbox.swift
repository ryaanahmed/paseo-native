import Foundation
import PaseoKit

// The inbox's ties to the rest of the client: which host it reads, the poll loop, the pending prompts the client
// already holds, sends and the index they return to, and files opened as tabs.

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

/// What the inbox page draws.
enum InboxPage: Equatable {
    /// The inbox itself.
    case inbox
    /// An empty page: the saved hosts are still being read, or this device has read the inbox before and its host
    /// has not answered yet.
    case waiting
    /// No host this device knows has an inbox: the start page.
    case startPage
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

    /// The inbox page waits quietly while the inbox may still come, so a launch never shows the start page first.
    var inboxPage: InboxPage {
        if inbox.isShown { return .inbox }
        if !savedHostsApplied || inbox.rememberedHostId != nil { return .waiting }
        return .startPage
    }

    /// The one line the waiting inbox page shows, when it is not simply waiting: its host is not connected, or the
    /// last call failed. Nil draws an empty page.
    var inboxWaitingNote: String? {
        if let id = inbox.rememberedHostId, let remembered = host(id) {
            switch remembered.state {
            case .idle, .connecting, .connected: break
            case .waiting, .offline, .paused, .failed:
                return remembered.label + " · " + String(localized: "未连接", bundle: AppBuild.resources)
            }
        }
        return inbox.lastError
    }

    func inboxClient() -> InboxClient? {
        guard !inbox.showingSavedList else { return nil }
        return inboxClientForTests ?? (try? inboxHost?.inboxClient())
    }

    /// Only a message row in the foreground reader can acknowledge mail.
    func inboxMessageVisible(_ id: String, messageId: String, foreground: Bool) async {
        guard foreground, appActive, destination == .inbox || destination == .seats,
              !Task.isCancelled, let client = inboxClient() else { return }
        await inbox.markRead(id, messageId: messageId, client: client)
    }

    /// Capture observable inputs in one pass. The worker groups and sorts immutable snapshots.
    private func inboxDerivation() -> @Sendable () -> InboxGroups {
        let hosts = self.hosts.map { (id: $0.id, label: $0.label, agents: $0.agents) }
        let runs = seats.workerRuns
        let server = inbox.hostId
        let list = inbox.wantsHistory ? inbox.archive : inbox.list
        let kept = Set(inbox.kept.keys)
        let open = inbox.open
        let filter = inbox.filter
        let done = inbox.showDone
        let archiveFilter = inbox.archiveFilter
        let project = filter.allSatisfy(\.isWhitespace) ? inbox.projects.entry(inbox.project) : nil
        let sort = inbox.sort
        // Only Project sort reads the project titles, so the other orders are not derived again when they change.
        let projects = sort == .project ? inbox.projects : nil
        return {
            var prompts = InboxGroups.prompts(in: hosts.map { ($0.id, $0.label, Array($0.agents.values)) }, workerRuns: runs)
            var threads = list.conversations
            if let project {
                threads = threads.filter { InboxProject($0) == project.id }
                prompts = prompts.filter { prompt in
                    guard let seat = project.agentId else { return false }
                    return inboxPromptSeats(prompt.ref, server: server, hosts: hosts).contains(seat)
                }
            }
            var groups = InboxGroups.make(conversations: threads, prompts: prompts, kept: kept)
            if let open {
                let agents = hosts.first { $0.id == server }?.agents ?? [:]
                groups.seatStatuses[open.id] = InboxGroups.seatStatus(of: open, seats: list.seats, agents: agents)
            }
            let titles = projects.map { InboxProjectTitles.make($0, prompts: prompts, server: server, hosts: hosts) }
                ?? InboxProjectTitles()
            groups.index = InboxIndex.make(groups, done: done, archiveFilter: archiveFilter, filter: filter,
                                           sort: sort, titles: titles)
            return groups
        }
    }

    #if DEBUG
    func makeInboxGroups() -> InboxGroups { inboxDerivation()() }
    #endif

    func followInboxGroups() async {
        var search: Task<Void, Never>?
        defer { search?.cancel() }
        await followDerivation({ self.inboxDerivation() }, cost: derivationCost) { derive in
            search?.cancel()
            let host = self.inbox.hostGeneration
            let filter = self.inbox.filter
            let done = self.inbox.showDone
            let sort = self.inbox.sort
            search = Task {
                let work = Task.detached(priority: .userInitiated) { derive() }
                let groups = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard !Task.isCancelled, self.inbox.filter == filter, self.inbox.showDone == done, self.inbox.sort == sort,
                      self.inbox.hostGeneration == host else { return }
                #if os(macOS)
                self.inbox.presentIndex(groups.index, highlighted: self.keyboard.inboxRow)
                #endif
                self.inboxGroups = groups
            }
        }
    }

    func openInbox() {
        showInboxList(archive: false, reveal: true)
    }

    /// Brings the page forward for either an index or a conversation opened elsewhere.
    func revealInbox() {
        guard inbox.isShown else { return }
        sidebarTab = .karkhana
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
        }
    }

    /// Shows a conversation in the reader. `order` is what j and k walk from it; the highlight follows it so u and
    /// i return to it.
    func openInboxConversation(_ id: String, order: [String]) {
        sidebarTab = .karkhana
        keyboard.pane = .main
        keyboard.inboxRow = "c:" + id
        keyboard.readerOrder = order
        let generation = inbox.hostGeneration
        let client = inboxClient()
        Task {
            guard generation == inbox.hostGeneration else { return }
            await inbox.select(id, client: client)
        }
    }

    /// Wake only the verified holder, or use Karkhana’s normal start for a parked project.
    func reactivateInbox(_ thread: InboxConversation, _ client: InboxClient) async throws {
        guard let host = inboxHost, let route = thread.replyRoute, route.kind == .paused,
              let target = try await client.seatState(seat: route.name).seats.first(where: { $0.assignmentId == route.assignmentId }),
              target.assignmentRole == "project", target.assignmentState == "paused",
              target.generation == route.generation, host === inboxHost, !Task.isCancelled else {
            throw InboxModel.RouteError.changed
        }
        if target.hasHolder {
            guard let holder = thread.seatAgentId, !holder.isEmpty else { throw InboxModel.RouteError.paused }
            let request = """
            Run bin/assignment resume --id \(route.assignmentId) --generation \(route.generation).
            Stop on failure. Read the brief. Discussion only, preserve independent holds.
            Wait for the Inbox message before answering. Do not send an opening message.
            """
            try await host.send(request, to: holder, steer: true)
        } else {
            let discussion = WorkshopDiscussionModel(target: target)
            guard discussion.start != nil else { throw InboxModel.RouteError.changed }
            await discussion.load(self)
            guard host === inboxHost, await discussion.open(self, forInbox: true) else {
                throw InboxModel.RouteError.paused
            }
        }
    }

    /// A number key or an answer button: answers the open card's option at once, with the reply box as its note.
    func answerInboxCard(_ option: Int) {
        guard inbox.canActOnConversation, let question = inbox.openQuestion else { return }
        sendFromInbox { inbox, client in
            guard inbox.openQuestion == question else { return false }
            return await inbox.answer(option, client: client, reactivate: self.reactivateInbox)
        }
    }

    /// A send from the Mac's reader or new message form: a reply, a new message or a card answer. After an
    /// archiving send the store shows the index, which then has the keys, with the conversation after the one sent
    /// from highlighted, else the one before it, as e leaves it. After a keeping send the reader stays on the
    /// conversation and the index's highlight moves to it, so u and i return to it.
    func sendFromInbox(_ send: @escaping @MainActor (InboxModel, InboxClient) async -> Bool) {
        guard let client = inboxClient() else { return }
        let generation = inbox.hostGeneration
        let selection = inbox.selection
        let from: String? = if case .conversation(let id) = selection { id } else { nil }
        let next = from.flatMap { InboxIndex.neighbour(of: $0, in: inboxGroups.index.conversationIds) }.map { "c:" + $0 }
        Task {
            let sends = inbox.sends
            guard generation == inbox.hostGeneration, inbox.selection == selection, await send(inbox, client),
                  generation == inbox.hostGeneration, inbox.sends != sends else { return }
            keyboard.pane = .main
            switch inbox.selection {
            case nil: keyboard.inboxRow = next
            case .conversation(let id): keyboard.inboxRow = "c:" + id
            case .write: break
            }
        }
    }

    /// e, or Done: closes the open conversation with the plugin's `close`. Once the plugin has closed it the index
    /// shows, with the next conversation in its order highlighted, else the one before it. A failed close leaves the reader open with the error.
    func archiveInboxConversation() {
        guard inbox.canActOnConversation, !inbox.openIsClosed, case .conversation(let id) = inbox.selection,
              let client = inboxClient() else { return }
        let next = InboxIndex.neighbour(of: id, in: inboxGroups.index.conversationIds).map { "c:" + $0 }
        let generation = inbox.hostGeneration
        let origin = inbox.selectionGeneration
        Task {
            guard generation == inbox.hostGeneration, origin == inbox.selectionGeneration,
                  await inbox.close(client: client), generation == inbox.hostGeneration,
                  origin == inbox.selectionGeneration else { return }
            inbox.showIndex()
            keyboard.pane = .main
            keyboard.inboxRow = next
        }
    }

    /// The defaults key of the host the inbox was last read from.
    static let inboxHostKey = "inboxHost"

    /// Reads the list when a poll is due: every few seconds while the inbox is in front, every half minute for
    /// the sidebar count. A host without the plugin is never called, except the remembered one at launch.
    func pollInbox(force: Bool = false) async {
        endInboxWaitIfUnanswerable()
        guard force || inbox.isDue(now: Date(), frontmost: destination == .inbox || destination == .seats) else { return }
        let target = InboxModel.pollTarget(hosts.map { ($0.id, $0.listsInboxPlugin) }, current: inbox.hostId)
            ?? rememberedInboxHostToTry
        if target == nil, let host = inboxHost, host.state != .connected {
            inbox.disconnected()
            return
        }
        let client = target.flatMap { host($0) }.flatMap { try? $0.inboxClient() }
        let wasSaved = inbox.showingSavedList
        let previousHost = inbox.hostId
        let remembered = inbox.rememberedHostId
        if force && destination == .inbox { inbox.renewHistory() }
        await inbox.refresh(target: target, client: client, frontmost: destination == .inbox) { arrivals in
            #if os(iOS)
            self.notifyNewInboxMessages(arrivals)
            #endif
        }
        // The seats read from the inbox's host: a host found or lost starts or clears them now.
        if inbox.hostId != previousHost || wasSaved != inbox.showingSavedList { seats.wake.wake() }
        if inbox.rememberedHostId != remembered { AppDefaults.store.set(inbox.rememberedHostId, forKey: Self.inboxHostKey) }
    }

    /// At launch, the remembered host once it is connected, read without waiting a round trip for its plugin
    /// catalog. A failed call ends the launch wait, and the host is not read again until its catalog lists the plugin.
    private var rememberedInboxHostToTry: String? {
        guard inbox.awaitingFirstList || (inbox.showingSavedList && inbox.lastError == nil),
              let id = inbox.rememberedHostId, host(id)?.state == .connected else { return nil }
        return id
    }

    /// Ends the launch wait once the remembered host is not among the saved hosts, or has stopped trying to connect
    /// for now. The poll loop runs this whenever a host's connection changes while no host lists the plugin.
    private func endInboxWaitIfUnanswerable() {
        guard inbox.awaitingFirstList, savedHostsApplied, let id = inbox.rememberedHostId else { return }
        guard let host = host(id) else {
            inbox.stopAwaitingFirstList()
            return
        }
        switch host.state {
        case .idle, .connecting, .connected: break
        case .waiting, .offline, .paused, .failed: inbox.stopAwaitingFirstList()
        }
    }

    #if os(iOS)
    /// The phone's only notifications: a new message or card for him. None while he is looking at the inbox.
    private func notifyNewInboxMessages(_ conversations: [InboxConversation]) {
        guard !conversations.isEmpty, !(appActive && destination == .inbox) else { return }
        for conversation in conversations { NotificationManager.shared.postInbox(conversation) }
    }
    #endif

    /// A tap on an inbox notification: the inbox in front with that conversation open.
    func openInboxNotification(_ id: String) {
        sidebarTab = .karkhana
        destination = .inbox
        revealDetail += 1
        let generation = inbox.hostGeneration
        let client = inboxClient()
        Task {
            guard generation == inbox.hostGeneration else { return }
            await inbox.select(id, client: client)
        }
    }

    /// The main window's `.task` holds this for the window's life. Every main window shares one loop.
    func runInboxPolling() async {
        await inboxLoop.hold { [weak self] in await self?.pollInboxUntilCancelled() }
    }

    /// Sleeps until the next poll is due, or until the inbox comes to the front or leaves it; while no host lists
    /// the plugin, until one does or a host's connection changes.
    private func pollInboxUntilCancelled() async {
        while !Task.isCancelled {
            await pollInbox()
            let next = inbox.nextPoll(frontmost: destination == .inbox || destination == .seats)
            if next == nil { wakeInboxWhenAHostListsThePlugin() }
            await inbox.wake.sleep(until: next)
        }
    }

    /// Wakes the inbox loop once the hosts are loaded or any host's connection or plugin list changes. Armed only
    /// while no host lists the plugin, and once until it fires, so registrations do not pile up.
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

    /// The absolute path a file named in the open conversation stands for on the inbox's host, as a session's file
    /// link resolves one: `~/` is the host's home and a relative path is taken from the seat session's directory. A
    /// relative path stays relative when the seat's session is not on the host. The seat's session comes with it.
    func inboxFileTarget(_ raw: String) -> (host: HostStore, path: String, seat: Agent?)? {
        guard let host = inboxHost, let conversation = inbox.open else { return nil }
        let seatId = conversation.seatAgentId ?? inbox.list.seats.first { $0.name == conversation.seat }?.agentId
        let seat = seatId.flatMap { host.agents[$0] }
        var path = raw
        if path.hasPrefix("~/"), let home = host.homeDirectory { path = home + path.dropFirst(1) }
        path = inboxAbsolutePath(path, base: seat?.cwd)
        if path.hasPrefix("/") { path = (path as NSString).standardizingPath }
        return (host, path, seat)
    }

    /// Opens a file named in the open conversation. On the Mac it shows in the file panel beside the inbox, and the
    /// conversation stays where it is; a path that names no file on the host shows the panel's own failure.
    /// Elsewhere it opens as a file tab of a workspace: the seat's, else the one whose directory holds the file,
    /// else the first seat's on the host; only a host with no workspace to open it in shows a failure here.
    func openInboxFile(path raw: String, line: Int?) {
        guard let target = inboxFileTarget(raw) else { return }
        #if os(macOS)
        inbox.files.open(target.path, line: line, serverId: target.host.id)
        #else
        let (host, path, seat) = target
        let anySeat = inbox.list.seats.lazy.compactMap { $0.agentId.flatMap { host.agents[$0]?.workspaceId } }.first
        let workspaceId = seat?.workspaceId ?? host.workspaces.values
            .filter { path.hasPrefix($0.directory.hasSuffix("/") ? $0.directory : $0.directory + "/") }
            .max { $0.directory.count < $1.directory.count }?.id ?? anySeat
        guard path.hasPrefix("/"), let workspaceId else {
            inbox.report(String(localized: "No workspace on \(host.label) to open \(raw) in", bundle: AppBuild.resources))
            return
        }
        openFile(path, line: line, in: WorkspaceRef(serverId: host.id, workspaceId: workspaceId))
        #endif
    }
}
