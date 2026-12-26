import Foundation
import Observation
import PaseoKit

// The inbox's state: which host carries the `sa-inbox` plugin, the conversations it lists, the one open, and his
// unsent drafts. The grouping and the card rules are plain functions so they are tested without a daemon; the calls
// go through `InboxClient`, which tests drive with a fake plugin.

enum InboxProject: Hashable, Sendable {
    case assignment(String)
    case formerSeat(String)

    init(_ thread: InboxConversation) {
        if let id = thread.assignmentId, !id.isEmpty {
            self = .assignment(id)
        } else if let route = thread.replyRoute, route.kind == .active {
            self = .assignment(route.assignmentId)
        } else {
            self = .formerSeat(thread.seat)
        }
    }
}

struct InboxProjects: Equatable, Sendable {
    struct Entry: Identifiable, Equatable, Sendable {
        let id: InboxProject
        let name: String
        let waiting: Int
        let latest: Date
        let agentId: String?

        var title: String { waiting == 0 ? name : "\(name) (\(waiting))" }
    }

    var active: [Entry] = []
    var paused: [Entry] = []
    var finished: [Entry] = []

    func entry(_ id: InboxProject?) -> Entry? {
        guard let id else { return nil }
        return active.first { $0.id == id } ?? paused.first { $0.id == id } ?? finished.first { $0.id == id }
    }

    static func make(_ list: InboxList, kept: Set<String>) -> Self {
        // Count exactly the rows the Waiting on you section would show, excluding prompts.
        let waiting = InboxGroups.make(conversations: list.conversations, prompts: [], kept: kept).waitingOnYou
        var counts: [InboxProject: Int] = [:]
        for thread in waiting { counts[InboxProject(thread), default: 0] += 1 }

        // The plugin's order breaks ties between names at the same activity time.
        var newest: [InboxProject: InboxConversation] = [:]
        for thread in list.conversations {
            let id = InboxProject(thread)
            if let old = newest[id], (old.updatedAt ?? .distantPast) >= (thread.updatedAt ?? .distantPast) { continue }
            newest[id] = thread
        }

        var result = Self()
        var seen = Set<InboxProject>()
        for seat in list.seats where seat.state == "active" || seat.state == "paused" {
            guard let assignment = seat.assignmentId else { continue }
            let id = InboxProject.assignment(assignment)
            guard seen.insert(id).inserted else { continue }
            let thread = newest.removeValue(forKey: id)
            let entry = Entry(id: id, name: seat.name, waiting: counts[id] ?? 0,
                              latest: thread?.updatedAt ?? .distantPast, agentId: seat.agentId)
            if seat.state == "active" { result.active.append(entry) }
            else if thread != nil { result.paused.append(entry) }
        }
        for (id, thread) in newest {
            result.finished.append(Entry(id: id, name: thread.seat, waiting: counts[id] ?? 0,
                                         latest: thread.updatedAt ?? .distantPast, agentId: thread.seatAgentId))
        }

        result.active.sort { (-$0.waiting, $0.name) < (-$1.waiting, $1.name) }
        result.paused.sort { $0.name < $1.name }
        result.finished.sort { $0.latest == $1.latest ? $0.name < $1.name : $0.latest > $1.latest }
        return result
    }
}

/// A session waiting on him for a permission or an answer, which the client already holds.
struct InboxPrompt: Identifiable, Equatable, Sendable {
    var id: String { ref.serverId + "|" + ref.agentId }
    let ref: AgentRef
    let sessionTitle: String
    let hostLabel: String
    /// The first pending request's title or tool name.
    let request: String
    let count: Int
    /// What a named worker was asked for.
    var tooltip: String? = nil
}

/// A seat's live state, as the reader's header shows it.
enum InboxSeatStatus: Equatable {
    case midTurn
    case idle
}

/// The list's groups, in display order.
struct InboxGroups: Equatable, Sendable {
    /// The inbox's own section: conversations waiting on him, and mail he kept there with Command-Return.
    var waitingOnYou: [InboxConversation] = []
    var prompts: [InboxPrompt] = []
    /// Conversations addressed only to the co-founder that wait on him, and any of them kept by Command-Return.
    var withCoFounder: [InboxConversation] = []
    /// Archive: the closed conversations, and mail waiting on a seat, which is where his send leaves it until the
    /// seat replies.
    var archive: [InboxConversation] = []
    /// The seat's live state for the open conversation, by conversation id.
    var seatStatuses: [String: InboxSeatStatus] = [:]
    /// The index: these groups in the index's order, filtered, or the Archive list.
    var index = InboxIndex()

    /// Conversations in the inbox that still need the owner's answer.
    var waitingCount: Int { waitingOnYou.count(where: \.needsAnswer) }

