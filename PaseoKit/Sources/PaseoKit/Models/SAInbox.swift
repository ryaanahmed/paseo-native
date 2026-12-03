import Foundation

// The Strength Architect inbox: Ryaan's mail with the standing seats, kept by the `sa-inbox` daemon plugin.
// Every plugin method name, record field and label the client relies on is in this file, so a change to the
// plugin's interface is one edit here.

public enum SAInbox {
    public static let pluginId = "sa-inbox"

    /// The plugin's RPC methods, as the client sends them through `plugin.rpc.invoke.request`.
    enum Method {
        static let list = "list"
        static let get = "get"
        static let send = "send"
        static let answer = "answer"
        static let close = "close"
        static let discussPrompt = "discuss_prompt"
    }

    /// The label a discussion session carries; its value is the conversation id, or empty for a subject-only one.
    public static let conversationLabel = "sa.inbox.conversation"
    /// Discussions are titled "Discuss: <subject>"; a session titled so counts as a discussion even without the label.
    public static let discussTitlePrefix = "Discuss: "
    /// The permission mode the standing seats run in; discussions start in it when the provider offers it.
    public static let seatPermissionMode = "bypassPermissions"
    /// The `from` value of Ryaan's own messages; any other value is a seat's name.
    public static let ownerSender = "ryaan"
}

/// How a message reaches a seat that may be mid-turn.
public enum InboxDelivery: String, Sendable, CaseIterable {
    /// Held until the seat's turn ends. The default.
    case queue
    /// Enters the running turn at its next step; cancels nothing.
    case steer
    /// Cuts the running turn and starts one with the message.
    case interrupt
}

public struct InboxOption: Sendable, Equatable {
    public let n: Int
    public let text: String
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

    public var isFromOwner: Bool { from == SAInbox.ownerSender }

    public init?(_ v: JSONValue) {
        guard let id = v["id"]?.stringValue, let from = v["from"]?.stringValue else { return nil }
        self.id = id
        self.from = from
        at = v["at"]?.dateValue
        text = v["text"]?.stringValue ?? ""
        files = (v["files"]?.arrayValue ?? []).compactMap(\.stringValue)
        delivery = v["delivery"]?.stringValue.flatMap(InboxDelivery.init(rawValue:))
        options = (v["options"]?.arrayValue ?? []).compactMap { o in
            guard let n = o["n"]?.doubleValue.flatMap({ Int(exactly: $0) }), let text = o["text"]?.stringValue else { return nil }
            return InboxOption(n: n, text: text)
        }
        recommendation = v["recommendation"]?.stringValue
        answer = v["answer"]?.doubleValue.flatMap { Int(exactly: $0) }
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
    public let state: State
    public let createdAt: Date?
    public let updatedAt: Date?
    public let snippet: String
    /// Empty in `list`; filled by `get`.
    public let messages: [InboxMessage]

    public init?(_ v: JSONValue) {
        guard let id = v["id"]?.stringValue,
              let state = v["state"]?.stringValue.flatMap(State.init(rawValue:)) else { return nil }
        self.id = id
        self.state = state
        kind = v["kind"]?.stringValue.flatMap(Kind.init(rawValue:)) ?? .mail
        subject = v["subject"]?.stringValue ?? ""
        seat = v["seat"]?.stringValue ?? ""
        seatAgentId = v["seatAgentId"]?.stringValue
        createdAt = v["createdAt"]?.dateValue
        updatedAt = v["updatedAt"]?.dateValue
        snippet = v["snippet"]?.stringValue ?? ""
        messages = (v["messages"]?.arrayValue ?? []).compactMap(InboxMessage.init)
    }
}

public struct InboxSeat: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let agentId: String?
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
            return InboxSeat(name: name, agentId: s["agentId"]?.stringValue)
        }
    }
}

/// What `discussPrompt` returns: everything the client needs to create the discussion session.
public struct InboxDiscussPrompt: Sendable, Equatable {
    public let title: String
    public let prompt: String
    public let cwd: String
    public let labels: [String: String]

