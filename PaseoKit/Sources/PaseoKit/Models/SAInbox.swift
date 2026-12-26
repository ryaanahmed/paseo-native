import Foundation

// The Strength Architect inbox: Ryaan's mail with the standing seats, kept by the `sa-inbox` daemon plugin, which
// also answers the Seats page's `seat_state` and `seat_health`. Every plugin method name and label the client
// relies on is in this file and the readout's records are in SASeatState.swift, so a change to the plugin's
// interface is an edit to these two.

public enum SAInbox {
    public static let pluginId = "sa-inbox"

    /// The plugin's RPC methods, as the client sends them through `plugin.rpc.invoke.request`.
    enum Method {
        static let list = "list"
        static let get = "get"
        static let markRead = "mark_read"
        static let send = "send"
        static let answer = "answer"
        static let close = "close"
        static let seatState = "seat_state"
        static let seatHealth = "seat_health"
    }

    /// `seat_state` runs the helper with a 20-second limit of its own, so the client waits longer than for the
    /// inbox's calls.
    static let seatStateTimeout: Duration = .seconds(30)

    /// The `from` value of Ryaan's own messages; any other value is a seat's name.
    public static let ownerSender = "ryaan"
}

/// How a message reaches a seat that may be mid-turn. The client sends every message as `steer`.
public enum InboxDelivery: String, Sendable, CaseIterable {
    /// Enters the running turn at its next step; cancels nothing. The client's default.
    case steer
    /// Held until the seat's turn ends.
    case queue
    /// Cuts the running turn and starts one with the message.
    case interrupt
}

/// Whether a message of his has reached the seat's session, from the message's `deliveredAt`.
public enum InboxReceipt: Sendable, Equatable {
    /// `deliveredAt` is null: the daemon holds the message until the seat's turn ends.
    case waiting
    /// The message entered the seat's session at this time.
    case seen(Date)
}

public struct InboxOption: Sendable, Equatable {
    public let n: Int
    public let text: String
    public let note: String?
    public let files: [String]

    init(n: Int, text: String, note: String? = nil, files: [String] = []) {
        self.n = n
        self.text = text
        self.note = note
        self.files = files
    }
}

public struct InboxMessage: Sendable, Identifiable, Equatable {
    public let id: String
    /// "ryaan" or a seat's name.
    public let from: String
    public let at: Date?
    public let text: String
    public let files: [String]
    /// Set on his messages only.
    public let delivery: InboxDelivery?
    /// A card's question only.
    public let options: [InboxOption]
    public let recommendation: String?
    /// The option number on his answering message.
    public let answer: Int?
    /// On his messages; nil when the plugin sent no `deliveredAt`, as for a message stored before the field existed.
    public let receipt: InboxReceipt?

    public var isFromOwner: Bool { from == SAInbox.ownerSender }

    public init?(_ v: JSONValue) {
        guard let id = v["id"]?.stringValue, let from = v["from"]?.stringValue else { return nil }
        self.id = id
        self.from = from
        at = v["at"]?.dateValue
        text = v["text"]?.stringValue ?? ""
        files = (v["files"]?.arrayValue ?? []).compactMap(\.stringValue)
        delivery = v["delivery"]?.stringValue.flatMap(InboxDelivery.init(rawValue:))
        options = (v["options"]?.arrayValue ?? []).enumerated().compactMap { index, o in
            if let text = o.stringValue { return InboxOption(n: index + 1, text: text) }
            guard let n = o["n"]?.doubleValue.flatMap({ Int(exactly: $0) }), let text = o["text"]?.stringValue else { return nil }
            return InboxOption(n: n, text: text, note: o["note"]?.stringValue,
                               files: (o["files"]?.arrayValue ?? []).compactMap(\.stringValue))
        }
        recommendation = v["recommendation"]?.stringValue
        answer = v["answer"]?.doubleValue.flatMap { Int(exactly: $0) }
        // Absent, null and a time are three different marks.
        switch v["deliveredAt"] {
        case .none: receipt = nil
        case .some(.null): receipt = .waiting
        case .some(let value): receipt = value.dateValue.map(InboxReceipt.seen)
        }
    }
}