    /// Conversations sort by the plugin's order (newest first); prompts by session title. Mail in `kept` that waits
    /// on its seat stays in the section it was in before his send, instead of going to Archive.
    static func make(conversations: [InboxConversation], prompts: [InboxPrompt], kept: Set<String> = []) -> InboxGroups {
        var groups = InboxGroups()
        for c in conversations {
            switch c.state {
            case .waitingOnSeat where kept.contains(c.id) && c.isForCoFounderOnly: groups.withCoFounder.append(c)
            case .waitingOnSeat where kept.contains(c.id): groups.waitingOnYou.append(c)
            case .closed, .waitingOnSeat: groups.archive.append(c)
            case .waitingOnYou where c.isForCoFounderOnly: groups.withCoFounder.append(c)
            case .waitingOnYou: groups.waitingOnYou.append(c)
            }
        }
        groups.prompts = prompts
        return groups
    }

    /// Every live session with a pending permission or question, across hosts. A worker the readout knows is
    /// titled by its run's name.
    static func prompts(in hosts: [(serverId: String, label: String, agents: [Agent])],
                        workerRuns: [String: SeatRun] = [:]) -> [InboxPrompt] {
        var rows: [InboxPrompt] = []
        for host in hosts {
            for agent in host.agents where agent.archivedAt == nil && !agent.pendingPermissions.isEmpty {
                let first = agent.pendingPermissions[0]
                let request = first.title ?? first.name ?? first.kind
                let worker = WorkerNaming.name(agentId: agent.id, title: agent.title, runs: workerRuns)
                rows.append(InboxPrompt(ref: AgentRef(serverId: host.serverId, agentId: agent.id),
                                        sessionTitle: worker?.title ?? agent.displayTitle,
                                        hostLabel: host.label, request: request, count: agent.pendingPermissions.count,
                                        tooltip: worker?.tooltip))
            }
        }
        return rows.sorted { ($0.sessionTitle, $0.id) < ($1.sessionTitle, $1.id) }
    }

    /// The seat's status from the session the client already has: running is mid-turn, anything else idle.
    static func seatStatus(of conversation: InboxConversation, seats: [InboxSeat], agents: [String: Agent]) -> InboxSeatStatus? {
        let agentId = conversation.seatAgentId ?? seats.first { $0.name == conversation.seat }?.agentId
        guard let agentId, let agent = agents[agentId] else { return nil }
        return agent.status == .running ? .midTurn : .idle
    }
}

/// One row of the index: a conversation, or a session waiting on him.
struct InboxIndexRow: Identifiable, Equatable, Sendable {
    enum Item: Equatable {
        case conversation(InboxConversation)
        case prompt(InboxPrompt)
    }

    /// "c:" and the conversation id, "p:" and the session for a prompt.
    let id: String
    let item: Item
    /// The marks in the row's left column.
    let waitingOnYou: Bool
    let card: Bool
    /// The conversation's list, shown only in search results. Prompts have no list label.
    let searchLocation: SearchLocation?

    enum SearchLocation: Sendable {
        case inbox, archive
    }

    var conversationId: String? {
        if case .conversation(let c) = item { c.id } else { nil }
    }

    static func conversation(_ c: InboxConversation, searchLocation: SearchLocation? = nil) -> InboxIndexRow {
        InboxIndexRow(id: "c:" + c.id, item: .conversation(c), waitingOnYou: c.isWaitingOnOwner,
                      card: c.kind == .card, searchLocation: searchLocation)
    }

    static func prompt(_ p: InboxPrompt) -> InboxIndexRow {
        InboxIndexRow(id: "p:" + p.id, item: .prompt(p), waitingOnYou: true, card: false, searchLocation: nil)
    }

    /// The text `/` matches against: the seat, subject and snippet, or the session's title and request.
    var searchText: [String] {
        switch item {
        case .conversation(let c): [c.seat, c.subject, c.snippet]
        case .prompt(let p): [p.sessionTitle, p.request, p.hostLabel]
        }
    }
}

/// Which of Archive's conversations the Archive list shows.
enum InboxArchiveFilter: Hashable, CaseIterable {
    case all
    /// Mail he wrote last, which no seat has answered.
    case noResponse
}

/// The index in display order, derived when the list, sessions, filter or archive selection changes.
struct InboxIndex: Equatable, Sendable {
    /// Conversations waiting on him, newest activity first, then sessions waiting on him for a permission or an
    /// answer. With Archive shown, Archive's conversations that its filter keeps, newest first.
    var waiting: [InboxIndexRow] = []
    /// Open conversations addressed only to the co-founder, newest activity first. Empty with Archive shown.
    var withCoFounder: [InboxIndexRow] = []

    var isEmpty: Bool { waiting.isEmpty && withCoFounder.isEmpty }
    var rows: [InboxIndexRow] { waiting + withCoFounder }
    /// Every row's id in the index's order: what j and k walk.
    var ids: [String] { rows.map(\.id) }
    /// The conversation ids in the index's order: what j and k walk in the reader.
    var conversationIds: [String] { rows.compactMap(\.conversationId) }

    static func make(_ groups: InboxGroups, done: Bool, archiveFilter: InboxArchiveFilter = .all, filter: String) -> InboxIndex {
        // Search covers both lists, including Archive mail hidden by No response.
        let words = filter.split(whereSeparator: \.isWhitespace).map(String.init)
        if !words.isEmpty {
            return search(groups, words: words)
        }
        var index = InboxIndex()
        if done {
            let shown = archiveFilter == .noResponse ? groups.archive.filter(hasNoResponse) : groups.archive
            index.waiting = newestFirst(shown).map { .conversation($0) }
        } else {
            index.waiting = newestFirst(groups.waitingOnYou).map { .conversation($0) } + groups.prompts.map(InboxIndexRow.prompt)
            index.withCoFounder = newestFirst(groups.withCoFounder).map { .conversation($0) }
        }
        return index
    }

