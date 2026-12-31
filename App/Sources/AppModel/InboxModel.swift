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

    /// The conversation's last activity; a prompt has none.
    var updatedAt: Date? {
        if case .conversation(let c) = item { c.updatedAt } else { nil }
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

/// The order the index lists its rows in. Chosen on each device and kept there between launches; the plugin never
/// sees it.
enum InboxSort: String, CaseIterable, Sendable {
    /// Newest activity first: the order the index always had.
    case newest
    /// Oldest activity first.
    case oldest
    /// Under each project's title, titles in reading order and "Other" last, newest activity first inside each.
    case project
}

/// What Project sort needs to put a row under its project's title: each known project's name, and the project each
/// waiting session goes with when the app can tell. Made in the derivation from the store's projects.
struct InboxProjectTitles: Sendable {
    var names: [InboxProject: String] = [:]
    /// A waiting session's project title, by prompt id.
    var prompts: [String: String] = [:]

    /// The title a row goes under; nil puts it under "Other".
    func title(_ row: InboxIndexRow) -> String? {
        switch row.item {
        case .conversation(let c): names[InboxProject(c)]
        case .prompt(let p): prompts[p.id]
        }
    }

    /// Every project the store knows, by name. A waiting session goes with the project whose seat it is or whose
    /// seat started it, by the same rule as the project filter (`inboxPromptSeats`).
    static func make(_ projects: InboxProjects, prompts: [InboxPrompt], server: String?,
                     hosts: [(id: String, label: String, agents: [String: Agent])]) -> InboxProjectTitles {
        var titles = InboxProjectTitles()
        var seats: [String: String] = [:]
        for entry in projects.active + projects.paused + projects.finished {
            // Mail from a seat with no name makes an entry named "": its rows go under "Other", never a blank heading.
            guard !entry.name.allSatisfy(\.isWhitespace) else { continue }
            titles.names[entry.id] = entry.name
            if let agentId = entry.agentId, seats[agentId] == nil { seats[agentId] = entry.name }
        }
        for prompt in prompts {
            let candidates = inboxPromptSeats(prompt.ref, server: server, hosts: hosts)
            if let name = candidates.lazy.compactMap({ seats[$0] }).first { titles.prompts[prompt.id] = name }
        }
        return titles
    }
}

/// The sessions on the inbox's host whose project a waiting session goes with: the session itself when it is on that
/// host, then the session that started it when that one is on that host. Empty without an inbox host.
func inboxPromptSeats(_ ref: AgentRef, server: String?,
                      hosts: [(id: String, label: String, agents: [String: Agent])]) -> [String] {
    guard let server else { return [] }
    var seats: [String] = []
    if ref.serverId == server { seats.append(ref.agentId) }
    if let agent = hosts.first(where: { $0.id == ref.serverId })?.agents[ref.agentId], let parent = agent.parentAgentId,
       (agent.parentServerId ?? ref.serverId) == server {
        seats.append(parent)
    }
    return seats
}

/// A run of one section's rows under one heading, by position in that section.
struct InboxIndexGroup: Identifiable, Equatable, Sendable {
    enum Heading: Hashable, Sendable {
        /// The index is not grouped: the run is the whole section and has no heading.
        case untitled
        case project(String)
        /// The rows whose project the app cannot tell, last.
        case other
    }

    let heading: Heading
    let rows: Range<Int>

    var id: Heading { heading }
}

/// The index in display order, derived when the list, sessions, filter, archive selection or sort changes.
struct InboxIndex: Equatable, Sendable {
    /// Conversations waiting on him, then sessions waiting on him for a permission or an answer. With Archive shown,
    /// Archive's conversations that its filter keeps. Search puts every match here. In `sort`'s order.
    var waiting: [InboxIndexRow] = []
    /// Open conversations addressed only to the co-founder, in `sort`'s order. Empty with Archive shown.
    var withCoFounder: [InboxIndexRow] = []
    /// The order the rows were put in.
    var sort: InboxSort = .newest
    /// The runs of `waiting` under each heading: one run without a heading unless `sort` is Project.
    var waitingGroups: [InboxIndexGroup] = []
    /// The runs of `withCoFounder`, the same way.
    var withCoFounderGroups: [InboxIndexGroup] = []

    var isEmpty: Bool { waiting.isEmpty && withCoFounder.isEmpty }
    var rows: [InboxIndexRow] { waiting + withCoFounder }
    /// Every row's id in the index's order: what j and k walk.
    var ids: [String] { rows.map(\.id) }
    /// The conversation ids in the index's order: what j and k walk in the reader.
    var conversationIds: [String] { rows.compactMap(\.conversationId) }

    /// Runs off the main actor in the inbox's derivation. Sorting is O(n log n) in the section's conversations and
    /// grouping one pass over its rows, made once per change of the list, filter or sort, never per frame.
    static func make(_ groups: InboxGroups, done: Bool, archiveFilter: InboxArchiveFilter = .all, filter: String,
                     sort: InboxSort = .newest, titles: InboxProjectTitles = InboxProjectTitles()) -> InboxIndex {
        // Search covers both lists, including Archive mail hidden by No response.
        let words = filter.split(whereSeparator: \.isWhitespace).map(String.init)
        var index: InboxIndex
        if !words.isEmpty {
            index = search(groups, words: words, sort: sort)
        } else {
            index = InboxIndex()
            if done {
                let shown = archiveFilter == .noResponse ? groups.archive.filter(hasNoResponse) : groups.archive
                index.waiting = ordered(shown, sort).map { .conversation($0) }
            } else {
                index.waiting = ordered(groups.waitingOnYou, sort).map { .conversation($0) } + groups.prompts.map(InboxIndexRow.prompt)
                index.withCoFounder = ordered(groups.withCoFounder, sort).map { .conversation($0) }
            }
        }
        index.sort = sort
        if sort == .project {
            (index.waiting, index.waitingGroups) = grouped(index.waiting, titles: titles)
            (index.withCoFounder, index.withCoFounderGroups) = grouped(index.withCoFounder, titles: titles)
        } else {
            index.waitingGroups = ungrouped(index.waiting)
            index.withCoFounderGroups = ungrouped(index.withCoFounder)
        }
        return index
    }

    /// Newest first and oldest first keep the lists' order: the inbox's matches, the sessions, John's, then Archive's,
    /// each list in the sort's order of time. Project sort puts every match under its project, and each project's
    /// conversations run newest first whichever list holds them, the lists' order breaking ties; the sessions follow.
    private static func search(_ groups: InboxGroups, words: [String], sort: InboxSort) -> InboxIndex {
        func matches(_ row: InboxIndexRow) -> Bool {
            if Task.isCancelled { return false }
            let text = row.searchText
            return words.allSatisfy { word in text.contains { $0.localizedCaseInsensitiveContains(word) } }
        }

        func matching(_ list: [InboxConversation], in location: InboxIndexRow.SearchLocation) -> [InboxIndexRow] {
            list.filter { matches(.conversation($0)) }.map { .conversation($0, searchLocation: location) }
        }

        let waiting = matching(groups.waitingOnYou, in: .inbox)
        let prompts = groups.prompts.map(InboxIndexRow.prompt).filter(matches)
        let withCoFounder = matching(groups.withCoFounder, in: .inbox)
        let archive = matching(groups.archive, in: .archive)

        // Grouping keeps the order it is given, so one newest-first pass over every list orders each project.
        if sort == .project {
            return InboxIndex(waiting: newestFirst(waiting + withCoFounder + archive, by: \.updatedAt) + prompts)
        }
        func inTimeOrder(_ rows: [InboxIndexRow]) -> [InboxIndexRow] {
            sort == .oldest ? oldestFirst(rows, by: \.updatedAt) : newestFirst(rows, by: \.updatedAt)
        }
        return InboxIndex(waiting: inTimeOrder(waiting) + prompts + inTimeOrder(withCoFounder) + inTimeOrder(archive))
    }

    /// Conversations in the sort's order of time: Project sort orders each project newest first.
    static func ordered(_ conversations: [InboxConversation], _ sort: InboxSort) -> [InboxConversation] {
        sort == .oldest ? oldestFirst(conversations) : newestFirst(conversations)
    }

    /// One run without a heading over the whole section, or none for an empty section.
    private static func ungrouped(_ rows: [InboxIndexRow]) -> [InboxIndexGroup] {
        rows.isEmpty ? [] : [InboxIndexGroup(heading: .untitled, rows: 0..<rows.count)]
    }

    /// Project sort: the rows under their projects' titles, titles in the order a person reads them (case and
    /// numbers as Finder sorts names), then the rows of no known project under "Other". Inside each title the rows
    /// keep the order they came in. Two projects of the same name share one heading.
    static func grouped(_ rows: [InboxIndexRow], titles: InboxProjectTitles) -> (rows: [InboxIndexRow], groups: [InboxIndexGroup]) {
        var byTitle: [String: [InboxIndexRow]] = [:]
        var other: [InboxIndexRow] = []
        for row in rows {
            if let title = titles.title(row) { byTitle[title, default: []].append(row) } else { other.append(row) }
        }
        let names = byTitle.keys.sorted { a, b in
            let order = a.localizedStandardCompare(b)
            return order == .orderedSame ? a < b : order == .orderedAscending
        }

        var result: [InboxIndexRow] = []
        result.reserveCapacity(rows.count)
        var groups: [InboxIndexGroup] = []
        for name in names {
            let start = result.count
            result += byTitle[name] ?? []
            groups.append(InboxIndexGroup(heading: .project(name), rows: start..<result.count))
        }
        if !other.isEmpty {
            let start = result.count
            result += other
            groups.append(InboxIndexGroup(heading: .other, rows: start..<result.count))
        }
        return (result, groups)
    }

    /// The parts of `groups` inside `page`, a range of the same section: what one bounded page of the list draws.
    /// A run that began on an earlier page keeps its heading at the top of this one.
    static func groups(_ groups: [InboxIndexGroup], within page: Range<Int>) -> [InboxIndexGroup] {
        groups.compactMap { group in
            let rows = group.rows.clamped(to: page)
            return rows.isEmpty ? nil : InboxIndexGroup(heading: group.heading, rows: rows)
        }
    }

    /// Mail he sent that no seat has answered: the plugin's state rule makes mail with his message last wait on its
    /// seat. Archiving it closes it, which takes it off this list. A card is never one: his answer closes it.
    static func hasNoResponse(_ c: InboxConversation) -> Bool {
        c.kind == .mail && c.state == .waitingOnSeat
    }

    /// Newest activity first. The plugin's own order breaks ties and places a conversation without a time.
    static func newestFirst(_ conversations: [InboxConversation]) -> [InboxConversation] {
        newestFirst(conversations, by: \.updatedAt)
    }

    /// Oldest activity first. The plugin's own order breaks ties; a conversation without a time stays last, as it is
    /// in newest first.
    static func oldestFirst(_ conversations: [InboxConversation]) -> [InboxConversation] {
        oldestFirst(conversations, by: \.updatedAt)
    }

    /// Newest first by `time`, for conversations and for rows; the given order breaks ties.
    static func newestFirst<Item>(_ items: [Item], by time: KeyPath<Item, Date?>) -> [Item] {
        items.enumerated().sorted { a, b in
            let at = a.element[keyPath: time] ?? .distantPast, bt = b.element[keyPath: time] ?? .distantPast
            return at != bt ? at > bt : a.offset < b.offset
        }.map(\.element)
    }

    /// Oldest first by `time`, items without a time last; the given order breaks ties.
    static func oldestFirst<Item>(_ items: [Item], by time: KeyPath<Item, Date?>) -> [Item] {
        items.enumerated().sorted { a, b in
            switch (a.element[keyPath: time], b.element[keyPath: time]) {
            case let (at?, bt?): at != bt ? at < bt : a.offset < b.offset
            case (.some, nil): true
            case (nil, .some): false
            case (nil, nil): a.offset < b.offset
            }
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

/// History supplies only the closed, read conversations outside the recent set.
/// Raw IDs reserve their positions even when the client cannot decode a summary.
private struct InboxArchive: Sendable {
    let list: InboxList
    let byID: [String: InboxConversation]
    let projects: InboxProjects

    init(recent: InboxList, ids: Set<String>, history: InboxServed?, kept: Set<String>) {
        let current = Dictionary(uniqueKeysWithValues: recent.conversations.map { ($0.id, $0) })
        var rows = recent.conversations
        if let history {
            rows = rows.filter { !history.ids.contains($0.id) }
            let older = Dictionary(uniqueKeysWithValues: history.list.conversations.map { ($0.id, $0) })
            for raw in history.rows {
                guard let id = raw["id"]?.stringValue else { continue }
                if let row = current[id] {
                    rows.append(row)
                } else if !ids.contains(id), let row = older[id], row.state == .closed, row.unreadMessageId == nil {
                    rows.append(row)
                }
            }
        }
        list = InboxList(conversations: rows, seats: recent.seats)
        byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        projects = InboxProjects.make(list, kept: kept)
    }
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
            var previousIds = Set<String>()
            for seat in list.seats {
                if let id = seat.agentId { ids.insert(id) }
                if let id = seat.coordinatorAgentId { ids.insert(id) }
                if let previous = seat.previousAgentIds { previousIds.formUnion(previous) }
            }
            seatAgentIds = ids
            previousSeatAgentIds = previousIds
        }
    }
    /// The inbox host's seats and their coordinators share the same sidebar rule.
    private(set) var seatAgentIds: Set<String> = []
    private(set) var previousSeatAgentIds: Set<String> = []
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
    var selection: InboxSelection? {
        didSet {
            if oldValue != selection {
                selectionGeneration += 1
                detailGeneration += 1
                compared = nil
                needsDetail = false
                detailFailure = nil
                loadingDetail = false
            }
        }
    }
    // The local reader stays mounted while this selection waits for a usable detail reply.
    private(set) var needsDetail = false
    private(set) var detailFailure: String?
    var canActOnConversation: Bool {
        guard !needsDetail, !busy, let open else { return false }
        return selection == .conversation(open.id)
    }

    // Keep the messages intact when the list already knows the question has closed.
    private var listedClosed = false
    private var hasClosedSummary: Bool { listedClosed && needsDetail }
    var openIsClosed: Bool { hasClosedSummary || open?.state == .closed }
    var openProgress: String? { hasClosedSummary ? nil : open?.progressLabel }

    /// The open conversation with its messages.
    private(set) var open: InboxConversation?
    /// The open conversation's message text with its inline Markdown parsed, by message id. Set with `open`.
    private(set) var openText: [String: AttributedString] = [:]
    /// The open conversation's card question still waiting for his answer. Set with `open`.
    private var readerQuestion: InboxMessage?
    var openQuestion: InboxMessage? { hasClosedSummary ? nil : readerQuestion }
    /// The option each of his answers in the open conversation chose, by message id. Set with `open`.
    private(set) var openAnswers: [String: InboxOption] = [:]
    /// Unsent text, kept across switching, leaving the inbox and relaunching.
    let drafts: InboxDrafts
    /// The files opened from messages, in the panel beside the inbox on the Mac.
    let files = InboxFiles()
    var project: InboxProject?
    private(set) var projects = InboxProjects()

    private(set) var archive = InboxList()
    @ObservationIgnored private var byID: [String: InboxConversation] = [:]

    // The plugin normally lists summaries. Retain the last eight readers on this host, newest last.
    private struct Reader {
        var conversation: InboxConversation
        let text: [String: AttributedString]
        let question: InboxMessage?
        let answers: [String: InboxOption]

        init(_ conversation: InboxConversation, text: [String: AttributedString] = [:]) {
            self.conversation = conversation
            self.text = text
            question = openCardQuestion(conversation)
            answers = answeredOptions(conversation)
        }
    }

    @ObservationIgnored private var readers: [Reader] = []

    private func rememberReader(_ reader: Reader) {
        readers.removeAll { $0.conversation.id == reader.conversation.id }
        readers.append(reader)
        if readers.count > 8 { readers.removeFirst() }
    }

    // An archiving send leaves before the result is drawn. Keep its messages even after
    // a poll replaces the full row with a summary, unless a later reply is already here.
    private func rememberWrite(_ response: InboxConversation) {
        if let cached = readers.first(where: { $0.conversation.id == response.id }),
           Self.isLater(cached.conversation, than: response) { return }
        if response.messages.isEmpty {
            readers.removeAll { $0.conversation.id == response.id }
        } else {
            rememberReader(Reader(response))
        }
    }

    private func publish(_ result: InboxArchive) {
        archive = result.list
        byID = result.byID
        if let open { listedClosed = byID[open.id]?.state == .closed }
        projects = result.projects
        if projects.entry(project) == nil { project = nil }
    }

    private func updateProjects() async {
        let generation = displayGeneration
        let snapshot = list
        let ids = recent?.ids ?? []
        let older = history
        let keys = Set(kept.keys)
        let result = await Task.detached {
            InboxArchive(recent: snapshot, ids: ids, history: older, kept: keys)
        }.value
        guard generation == displayGeneration else { return }
        publish(result)
    }

    #if os(macOS)
    /// Search and Archive put all matches in waiting. Keep the complete order for navigation.
    private static let pageSize = 240
    private(set) var pageStart = 0
    private var windowed = false

    func presentIndex(_ index: InboxIndex, highlighted: String?) {
        windowed = wantsHistory
        revealRow(highlighted, in: index)
    }

    func visibleRows(_ index: InboxIndex) -> ArraySlice<InboxIndexRow> {
        let rows = index.waiting
        guard windowed else { return rows[...] }
        return rows.dropFirst(pageStart).prefix(Self.pageSize)
    }

    /// The headings and runs of rows the current page draws, in order.
    func visibleGroups(_ index: InboxIndex) -> [InboxIndexGroup] {
        let count = index.waiting.count
        guard windowed else { return index.waitingGroups }
        let start = min(pageStart, count)
        return InboxIndex.groups(index.waitingGroups, within: start..<min(start + Self.pageSize, count))
    }

    func pageTarget(_ index: InboxIndex, older: Bool) -> String? {
        let offset = pageStart + (older ? Self.pageSize : -Self.pageSize)
        guard windowed, index.waiting.indices.contains(offset) else { return nil }
        return index.waiting[offset].id
    }

    @discardableResult func revealRow(_ id: String?, in index: InboxIndex) -> Bool {
        let offset = windowed ? (index.waiting.firstIndex { $0.id == id } ?? 0) : 0
        let start = offset / Self.pageSize * Self.pageSize
        guard start != pageStart else { return false }
        pageStart = start
        return true
    }
    #endif

    var showDone = false {
        didSet { if showDone != oldValue { renewHistory() } }
    }
    /// The index's order, kept in this device's defaults. `AppModel` reads it back at launch.
    var sort: InboxSort = .newest {
        didSet { if sort != oldValue { AppDefaults.store.set(sort.rawValue, forKey: Self.sortKey) } }
    }
    static let sortKey = "inboxSort"
    var archiveFilter: InboxArchiveFilter = .all
    var filter = "" {
        didSet { if filter != oldValue { renewHistory() } }
    }
    var wantsHistory: Bool { showDone || !filter.isEmpty }
    private(set) var historyNote: String?

    // A new demand allows another attempt even after a failure or a legacy reply.
    func renewHistory() {
        guard wantsHistory else { return }
        if !renewed || historyNote == nil { dateHistory(updating: !showingSavedList) }
        renewed = true
        // Fold edits into an outstanding history request or the next scheduled mail read.
        guard historyTask == nil, staged == nil else { return }
        lastPoll = nil
        wake.wake()
    }

    private func dateHistory(updating: Bool) {
        guard let readAt else {
            historyNote = String(localized: "Older threads load when connected.", bundle: AppBuild.resources)
            return
        }
        let time = readAt.formatted(date: .omitted, time: .shortened)
        historyNote = updating
            ? String(localized: "Older threads as of \(time) · Updating…", bundle: AppBuild.resources)
            : String(localized: "Older threads as of \(time)", bundle: AppBuild.resources)
    }

    // A successful background poll must not hide an unsent reply.
    private(set) var replyFailure: String?
    private(set) var busy = false
    /// Only a send completed in its original reader or form asks for scrolling and keyboard focus.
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
    @ObservationIgnored private(set) var hostGeneration = 0
    @ObservationIgnored private var displayGeneration = 0
    @ObservationIgnored private var edited = false
    @ObservationIgnored private(set) var selectionGeneration = 0
    @ObservationIgnored private var detailGeneration = 0
    @ObservationIgnored private var loadingDetail = false
    @ObservationIgnored private var compared: InboxConversation?
    @ObservationIgnored private var history: InboxServed?
    @ObservationIgnored private var readAt: Date?
    @ObservationIgnored private var staged: (served: InboxServed, date: Date)?
    @ObservationIgnored private var historyGeneration = 0
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var historyFailed = false
    @ObservationIgnored private var renewed = true
    @ObservationIgnored private var confirmed = false
    @ObservationIgnored private var recent: InboxServed?
    @ObservationIgnored private var readGeneration = 0
    @ObservationIgnored private let parse: @Sendable ([InboxMessage]) async -> [String: AttributedString]
    @ObservationIgnored private let cache: InboxListCache
    @ObservationIgnored private var cacheWork: Task<Void, Never>?

    init(drafts: InboxDrafts = InboxDrafts(), cache: InboxListCache = InboxListCache(
        directory: URL.applicationSupportDirectory.appendingPathComponent("Paseo/Inbox/" + AppModel.hostsKey)),
         parse: @escaping @Sendable ([InboxMessage]) async -> [String: AttributedString] = { messages in
             await Task.detached(priority: .userInitiated) { inboxMessageText(messages) }.value
         }) {
        self.parse = parse
        self.drafts = drafts
        self.cache = cache
    }

    deinit {
        cacheWork?.cancel()
        historyTask?.cancel()
    }

    /// Either file can survive a failed write of the other. Neither establishes a live baseline.
    func restoreSavedList() async {
        guard let id = rememberedHostId, hostId == nil else { return }
        let generation = readGeneration
        let saved = await cache.read(id)
        guard generation == readGeneration, rememberedHostId == id, hostId == nil else { return }
        let older = await cache.read(id, history: true)
        guard generation == readGeneration, rememberedHostId == id, hostId == nil,
              saved != nil || older != nil else { return }
        let fresh = saved?.served.list ?? InboxList()
        let result = await Task.detached {
            InboxArchive(recent: fresh, ids: saved?.served.ids ?? [], history: older?.served, kept: [])
        }.value
        guard generation == readGeneration, rememberedHostId == id, hostId == nil else { return }
        recent = saved?.served
        history = older?.served
        readAt = older?.readAt
        dateHistory(updating: false)
        list = fresh
        publish(result)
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

    /// A disconnected host can still show the last confirmed lists, just like a cold launch.
    func disconnected() {
        guard hostId != nil else { return }
        if !showingSavedList {
            hostGeneration += 1
            readGeneration += 1
            historyGeneration += 1
            historyTask?.cancel()
            historyTask = nil
            staged = nil
            readingMessage = nil
            busy = false
            detailGeneration += 1
            loadingDetail = false
            if case .conversation = selection { holdOfflineReader() }
            showingSavedList = true
            confirmed = false
            renewed = true
            dateHistory(updating: false)
        }
        lastPoll = nil
    }

    /// A history reply is eligible only for a recent request that starts after it returned.
    /// A concurrent history completion stays staged for the following poll.
    func refresh(target: String?, client: InboxClient?, now: Date = Date(), frontmost: Bool = true,
                 notify: @MainActor ([InboxConversation]) -> Void = { _ in }) async {
        readGeneration += 1
        guard let target, let client else {
            if !showingSavedList { clear() }
            lastPoll = nil
            return
        }
        if let hostId, hostId != target { clear() }
        lastPoll = now
        let generation = readGeneration
        let host = hostGeneration
        let base = recent
        let pending = staged
        let older = pending?.served ?? history
        let before = list
        let baseline = notificationBaseline(for: target)
        func current() -> Bool {
            host == hostGeneration && generation == readGeneration && recent === base && !Task.isCancelled
        }
        do {
            let served = try await client.list(all: false, after: base, timeout: .seconds(15))
            guard current() else { return }
            let changed = served !== base || edited
            var arrivals: [InboxConversation] = []
            if changed || older !== history {
                let previousKept = kept
                let (result, remaining, waiting) = await Task.detached {
                    let fresh = served.list
                    let remaining = Self.stillKept(previousKept, in: fresh)
                    let result = InboxArchive(recent: fresh, ids: served.ids, history: older, kept: Set(remaining.keys))
                    let arrivals = changed && baseline != nil ? Self.newlyWaiting(fresh, since: before) : []
                    return (result, remaining, arrivals)
                }.value
                guard current() else { return }
                displayGeneration += 1
                kept = remaining
                list = served.list
                edited = false
                publish(result)
                arrivals = waiting
            }

            // Publish and notify in one main-actor turn, before cache or detail work can suspend.
            let previousHistory = history
            if let pending {
                history = pending.served
                readAt = pending.date
                confirmed = true
                staged = nil
                historyNote = nil
            }
            recent = served
            hostId = target
            showingSavedList = false
            rememberedHostId = target
            awaitingFirstList = false
            lastError = nil
            if !arrivals.isEmpty { notify(arrivals) }

            if frontmost && wantsHistory { requestHistory(client: client, target: target) }
            if served !== base || history !== previousHistory {
                await cache.receivePoll(host: target, recent: served !== base ? served : nil,
                                        history: history !== previousHistory ? history : nil, readAt: readAt)
            }
            guard host == hostGeneration, generation == readGeneration else { return }
            await reloadOpenIfChanged(client: client)
        } catch {
            guard current() else { return }
            if target == rememberedHostId { awaitingFirstList = false }
            lastError = "\(error)"
            confirmed = false
            dateHistory(updating: false)
        }
    }

    #if DEBUG
    func waitForHistory() async { await historyTask?.value }
    #endif

    private func requestHistory(client: InboxClient, target: String) {
        // Once another mail read overtakes a slow request, the last pair is dated.
        guard historyTask == nil, staged == nil else {
            if historyNote == nil { dateHistory(updating: true) }
            return
        }
        let base = history
        guard renewed || (!historyFailed && base?.token != nil) else {
            if !historyFailed { dateHistory(updating: false) }
            return
        }

        let timeout: Duration = !confirmed || historyFailed ? .seconds(60) : .seconds(15)
        if renewed || !confirmed { dateHistory(updating: true) }
        renewed = false
        historyGeneration += 1
        let generation = historyGeneration
        let host = hostGeneration
        historyTask = Task { [weak self] in
            let result = try? await client.list(all: true, after: base, timeout: timeout)
            guard let self, !Task.isCancelled, self.hostId == target, self.hostGeneration == host,
                  self.historyGeneration == generation, self.history === base else { return }
            self.historyTask = nil
            self.historyFailed = result == nil
            if let result {
                self.staged = (result, Date())
            } else {
                self.confirmed = false
                self.dateHistory(updating: false)
            }
        }
    }

    /// A write can overtake both list requests. Only the displayed copy includes the edit.
    private func invalidateReads() {
        readGeneration += 1
        displayGeneration += 1
        edited = true
        historyGeneration += 1
        historyTask?.cancel()
        historyTask = nil
        if !historyFailed && (staged != nil || !confirmed) { renewed = true }
        staged = nil
    }

    /// The conversations in `fresh` that wait on him and did not in `previous`, or that changed since: a new message
    /// or card for him. One he has seen and that has not changed is not new again.
    nonisolated static func newlyWaiting(_ fresh: InboxList, since previous: InboxList) -> [InboxConversation] {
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
    nonisolated static func stillKept(_ kept: [String: Date], in list: InboxList) -> [String: Date] {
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
        hostGeneration += 1
        invalidateReads()
        edited = false
        history = nil
        readAt = nil
        confirmed = false
        historyFailed = false
        renewed = true
        historyNote = nil
        archive = InboxList()
        byID = [:]
        readers.removeAll()
        selection = nil
        detailGeneration += 1
        readingMessage = nil
        busy = false
        replyFailure = nil
        lastError = nil
        files.closeAll()
        recent = nil
        hostId = nil
        showingSavedList = false
        kept = [:]
        replyFocusPending = nil
        list = InboxList()
        project = nil
        projects = InboxProjects()
        display(nil)
    }

    // Publish all parts before yielding. Message IDs are local to a conversation.
    private func display(_ reader: Reader?) {
        open = reader?.conversation
        openText = reader?.text ?? [:]
        listedClosed = open.flatMap { byID[$0.id] }?.state == .closed
        readerQuestion = reader?.question
        openAnswers = reader?.answers ?? [:]
    }

    private func showLocalCopy(_ id: String) {
        var reader = readers.first { $0.conversation.id == id }
        // A full row can arrive with a write or a list. A summary alone cannot populate a reader.
        if let row = byID[id], !row.messages.isEmpty,
           reader.map({ Self.isLater(row, than: $0.conversation) }) ?? true {
            reader = Reader(row)
        }
        if let reader { rememberReader(reader) }
        display(reader)
    }

    /// A failure the inbox shows under its list, such as a file link with nowhere to open.
    func report(_ failure: String) {
        lastError = failure
    }

    /// Shows a conversation the plugin returned, if it is still the one selected and it changed. The Markdown of
    /// messages not shown before is parsed off the main actor first, so the views only draw; a message keeps its
    /// text once sent, so the others reuse what was parsed.
    private func show(_ conversation: InboxConversation, whileCurrent current: () -> Bool) async -> Bool {
        // A full list row or write may be on screen before its first Markdown pass.
        guard conversation != open || (openText.isEmpty && !conversation.messages.isEmpty) else { return current() }
        let known = open?.id == conversation.id ? openText : [:]
        let fresh = conversation.messages.filter { known[$0.id] == nil }
        let parsed = await parse(fresh)
        guard current() else { return false }
        let reader = Reader(conversation, text: known.merging(parsed) { _, new in new })
        rememberReader(reader)
        display(reader)
        return true
    }

    /// Leave the reader or new message form for the index. Reopening still asks for fresh mail.
    func showIndex() {
        selection = nil
        replyFocusPending = nil
        display(nil)
    }

    /// ⌘N in the inbox: shows the new message form with the keyboard in its first field.
    func newMessage() {
        selection = .write
        newMessageRequests += 1
    }

    private func holdOfflineReader() {
        needsDetail = true
        detailFailure = String(localized: "Inbox is offline", bundle: AppBuild.resources)
        lastError = detailFailure
    }

    /// Loads a conversation's messages and shows it.
    func select(_ id: String, client: InboxClient?) async {
        if selection != .conversation(id) { replyFailure = nil }
        selection = .conversation(id)
        replyFocusPending = nil
        needsDetail = true
        if open?.id != id { showLocalCopy(id) }
        guard let client else {
            detailGeneration += 1
            loadingDetail = false
            holdOfflineReader()
            return
        }
        await loadDetail(id, client: client)
    }

    private func loadDetail(_ id: String, client: InboxClient) async {
        let host = hostGeneration
        let summary = byID[id]
        detailGeneration += 1
        let generation = detailGeneration
        loadingDetail = true
        needsDetail = true
        defer { if generation == detailGeneration { loadingDetail = false } }
        func current() -> Bool {
            hostGeneration == host && generation == detailGeneration && selection == .conversation(id)
                && !Task.isCancelled
        }
        // A poll can list later mail while this read is out. The reply then predates that mail.
        func overtaken(_ conversation: InboxConversation) -> Bool {
            byID[id].map { Self.isLater($0, than: conversation) } ?? false
        }
        do {
            // Read once more at once when later mail overtook the first reply.
            for _ in 0..<2 {
                let conversation = try await client.get(id)
                guard current() else { return }
                // A mismatched or older reply cannot authorize actions on the held messages.
                let held = open?.id == id ? open : nil
                guard conversation.id == id,
                      (conversation.updatedAt ?? .distantPast) >= (held?.updatedAt ?? .distantPast) else {
                    throw InboxError.invalidResponse("get")
                }
                if overtaken(conversation) { continue }
                guard await show(conversation, whileCurrent: { current() && !overtaken(conversation) }) else {
                    guard current() else { return }
                    continue
                }
                // Keep the row this read started from. The next poll then applies a marker that changed meanwhile.
                compared = summary
                needsDetail = false
                detailFailure = nil
                lastError = nil
                return
            }
            throw InboxError.invalidResponse("get")
        } catch {
            guard current() else { return }
            detailFailure = "\(error)"
            lastError = detailFailure
        }
    }

    /// A receipt changes only the unread marker. Keep the decision and list position intact.
    func markRead(_ id: String, messageId: String, client: InboxClient) async {
        guard !needsDetail, let hostId, selection == .conversation(id), open?.id == id,
              open?.unreadMessageId == messageId, !messageId.isEmpty,
              let last = open?.messages.last, last.id == messageId, !last.isFromOwner else { return }

        // A remount can report the same visible message while its request is in flight.
        let host = hostGeneration
        let summary = byID[id]
        let key = (hostId, id, messageId)
        if let readingMessage, readingMessage == key { return }
        readingMessage = key
        defer {
            if host == hostGeneration, let current = readingMessage, current == key { readingMessage = nil }
        }

        do {
            let remaining = try await client.markRead(id, messageId: messageId)
            guard hostGeneration == host, self.hostId == hostId, byID[id] == summary,
                  remaining != messageId, !Task.isCancelled else { return }
            invalidateReads()
            // A poll, reply or archive can have replaced either marker during the call.
            if open?.id == id, open?.unreadMessageId == messageId {
                open?.unreadMessageId = remaining
            }
            if let slot = readers.firstIndex(where: { $0.conversation.id == id }),
               readers[slot].conversation.unreadMessageId == messageId {
                readers[slot].conversation.unreadMessageId = remaining
            }
            if let index = list.conversations.firstIndex(where: { $0.id == id }),
               list.conversations[index].unreadMessageId == messageId {
                var rows = list.conversations
                rows[index].unreadMessageId = remaining
                list = InboxList(conversations: rows, seats: list.seats)
                if selection == .conversation(id) { compared = rows[index] }
            }
            await updateProjects()
        } catch {
            guard hostGeneration == host, byID[id] == summary, self.hostId == hostId, open?.id == id, open?.unreadMessageId == messageId,
                  !Task.isCancelled else { return }
            lastError = "\(error)"
        }
    }

    /// A read on another device changes only the marker. Fetch messages only for changed mail.
    private func reloadOpenIfChanged(client: InboxClient) async {
        guard case .conversation(let id) = selection, !loadingDetail, !busy else { return }
        if needsDetail || open?.id != id {
            await loadDetail(id, client: client)
            return
        }
        guard let listed = byID[id] else {
            compared = nil
            return
        }
        guard compared != listed else { return }
        if (listed.updatedAt ?? .distantPast) < (open?.updatedAt ?? .distantPast) {
            compared = listed
            return
        }
        let missingMessage = listed.unreadMessageId != nil && listed.unreadMessageId != open?.messages.last?.id
        // Only recent can correct read markers directly. An older snapshot may predate the detail.
        if recent?.ids.contains(id) != true || listed.updatedAt != open?.updatedAt
            || listed.state != open?.state || listed.replyRoute != open?.replyRoute
            || listed.to != open?.to || listed.isForCoFounderOnly != open?.isForCoFounderOnly || missingMessage {
            await loadDetail(id, client: client)
            return
        }
        compared = listed
        if open?.progressLabel != listed.progressLabel { open?.progressLabel = listed.progressLabel }
        if open?.unreadMessageId != listed.unreadMessageId { open?.unreadMessageId = listed.unreadMessageId }
        if let open, let slot = readers.firstIndex(where: { $0.conversation.id == id }) {
            readers[slot].conversation = open
        }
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
        let host = hostGeneration
        let current = try await client.get(thread.id)
        guard current.replyRoute == route, current.messages.last?.id == thread.messages.last?.id,
              hostGeneration == host, selection == .conversation(thread.id) else { throw RouteError.changed }
        try await reactivate(current, client)
        guard hostGeneration == host else { throw RouteError.changed }
        for _ in 0..<45 {
            try await Task.sleep(for: .seconds(2))
            guard hostGeneration == host, selection == .conversation(thread.id) else { throw RouteError.changed }
            let latest = try await client.get(thread.id)
            guard let target = latest.replyRoute, target.assignmentId == route.assignmentId,
                  hostGeneration == host, selection == .conversation(thread.id),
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
        guard canActOnConversation, let open else { return false }
        let id = open.id
        let text = drafts.reply(id)
        return await send(kind, fromInbox: isInInbox(open), client: client) {
            let route = try await destination(open, client: client, reactivate: reactivate)
            return try await client.send(id, text: text, delivery: Self.defaultDelivery, expectedRoute: route)
        } clearDraft: {
            drafts.setReply(Self.draftAfterSending(text, from: drafts.reply(id)), for: id)
        }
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
        return await send(kind, fromInbox: true, client: client) {
            try await client.write(seat: draft.seat, subject: subject, text: draft.text, delivery: Self.defaultDelivery)
        } clearDraft: {
            if drafts.newMessage == draft { drafts.setNewMessage(InboxNewMessageDraft()) }
        }
    }

    /// Answers the open card with an option, and the reply box as an optional note.
    func answer(_ option: Int, client: InboxClient, reactivate: Reactivate? = nil) async -> Bool {
        // A poll can close the card while its replacement messages are still
        // loading. The plugin serializes answers that race after this check.
        guard canActOnConversation, let open, cardOption(option, in: open) != nil else { return false }
        if let listed = list.conversations.first(where: { $0.id == open.id }),
           listed.state == .closed || (listed.updatedAt ?? .distantPast) > (open.updatedAt ?? .distantPast) {
            await reloadOpenIfChanged(client: client)
            return false
        }
        let draft = drafts.reply(open.id)
        let note = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return await send(.archiving, fromInbox: isInInbox(open), client: client) {
            let route = try await destination(open, client: client, reactivate: reactivate)
            return try await client.answer(open.id, option: option, note: note.isEmpty ? nil : note, delivery: Self.defaultDelivery, expectedRoute: route)
        } clearDraft: {
            drafts.setReply(Self.draftAfterSending(draft, from: drafts.reply(open.id)), for: open.id)
        }
    }

    /// Done: closes the open conversation. It is no longer kept in the inbox.
    func close(client: InboxClient) async -> Bool {
        guard canActOnConversation, !openIsClosed, let id = open?.id else { return false }
        let result = await perform(client: client, showResult: true, call: { try await client.close(id) }) { _ in
            kept[id] = nil
        }
        return result != nil
    }

    private func send(_ kind: InboxSendKind, fromInbox: Bool, client: InboxClient,
                      call: () async throws -> InboxConversation, clearDraft: () -> Void) async -> Bool {
        guard !busy else { return false }
        let host = hostGeneration
        var origin = selectionGeneration
        let wasWriting = selection == .write
        replyFailure = nil
        let result = await perform(client: client, showResult: kind == .keeping, call: call) { latest in
            // Settle the original draft and its filing even if another reader is in front.
            clearDraft()
            if kind == .keeping && fromInbox && latest.state == .waitingOnSeat {
                kept[latest.id] = latest.updatedAt ?? .distantFuture
            } else {
                kept[latest.id] = nil
            }

            // A new thread needs a selection before a more recent summary can load its messages.
            if wasWriting && kind == .keeping && origin == selectionGeneration {
                selection = .conversation(latest.id)
                replyFocusPending = latest.id
                origin = selectionGeneration
            }
        }
        guard result != nil else {
            if hostGeneration == host, origin == selectionGeneration, !wasWriting { replyFailure = lastError }
            return false
        }

        // Both readers use sends as a scroll event. Fire it only after the message is ready.
        guard hostGeneration == host, origin == selectionGeneration else { return true }
        lastSendKind = kind
        sends += 1
        if kind == .archiving { showIndex() }
        return true
    }

    /// A poll can see the committed message before the plugin finishes delivering it.
    /// Settle the write on its host before any display work can suspend.
    private func perform(client: InboxClient, showResult: Bool, call: () async throws -> InboxConversation,
                         accepted: (InboxConversation) -> Void) async -> InboxConversation? {
        guard !busy else { return nil }
        let host = hostGeneration
        let origin = selectionGeneration
        busy = true
        defer { if host == hostGeneration { busy = false } }

        let response: InboxConversation
        do {
            response = try await call()
        } catch {
            if host == hostGeneration, origin == selectionGeneration { lastError = "\(error)" }
            return nil
        }
        guard host == hostGeneration else { return nil }
        invalidateReads()
        lastError = nil

        // Prefer a later detail or summary. A later listed row already has the right position.
        let id = response.id
        var latest = response
        if let open, open.id == id, Self.isLater(open, than: latest) { latest = open }
        if let listed = byID[id], Self.isLater(listed, than: latest) {
            latest = listed
        } else {
            upsert(latest)
        }
        rememberWrite(response)
        let stillHere = origin == selectionGeneration
        accepted(latest)

        // Supersede an older get only for the thread we are about to show.
        let refreshReader = showResult && stillHere && selection == .conversation(id)
        if refreshReader {
            detailGeneration += 1
            loadingDetail = false
            needsDetail = false
        }
        let detail = detailGeneration
        await updateProjects()
        guard refreshReader, hostGeneration == host, detailGeneration == detail else { return response }

        // A summary has no messages. Read its detail once if it overtook the write.
        let reader = open?.id == id ? open : nil
        if let listed = byID[id], Self.isLater(listed, than: response) {
            if let reader, (reader.updatedAt ?? .distantPast) >= (listed.updatedAt ?? .distantPast) {
                compared = listed
            } else {
                await loadDetail(id, client: client)
            }
            return response
        }
        if let reader, Self.isLater(reader, than: response) {
            compared = byID[id]
            return response
        }

        let shown = await show(response) {
            guard self.hostGeneration == host, self.detailGeneration == detail else { return false }
            if let listed = self.byID[id], Self.isLater(listed, than: response) { return false }
            return true
        }
        guard host == hostGeneration, detail == detailGeneration else { return response }
        if shown {
            compared = response
        } else {
            // Mail can arrive while the outgoing Markdown is being parsed.
            await loadDetail(id, client: client)
        }
        return response
    }

    private static func isLater(_ candidate: InboxConversation, than other: InboxConversation) -> Bool {
        guard let time = candidate.updatedAt, let previous = other.updatedAt else { return false }
        return time > previous
    }

    private func upsert(_ conversation: InboxConversation) {
        var rows = list.conversations.filter { $0.id != conversation.id }
        rows.insert(conversation, at: 0)
        list = InboxList(conversations: rows, seats: list.seats)
    }
}