/// The plugin resolves custody independently of the original sender and archive state.
public struct InboxReplyRoute: Equatable, Sendable {
    public enum Kind: String, Sendable { case active, intake, paused, unavailable }
    public let kind: Kind
    public let assignmentId: String
    public let generation: Int
    public let name: String

    init(_ value: JSONValue) {
        name = value["name"]?.stringValue ?? ""
        assignmentId = value["assignmentId"]?.stringValue ?? ""
        generation = value["generation"]?.doubleValue.flatMap { Int(exactly: $0) } ?? 0
        if generation > 0, !assignmentId.isEmpty, !name.isEmpty {
            kind = value["kind"]?.stringValue.flatMap(Kind.init(rawValue:)) ?? .unavailable
        } else {
            kind = .unavailable
        }
    }

    var expected: JSONValue {
        ["kind": .string(kind.rawValue), "assignmentId": .string(assignmentId),
         "generation": .number(Double(generation)), "name": .string(name)]
    }
}

public struct InboxConversation: Sendable, Identifiable, Equatable {
    public enum Kind: String, Sendable { case mail, card }
    public enum State: String, Sendable {
        case waitingOnYou = "waiting_on_you"
        case waitingOnSeat = "waiting_on_seat"
        case closed
    }

    public let id: String
    public let kind: Kind
    public let subject: String
    /// The seat's name, e.g. "Engine".
    public let seat: String
    public let seatAgentId: String?
    public let replyRoute: InboxReplyRoute?
    public let assignmentId: String?
    public let state: State
    public let to: String
    /// Whether the conversation has an unanswered question for the owner.
    public let needsAnswer: Bool
    /// The latest incoming message still unread across devices. Older mail has no marker.
    public var unreadMessageId: String?
    public let createdAt: Date?
    public let updatedAt: Date?
    public let snippet: String
    /// The card's progress from the plugin, localized before it reaches a view.
    public var progressLabel: String?
    /// Empty in `list`; filled by `get`.
    public let messages: [InboxMessage]

    private static let progressLabels: [String: String] = [
        "Withdrawn": String(localized: "Withdrawn", bundle: .module),
        "Answered": String(localized: "Answered", bundle: .module),
        "Landed · planned": String(localized: "Landed · planned", bundle: .module),
        "Landed · no change needed": String(localized: "Landed · no change needed", bundle: .module),
        "Built": String(localized: "Built", bundle: .module),
    ]

    private static let coFounderRecipient = "hanley"

    /// A plain reply can reopen a withdrawn thread without asking John again.
    public let isForCoFounderOnly: Bool
    public var isWaitingOnOwner: Bool { state == .waitingOnYou && !isForCoFounderOnly }

    public init?(_ v: JSONValue) {
        guard let id = v["id"]?.stringValue,
              let state = v["state"]?.stringValue.flatMap(State.init(rawValue:)) else { return nil }
        self.id = id
        self.state = state
        let recipient = v["to"]?.stringValue ?? SAInbox.ownerSender
        to = recipient
        isForCoFounderOnly = recipient == Self.coFounderRecipient && v["progress"]?.stringValue != "Withdrawn"
        // Older plugins only report the inbox state and recipient.
        needsAnswer = v["needsAnswer"]?.boolValue ?? (state == .waitingOnYou && recipient != Self.coFounderRecipient)
        unreadMessageId = v["unreadMessageId"]?.stringValue
        kind = v["kind"]?.stringValue.flatMap(Kind.init(rawValue:)) ?? .mail
        subject = v["subject"]?.stringValue ?? ""
        seat = v["seat"]?.stringValue ?? ""
        seatAgentId = v["seatAgentId"]?.stringValue
        replyRoute = v["replyRoute"].map(InboxReplyRoute.init)
        assignmentId = v["assignmentId"]?.stringValue
        createdAt = v["createdAt"]?.dateValue
        updatedAt = v["updatedAt"]?.dateValue
        snippet = v["snippet"]?.stringValue ?? ""
        progressLabel = v["progress"]?.stringValue.flatMap { Self.progressLabels[$0] }
        messages = (v["messages"]?.arrayValue ?? []).compactMap(InboxMessage.init)
    }
}

public struct InboxSeat: Sendable, Equatable, Identifiable {
    public var id: String { assignmentId ?? name }
    public let assignmentId: String?
    public let name: String
    public let agentId: String?
    public let coordinatorAgentId: String?

