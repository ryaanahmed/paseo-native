import Foundation
import Observation
import PaseoKit

// The inbox's state: which host carries the `sa-inbox` plugin, the conversations it lists, the one open, his
// unsent drafts, and the delivery and closing he picked for the next send. The grouping and the card rules are plain functions so they are
// tested without a daemon; the calls go through `InboxClient`, which tests drive with a fake plugin.

/// A session waiting on him for a permission or an answer, which the client already holds.
struct InboxPrompt: Identifiable, Equatable {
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

/// An open discussion session started from the inbox.
struct InboxDiscussion: Identifiable, Equatable {
    var id: String { ref.serverId + "|" + ref.agentId }
    let ref: AgentRef
    let title: String
    /// The conversation it discusses; nil for one started from a subject only.
    let conversationId: String?
    let running: Bool
    let model: String?
}

/// A seat's live state, as the waiting-on-seat row shows it.
enum InboxSeatStatus: Equatable {
    case midTurn
    case idle
}

/// The list's groups, in display order.
struct InboxGroups: Equatable {
    var waitingOnYou: [InboxConversation] = []
    var prompts: [InboxPrompt] = []
    var waitingOnSeats: [InboxConversation] = []
    var discussions: [InboxDiscussion] = []
    var withCoFounder: [InboxConversation] = []
    var closed: [InboxConversation] = []
    /// The seat's live state for each conversation waiting on a seat, and for the open one, by conversation id.
    var seatStatuses: [String: InboxSeatStatus] = [:]
    /// The Mac's index: these groups in the index's order, filtered, or the Done list.
    var index = InboxIndex()

    /// The conversations waiting on the owner, excluding session prompts.
    var waitingCount: Int { waitingOnYou.count }

    /// Conversations sort by the plugin's order (newest first); prompts and discussions by session title.
    static func make(conversations: [InboxConversation], prompts: [InboxPrompt], discussions: [InboxDiscussion]) -> InboxGroups {
        var groups = InboxGroups()
        for c in conversations {
            switch c.state {
            case .closed: groups.closed.append(c)
            case _ where c.isForCoFounderOnly: groups.withCoFounder.append(c)
            case .waitingOnYou: groups.waitingOnYou.append(c)
            case .waitingOnSeat: groups.waitingOnSeats.append(c)
            }
        }
        groups.prompts = prompts
        groups.discussions = discussions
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

    /// Open top-level sessions that carry the conversation label or are titled "Discuss: …".
    static func discussions(in hosts: [(serverId: String, agents: [Agent])]) -> [InboxDiscussion] {
        var rows: [InboxDiscussion] = []
        for host in hosts {
            for agent in host.agents where agent.archivedAt == nil && !agent.isSubagent {
                let label = agent.labels[SAInbox.conversationLabel]
                let titled = agent.title?.hasPrefix(SAInbox.discussTitlePrefix) == true
                guard label != nil || titled else { continue }
                rows.append(InboxDiscussion(ref: AgentRef(serverId: host.serverId, agentId: agent.id), title: agent.displayTitle,
                                            conversationId: label.flatMap { $0.isEmpty ? nil : $0 },
                                            running: agent.status == .running, model: agent.model))
            }
        }
        return rows.sorted { ($0.title, $0.id) < ($1.title, $1.id) }
    }

    /// The seat's status from the session the client already has: running is mid-turn, anything else idle.
    static func seatStatus(of conversation: InboxConversation, seats: [InboxSeat], agents: [String: Agent]) -> InboxSeatStatus? {
        let agentId = conversation.seatAgentId ?? seats.first { $0.name == conversation.seat }?.agentId
        guard let agentId, let agent = agents[agentId] else { return nil }
        return agent.status == .running ? .midTurn : .idle
    }
}

/// One row of the Mac's index: a conversation, a session waiting on him, or a discussion.
struct InboxIndexRow: Identifiable, Equatable {
    enum Item: Equatable {
        case conversation(InboxConversation)
        case prompt(InboxPrompt)
        case discussion(InboxDiscussion)
    }

    /// "c:" and the conversation id, "p:" and the session for a prompt, "d:" and the session for a discussion.
    let id: String
    let item: Item
    /// The marks in the row's left column.
    let waitingOnYou: Bool
    let card: Bool

    var conversationId: String? {
        if case .conversation(let c) = item { c.id } else { nil }
    }

