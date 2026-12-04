import Foundation
import Observation
import PaseoKit

// The inbox's state: which host carries the `sa-inbox` plugin, the conversations it lists, the one open, and
// the delivery he picked for the next send. The grouping and the card rules are plain functions so they are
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
    var closed: [InboxConversation] = []

    /// The conversations waiting on him: the sidebar row's count.
    var waitingCount: Int { waitingOnYou.count }

    /// Conversations sort by the plugin's order (newest first); prompts and discussions by session title.
    static func make(conversations: [InboxConversation], prompts: [InboxPrompt], discussions: [InboxDiscussion]) -> InboxGroups {
        var groups = InboxGroups()
        for c in conversations {
            switch c.state {
            case .waitingOnYou: groups.waitingOnYou.append(c)
            case .waitingOnSeat: groups.waitingOnSeats.append(c)
            case .closed: groups.closed.append(c)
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

/// The card question he can still answer: the latest message with options that no later answer of his follows.
func openCardQuestion(_ conversation: InboxConversation) -> InboxMessage? {
    guard let index = conversation.messages.lastIndex(where: { !$0.options.isEmpty }) else { return nil }
    let answered = conversation.messages[(index + 1)...].contains { $0.isFromOwner && $0.answer != nil }
    return answered ? nil : conversation.messages[index]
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

/// What a discussion is about.
enum DiscussSource: Equatable, Identifiable {
    case conversation(id: String, subject: String)
    case subject(String, seat: String?)

    var id: String {
        switch self {
        case .conversation(let id, _): "c:" + id
        case .subject(let s, let seat): "s:" + s + "|" + (seat ?? "")
        }
    }

    var subject: String {
        switch self {
        case .conversation(_, let s): s
        case .subject(let s, _): s
        }
    }
}

/// A control in the inbox's detail pane that the keyboard can reach.
enum InboxFocus: Hashable {
    case to, subject, text, send, delivery, discuss, done
    case option(Int)
    /// The conversation's message pane, where number keys answer an open card. It is not in the Tab order.
    case messages
}

/// The order Tab walks the detail pane's controls in: visual order, left to right and top to bottom, skipping
/// controls that are disabled or absent, as AppKit's own Tab order skips them.
enum InboxTabOrder {
    /// The new message form: To, subject, text, then the Send button, its delivery menu and Discuss.
    static func write(canSend: Bool, canDiscuss: Bool) -> [InboxFocus] {
        var order: [InboxFocus] = [.to, .subject, .text]
        if canSend { order.append(.send) }
        order.append(.delivery)
        if canDiscuss { order.append(.discuss) }
        return order
    }

    /// A conversation: a card's answer buttons above the reply box, then Send, its delivery menu, Discuss and Done.
    static func conversation(options: [Int], canAnswer: Bool, canSend: Bool, canClose: Bool) -> [InboxFocus] {
        var order: [InboxFocus] = canAnswer ? options.map { .option($0) } : []
        order.append(.text)
        if canSend { order.append(.send) }
        order.append(contentsOf: [.delivery, .discuss])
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
    /// The delivery for the next send. Every successful send puts it back to `.queue`.
    var delivery: InboxDelivery = .queue
    var showClosed = false
    private(set) var busy = false
    /// Counts ⌘N presses, so the new message form takes the keyboard even when it is already shown.
    private(set) var newMessageRequests = 0

    @ObservationIgnored private var lastPoll: Date?

    var isShown: Bool { hostId != nil }

    /// Conversations waiting on him, for the sidebar row; the same rule as `InboxGroups.waitingCount`.
    var waitingCount: Int { list.conversations.filter { $0.state == .waitingOnYou }.count }

    /// The seconds between `list` calls: a quick beat while the inbox is in front, a slow one for the sidebar count.
    static func pollInterval(frontmost: Bool) -> TimeInterval { frontmost ? 4 : 30 }

    /// The host to poll: the current one while it still lists the plugin, else the first that does. Hosts
    /// without the plugin are never called.
    static func pollTarget(_ hosts: [(id: String, listsPlugin: Bool)], current: String?) -> String? {
        if let current, hosts.contains(where: { $0.id == current && $0.listsPlugin }) { return current }
        return hosts.first { $0.listsPlugin }?.id
    }

    /// Whether a poll is due now.
    func isDue(now: Date, frontmost: Bool) -> Bool {
        guard let lastPoll else { return true }
        return now.timeIntervalSince(lastPoll) >= Self.pollInterval(frontmost: frontmost)
    }

    /// Reads the list from `target` with `client`. No target clears the inbox and makes no call. A failure keeps
    /// what was shown; a host whose first call fails stays hidden.
    func refresh(target: String?, client: InboxClient?, now: Date = Date()) async {
        guard let target, let client else {
            // No call is made, so the first host to list the plugin is read at once.
            hostId = nil
            list = InboxList()
            open = nil
            return
        }
        lastPoll = now
        do {
            let fresh = try await client.list()
            if hostId != target { open = nil }
            hostId = target
            list = fresh
            lastError = nil
            await reloadOpenIfChanged(client: client)
        } catch {
            if hostId != target {
                hostId = nil
                list = InboxList()
            }
            lastError = "\(error)"
        }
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
            if selection == .conversation(id) { open = conversation }
            lastError = nil
        } catch {
            lastError = "\(error)"
        }
    }

    /// Re-reads the open conversation when the list shows it changed.
    private func reloadOpenIfChanged(client: InboxClient) async {
        guard case .conversation(let id) = selection else { return }
        let listed = list.conversations.first { $0.id == id }
        guard open?.id != id || listed?.updatedAt != open?.updatedAt || listed?.state != open?.state else { return }
        if let conversation = try? await client.get(id), selection == .conversation(id) { open = conversation }
    }

    /// Replies in the open conversation with the picked delivery. Returns true when the plugin took it.
    func reply(_ text: String, client: InboxClient) async -> Bool {
        guard let id = open?.id else { return false }
        return await perform { try await client.send(id, text: text, delivery: self.delivery) }
    }

    /// Starts a conversation with a seat. Returns true when the plugin took it.
    func write(seat: String, subject: String, text: String, client: InboxClient) async -> Bool {
        await perform { try await client.write(seat: seat, subject: subject, text: text, delivery: self.delivery) }
    }

    /// Answers the open card with an option and an optional note.
    func answer(_ option: Int, note: String, client: InboxClient) async -> Bool {
        guard let open, cardOption(option, in: open) != nil else { return false }
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return await perform { try await client.answer(open.id, option: option, note: note.isEmpty ? nil : note, delivery: self.delivery) }
    }

    /// Done: closes the open conversation.
    func close(client: InboxClient) async -> Bool {
        guard let id = open?.id else { return false }
        return await perform(resetsDelivery: false) { try await client.close(id) }
    }

    /// Runs one call that returns the changed conversation, shows it and puts it at the top of the list.
    private func perform(resetsDelivery: Bool = true, _ call: () async throws -> InboxConversation) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            let conversation = try await call()
            open = conversation
            selection = .conversation(conversation.id)
            upsert(conversation)
            if resetsDelivery { delivery = .queue }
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