    public init?(_ v: JSONValue) {
        guard let title = v["title"]?.stringValue, let prompt = v["prompt"]?.stringValue,
              let cwd = v["cwd"]?.stringValue else { return nil }
        self.title = title
        self.prompt = prompt
        self.cwd = cwd
        labels = (v["labels"]?.objectValue ?? [:]).compactMapValues(\.stringValue)
    }
}

/// Calls the plugin with a method name and an input object, returning its output.
public protocol InboxTransport: Sendable {
    func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue
}

public enum InboxError: Error, Equatable {
    case invalidResponse(String)
}

/// The plugin's calls, decoded. Built on any transport, so tests use a fake plugin.
public struct InboxClient: Sendable {
    let transport: any InboxTransport

    public init(transport: any InboxTransport) { self.transport = transport }

    public func list() async throws -> InboxList {
        let output = try await transport.invoke(SAInbox.Method.list, [:])
        guard let list = InboxList(output) else { throw InboxError.invalidResponse(SAInbox.Method.list) }
        return list
    }

    public func get(_ id: String) async throws -> InboxConversation {
        try await conversation(SAInbox.Method.get, ["id": .string(id)])
    }

    /// A message in an existing conversation.
    public func send(_ id: String, text: String, delivery: InboxDelivery) async throws -> InboxConversation {
        try await conversation(SAInbox.Method.send, ["id": .string(id), "text": .string(text), "delivery": .string(delivery.rawValue)])
    }

    /// A new conversation with a seat under a subject.
    public func write(seat: String, subject: String, text: String, delivery: InboxDelivery) async throws -> InboxConversation {
        try await conversation(SAInbox.Method.send, ["seat": .string(seat), "subject": .string(subject), "text": .string(text),
                                                     "delivery": .string(delivery.rawValue)])
    }

    /// Answers a card with an option number and an optional note.
    public func answer(_ id: String, option: Int, note: String?, delivery: InboxDelivery) async throws -> InboxConversation {
        var input: [String: JSONValue] = ["id": .string(id), "option": .number(Double(option)), "delivery": .string(delivery.rawValue)]
        if let note, !note.isEmpty { input["text"] = .string(note) }
        return try await conversation(SAInbox.Method.answer, input)
    }

    public func close(_ id: String) async throws -> InboxConversation {
        try await conversation(SAInbox.Method.close, ["id": .string(id)])
    }

    /// The opening of a discussion about a conversation.
    public func discussPrompt(conversation id: String) async throws -> InboxDiscussPrompt {
        try await discussPrompt(["id": .string(id)])
    }

    /// The opening of a discussion about a subject with no conversation yet.
    public func discussPrompt(subject: String, seat: String?) async throws -> InboxDiscussPrompt {
        var input: [String: JSONValue] = ["subject": .string(subject)]
        if let seat, !seat.isEmpty { input["seat"] = .string(seat) }
        return try await discussPrompt(input)
    }

    private func discussPrompt(_ input: [String: JSONValue]) async throws -> InboxDiscussPrompt {
        let output = try await transport.invoke(SAInbox.Method.discussPrompt, input)
        guard let prompt = InboxDiscussPrompt(output) else { throw InboxError.invalidResponse(SAInbox.Method.discussPrompt) }
        return prompt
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
        let response = try await connection.request("plugin.rpc.invoke.request", [
            "pluginId": .string(SAInbox.pluginId),
            "method": .string(method),
            "input": .object(input),
        ], timeout: .seconds(15))
        guard let output = response["payload"]?["output"] else { throw InboxError.invalidResponse(method) }
        return output
    }
}

extension HostStore {
    /// The daemon lists the inbox plugin as running. The inbox shows only once a `list` call has also succeeded.
    public var listsInboxPlugin: Bool {
        state == .connected && plugins.contains { $0.id == SAInbox.pluginId && $0.isRunning }
    }

    public func inboxClient() throws -> InboxClient {
        InboxClient(transport: DaemonInboxTransport(connection: try conn()))
    }
}