    public let state: String?

    public var canReceiveNewMail: Bool {
        guard let agentId, !agentId.isEmpty else { return false }
        // Only older directories omit both assignment fields.
        return state == "active" || (assignmentId == nil && state == nil)
    }

    init(name: String, agentId: String?, coordinatorAgentId: String? = nil, assignmentId: String? = nil,
         state: String? = nil) {
        self.state = state
        self.assignmentId = assignmentId
        self.name = name
        self.agentId = agentId
        self.coordinatorAgentId = coordinatorAgentId
    }
}

/// The `list` result: conversations without messages, newest first, and the seats he can write to.
public struct InboxList: Sendable, Equatable {
    public let conversations: [InboxConversation]
    public let seats: [InboxSeat]

    public init(conversations: [InboxConversation] = [], seats: [InboxSeat] = []) {
        self.conversations = conversations
        self.seats = seats
    }

    public init?(_ v: JSONValue) {
        guard let rows = v["conversations"]?.arrayValue else { return nil }
        conversations = rows.compactMap(InboxConversation.init)
        seats = (v["seats"]?.arrayValue ?? []).compactMap { s in
            guard let name = s["name"]?.stringValue else { return nil }
            let coordinatorId = s["coordinatorAgentId"]?.stringValue
            return InboxSeat(name: name, agentId: s["agentId"]?.stringValue,
                             coordinatorAgentId: coordinatorId == "" ? nil : coordinatorId,
                             assignmentId: s["assignmentId"]?.stringValue, state: s["state"]?.stringValue)
        }
    }
}

/// The plugin names the complete document, including rows this version cannot draw.
/// Identity stays stable across quiet reads and never follows edits to the displayed list.
public final class InboxServed: Sendable {
    public let token: String?
    public let rows: [JSONValue]
    public let seats: [JSONValue]
    public let list: InboxList
    public let ids: Set<String>

    public init?(token: String?, rows: [JSONValue], seats: [JSONValue]) {
        var ids = Set<String>()
        for row in rows {
            if let id = row["id"]?.stringValue, !ids.insert(id).inserted { return nil }
        }
        guard let list = InboxList(["conversations": .array(rows), "seats": .array(seats)]) else { return nil }
        if list.conversations.count < rows.count {
            NSLog("Inbox skipped %d undecodable conversations", rows.count - list.conversations.count)
        }
        self.token = token
        self.rows = rows
        self.seats = seats
        self.list = list
        self.ids = ids
    }

    public func matches(_ other: InboxServed) -> Bool {
        if token != nil || other.token != nil { return token == other.token }
        return rows == other.rows && seats == other.seats
    }

    static func merge(_ output: JSONValue, after base: InboxServed?) -> InboxServed? {
        let result: InboxServed?
        if output["kind"] == nil {
            guard let rows = output["conversations"]?.arrayValue else { return nil }
            result = InboxServed(token: nil, rows: rows, seats: output["seats"]?.arrayValue ?? [])
        } else {
            guard let token = output["token"]?.stringValue, !token.isEmpty else { return nil }
            switch output["kind"]?.stringValue {
            case "unchanged":
                return base?.token == token ? base : nil
            case "full":
                guard let rows = output["conversations"]?.arrayValue,
                      let seats = output["seats"]?.arrayValue else { return nil }
                result = InboxServed(token: token, rows: rows, seats: seats)
            case "changed":
                guard let base, base.token != nil, let order = output["order"]?.arrayValue,
                      let changed = output["changed"]?.arrayValue else { return nil }
                let seats = output["seats"] ?? .array(base.seats)
                guard let directory = seats.arrayValue else { return nil }

                // Consume every replacement exactly once. Omitting an old ID drops it.
                var held: [String: JSONValue] = [:]
                for row in base.rows {
                    if let id = row["id"]?.stringValue { held[id] = row }
                }
                var replacements: [String: JSONValue] = [:]
                for row in changed {
                    guard let id = row["id"]?.stringValue, replacements[id] == nil else { return nil }
                    replacements[id] = row
                }
                var rows: [JSONValue] = []
                for item in order {
                    guard let id = item.stringValue, let row = replacements.removeValue(forKey: id) ?? held[id]
                    else { return nil }
                    rows.append(row)
                }
                guard replacements.isEmpty else { return nil }
                result = InboxServed(token: token, rows: rows, seats: directory)
            default: return nil
            }
        }
        if let base, result?.matches(base) == true { return base }
        return result
    }
}