    private static func search(_ groups: InboxGroups, words: [String]) -> InboxIndex {
        func matches(_ row: InboxIndexRow) -> Bool {
            if Task.isCancelled { return false }
            let text = row.searchText
            return words.allSatisfy { word in text.contains { $0.localizedCaseInsensitiveContains(word) } }
        }

        func conversations(_ list: [InboxConversation], in location: InboxIndexRow.SearchLocation) -> [InboxIndexRow] {
            newestFirst(list.filter { matches(.conversation($0)) }).map { .conversation($0, searchLocation: location) }
        }

        let waiting = conversations(groups.waitingOnYou, in: .inbox)
        let prompts = groups.prompts.map(InboxIndexRow.prompt).filter(matches)
        let withCoFounder = conversations(groups.withCoFounder, in: .inbox)
        let archive = conversations(groups.archive, in: .archive)
        return InboxIndex(waiting: waiting + prompts + withCoFounder + archive)
    }

    /// Mail he sent that no seat has answered: the plugin's state rule makes mail with his message last wait on its
    /// seat. Archiving it closes it, which takes it off this list. A card is never one: his answer closes it.
    static func hasNoResponse(_ c: InboxConversation) -> Bool {
        c.kind == .mail && c.state == .waitingOnSeat
    }

    /// Newest activity first. The plugin's own order breaks ties and places a conversation without a time.
    static func newestFirst(_ conversations: [InboxConversation]) -> [InboxConversation] {
        conversations.enumerated().sorted { a, b in
            let at = a.element.updatedAt ?? .distantPast, bt = b.element.updatedAt ?? .distantPast
            return at != bt ? at > bt : a.offset < b.offset
        }.map(\.element)
    }

    /// The conversation j (+1) or k (-1) opens from `current` in `order`; nil at either end. From a conversation
    /// no longer in the order, both start at the first.
    static func step(from current: String?, in order: [String], by delta: Int) -> String? {
        guard let current, let at = order.firstIndex(of: current) else { return order.first }
        let next = at + delta
        return order.indices.contains(next) ? order[next] : nil
    }

    /// The row highlighted once `id` leaves the index: the one after it, else the one before it.
    static func neighbour(of id: String, in ids: [String]) -> String? {
        guard let at = ids.firstIndex(of: id) else { return ids.first }
        if at + 1 < ids.count { return ids[at + 1] }
        return at > 0 ? ids[at - 1] : nil
    }
}

/// The card question he can still answer: the latest message with options, while no message of his follows it.
/// An answer closes the question, and so does a plain reply of his: from then on the conversation is mail. A later
/// seat message with new options opens a question again.
func openCardQuestion(_ conversation: InboxConversation) -> InboxMessage? {
    guard conversation.state != .closed,
          let index = conversation.messages.lastIndex(where: { !$0.options.isEmpty }) else { return nil }
    let replied = conversation.messages[(index + 1)...].contains {
        $0.isFromOwner || $0.from == "hanley" || $0.answer != nil
    }
    return replied ? nil : conversation.messages[index]
}

/// The option each answering message of his chose, from the newest question before it, by message id. One walk
/// over the conversation, made when it changes.
func answeredOptions(_ conversation: InboxConversation) -> [String: InboxOption] {
    var answered: [String: InboxOption] = [:]
    var question: InboxMessage?
    for message in conversation.messages {
        if let answer = message.answer, let option = question?.options.first(where: { $0.n == answer }) {
            answered[message.id] = option
        }
        if !message.options.isEmpty { question = message }
    }
    return answered
}