    static func conversation(_ c: InboxConversation) -> InboxIndexRow {
        InboxIndexRow(id: "c:" + c.id, item: .conversation(c), waitingOnYou: c.isWaitingOnOwner, card: c.kind == .card)
    }

    static func prompt(_ p: InboxPrompt) -> InboxIndexRow {
        InboxIndexRow(id: "p:" + p.id, item: .prompt(p), waitingOnYou: true, card: false)
    }

    static func discussion(_ d: InboxDiscussion) -> InboxIndexRow {
        InboxIndexRow(id: "d:" + d.id, item: .discussion(d), waitingOnYou: false, card: false)
    }

    /// The text `/` matches against: the seat, subject and snippet, or the session's title and request.
    var searchText: [String] {
        switch item {
        case .conversation(let c): [c.seat, c.subject, c.snippet]
        case .prompt(let p): [p.sessionTitle, p.request, p.hostLabel]
        case .discussion(let d): [d.title]
        }
    }
}

/// The Mac inbox's index in display order, derived when the list, sessions, filter or archive selection changes.
struct InboxIndex: Equatable {
    /// Conversations waiting on him, newest activity first, then sessions waiting on him for a permission or an
    /// answer. With Done shown, the closed conversations, newest first.
    var waiting: [InboxIndexRow] = []
    /// Conversations waiting on a seat, newest activity first, then open discussions. Empty with Done shown.
    var onSeats: [InboxIndexRow] = []
    /// Open conversations addressed only to the co-founder, newest activity first.
    var withCoFounder: [InboxIndexRow] = []

    var isEmpty: Bool { waiting.isEmpty && onSeats.isEmpty && withCoFounder.isEmpty }
    var rows: [InboxIndexRow] { waiting + onSeats + withCoFounder }
    /// Every row's id in the index's order: what j and k walk.
    var ids: [String] { rows.map(\.id) }
    /// The conversation ids in the index's order: what j and k walk in the reader.
    var conversationIds: [String] { rows.compactMap(\.conversationId) }

    static func make(_ groups: InboxGroups, done: Bool, filter: String) -> InboxIndex {
        var index = InboxIndex()
        if done {
            index.waiting = newestFirst(groups.closed).map(InboxIndexRow.conversation)
        } else {
            index.waiting = newestFirst(groups.waitingOnYou).map(InboxIndexRow.conversation) + groups.prompts.map(InboxIndexRow.prompt)
            index.onSeats = newestFirst(groups.waitingOnSeats).map(InboxIndexRow.conversation) + groups.discussions.map(InboxIndexRow.discussion)
            index.withCoFounder = newestFirst(groups.withCoFounder).map(InboxIndexRow.conversation)
        }

        // `/`: rows whose text holds every word typed, in any case.
        let words = filter.split(whereSeparator: \.isWhitespace).map(String.init)
        if !words.isEmpty {
            func matches(_ row: InboxIndexRow) -> Bool {
                let text = row.searchText
                return words.allSatisfy { word in text.contains { $0.localizedCaseInsensitiveContains(word) } }
            }
            index.waiting = index.waiting.filter(matches)
            index.onSeats = index.onSeats.filter(matches)
            index.withCoFounder = index.withCoFounder.filter(matches)
        }
        return index
    }

    /// Newest activity first. The plugin's own order breaks ties and places a conversation without a time.
    static func newestFirst(_ conversations: [InboxConversation]) -> [InboxConversation] {
        conversations.enumerated().sorted { a, b in
            let at = a.element.updatedAt ?? .distantPast, bt = b.element.updatedAt ?? .distantPast
            return at != bt ? at > bt : a.offset < b.offset
        }.map(\.element)
    }

    /// The conversation `n` (+1) or `p` (-1) opens from `current` in `order`; nil at either end. From a conversation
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
    guard let index = conversation.messages.lastIndex(where: { !$0.options.isEmpty }) else { return nil }
    let replied = conversation.messages[(index + 1)...].contains { $0.isFromOwner }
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

/// The model and thinking level a discussion starts with: Fable 5.2 at high, else the provider's default.
struct DiscussChoice: Equatable {
    var provider: String
    var model: String?
    var thinking: String?