/// Calls the plugin with a method name and an input object, returning its output.
public protocol InboxTransport: Sendable {
    func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue
    /// The same call with its own time limit; a transport without one ignores it.
    func invoke(_ method: String, _ input: [String: JSONValue], timeout: Duration) async throws -> JSONValue
}

extension InboxTransport {
    public func invoke(_ method: String, _ input: [String: JSONValue], timeout: Duration) async throws -> JSONValue {
        try await invoke(method, input)
    }
}

public enum InboxError: Error, Equatable {
    case invalidResponse(String)
    /// The plugin answered `{ "error": "…" }`.
    case plugin(String)
}

/// The plugin's calls, decoded. Built on any transport, so tests use a fake plugin.
public struct InboxClient: Sendable {
    let transport: any InboxTransport

    public init(transport: any InboxTransport) { self.transport = transport }

    public func list(all: Bool, after base: InboxServed?, timeout: Duration) async throws -> InboxServed {
        // Retry malformed replies once without a base. Transport failures wait for the next poll.
        for candidate in [base, nil] {
            try Task.checkCancellation()
            let input: [String: JSONValue] = ["all": .bool(all), "since": .string(candidate?.token ?? "")]
            let output = try await transport.invoke(SAInbox.Method.list, input, timeout: timeout)
            if let served = await Task.detached(operation: { InboxServed.merge(output, after: candidate) }).value {
                return served
            }
        }
        throw InboxError.invalidResponse(SAInbox.Method.list)
    }

    public func list() async throws -> InboxList {
        try await listWithFrame().list
    }

    /// Only the daemon transport has a wire frame. Standalone transports still return the same list.
    public func listWithFrame() async throws -> (list: InboxList, frame: Data?) {
        let output: JSONValue
        let frame: Data?
        if let daemon = transport as? DaemonInboxTransport {
            let (response, bytes) = try await daemon.connection.requestWithFrame(
                "plugin.rpc.invoke.request", daemon.parameters(SAInbox.Method.list, [:]), timeout: .seconds(15))
            guard let value = response["payload"]?["output"] else { throw InboxError.invalidResponse(SAInbox.Method.list) }
            output = value
            frame = bytes
        } else {
            output = try await transport.invoke(SAInbox.Method.list, [:])
            frame = nil
        }
        guard let list = InboxList(output) else { throw InboxError.invalidResponse(SAInbox.Method.list) }
        return (list, frame)
    }

    /// Only the daemon transport has a wire frame. Standalone transports still return the same list.
    public func listWithFrame() async throws -> (list: InboxList, frame: Data?) {
        let output: JSONValue
        let frame: Data?
        if let daemon = transport as? DaemonInboxTransport {
            let (response, bytes) = try await daemon.connection.requestWithFrame(
                "plugin.rpc.invoke.request", daemon.parameters(SAInbox.Method.list, [:]), timeout: .seconds(15))
            guard let value = response["payload"]?["output"] else { throw InboxError.invalidResponse(SAInbox.Method.list) }
            output = value
            frame = bytes
        } else {
            output = try await transport.invoke(SAInbox.Method.list, [:])
            frame = nil
        }
        guard let list = InboxList(output) else { throw InboxError.invalidResponse(SAInbox.Method.list) }
        return (list, frame)
    }

    public func get(_ id: String) async throws -> InboxConversation {
        try await conversation(SAInbox.Method.get, ["id": .string(id)])
    }

    /// The plugin returns the outstanding message if newer mail won the race.
    public func markRead(_ id: String, messageId: String) async throws -> String? {
        let output = try await transport.invoke(SAInbox.Method.markRead, ["id": .string(id), "messageId": .string(messageId)])
        if let message = output["error"]?.stringValue { throw InboxError.plugin(message) }
        switch output["unreadMessageId"] {
        case .some(.null): return nil
        case .some(.string(let remaining)) where !remaining.isEmpty: return remaining
        default: throw InboxError.invalidResponse(SAInbox.Method.markRead)
        }
    }