/// Each message's text with its inline Markdown (code, emphasis, links) parsed and its own line breaks kept. A
/// file path becomes a `paseo-file:` link by the session timeline's rules (`FileLink`): a Markdown link to a path,
/// a path in backticks, and an absolute path in plain text.
nonisolated func inboxMessageText(_ messages: [InboxMessage]) -> [String: AttributedString] {
    var text: [String: AttributedString] = [:]
    for m in messages where !m.text.isEmpty {
        var parsed = (try? AttributedString(markdown: m.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(m.text)
        FileLink.annotate(&parsed, commands: false)
        text[m.id] = parsed
    }
    return text
}

/// The option a number key or button picks, if the open question has it.
func cardOption(_ number: Int, in conversation: InboxConversation) -> InboxOption? {
    openCardQuestion(conversation)?.options.first { $0.n == number }
}

/// A control in the inbox's detail pane that the keyboard can reach.
enum InboxFocus: Hashable {
    case to, subject, text, send, done
    case option(Int)
}

/// The order Tab walks the detail pane's controls in: visual order, left to right and top to bottom, skipping
/// controls that are disabled or absent, as AppKit's own Tab order skips them.
enum InboxTabOrder {
    /// The new message form: To, subject, text, then the Send button.
    static func write(canSend: Bool) -> [InboxFocus] {
        var order: [InboxFocus] = [.to, .subject, .text]
        if canSend { order.append(.send) }
        return order
    }

    /// A conversation: a card's answer buttons above the reply box, then Send and Archive.
    static func conversation(options: [Int], canAnswer: Bool, canSend: Bool, canClose: Bool) -> [InboxFocus] {
        var order: [InboxFocus] = canAnswer ? options.map { .option($0) } : []
        order.append(.text)
        if canSend { order.append(.send) }
        if canClose { order.append(.done) }
        return order
    }

    /// The control Tab (or Shift+Tab) moves to, wrapping around. From a control outside the order, Tab starts at
    /// the first and Shift+Tab at the last.
    static func next(after current: InboxFocus?, in order: [InboxFocus], backward: Bool) -> InboxFocus? {
        guard !order.isEmpty else { return nil }
        guard let current, let index = order.firstIndex(of: current) else { return backward ? order.last : order.first }
        let step = backward ? order.count - 1 : 1
        return order[(index + step) % order.count]
    }
}

/// The choice an arrow key or Space moves a focused pop-up to: the next or previous one, wrapping around.
func cycledChoice<T: Equatable>(_ choices: [T], from current: T, by step: Int) -> T {
    guard let index = choices.firstIndex(of: current) else { return choices.first ?? current }
    let n = choices.count
    return choices[((index + step) % n + n) % n]
}

enum InboxSelection: Hashable {
    case conversation(String)
    case write
}

/// What a send does to the conversation it was sent in.
enum InboxSendKind: Equatable {
    /// Return, or the Send button: the conversation goes to Archive until a seat replies, and the index shows.
    case archiving
    /// Command-Return: the conversation stays where it was and the reader stays on it, with the keys in the reply
    /// box for the next message.
    case keeping
}

@MainActor @Observable
final class InboxModel {
    /// The host of the displayed list, including a saved list during launch.
    private(set) var hostId: String?
    /// The host the inbox was last read from, kept between launches. While it is set and no list has arrived, the
    /// inbox page waits quietly instead of offering the start page.
    private(set) var rememberedHostId: String?
    /// From launch until the remembered host's first `list` call ends, or that host cannot answer. The sidebar draws
    /// no sessions meanwhile: the seat list in that answer decides which sessions it groups and leaves out.
    private(set) var awaitingFirstList = false
    private(set) var list = InboxList() {
        didSet {
            guard oldValue.seats != list.seats else { return }
            // Preserve the full directory for thread history and project lookup.
            recipients = list.seats.filter(\.canReceiveNewMail)
            recipientNames = [""] + recipients.map(\.name)
            var ids = Set<String>()
            for seat in list.seats {
                if let id = seat.agentId { ids.insert(id) }
                if let id = seat.coordinatorAgentId { ids.insert(id) }
            }
            seatAgentIds = ids
        }
    }
    /// The inbox host's seats and their coordinators share the same sidebar rule.
    private(set) var seatAgentIds: Set<String> = []
    private(set) var recipients: [InboxSeat] = []
    private(set) var recipientNames: [String] = [""]

    var selectedRecipient: String {
        let name = drafts.newMessage.seat
        return recipientNames.contains(name) ? name : ""
    }

    var canWrite: Bool {
        let draft = drafts.newMessage
        return !selectedRecipient.isEmpty && !draft.subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private(set) var lastError: String?
    var selection: InboxSelection?
    /// The open conversation with its messages.
    private(set) var open: InboxConversation?
    /// The open conversation's message text with its inline Markdown parsed, by message id. Set with `open`.
    private(set) var openText: [String: AttributedString] = [:]
    /// The open conversation's card question still waiting for his answer. Set with `open`.
    private(set) var openQuestion: InboxMessage?
    /// The option each of his answers in the open conversation chose, by message id. Set with `open`.
    private(set) var openAnswers: [String: InboxOption] = [:]
    /// Unsent text, kept across switching, leaving the inbox and relaunching.
    let drafts: InboxDrafts
    /// The files opened from messages, in the panel beside the inbox on the Mac.
    let files = InboxFiles()
    var project: InboxProject?
    private(set) var projects = InboxProjects()

    private func updateProjects() async {
        let snapshot = list
        let keys = Set(kept.keys)
        let entries = await Task.detached { InboxProjects.make(snapshot, kept: keys) }.value
        guard list == snapshot, Set(kept.keys) == keys else { return }
        projects = entries
        if entries.entry(project) == nil { project = nil }
    }

    /// The index lists Archive instead of the inbox.
    var showDone = false
    /// Which of Archive's conversations the Archive list shows.
    var archiveFilter: InboxArchiveFilter = .all
    /// The search text. Empty shows the chosen list.
    var filter = ""
    // A successful background poll must not hide an unsent reply.
    private(set) var replyFailure: String?
    private(set) var busy = false
    /// Counts the sends the plugin took (replies, answers, new messages), so the open conversation scrolls to his
    /// message once per send, whichever key or button sent it.
    private(set) var sends = 0
    /// The kind of the last send counted in `sends`: after an archiving send the keyboard returns to nav mode, after
    /// a keeping send it stays in the reply box.
    private(set) var lastSendKind: InboxSendKind = .archiving
    /// Mail he sent with Command-Return from the inbox, by conversation id, with the time the plugin gave the send.
    /// The plugin files mail he sent as waiting on its seat, which Archive shows; these stay in the inbox instead
    /// until he archives one, sends in it with Return, or a seat writes after his send. Kept in memory only: after a
    /// relaunch they show in Archive, as the plugin files them.
    private(set) var kept: [String: Date] = [:]
    /// The conversation whose reader opens with the keys in its reply box: the one a Command-Return send from the
    /// new message form started. The reader takes it once, when it appears.
    private(set) var replyFocusPending: String?
    /// Counts ⌘N presses, so the new message form takes the keyboard even when it is already shown.
    private(set) var newMessageRequests = 0

    @ObservationIgnored private var lastPoll: Date?
    @ObservationIgnored private var readingMessage: (host: String, thread: String, message: String)?
    /// Wakes the poll loop before its due time: the inbox came to the front or left it, or a host began to list
    /// the plugin.
    @ObservationIgnored let wake = LoopWake()

    private(set) var showingSavedList = false
    @ObservationIgnored private var readGeneration = 0
    @ObservationIgnored private let cache: InboxListCache
    @ObservationIgnored private var cacheWork: Task<Void, Never>?

    init(drafts: InboxDrafts = InboxDrafts(), cache: InboxListCache = InboxListCache(
        directory: URL.applicationSupportDirectory.appendingPathComponent("Paseo/Inbox/" + AppModel.hostsKey))) {
        self.drafts = drafts
        self.cache = cache
    }

    deinit { cacheWork?.cancel() }

    /// Restore before publishing the host directory so the first sidebar pass already knows the seats.
    func restoreSavedList() async {
        guard let id = rememberedHostId, hostId == nil, let saved = await cache.read(id),
              rememberedHostId == id, hostId == nil else { return }
        let fresh = Self.distinctThreads(saved)
        let entries = await Task.detached { InboxProjects.make(fresh, kept: []) }.value
        guard rememberedHostId == id, hostId == nil else { return }
        list = fresh
        projects = entries
        hostId = id
        showingSavedList = true
        awaitingFirstList = false
    }

    func flushSavedList() {
        cacheWork = Task { [cache, cacheWork] in
            await cacheWork?.value
            await cache.flush()
        }
    }

    @discardableResult func forgetHost(_ id: String) -> Task<Void, Never> {
        // Invalidate in-flight reads before deletion, including a first read without a host yet.
        readGeneration += 1
        if rememberedHostId == id { remember(hostId: nil) }
        if hostId == id {
            clear()
            lastPoll = nil
            wake.wake()
        }
        let removal = Task { [cache, cacheWork] in
            await cacheWork?.value
            await cache.remove(id)
        }
        cacheWork = removal
        return removal
    }

    func notificationBaseline(for target: String?) -> InboxList? {
        guard !showingSavedList, let hostId, hostId == target else { return nil }
        return list
    }

    /// Every send joins the seat's running turn: it sees the message within seconds and keeps working.
    static let defaultDelivery: InboxDelivery = .steer

    var isShown: Bool { hostId != nil }

    /// At launch: the host the inbox was read from before, which the window waits for. Nil waits for nothing.
    func remember(hostId: String?) {
        rememberedHostId = hostId
        awaitingFirstList = hostId != nil
    }

    /// The remembered host is gone or cannot connect, so its answer will not come soon: the sidebar draws as it is.
    func stopAwaitingFirstList() {
        awaitingFirstList = false
    }

    /// Conversations that still need the owner's answer, for the sidebar badge.
    var waitingCount: Int { list.conversations.count(where: \.needsAnswer) }

    /// The seconds between `list` calls: a quick beat while the inbox is in front, a slow one for the sidebar count.
    static func pollInterval(frontmost: Bool) -> TimeInterval { frontmost ? 4 : 30 }

    /// The host to poll: the current one while it still lists the plugin, else the first that does. Hosts
    /// without the plugin are never called.
    static func pollTarget(_ hosts: [(id: String, listsPlugin: Bool)], current: String?) -> String? {
        if let current, hosts.contains(where: { $0.id == current && $0.listsPlugin }) { return current }
        return hosts.first { $0.listsPlugin }?.id
    }

    /// Whether a poll is due now. Compares two dates; scans and allocates nothing.
    func isDue(now: Date, frontmost: Bool) -> Bool {
        guard let next = nextPoll(frontmost: frontmost) else { return true }
        return now >= next
    }

    /// When the next poll is due: the last poll plus the interval for the page in front. Nil before the first
    /// poll, and while no host lists the plugin, when only a wake starts the next one.
    func nextPoll(frontmost: Bool) -> Date? {
        lastPoll.map { $0.addingTimeInterval(Self.pollInterval(frontmost: frontmost)) }
    }

    /// Reads the list from `target` with `client`. No target clears the inbox and makes no call. A failure keeps
    /// what was shown; a host whose first call fails stays hidden.
    func refresh(target: String?, client: InboxClient?, now: Date = Date()) async {
        readGeneration += 1
        guard let target, let client else {
            // No call is made, so the first host to list the plugin is read at once.
            if !showingSavedList { clear() }
            lastPoll = nil
            return
        }
        lastPoll = now
        let generation = readGeneration
        do {
            let before = list
            let (response, frame) = try await client.listWithFrame()
            // An older read must not restore a badge cleared by a send.
            guard generation == readGeneration, list == before else { return }
            let changed = response != before
            let fresh = changed ? Self.distinctThreads(response) : before
            if changed {
                // Publish the menu and list together so a removed choice never filters a new list.
                let remaining = kept.isEmpty ? kept : Self.stillKept(kept, in: fresh)
                let entries = await Task.detached { InboxProjects.make(fresh, kept: Set(remaining.keys)) }.value
                guard generation == readGeneration, list == before else { return }
                if !kept.isEmpty { kept = remaining }
                projects = entries
                if entries.entry(project) == nil { project = nil }
            }
            // Each value is Equatable, so assigning an equal one notifies no view: a quiet poll redraws nothing.
            // The wait ends in the same change as the list arrives, so the sidebar derives once, with the seats.
            if hostId != target { hide() }
            hostId = target
            showingSavedList = false
            list = fresh
            rememberedHostId = target
            awaitingFirstList = false
            lastError = nil
            if let frame { await cache.receive(frame, list: response, host: target) }
            guard generation == readGeneration else { return }
            await reloadOpenIfChanged(client: client)
        } catch {
            guard generation == readGeneration else { return }
            if hostId != target && !showingSavedList { clear() }
            if target == rememberedHostId { awaitingFirstList = false }
            lastError = "\(error)"
        }
    }

    /// Inbox, the sidebar and Workshop count the same newest row per thread.
    private static func distinctThreads(_ response: InboxList) -> InboxList {
        var seen = Set<String>()
        for thread in response.conversations {
            if !seen.insert(thread.id).inserted { break }
        }
        guard seen.count != response.conversations.count else { return response }
        seen.removeAll(keepingCapacity: true)
        let unique = response.conversations.filter { seen.insert($0.id).inserted }
        return InboxList(conversations: unique, seats: response.seats)
    }

    /// The conversations in `fresh` that wait on him and did not in `previous`, or that changed since: a new message
    /// or card for him. One he has seen and that has not changed is not new again.
    static func newlyWaiting(_ fresh: InboxList, since previous: InboxList) -> [InboxConversation] {
        let before = Dictionary(previous.conversations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return fresh.conversations.filter { conversation in
            guard conversation.isWaitingOnOwner else { return false }
            guard let old = before[conversation.id], old.isWaitingOnOwner else { return true }
            return old.updatedAt != conversation.updatedAt
        }
    }

    /// The kept mail a fresh list leaves kept. A closed conversation was archived, here or on another device. One
    /// a seat wrote in after his send waits on him again, and from then on the plugin's rule places it. A list read
    /// before the send still shows the older state with an older time, so it ends no keep.
    static func stillKept(_ kept: [String: Date], in list: InboxList) -> [String: Date] {
        var still = kept
        for c in list.conversations {
            guard let sentAt = kept[c.id] else { continue }
            switch c.state {
            case .closed: still[c.id] = nil
            case .waitingOnYou: if let updatedAt = c.updatedAt, updatedAt > sentAt { still[c.id] = nil }
            case .waitingOnSeat: break
            }
        }
        return still
    }

    /// Whether a conversation shows in the inbox rather than Archive: it waits on him, or he kept it there.
    func isInInbox(_ conversation: InboxConversation) -> Bool {
        conversation.state == .waitingOnYou || kept[conversation.id] != nil
    }

    /// The reader of `id` calls this as it appears: true once when a Command-Return send from the new message form
    /// opened it, so its reply box takes the keys.
    func takeReplyFocus(_ id: String) -> Bool {
        guard replyFocusPending == id else { return false }
        replyFocusPending = nil
        return true
    }

    private func clear() {
        hostId = nil
        showingSavedList = false
        kept = [:]
        replyFocusPending = nil
        list = InboxList()
        project = nil
        projects = InboxProjects()
        hide()
    }

    private func hide() {
        open = nil
        openText = [:]
        openQuestion = nil
        openAnswers = [:]
    }

    /// A failure the inbox shows under its list, such as a file link with nowhere to open.
    func report(_ failure: String) {
        lastError = failure
    }

    /// Shows a conversation the plugin returned, if it is still the one selected and it changed. The Markdown of
    /// messages not shown before is parsed off the main actor first, so the views only draw; a message keeps its
    /// text once sent, so the others reuse what was parsed.
    private func show(_ conversation: InboxConversation) async {
        guard conversation != open else { return }
        let known = open?.id == conversation.id ? openText : [:]
        let fresh = conversation.messages.filter { known[$0.id] == nil }
        let parsed = await Task.detached(priority: .userInitiated) { inboxMessageText(fresh) }.value
        guard selection == .conversation(conversation.id) else { return }
        open = conversation
        openText = known.merging(parsed) { _, new in new }
        openQuestion = openCardQuestion(conversation)
        openAnswers = answeredOptions(conversation)
    }

    /// Leaves the reader or the new message form for the index. The open conversation is dropped; opening it again
    /// reads it again.
    func showIndex() {
        selection = nil
        replyFocusPending = nil
        hide()
    }

    /// ⌘N in the inbox: shows the new message form with the keyboard in its first field.
    func newMessage() {
        selection = .write
        newMessageRequests += 1
    }

    /// Loads a conversation's messages and shows it.
    func select(_ id: String, client: InboxClient?) async {
        if selection != .conversation(id) { replyFailure = nil }
        selection = .conversation(id)
        replyFocusPending = nil
        guard let client else { return }
        do {
            let conversation = try await client.get(id)
            await show(conversation)
            lastError = nil
        } catch {
            lastError = "\(error)"
        }
    }

    /// A receipt changes only the unread marker. Keep the decision and list position intact.
    func markRead(_ id: String, messageId: String, client: InboxClient) async {
        guard let hostId, selection == .conversation(id), open?.id == id,
              open?.unreadMessageId == messageId, !messageId.isEmpty,
              let last = open?.messages.last, last.id == messageId, !last.isFromOwner else { return }

        // A remount can report the same visible message while its request is in flight.
        let key = (hostId, id, messageId)
        if let readingMessage, readingMessage == key { return }
        readingMessage = key
        defer {
            if let current = readingMessage, current == key { readingMessage = nil }
        }

        do {
            let remaining = try await client.markRead(id, messageId: messageId)
            guard self.hostId == hostId, remaining != messageId else { return }
            // A poll, reply or archive can have replaced either marker during the call.
            if open?.id == id, open?.unreadMessageId == messageId {
                open?.unreadMessageId = remaining
            }
            if let index = list.conversations.firstIndex(where: { $0.id == id }),
               list.conversations[index].unreadMessageId == messageId {
                var rows = list.conversations
                rows[index].unreadMessageId = remaining
                list = InboxList(conversations: rows, seats: list.seats)
            }
        } catch {
            guard self.hostId == hostId, open?.id == id, open?.unreadMessageId == messageId,
                  !Task.isCancelled else { return }
            lastError = "\(error)"
        }
    }

    /// A read on another device changes only the marker. Fetch messages only for changed mail.
    private func reloadOpenIfChanged(client: InboxClient) async {
        guard case .conversation(let id) = selection else { return }
        let listed = list.conversations.first { $0.id == id }
        let missingMessage = listed?.unreadMessageId != nil && listed?.unreadMessageId != open?.messages.last?.id
        guard open?.id != id || listed?.updatedAt != open?.updatedAt || listed?.state != open?.state
                || listed?.replyRoute != open?.replyRoute || listed?.to != open?.to
                || listed?.isForCoFounderOnly != open?.isForCoFounderOnly || missingMessage else {
            if open?.progressLabel != listed?.progressLabel { open?.progressLabel = listed?.progressLabel }
            if open?.unreadMessageId != listed?.unreadMessageId { open?.unreadMessageId = listed?.unreadMessageId }
            return
        }
        if let conversation = try? await client.get(id) { await show(conversation) }
    }

    typealias Reactivate = @MainActor (InboxConversation, InboxClient) async throws -> Void

    /// Leave the draft in place until the registry confirms the next active generation.
    private func destination(_ thread: InboxConversation, client: InboxClient,
                             reactivate: Reactivate?) async throws -> InboxReplyRoute? {
        guard let route = thread.replyRoute else { return nil }
        switch route.kind {
        case .active, .intake: return route
        case .unavailable: throw RouteError.changed
        case .paused: break
        }
        guard let reactivate else { throw RouteError.paused }
        let host = hostId
        let current = try await client.get(thread.id)
        guard current.replyRoute == route, current.messages.last?.id == thread.messages.last?.id,
              hostId == host, selection == .conversation(thread.id) else { throw RouteError.changed }
        try await reactivate(current, client)
        for _ in 0..<45 {
            try await Task.sleep(for: .seconds(2))
            let latest = try await client.get(thread.id)
            guard let target = latest.replyRoute, target.assignmentId == route.assignmentId,
                  hostId == host, selection == .conversation(thread.id),
                  latest.messages.last?.id == thread.messages.last?.id else { throw RouteError.changed }
            if target.kind == .active, target.generation == route.generation + 1 { return target }
            guard target == route || (target.kind == .paused && target.generation == route.generation + 1)
            else { throw RouteError.changed }
        }
        throw RouteError.paused
    }

    enum RouteError: Error, CustomStringConvertible {
        case changed, paused
        var description: String {
            switch self {
            case .changed: String(localized: "The recipient changed. Check the thread before sending.", bundle: AppBuild.resources)
            case .paused: String(localized: "The project hasn’t resumed. Your message wasn’t sent. Check Karkhana before trying again.", bundle: AppBuild.resources)
            }
        }
    }

    /// Sends the open conversation's reply box. Returns true when the plugin took the message. The draft loses the
    /// text sent; anything typed after it while the send was out stays for the next message.
    func reply(_ kind: InboxSendKind, client: InboxClient, reactivate: Reactivate? = nil) async -> Bool {
        guard let open, selection == .conversation(open.id) else { return false }
        let id = open.id
        let text = drafts.reply(id)
        guard await send(kind, fromInbox: isInInbox(open), {
            let route = try await destination(open, client: client, reactivate: reactivate)
            return try await client.send(id, text: text, delivery: Self.defaultDelivery, expectedRoute: route)
        }) else { return false }
        drafts.setReply(Self.draftAfterSending(text, from: drafts.reply(id)), for: id)
        return true
    }

    /// What is left of a reply draft once `sent` went out: what he typed after it while the send was out, else
    /// nothing. A draft he changed in some other way during the send is kept whole, so nothing he typed is lost.
    static func draftAfterSending(_ sent: String, from draft: String) -> String {
        draft.hasPrefix(sent) ? String(draft.dropFirst(sent.count)) : draft
    }

    /// Starts a conversation from the new message form. Returns true when the plugin took the message.
    func write(_ kind: InboxSendKind, client: InboxClient) async -> Bool {
        guard canWrite else { return false }
        let draft = drafts.newMessage
        let subject = draft.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard await send(kind, fromInbox: true, {
            try await client.write(seat: draft.seat, subject: subject, text: draft.text, delivery: Self.defaultDelivery)
        }) else { return false }
        drafts.setNewMessage(InboxNewMessageDraft())
        return true
    }

    /// Answers the open card with an option, and the reply box as an optional note.
    func answer(_ option: Int, client: InboxClient, reactivate: Reactivate? = nil) async -> Bool {
        // A poll can close the card while its replacement messages are still
        // loading. The plugin serializes answers that race after this check.
        guard !busy, let open, selection == .conversation(open.id),
              cardOption(option, in: open) != nil else { return false }
        if let listed = list.conversations.first(where: { $0.id == open.id }),
           listed.state == .closed || (listed.updatedAt ?? .distantPast) > (open.updatedAt ?? .distantPast) {
            await reloadOpenIfChanged(client: client)
            return false
        }
        let draft = drafts.reply(open.id)
        let note = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard await send(.archiving, fromInbox: isInInbox(open), {
            let route = try await destination(open, client: client, reactivate: reactivate)
            return try await client.answer(open.id, option: option, note: note.isEmpty ? nil : note, delivery: Self.defaultDelivery, expectedRoute: route)
        }) else { return false }
        drafts.setReply(Self.draftAfterSending(draft, from: drafts.reply(open.id)), for: open.id)
        return true
    }

    /// Done: closes the open conversation. It is no longer kept in the inbox.
    func close(client: InboxClient) async -> Bool {
        guard let id = open?.id, selection == .conversation(id) else { return false }
        guard await perform({ try await client.close(id) }) != nil else { return false }
        kept[id] = nil
        await updateProjects()
        return true
    }

    /// Every send (a reply, a new message, a card answer) goes through here: the call, always with the default
    /// delivery, then what the send's kind does to its conversation. `fromInbox` says whether the conversation
    /// showed in the inbox before the send; a new message counts as in the inbox. Returns true when the plugin took
    /// the message, so the caller clears the draft and nothing is sent twice.
    private func send(_ kind: InboxSendKind, fromInbox: Bool, _ call: () async throws -> InboxConversation) async -> Bool {
        let wasWriting = selection == .write
        guard !busy else { return false }
        let original = selection
        replyFailure = nil
        guard let conversation = await perform(call) else {
            if !wasWriting, selection == original { replyFailure = lastError }
            return false
        }
        lastSendKind = kind
        sends += 1
        switch kind {
        case .archiving:
            // The reader leaves it for the index. The plugin has already moved it out of the inbox: mail he wrote
            // waits on its seat, which Archive shows and its No response list keeps until he archives it, and an
            // answered card is closed. A seat's reply brings it back to the inbox.
            kept[conversation.id] = nil
            showIndex()
        case .keeping:
            // The reader stays on it. Mail the plugin filed as waiting on its seat stays in the inbox when it was
            // there; one opened from Archive stays in Archive.
            if fromInbox && conversation.state == .waitingOnSeat {
                // Without a time from the plugin no seat message can be told to come after the send, so only
                // archiving, a Return send or a close ends the keep.
                kept[conversation.id] = conversation.updatedAt ?? .distantFuture
            }
            if wasWriting { replyFocusPending = conversation.id }
        }
        await updateProjects()
        return true
    }

    /// Runs one call that returns the changed conversation, shows it, puts it at the top of the list and returns
    /// it. A failed call returns nil and leaves the selection and the reader as they were.
    private func perform(_ call: () async throws -> InboxConversation) async -> InboxConversation? {
        guard !busy else { return nil }
        busy = true
        defer { busy = false }
        do {
            let conversation = try await call()
            selection = .conversation(conversation.id)
            await show(conversation)
            upsert(conversation)
            lastError = nil
            return conversation
        } catch {
            lastError = "\(error)"
            return nil
        }
    }

    private func upsert(_ conversation: InboxConversation) {
        var rows = list.conversations.filter { $0.id != conversation.id }
        rows.insert(conversation, at: 0)
        list = InboxList(conversations: rows, seats: list.seats)
    }
}