    static func defaultChoice(providers: [JSONValue]) -> DiscussChoice {
        let claude = providers.first { $0["provider"]?.stringValue == "claude" }
        let models = claude?["models"]?.arrayValue ?? []
        let fable = models.first { ($0["label"]?.stringValue ?? "").localizedCaseInsensitiveContains("Fable 5.2") }
            ?? models.first { ($0["id"]?.stringValue ?? "").localizedCaseInsensitiveContains("fable-5-2") }
            ?? models.first { ($0["id"]?.stringValue ?? "").localizedCaseInsensitiveContains("fable") }
        let options = fable?["thinkingOptions"]?.arrayValue ?? []
        let high = options.first { $0["id"]?.stringValue == "high" }?["id"]?.stringValue
        return DiscussChoice(provider: "claude", model: fable?["id"]?.stringValue, thinking: high)
    }
}

/// The permission mode a discussion starts in: the standing seats' `bypassPermissions` when the provider offers
/// it, since a discussion agent may dispatch workers; otherwise nil, the provider's default.
func discussionMode(providers: [JSONValue], provider: String) -> String? {
    let entry = providers.first { $0["provider"]?.stringValue == provider }
    let modes = (entry?["modes"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }
    return modes.contains(SAInbox.seatPermissionMode) ? SAInbox.seatPermissionMode : nil
}

/// The running sessions under a discussion, its workers and theirs, on any host, deepest first so each is
/// archived before its parent. A child whose archive is already pending is left out, and so is everything below
/// a session the walk has already seen.
func runningDescendants(of root: AgentRef, in hosts: [SessionChildren.HostSummaries]) -> [AgentRef] {
    var children: [String: [(serverId: String, summary: ChildSessionSummary)]] = [:]
    for host in hosts {
        for child in host.summaries where !host.pendingArchive.contains(child.id) {
            children[(child.parentServerId ?? host.serverId) + "|" + child.parentAgentId, default: []].append((host.serverId, child))
        }
    }
    var visited: Set<String> = [root.serverId + "|" + root.agentId]
    var out: [AgentRef] = []
    func walk(_ key: String) {
        let siblings = (children[key] ?? []).sorted { ($0.serverId, $0.summary.id) < ($1.serverId, $1.summary.id) }
        for c in siblings {
            let childKey = c.serverId + "|" + c.summary.id
            guard visited.insert(childKey).inserted else { continue }
            // A finished worker can still have running workers of its own, so the walk goes through every child.
            walk(childKey)
            if c.summary.status == .running { out.append(AgentRef(serverId: c.serverId, agentId: c.summary.id)) }
        }
    }
    walk(root.serverId + "|" + root.agentId)
    return out
}

/// What a discussion is about, with the text he had typed for it and not sent: the new message form's text, or
/// the open conversation's reply box.
enum DiscussSource: Equatable, Identifiable {
    case conversation(id: String, subject: String, unsentReply: String)
    case subject(String, seat: String?, text: String)

    var id: String {
        switch self {
        case .conversation(let id, _, _): "c:" + id
        case .subject(let s, let seat, _): "s:" + s + "|" + (seat ?? "")
        }
    }

    var subject: String {
        switch self {
        case .conversation(_, let s, _): s
        case .subject(let s, _, _): s
        }
    }

    /// The line the typed text goes under in the opening prompt, and the text exactly as typed; nil when he typed
    /// nothing but blank space.
    var carriedText: (heading: String, text: String)? {
        let (heading, text) = switch self {
        case .conversation(_, _, let reply): ("Ryaan's unsent reply:", reply)
        case .subject(_, _, let text): ("Ryaan's message:", text)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : (heading, text)
    }

    /// The session's first message: the plugin's opening, then a blank line, the heading and the text he typed.
    /// The plugin's `discuss_prompt` takes no text, so the client adds it.
    func prompt(opening: String) -> String {
        guard let carried = carriedText else { return opening }
        return opening + "\n\n" + carried.heading + "\n" + carried.text
    }
}

/// A control in the inbox's detail pane that the keyboard can reach.
enum InboxFocus: Hashable {
    case to, subject, text, send, delivery, closeAfterSending, discuss, done
    case option(Int)
}

/// The order Tab walks the detail pane's controls in: visual order, left to right and top to bottom, skipping
/// controls that are disabled or absent, as AppKit's own Tab order skips them.
enum InboxTabOrder {
    /// The new message form: To, subject, text, then the Send button, its delivery menu, "Close after sending"
    /// and Discuss.
    static func write(canSend: Bool, canDiscuss: Bool) -> [InboxFocus] {
        var order: [InboxFocus] = [.to, .subject, .text]
        if canSend { order.append(.send) }
        order.append(contentsOf: [.delivery, .closeAfterSending])
        if canDiscuss { order.append(.discuss) }
        return order
    }

    /// A conversation: a card's answer buttons above the reply box, then Send, its delivery menu, "Close after
    /// sending", Discuss and Done.
    static func conversation(options: [Int], canAnswer: Bool, canSend: Bool, canClose: Bool) -> [InboxFocus] {
        var order: [InboxFocus] = canAnswer ? options.map { .option($0) } : []
        order.append(.text)
        if canSend { order.append(.send) }
        order.append(contentsOf: [.delivery, .closeAfterSending, .discuss])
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

@MainActor @Observable
final class InboxModel {
    /// The host whose `list` call has succeeded and still lists the plugin; nil hides the inbox.
    private(set) var hostId: String?
    private(set) var list = InboxList()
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
    /// The delivery for the next send. Every successful send puts it back to the default.
    var delivery: InboxDelivery = InboxModel.defaultDelivery
    /// "Close after sending": the next send also closes its conversation. Every successful send turns it off.
    var closeAfterSending = false
    /// Unsent text, kept across switching, leaving the inbox and relaunching.
    let drafts: InboxDrafts
    /// The Mac's index lists the closed conversations, under Done, instead of the open ones.
    var showDone = false
    /// The text `/` filters the Mac's index by; empty lists every row.
    var filter = ""
    /// The discussion sheet's subject while it is open.
    var discussing: DiscussSource?
    private(set) var busy = false
    /// Counts the sends the plugin took (replies, answers, new messages), so the open conversation scrolls to his
    /// message and returns the keyboard to nav mode once per send, whichever key or button sent it.
    private(set) var sends = 0
    /// Counts ⌘N presses, so the new message form takes the keyboard even when it is already shown.
    private(set) var newMessageRequests = 0

    @ObservationIgnored private var lastPoll: Date?
    /// Wakes the poll loop before its due time: the inbox came to the front or left it, or a host began to list
    /// the plugin.
    @ObservationIgnored let wake = LoopWake()

    init(drafts: InboxDrafts = InboxDrafts()) {
        self.drafts = drafts
    }

    /// Send joins the seat's running turn: it sees the message within seconds and keeps working.
    static let defaultDelivery: InboxDelivery = .steer

    /// The last line of a message sent with "Close after sending", so the seat knows not to answer it.
    static let closingLine = "Ryaan has closed this conversation with this message. Reply only if it is not finished or you need a follow-up."

    /// The text the plugin receives: his text, and the closing line after it when the send closes the conversation.
    static func outgoingText(_ text: String, closing: Bool) -> String {
        guard closing else { return text }
        var body = text
        while let last = body.last, last.isWhitespace { body.removeLast() }
        return body.isEmpty ? closingLine : body + "\n\n" + closingLine
    }

    var isShown: Bool { hostId != nil }

    /// Conversations waiting on him, for the sidebar row; the same rule as `InboxGroups.waitingCount`.
    var waitingCount: Int { list.conversations.count(where: \.isWaitingOnOwner) }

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
        guard let target, let client else {
            // No call is made, so the first host to list the plugin is read at once.
            clear()
            lastPoll = nil
            return
        }
        lastPoll = now
        do {
            let fresh = try await client.list()
            // Each value is Equatable, so assigning an equal one notifies no view: a quiet poll redraws nothing.
            if hostId != target { hide() }
            hostId = target
            list = fresh
            lastError = nil
            await reloadOpenIfChanged(client: client)
        } catch {
            if hostId != target { clear() }
            lastError = "\(error)"
        }
    }

    private func clear() {
        hostId = nil
        list = InboxList()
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
        hide()
    }

    /// ⌘N in the inbox: shows the new message form with the keyboard in its first field.
    func newMessage() {
        selection = .write
        newMessageRequests += 1
    }

    /// The agent ids of the seats `list` names, on the inbox's host.
    var seatAgentIds: Set<String> { Set(list.seats.compactMap(\.agentId)) }

    /// Loads a conversation's messages and shows it.
    func select(_ id: String, client: InboxClient?) async {
        selection = .conversation(id)
        guard let client else { return }
        do {
            let conversation = try await client.get(id)
            await show(conversation)
            lastError = nil
        } catch {
            lastError = "\(error)"
        }
    }

    /// Re-reads the open conversation when the list shows it changed.
    private func reloadOpenIfChanged(client: InboxClient) async {
        guard case .conversation(let id) = selection else { return }
        let listed = list.conversations.first { $0.id == id }
        guard open?.id != id || listed?.updatedAt != open?.updatedAt || listed?.state != open?.state
                || listed?.to != open?.to else { return }
        if let conversation = try? await client.get(id) { await show(conversation) }
    }

    /// Sends the open conversation's reply box with the picked delivery, then closes the conversation when "Close
    /// after sending" is on. Returns true when the plugin took the message, even if the close then failed: the
    /// conversation stays open with the error shown, and the message is not sent again.
    func reply(client: InboxClient) async -> Bool {
        guard let id = open?.id else { return false }
        let closing = closeAfterSending
        let text = Self.outgoingText(drafts.reply(id), closing: closing)
        guard await perform({ try await client.send(id, text: text, delivery: self.delivery) }) else { return false }
        drafts.setReply("", for: id)
        if closing { _ = await perform(resetsChoices: false) { try await client.close(id) } }
        return true
    }

    /// Asks the plugin for the discussion's opening, has `create` start the session with it and the text he typed,
    /// and returns the session's id. Once the session exists, the draft that went with it is cleared: the new
    /// message form, or the conversation's reply box. A failure anywhere keeps the draft.
    func startDiscussion(_ source: DiscussSource, client: InboxClient,
                         create: (InboxDiscussPrompt, String) async throws -> String) async throws -> String {
        let opening = switch source {
        case .conversation(let id, _, _): try await client.discussPrompt(conversation: id)
        case .subject(let subject, let seat, _): try await client.discussPrompt(subject: subject, seat: seat)
        }
        let id = try await create(opening, source.prompt(opening: opening.prompt))
        if source.carriedText != nil {
            switch source {
            case .conversation(let conversation, _, _): drafts.setReply("", for: conversation)
            case .subject: drafts.setNewMessage(InboxNewMessageDraft())
            }
        }
        return id
    }

    /// Starts a conversation from the new message form, closing it at once when "Close after sending" is on.
    /// Returns true when the plugin took the message.
    func write(client: InboxClient) async -> Bool {
        let draft = drafts.newMessage
        let closing = closeAfterSending
        let subject = draft.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = Self.outgoingText(draft.text, closing: closing)
        guard await perform({ try await client.write(seat: draft.seat, subject: subject, text: text, delivery: self.delivery) })
        else { return false }
        drafts.setNewMessage(InboxNewMessageDraft())
        // The send opened the new conversation.
        if closing, let started = open?.id { _ = await perform(resetsChoices: false) { try await client.close(started) } }
        return true
    }

    /// Answers the open card with an option, and the reply box as an optional note.
    func answer(_ option: Int, client: InboxClient) async -> Bool {
        guard let open, cardOption(option, in: open) != nil else { return false }
        let note = drafts.reply(open.id).trimmingCharacters(in: .whitespacesAndNewlines)
        guard await perform({ try await client.answer(open.id, option: option, note: note.isEmpty ? nil : note, delivery: self.delivery) })
        else { return false }
        drafts.setReply("", for: open.id)
        return true
    }

    /// Done: closes the open conversation.
    func close(client: InboxClient) async -> Bool {
        guard let id = open?.id else { return false }
        return await perform(resetsChoices: false) { try await client.close(id) }
    }

    /// Runs one call that returns the changed conversation, shows it and puts it at the top of the list. A send
    /// puts the delivery and "Close after sending" back to their defaults; a failed call keeps them for the retry.
    private func perform(resetsChoices: Bool = true, _ call: () async throws -> InboxConversation) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            let conversation = try await call()
            selection = .conversation(conversation.id)
            await show(conversation)
            upsert(conversation)
            if resetsChoices {
                delivery = Self.defaultDelivery
                closeAfterSending = false
                sends += 1
            }
            lastError = nil
            return true
        } catch {
            lastError = "\(error)"
            return false
        }
    }

    private func upsert(_ conversation: InboxConversation) {
        var rows = list.conversations.filter { $0.id != conversation.id }
        rows.insert(conversation, at: 0)
        list = InboxList(conversations: rows, seats: list.seats)
    }
}