    /// A message in an existing conversation.
    public func send(_ id: String, text: String, delivery: InboxDelivery,
                     expectedRoute: InboxReplyRoute? = nil) async throws -> InboxConversation {
        var input: [String: JSONValue] = ["id": .string(id), "text": .string(text), "delivery": .string(delivery.rawValue)]
        input["expectedRoute"] = expectedRoute?.expected
        return try await conversation(SAInbox.Method.send, input)
    }

    /// A new conversation with a seat under a subject.
    public func write(seat: String, subject: String, text: String, delivery: InboxDelivery) async throws -> InboxConversation {
        try await conversation(SAInbox.Method.send, ["seat": .string(seat), "subject": .string(subject), "text": .string(text),
                                                     "delivery": .string(delivery.rawValue)])
    }

    /// Answers a card with an option number and an optional note.
    public func answer(_ id: String, option: Int, note: String?, delivery: InboxDelivery,
                       expectedRoute: InboxReplyRoute? = nil) async throws -> InboxConversation {
        var input: [String: JSONValue] = ["id": .string(id), "option": .number(Double(option)), "delivery": .string(delivery.rawValue)]
        input["expectedRoute"] = expectedRoute?.expected
        if let note, !note.isEmpty { input["text"] = .string(note) }
        return try await conversation(SAInbox.Method.answer, input)
    }

    public func close(_ id: String) async throws -> InboxConversation {
        try await conversation(SAInbox.Method.close, ["id": .string(id)])
    }

    /// Every seat's readout, or one seat's. The plugin's `{ "error": "…" }` throws `InboxError.plugin`.
    public func seatState(seat: String? = nil) async throws -> SeatState {
        var input: [String: JSONValue] = [:]
        if let seat, !seat.isEmpty { input["seat"] = .string(seat) }
        let output = try await transport.invoke(SAInbox.Method.seatState, input, timeout: SAInbox.seatStateTimeout)
        if let message = output["error"]?.stringValue { throw InboxError.plugin(message) }
        guard let state = SeatState(output) else { throw InboxError.invalidResponse(SAInbox.Method.seatState) }
        return state
    }

    /// Starts a seat's health read; the plugin runs it detached and returns its run directory.
    public func seatHealth(seat: String) async throws -> SeatHealthStart {
        let output = try await transport.invoke(SAInbox.Method.seatHealth, ["seat": .string(seat)])
        if let message = output["error"]?.stringValue { throw InboxError.plugin(message) }
        guard let started = SeatHealthStart(output) else { throw InboxError.invalidResponse(SAInbox.Method.seatHealth) }
        return started
    }

    private func conversation(_ method: String, _ input: [String: JSONValue]) async throws -> InboxConversation {
        let output = try await transport.invoke(method, input)
        guard let conversation = InboxConversation(output) else { throw InboxError.invalidResponse(method) }
        return conversation
    }
}

/// The daemon's plugin call, the same one the usage panel uses for ZeroSub.
struct DaemonInboxTransport: InboxTransport {
    let connection: DaemonConnection

    func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
        try await invoke(method, input, timeout: .seconds(15))
    }

    func parameters(_ method: String, _ input: [String: JSONValue]) -> [String: JSONValue] {
        [
            "pluginId": .string(SAInbox.pluginId),
            "method": .string(method),
            "input": .object(input),
        ]
    }

    func invoke(_ method: String, _ input: [String: JSONValue], timeout: Duration) async throws -> JSONValue {
        let response = try await connection.request("plugin.rpc.invoke.request", parameters(method, input), timeout: timeout)
        guard let output = response["payload"]?["output"] else { throw InboxError.invalidResponse(method) }
        return output
    }
}

extension HostStore {
    /// The daemon lists the inbox plugin as running. The inbox shows only once a `list` call has also succeeded.
    public var listsInboxPlugin: Bool {
        state == .connected && plugins.contains { $0.id == SAInbox.pluginId && $0.isRunning }
    }

    /// Whether `inboxClient()` succeeds now: the store holds an open connection. Builds nothing. `state` alone
    /// differs from it while a dropped connection is being torn down.
    public var canMakeInboxClient: Bool { connection != nil }

    public func inboxClient() throws -> InboxClient {
        InboxClient(transport: DaemonInboxTransport(connection: try conn()))
    }
}
