import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// A stand-in for the `sa-inbox` plugin: records each call and answers from a table, or fails.
actor FakeInboxPlugin: InboxTransport {
    struct Call: Equatable {
        let method: String
        let input: [String: JSONValue]
    }

    private(set) var calls: [Call] = []
    private var outputs: [String: JSONValue]
    private var failing = false

    init(_ outputs: [String: JSONValue]) { self.outputs = outputs }

    func setFailing(_ value: Bool) { failing = value }

    /// What a method answers from now on, as the plugin's state moves on.
    func set(_ method: String, _ output: JSONValue) { outputs[method] = output }

    func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
        calls.append(Call(method: method, input: input))
        if failing { throw HostStore.ActionError.rejected("plugin sa-inbox not found") }
        guard let output = outputs[method] else { throw HostStore.ActionError.rejected("no method " + method) }
        return output
    }
}

@Suite struct InboxRecordTests {
    static let coFounderRecipient = "hanley"

    static let card = """
    { "id": "w-7", "kind": "card", "subject": "Skip week: what happens to the missed sessions?", "seat": "App",
      "seatAgentId": "app-1", "state": "waiting_on_you", "createdAt": "2026-12-03T13:40:00.000Z",
      "updatedAt": "2026-12-03T13:40:00Z", "snippet": "An athlete skips a whole week",
      "messages": [
        { "id": "m-1", "from": "App", "at": "2026-12-03T13:40:00.000Z", "text": "An athlete skips a whole week.",
          "files": ["docs/plans/skip-week/QUESTIONS.md"],
          "options": [ { "n": 1, "text": "Drop them" }, { "n": 2, "text": "Carry them" }, { "n": 3, "text": "Ask each time" } ],
          "recommendation": "2: athletes expect a block to keep its length." }
      ] }
    """

    @Test func decodesAConversationWithACardQuestion() throws {
        let c = try #require(InboxConversation(try JSONValue.parse(Self.card)))
        #expect(c.id == "w-7")
        #expect(c.kind == .card)
        #expect(c.subject == "Skip week: what happens to the missed sessions?")
        #expect(c.seat == "App")
        #expect(c.seatAgentId == "app-1")
        #expect(c.state == .waitingOnYou)
        #expect(c.createdAt == Date(timeIntervalSince1970: 1_796_305_200))
        #expect(c.updatedAt == Date(timeIntervalSince1970: 1_796_305_200))
        #expect(c.snippet == "An athlete skips a whole week")
        let m = try #require(c.messages.first)
        #expect(m.id == "m-1")
        #expect(m.from == "App")
        #expect(!m.isFromOwner)
        #expect(m.files == ["docs/plans/skip-week/QUESTIONS.md"])
        #expect(m.options == [InboxOption(n: 1, text: "Drop them"), InboxOption(n: 2, text: "Carry them"),
                              InboxOption(n: 3, text: "Ask each time")])
        #expect(m.recommendation == "2: athletes expect a block to keep its length.")
        #expect(m.delivery == nil)
        #expect(m.answer == nil)
    }

    @Test func decodesTheAddresseeAndDefaultsOlderConversationsToTheOwner() throws {
        let card = try #require(JSONValue.parse(Self.card).objectValue)
        for recipient in [nil, SAInbox.ownerSender, "both", Self.coFounderRecipient] {
            var raw = card
            raw["to"] = recipient.map(JSONValue.string)
            let conversation = try #require(InboxConversation(.object(raw)))
            #expect(conversation.to == (recipient ?? SAInbox.ownerSender))
            #expect(conversation.isForCoFounderOnly == (recipient == Self.coFounderRecipient))
        }
    }

    @Test func decodesHisMessagesWithDeliveryAndAnswer() throws {
        let m = try #require(InboxMessage(try JSONValue.parse("""
        { "id": "m-2", "from": "ryaan", "at": "2026-12-03T14:02:00Z", "text": "Carry them.", "files": [],
          "delivery": "interrupt", "answer": 2 }
        """)))
        #expect(m.isFromOwner)
        #expect(m.delivery == .interrupt)
        #expect(m.answer == 2)
        #expect(m.options.isEmpty)
        for (raw, delivery) in [("queue", InboxDelivery.queue), ("steer", .steer), ("interrupt", .interrupt)] {
            let v = try JSONValue.parse(#"{"id":"m","from":"ryaan","text":"x","delivery":"\#(raw)"}"#)
            #expect(InboxMessage(v)?.delivery == delivery)
        }
    }

    @Test func decodesEveryStateAndRejectsAConversationWithoutOne() throws {
        for (raw, state) in [("waiting_on_you", InboxConversation.State.waitingOnYou), ("waiting_on_seat", .waitingOnSeat),
                             ("closed", .closed)] {
            let v = try JSONValue.parse(#"{"id":"w-1","kind":"mail","subject":"s","seat":"Engine","state":"\#(raw)"}"#)
            let c = try #require(InboxConversation(v))
            #expect(c.state == state)
            #expect(c.kind == .mail)
            #expect(c.messages.isEmpty)
        }
        #expect(InboxConversation(try JSONValue.parse(#"{"id":"w-1","seat":"Engine"}"#)) == nil)
        #expect(InboxConversation(try JSONValue.parse(#"{"id":"w-1","state":"archived"}"#)) == nil)
        #expect(InboxConversation(try JSONValue.parse(#"{"state":"closed"}"#)) == nil)
    }

    @Test func decodesTheListWithSeats() throws {
        let list = try #require(InboxList(try JSONValue.parse("""
        { "conversations": [
            { "id": "w-2", "kind": "mail", "subject": "b", "seat": "Ustad", "seatAgentId": "u", "state": "waiting_on_seat",
              "createdAt": "2026-12-03T14:20:00Z", "updatedAt": "2026-12-03T14:20:00Z", "snippet": "Which morning?" },
            { "id": "w-1", "kind": "mail", "subject": "a", "seat": "Engine", "seatAgentId": "e", "state": "waiting_on_you",
              "createdAt": "2026-12-03T14:02:00Z", "updatedAt": "2026-12-03T14:16:00Z", "snippet": "Opening the Lift page" } ],
          "seats": [ { "name": "Engine", "agentId": "e" }, { "name": "App", "agentId": "a" }, { "name": "Ustad", "agentId": "u" } ] }
        """)))
        #expect(list.conversations.map(\.id) == ["w-2", "w-1"])
        #expect(list.seats == [InboxSeat(name: "Engine", agentId: "e"), InboxSeat(name: "App", agentId: "a"),
                               InboxSeat(name: "Ustad", agentId: "u")])
        #expect(InboxList(try JSONValue.parse(#"{"seats":[]}"#)) == nil)
    }

    @Test func decodesTheDiscussionOpening() throws {
        let opening = try #require(InboxDiscussPrompt(try JSONValue.parse("""
        { "title": "Discuss: Skip week", "prompt": "You are discussing…", "cwd": "/home/ryaan/dev/strengtharchitect",
          "labels": { "sa.inbox.conversation": "w-7" } }
        """)))
        #expect(opening.title == "Discuss: Skip week")
        #expect(opening.prompt == "You are discussing…")
        #expect(opening.cwd == "/home/ryaan/dev/strengtharchitect")
        #expect(opening.labels == [SAInbox.conversationLabel: "w-7"])
        #expect(InboxDiscussPrompt(try JSONValue.parse(#"{"title":"t","prompt":"p"}"#)) == nil)
    }

    @Test func callsThePluginMethodsWithTheirInputs() async throws {
        let conversation = try JSONValue.parse(Self.card)
        let plugin = FakeInboxPlugin([
            "list": try JSONValue.parse(#"{"conversations":[],"seats":[]}"#),
            "get": conversation, "send": conversation, "answer": conversation, "close": conversation,
            "discuss_prompt": try JSONValue.parse(#"{"title":"Discuss: x","prompt":"p","cwd":"/w","labels":{"sa.inbox.conversation":""}}"#),
        ])
        let client = InboxClient(transport: plugin)
        _ = try await client.list()
        _ = try await client.get("w-7")
        _ = try await client.send("w-7", text: "hi", delivery: .steer)
        _ = try await client.write(seat: "Engine", subject: "Latency", text: "where are we?", delivery: .queue)
        _ = try await client.answer("w-7", option: 2, note: "and tell Engine", delivery: .queue)
        _ = try await client.answer("w-7", option: 1, note: nil, delivery: .interrupt)
        _ = try await client.close("w-7")
        _ = try await client.discussPrompt(conversation: "w-7")
        _ = try await client.discussPrompt(subject: "Skip week", seat: nil)
        let calls = await plugin.calls
        #expect(calls == [
            .init(method: "list", input: [:]),
            .init(method: "get", input: ["id": "w-7"]),
            .init(method: "send", input: ["id": "w-7", "text": "hi", "delivery": "steer"]),
            .init(method: "send", input: ["seat": "Engine", "subject": "Latency", "text": "where are we?", "delivery": "queue"]),
            .init(method: "answer", input: ["id": "w-7", "option": 2, "text": "and tell Engine", "delivery": "queue"]),
            .init(method: "answer", input: ["id": "w-7", "option": 1, "delivery": "interrupt"]),
            .init(method: "close", input: ["id": "w-7"]),
            .init(method: "discuss_prompt", input: ["id": "w-7"]),
            .init(method: "discuss_prompt", input: ["subject": "Skip week"]),
        ])
    }
}

@MainActor @Suite struct InboxModelTests {
    /// Preferences of their own, so drafts neither leak between tests nor reach the app's.
    static func freshDefaults() -> UserDefaults {
        let name = "inbox-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    static func makeInbox(_ defaults: UserDefaults = freshDefaults()) -> InboxModel {
        InboxModel(drafts: InboxDrafts(defaults: defaults))
    }

    static func conversation(_ id: String, _ state: String, seat: String = "Engine", seatAgentId: String? = "engine",
                             updated: String = "2026-12-03T14:16:00Z") -> InboxConversation {
        var raw: [String: JSONValue] = ["id": .string(id), "kind": "mail", "subject": .string("Subject " + id),
                                        "seat": .string(seat), "state": .string(state), "updatedAt": .string(updated)]
        if let seatAgentId { raw["seatAgentId"] = .string(seatAgentId) }
        return InboxConversation(.object(raw))!
    }

    static func session(_ id: String, _ extra: [String: JSONValue] = [:]) -> Agent {
        var raw: [String: JSONValue] = ["id": .string(id), "status": "idle", "title": .string("Session " + id)]
        raw.merge(extra) { _, new in new }
        return Agent(.object(raw))!
    }

    static func listJSON(_ rows: [(String, String)]) -> JSONValue {
        .object([
            "conversations": .array(rows.map { id, state in
                .object(["id": .string(id), "kind": "mail", "subject": "s", "seat": "Engine", "state": .string(state)])
            }),
            "seats": [["name": "Engine", "agentId": "engine"]],
        ])
    }

    static let cardWithAnswer = """
    { "id": "w-7", "kind": "card", "subject": "Skip week", "seat": "App", "state": "waiting_on_seat",
      "messages": [
        { "id": "m-1", "from": "App", "text": "q", "options": [ { "n": 1, "text": "Drop" }, { "n": 2, "text": "Carry" } ] },
        { "id": "m-2", "from": "ryaan", "text": "", "answer": 2, "delivery": "queue" } ] }
    """

    @Test func groupsConversationsByStateAndKeepsTheirOrder() {
        let groups = InboxGroups.make(conversations: [
            Self.conversation("w-5", "waiting_on_seat"),
            Self.conversation("w-4", "waiting_on_you"),
            Self.conversation("w-3", "closed"),
            Self.conversation("w-2", "waiting_on_you"),
            Self.conversation("w-1", "waiting_on_seat"),
        ], prompts: [], discussions: [])
        #expect(groups.waitingOnYou.map(\.id) == ["w-4", "w-2"])
        #expect(groups.waitingOnSeats.map(\.id) == ["w-5", "w-1"])
        #expect(groups.closed.map(\.id) == ["w-3"])
        #expect(groups.waitingCount == 2)
    }

    @Test func theSidebarCountIsTheConversationsWaitingOnHim() async throws {
        let inbox = Self.makeInbox()
        let plugin = FakeInboxPlugin(["list": Self.listJSON([("w-3", "waiting_on_you"), ("w-2", "waiting_on_seat"),
                                                             ("w-1", "waiting_on_you"), ("w-0", "closed")])])
        await inbox.refresh(target: "winbox", client: InboxClient(transport: plugin))
        #expect(inbox.waitingCount == 2)
        let prompt = InboxPrompt(ref: AgentRef(serverId: "mac", agentId: "x"), sessionTitle: "t", hostLabel: "Mac", request: "Bash", count: 1)
        let groups = InboxGroups.make(conversations: inbox.list.conversations, prompts: [prompt], discussions: [])
        // Prompts are listed under "waiting on you" but are not conversations, so the sidebar count leaves them out.
        #expect(groups.waitingCount == inbox.waitingCount)
        #expect(groups.prompts.count == 1)
    }

    @Test func onlyCardsAddressedToTheOwnerCountAsWaitingOnTheOwner() async throws {
        let inbox = Self.makeInbox()
        let list: JSONValue = ["conversations": [
            ["id": "exclusive", "kind": "card", "seat": "Engine", "state": "waiting_on_you",
             "to": .string(InboxRecordTests.coFounderRecipient)],
            ["id": "shared", "kind": "card", "seat": "Engine", "state": "waiting_on_you", "to": "both"],
            ["id": "legacy", "kind": "card", "seat": "Engine", "state": "waiting_on_you"],
        ]]
        let plugin = FakeInboxPlugin(["list": list])
        await inbox.refresh(target: "host", client: InboxClient(transport: plugin))
        let conversations = inbox.list.conversations
        let groups = InboxGroups.make(conversations: conversations, prompts: [], discussions: [])
        #expect(inbox.waitingCount == 2)
        #expect(groups.waitingCount == 2)
        #expect(groups.waitingOnYou.map(\.id) == ["shared", "legacy"])
        #expect(SeatsPage.mail(seat: "Engine", conversations: conversations).waitingOnYou.map(\.id) == ["shared", "legacy"])
    }

    @Test func anOpenConversationFollowsAddresseeChanges() async {
        let inbox = Self.makeInbox()
        let original: [String: JSONValue] = ["id": "card", "kind": "card", "state": "waiting_on_you", "to": "both"]
        let plugin = FakeInboxPlugin(["list": ["conversations": [.object(original)]], "get": .object(original)])
        let client = InboxClient(transport: plugin)
        await inbox.refresh(target: "host", client: client)
        await inbox.select("card", client: client)
        #expect(inbox.open?.isForCoFounderOnly == false)

        var exclusive = original
        exclusive["to"] = .string(InboxRecordTests.coFounderRecipient)
        await plugin.set("list", ["conversations": [.object(exclusive)]])
        await plugin.set("get", .object(exclusive))
        await inbox.refresh(target: "host", client: client)
        #expect(inbox.open?.isForCoFounderOnly == true)
    }

    @Test func listsPendingPromptsFromEveryHost() {
        let permission: JSONValue = ["id": "p1", "kind": "tool", "title": "Run git push"]
        let question: JSONValue = ["id": "q1", "kind": "question", "name": "AskUserQuestion"]
        let rows = InboxGroups.prompts(in: [
            ("winbox", "winbox", [Self.session("a", ["pendingPermissions": [permission, question]]), Self.session("b")]),
            ("mac", "Mac", [Self.session("c", ["pendingPermissions": [question]]),
                            Self.session("d", ["pendingPermissions": [permission], "archivedAt": "2026-12-03T10:00:00Z"])]),
        ])
        #expect(rows.map(\.id) == ["winbox|a", "mac|c"])
        #expect(rows.map(\.request) == ["Run git push", "AskUserQuestion"])
        #expect(rows.map(\.count) == [2, 1])
        #expect(rows.map(\.hostLabel) == ["winbox", "Mac"])
    }

    @Test func listsOpenDiscussionsByLabelOrTitle() {
        let rows = InboxGroups.discussions(in: [("winbox", [
            Self.session("d1", ["labels": [SAInbox.conversationLabel: "w-7"], "title": "Discuss: Skip week", "status": "running"]),
            Self.session("d2", ["title": "Discuss: Retire Decisions"]),
            Self.session("d3", ["labels": [SAInbox.conversationLabel: ""], "title": "Catch-up"]),
            Self.session("d4", ["title": "Discuss: archived", "archivedAt": "2026-12-03T10:00:00Z"]),
            Self.session("d5", ["title": "Discuss: a worker", "labels": ["paseo.parent-agent-id": "d1"]]),
            Self.session("s1", ["title": "Engine"]),
        ])])
        #expect(rows.map(\.ref.agentId) == ["d3", "d2", "d1"])
        #expect(rows.map(\.conversationId) == [nil, nil, "w-7"])
        #expect(rows.map(\.running) == [false, false, true])
    }

    @Test func showsTheSeatsLiveStatus() {
        let seats = [InboxSeat(name: "Ustad", agentId: "ustad")]
        let agents = ["engine": Self.session("engine", ["status": "running"]), "ustad": Self.session("ustad")]
        #expect(InboxGroups.seatStatus(of: Self.conversation("w-1", "waiting_on_seat"), seats: seats, agents: agents) == .midTurn)
        #expect(InboxGroups.seatStatus(of: Self.conversation("w-2", "waiting_on_seat", seat: "Ustad", seatAgentId: nil),
                                       seats: seats, agents: agents) == .idle)
        #expect(InboxGroups.seatStatus(of: Self.conversation("w-3", "waiting_on_seat", seatAgentId: "gone"),
                                       seats: seats, agents: agents) == nil)
    }

    @Test func onlyAHostWhoseListSucceedsShowsTheInbox() async throws {
        #expect(InboxModel.pollTarget([("mac", false), ("winbox", true)], current: nil) == "winbox")
        #expect(InboxModel.pollTarget([("mac", false), ("winbox", false)], current: "winbox") == nil)
        #expect(InboxModel.pollTarget([("a", true), ("b", true)], current: "b") == "b")

        let inbox = Self.makeInbox()
        // No host lists the plugin: nothing is called and the inbox stays hidden.
        await inbox.refresh(target: nil, client: nil)
        #expect(!inbox.isShown)

        // A host that lists it but whose call fails stays hidden.
        let broken = FakeInboxPlugin([:])
        await inbox.refresh(target: "mac", client: InboxClient(transport: broken))
        #expect(!inbox.isShown)
        #expect(inbox.lastError != nil)

        let plugin = FakeInboxPlugin(["list": Self.listJSON([("w-1", "waiting_on_you")])])
        await inbox.refresh(target: "winbox", client: InboxClient(transport: plugin))
        #expect(inbox.isShown)
        #expect(inbox.hostId == "winbox")
        #expect(inbox.lastError == nil)

        // A later failure on the same host keeps what is shown.
        await plugin.setFailing(true)
        await inbox.refresh(target: "winbox", client: InboxClient(transport: plugin))
        #expect(inbox.isShown)
        #expect(inbox.list.conversations.map(\.id) == ["w-1"])

        // The plugin leaving the host's catalog hides the inbox.
        await inbox.refresh(target: nil, client: nil)
        #expect(!inbox.isShown)
        #expect(inbox.list.conversations.isEmpty)
    }

    @Test func pollsQuicklyInFrontAndSlowlyForTheSidebar() async {
        let inbox = Self.makeInbox()
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(inbox.isDue(now: start, frontmost: false))
        let plugin = FakeInboxPlugin(["list": Self.listJSON([])])
        await inbox.refresh(target: "winbox", client: InboxClient(transport: plugin), now: start)
        #expect(!inbox.isDue(now: start.addingTimeInterval(3), frontmost: true))
        #expect(inbox.isDue(now: start.addingTimeInterval(4), frontmost: true))
        #expect(!inbox.isDue(now: start.addingTimeInterval(29), frontmost: false))
        #expect(inbox.isDue(now: start.addingTimeInterval(30), frontmost: false))
    }

    /// The loop sleeps until this time. No host listing the plugin leaves no due time: a wake starts the next poll.
    @Test func theNextPollIsTheLastPlusThePagesInterval() async {
        let inbox = Self.makeInbox()
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(inbox.nextPoll(frontmost: true) == nil)
        await inbox.refresh(target: "winbox", client: InboxClient(transport: FakeInboxPlugin(["list": Self.listJSON([])])), now: start)
        #expect(inbox.nextPoll(frontmost: true) == start.addingTimeInterval(4))
        #expect(inbox.nextPoll(frontmost: false) == start.addingTimeInterval(30))
        await inbox.refresh(target: nil, client: nil, now: start.addingTimeInterval(30))
        #expect(inbox.nextPoll(frontmost: false) == nil)
    }

    @Test func sendJoinsTheTurnByDefaultAndEverySendResetsTheChoice() async throws {
        let conversation = try JSONValue.parse(InboxRecordTests.card)
        let plugin = FakeInboxPlugin(["get": conversation, "send": conversation])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        #expect(inbox.delivery == .steer)
        await inbox.select("w-7", client: client)
        #expect(inbox.open?.id == "w-7")

        inbox.drafts.setReply("where are we?", for: "w-7")
        #expect(await inbox.reply(client: client))
        #expect(inbox.delivery == .steer)

        inbox.delivery = .interrupt
        inbox.drafts.setReply("stop and look at this", for: "w-7")
        #expect(await inbox.reply(client: client))
        #expect(inbox.delivery == .steer)

        inbox.delivery = .queue
        inbox.drafts.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: " Latency ", text: "where?"))
        #expect(await inbox.write(client: client))
        #expect(inbox.delivery == .steer)

        // A send the plugin refuses keeps his pick, and his text, for the retry.
        await plugin.setFailing(true)
        inbox.delivery = .queue
        inbox.drafts.setReply("again", for: "w-7")
        #expect(!(await inbox.reply(client: client)))
        #expect(inbox.delivery == .queue)
        #expect(inbox.drafts.reply("w-7") == "again")

        let sent = await plugin.calls.filter { $0.method == "send" }
        #expect(sent.map { $0.input["delivery"] } == ["steer", "interrupt", "queue", "queue"])
        #expect(sent[2].input == ["seat": "Engine", "subject": "Latency", "text": "where?", "delivery": "queue"])
    }

    @Test func theDeliveryLabelsNameWhatEachDoes() {
        // The menu lists the default first; each label maps to the plugin's delivery value.
        #expect(InboxDelivery.allCases == [.steer, .queue, .interrupt])
        #expect(InboxDelivery.allCases.map(\.rawValue) == ["steer", "queue", "interrupt"])
        func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: AppBuild.resources) }
        #expect(InboxDelivery.allCases.map(\.buttonTitle) == [text("Send"), text("Send when it's free"), text("Interrupt")])
        // A sent message names its delivery only when it was not the default.
        #expect(InboxDelivery.allCases.map(\.sentLabel) == [nil, text("queued"), text("interrupted the turn")])
    }

    @Test func answersACardByNumberWithTheReplyBoxAsItsNote() async throws {
        let card = try JSONValue.parse(InboxRecordTests.card)
        let answered = try JSONValue.parse(Self.cardWithAnswer)
        let plugin = FakeInboxPlugin(["get": card, "answer": answered])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        await inbox.select("w-7", client: client)
        let open = try #require(inbox.open)
        #expect(openCardQuestion(open)?.id == "m-1")
        #expect(cardOption(3, in: open)?.text == "Ask each time")
        #expect(cardOption(4, in: open) == nil)

        // A number the card does not offer makes no call.
        #expect(!(await inbox.answer(4, client: client)))
        #expect(await plugin.calls.filter { $0.method == "answer" }.isEmpty)

        inbox.delivery = .queue
        inbox.closeAfterSending = true
        inbox.drafts.setReply("  and tell Engine \n", for: "w-7")
        #expect(await inbox.answer(2, client: client))
        #expect(inbox.delivery == .steer)
        #expect(!inbox.closeAfterSending)
        #expect(inbox.drafts.reply("w-7").isEmpty)
        let call = try #require(await plugin.calls.last)
        #expect(call == .init(method: "answer", input: ["id": "w-7", "option": 2, "text": "and tell Engine", "delivery": "queue"]))

        // Once answered, the question is closed and its numbers no longer answer it.
        let now = try #require(inbox.open)
        #expect(openCardQuestion(now) == nil)
        #expect(cardOption(1, in: now) == nil)
        #expect(answeredOptions(now)[now.messages[1].id]?.text == "Carry")
        #expect(inbox.list.conversations.first?.id == "w-7")
    }

    @Test func doneClosesWithoutTouchingTheChoices() async throws {
        let closed = try JSONValue.parse(#"{"id":"w-7","kind":"mail","subject":"s","seat":"App","state":"closed"}"#)
        let plugin = FakeInboxPlugin(["get": try JSONValue.parse(InboxRecordTests.card), "close": closed])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        await inbox.select("w-7", client: client)
        inbox.delivery = .queue
        inbox.closeAfterSending = true
        #expect(await inbox.close(client: client))
        #expect(inbox.open?.state == .closed)
        #expect(inbox.delivery == .queue)
        #expect(inbox.closeAfterSending)
    }

    // MARK: Close after sending

    static let closingLine = "Ryaan has closed this conversation with this message. Reply only if it is not finished or you need a follow-up."

    @Test func closingAddsOneFinalLine() {
        #expect(InboxModel.closingLine == Self.closingLine)
        #expect(InboxModel.outgoingText("Thanks, done.", closing: false) == "Thanks, done.")
        #expect(InboxModel.outgoingText("Thanks, done.", closing: true) == "Thanks, done.\n\n" + Self.closingLine)
        // Trailing blank lines of his are not kept between his text and the closing line.
        #expect(InboxModel.outgoingText("Thanks.\n\n  ", closing: true) == "Thanks.\n\n" + Self.closingLine)
    }

    @Test func sendAndCloseSendsThenClosesAndResets() async throws {
        let closed = try JSONValue.parse(#"{"id":"w-7","kind":"card","subject":"s","seat":"App","state":"closed"}"#)
        let plugin = FakeInboxPlugin(["get": try JSONValue.parse(InboxRecordTests.card),
                                      "send": try JSONValue.parse(InboxRecordTests.card), "close": closed])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        await inbox.select("w-7", client: client)
        inbox.closeAfterSending = true
        inbox.drafts.setReply("Thanks, done.", for: "w-7")
        #expect(await inbox.reply(client: client))

        let calls = await plugin.calls.filter { $0.method != "get" }
        #expect(calls == [
            .init(method: "send", input: ["id": "w-7", "text": .string("Thanks, done.\n\n" + Self.closingLine), "delivery": "steer"]),
            .init(method: "close", input: ["id": "w-7"]),
        ])
        #expect(inbox.open?.state == .closed)
        #expect(!inbox.closeAfterSending)
        #expect(inbox.lastError == nil)

        // Off again, the next send is a plain one.
        inbox.drafts.setReply("one more thing", for: "w-7")
        #expect(await inbox.reply(client: client))
        #expect(await plugin.calls.last?.method == "send")
        #expect(await plugin.calls.last?.input["text"] == "one more thing")
    }

    @Test func aNewMessageCanBeSentAndClosed() async throws {
        let started = try JSONValue.parse(#"{"id":"w-9","kind":"mail","subject":"Latency","seat":"Engine","state":"waiting_on_seat"}"#)
        let closed = try JSONValue.parse(#"{"id":"w-9","kind":"mail","subject":"Latency","seat":"Engine","state":"closed"}"#)
        let plugin = FakeInboxPlugin(["send": started, "close": closed])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        inbox.closeAfterSending = true
        inbox.drafts.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: "Latency", text: "FYI: fixed."))
        #expect(await inbox.write(client: client))
        let calls = await plugin.calls
        #expect(calls == [
            .init(method: "send", input: ["seat": "Engine", "subject": "Latency",
                                          "text": .string("FYI: fixed.\n\n" + Self.closingLine), "delivery": "steer"]),
            .init(method: "close", input: ["id": "w-9"]),
        ])
        #expect(inbox.open?.state == .closed)
        #expect(inbox.drafts.newMessage.isEmpty)
    }

    /// A transport whose `close` fails while everything else answers.
    actor CloseFailsPlugin: InboxTransport {
        private(set) var calls: [String] = []
        let conversation: JSONValue
        init(_ conversation: JSONValue) { self.conversation = conversation }
        func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
            calls.append(method)
            if method == "close" { throw HostStore.ActionError.rejected("close failed") }
            return conversation
        }
    }

    @Test func aFailedCloseKeepsTheSentMessageAndDoesNotResend() async throws {
        let plugin = CloseFailsPlugin(try JSONValue.parse(InboxRecordTests.card))
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        await inbox.select("w-7", client: client)
        inbox.closeAfterSending = true
        inbox.drafts.setReply("Thanks, done.", for: "w-7")
        // The send went through, so the reply box empties and nothing is sent again.
        #expect(await inbox.reply(client: client))
        #expect(await plugin.calls == ["get", "send", "close"])
        #expect(inbox.drafts.reply("w-7").isEmpty)
        // The conversation stays open with the error shown.
        #expect(inbox.open?.state == .waitingOnYou)
        #expect(inbox.lastError?.contains("close failed") == true)
        #expect(!inbox.closeAfterSending)
    }

    // MARK: Card questions

    static func message(_ id: String, from: String, options: Int = 0, answer: Int? = nil) -> JSONValue {
        var raw: [String: JSONValue] = ["id": .string(id), "from": .string(from), "text": .string("text " + id)]
        if options > 0 { raw["options"] = .array((1...options).map { ["n": .number(Double($0)), "text": .string("option \($0)")] }) }
        if let answer { raw["answer"] = .number(Double(answer)) }
        return .object(raw)
    }

    static func card(_ messages: [JSONValue]) -> InboxConversation {
        InboxConversation(.object(["id": "w-7", "kind": "card", "subject": "s", "seat": "Ustad", "state": "waiting_on_you",
                                   "messages": .array(messages)]))!
    }

    @Test func aCardsQuestionIsOpenUntilHeAnswersOrReplies() {
        // A question nobody has answered: its buttons show.
        #expect(openCardQuestion(Self.card([Self.message("m-1", from: "Ustad", options: 3)]))?.id == "m-1")

        // w-7 as the plugin holds it: the card, then he replied in plain mail and the seat answered him. The
        // conversation is mail now, with no buttons.
        let w7 = Self.card([Self.message("m-1", from: "Ustad", options: 3), Self.message("m-2", from: "ryaan"),
                            Self.message("m-3", from: "Ustad"), Self.message("m-4", from: "ryaan"),
                            Self.message("m-5", from: "Ustad")])
        #expect(openCardQuestion(w7) == nil)
        #expect(cardOption(1, in: w7) == nil)

        // An answered card, then the seat's plain reply: no buttons, and his answering message shows his choice.
        let answered = Self.card([Self.message("m-1", from: "Ustad", options: 3), Self.message("m-2", from: "ryaan", answer: 2),
                                  Self.message("m-3", from: "Ustad")])
        #expect(openCardQuestion(answered) == nil)
        #expect(answeredOptions(answered)[answered.messages[1].id]?.text == "option 2")

        // A health read or other non-seat sender after the card does not close it.
        let read = Self.card([Self.message("m-1", from: "Ustad", options: 2), Self.message("m-2", from: "Health read")])
        #expect(openCardQuestion(read)?.id == "m-1")

        // New options from a later seat message bring the buttons back; the earlier answer still shows its own choice.
        let again = Self.card([Self.message("m-1", from: "Ustad", options: 3), Self.message("m-2", from: "ryaan", answer: 2),
                               Self.message("m-3", from: "Ustad", options: 2)])
        #expect(openCardQuestion(again)?.id == "m-3")
        #expect(cardOption(2, in: again)?.text == "option 2")
        #expect(cardOption(3, in: again) == nil)
        #expect(answeredOptions(again)[again.messages[1].id]?.text == "option 2")
    }

    // MARK: Delivery marks

    @Test func hisMessagesCarryAReceiptOnlyWhenThePluginSendsOne() throws {
        func receipt(_ json: String) throws -> InboxReceipt? {
            try #require(InboxMessage(try JSONValue.parse(json))).receipt
        }
        // Absent: a message stored before the field existed, and the live plugin today. No mark.
        #expect(try receipt(#"{"id":"m-1","from":"ryaan","text":"x"}"#) == nil)
        // Null: the daemon holds it for the seat's turn to end.
        #expect(try receipt(#"{"id":"m-1","from":"ryaan","text":"x","deliveredAt":null}"#) == .waiting)
        // A time: it entered the seat's session then.
        #expect(try receipt(#"{"id":"m-1","from":"ryaan","text":"x","deliveredAt":"2026-12-04T09:51:52.000Z"}"#)
                == .seen(Date(timeIntervalSince1970: 1_796_377_912)))
    }

    @Test func thePollRefreshesAReceipt() async throws {
        func conversation(_ delivered: JSONValue, updated: String) -> JSONValue {
            ["id": "w-1", "kind": "mail", "subject": "s", "seat": "Engine", "state": "waiting_on_seat", "updatedAt": .string(updated),
             "messages": [["id": "m-1", "from": "ryaan", "text": "hi", "delivery": "queue", "deliveredAt": delivered]]]
        }
        func list(updated: String) -> JSONValue {
            ["conversations": [["id": "w-1", "kind": "mail", "subject": "s", "seat": "Engine", "state": "waiting_on_seat",
                                "updatedAt": .string(updated)]], "seats": []]
        }
        let waiting = FakeInboxPlugin(["list": list(updated: "2026-12-04T09:00:00Z"),
                                       "get": conversation(.null, updated: "2026-12-04T09:00:00Z")])
        let inbox = Self.makeInbox()
        await inbox.refresh(target: "winbox", client: InboxClient(transport: waiting))
        await inbox.select("w-1", client: InboxClient(transport: waiting))
        #expect(inbox.open?.messages.first?.receipt == .waiting)

        let seen = FakeInboxPlugin(["list": list(updated: "2026-12-04T09:01:00Z"),
                                    "get": conversation("2026-12-04T09:01:00Z", updated: "2026-12-04T09:01:00Z")])
        await inbox.refresh(target: "winbox", client: InboxClient(transport: seen))
        #expect(inbox.open?.messages.first?.receipt == .seen(Date(timeIntervalSince1970: 1_796_374_860)))
    }

    @Test func messageTextIsParsedOnceWhenItArrives() async throws {
        func conversation(_ messages: [JSONValue]) -> JSONValue {
            ["id": "w-1", "kind": "mail", "subject": "s", "seat": "Engine", "state": "waiting_on_you", "messages": .array(messages)]
        }
        let first: JSONValue = ["id": "m-1", "from": "Engine", "text": "Run **bin/check** first"]
        let second: JSONValue = ["id": "m-2", "from": "ryaan", "text": "`done`"]
        let inbox = Self.makeInbox()
        await inbox.select("w-1", client: InboxClient(transport: FakeInboxPlugin(["get": conversation([first])])))
        #expect(inbox.openText["m-1"].map { String($0.characters) } == "Run bin/check first")

        // A new message is parsed; the one already shown keeps its parsed text.
        let parsedBefore = inbox.openText["m-1"]
        await inbox.select("w-1", client: InboxClient(transport: FakeInboxPlugin(["get": conversation([first, second])])))
        #expect(inbox.openText["m-1"] == parsedBefore)
        #expect(inbox.openText["m-2"].map { String($0.characters) } == "done")

        // Another conversation starts from nothing.
        await inbox.select("w-7", client: InboxClient(transport: FakeInboxPlugin(["get": try JSONValue.parse(InboxRecordTests.card)])))
        #expect(Set(inbox.openText.keys) == ["m-1"])
        #expect(inbox.openText["m-1"].map { String($0.characters) } == "An athlete skips a whole week.")
    }

    // MARK: The poll

    @Test func aPollThatReturnsTheSameListAssignsNothing() async throws {
        let plugin = FakeInboxPlugin(["list": Self.listJSON([("w-1", "waiting_on_you")])])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        await inbox.refresh(target: "winbox", client: client)

        nonisolated(unsafe) var changed = false
        withObservationTracking {
            _ = inbox.list
            _ = inbox.hostId
            _ = inbox.lastError
            _ = inbox.open
        } onChange: { changed = true }
        await inbox.refresh(target: "winbox", client: client)
        #expect(!changed)
        #expect(inbox.list.conversations.map(\.id) == ["w-1"])
    }

    // MARK: Drafts

    @Test func aReplyDraftIsKeptAcrossSwitchingConversations() async throws {
        let plugin = FakeInboxPlugin(["get": try JSONValue.parse(InboxRecordTests.card)])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        await inbox.select("w-7", client: client)
        inbox.drafts.setReply("half a thought", for: "w-7")
        #expect(inbox.drafts.conversationsWithDrafts == ["w-7"])

        inbox.selection = .write
        inbox.drafts.setReply("another", for: "w-2")
        await inbox.select("w-7", client: client)
        #expect(inbox.drafts.reply("w-7") == "half a thought")
        #expect(inbox.drafts.reply("w-2") == "another")

        // Emptying the box drops the draft and its mark; blank space alone keeps the text but shows no mark.
        inbox.drafts.setReply("", for: "w-2")
        inbox.drafts.setReply("  \n", for: "w-3")
        #expect(inbox.drafts.replies["w-2"] == nil)
        #expect(inbox.drafts.reply("w-3") == "  \n")
        #expect(inbox.drafts.conversationsWithDrafts == ["w-7"])
    }

    @Test func draftsSurviveANewStore() {
        let defaults = Self.freshDefaults()
        let first = InboxDrafts(defaults: defaults)
        first.setReply("half a thought", for: "w-7")
        first.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: "Latency", text: "where are we"))

        // A relaunch reads the same preferences.
        let relaunched = InboxDrafts(defaults: defaults)
        #expect(relaunched.reply("w-7") == "half a thought")
        #expect(relaunched.conversationsWithDrafts == ["w-7"])
        #expect(relaunched.newMessage == InboxNewMessageDraft(seat: "Engine", subject: "Latency", text: "where are we"))

        // Emptying every field of the form drops its draft.
        relaunched.setNewMessage(InboxNewMessageDraft())
        #expect(InboxDrafts(defaults: defaults).newMessage.isEmpty)
    }

    @Test func aSendClearsItsDraftAndAFailedOneKeepsIt() async throws {
        let card = try JSONValue.parse(InboxRecordTests.card)
        let defaults = Self.freshDefaults()
        let plugin = FakeInboxPlugin(["get": card, "send": card])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox(defaults)
        await inbox.select("w-7", client: client)

        inbox.drafts.setReply("sent soon", for: "w-7")
        await plugin.setFailing(true)
        #expect(!(await inbox.reply(client: client)))
        #expect(InboxDrafts(defaults: defaults).reply("w-7") == "sent soon")

        await plugin.setFailing(false)
        #expect(await inbox.reply(client: client))
        #expect(inbox.drafts.reply("w-7").isEmpty)
        #expect(inbox.drafts.conversationsWithDrafts.isEmpty)
        #expect(InboxDrafts(defaults: defaults).reply("w-7").isEmpty)

        inbox.drafts.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: "s", text: "t"))
        #expect(await inbox.write(client: client))
        #expect(InboxDrafts(defaults: defaults).newMessage.isEmpty)
    }

    @Test func discussionsDefaultToFableAtHigh() {
        let providers: [JSONValue] = [
            ["provider": "codex", "models": [["id": "gpt-6.2-sol", "label": "Sol 6.2"]]],
            ["provider": "claude", "models": [
                ["id": "claude-opus-5-5", "label": "Opus 5.5", "isDefault": true,
                 "thinkingOptions": [["id": "medium"], ["id": "high"]]],
                ["id": "claude-fable-5-2", "label": "Fable 5.2",
                 "thinkingOptions": [["id": "low"], ["id": "high"], ["id": "max"]]],
            ]],
        ]
        #expect(DiscussChoice.defaultChoice(providers: providers) == DiscussChoice(provider: "claude", model: "claude-fable-5-2", thinking: "high"))
        // Without Fable the provider's own default model and thinking apply.
        #expect(DiscussChoice.defaultChoice(providers: []) == DiscussChoice(provider: "claude", model: nil, thinking: nil))
    }

    @Test func discussionsStartInTheSeatsPermissionModeWhenOffered() {
        let providers: [JSONValue] = [
            ["provider": "claude", "defaultModeId": "default",
             "modes": [["id": "default"], ["id": "acceptEdits"], ["id": "bypassPermissions"]]],
            ["provider": "codex", "modes": [["id": "auto"], ["id": "full-access"]]],
        ]
        #expect(discussionMode(providers: providers, provider: "claude") == "bypassPermissions")
        // A provider without it starts in its own default.
        #expect(discussionMode(providers: providers, provider: "codex") == nil)
        #expect(discussionMode(providers: [], provider: "claude") == nil)
    }

    @Test func closingADiscussionReachesItsRunningWorkersOnEveryHost() {
        func child(_ id: String, of parent: String, _ status: AgentStatus, parentServer: String? = nil) -> ChildSessionSummary {
            ChildSessionSummary(id: id, parentAgentId: parent, parentServerId: parentServer, status: status,
                                bucket: status == .running ? .running : .done)
        }
        let hosts = [
            SessionChildren.HostSummaries(serverId: "winbox", summaries: [
                child("w1", of: "disc", .running),
                child("w2", of: "disc", .closed),
                child("w2a", of: "w2", .running),
                child("w1a", of: "w1", .running),
                child("w3", of: "disc", .running),
                child("other", of: "engine", .running),
            ], pendingArchive: ["w3"]),
            SessionChildren.HostSummaries(serverId: "mac", summaries: [
                child("m1", of: "disc", .running, parentServer: "winbox"),
                // Same parent id on another host's own session: not this discussion's.
                child("m2", of: "disc", .running),
            ], pendingArchive: []),
        ]
        let refs = runningDescendants(of: AgentRef(serverId: "winbox", agentId: "disc"), in: hosts)
        // Each worker comes before its parent; the finished one is skipped but its running worker is not;
        // one already being archived, another session's workers and another host's same-named parent are left out.
        #expect(refs.map { $0.serverId + "|" + $0.agentId } == ["mac|m1", "winbox|w1a", "winbox|w1", "winbox|w2a"])
        #expect(runningDescendants(of: AgentRef(serverId: "winbox", agentId: "none"), in: hosts).isEmpty)
    }

    @Test func resolvesMessageFilesAgainstTheSeatsDirectory() {
        #expect(inboxFilePath("docs/plans/a/STATUS.md", base: "/home/ryaan/dev/sa") == ("/home/ryaan/dev/sa/docs/plans/a/STATUS.md", nil))
        #expect(inboxFilePath("./src/x.ts:42", base: "/w/") == ("/w/src/x.ts", 42))
        #expect(inboxFilePath("/abs/file.md", base: "/w") == ("/abs/file.md", nil))
        #expect(inboxFilePath("notes.md", base: nil) == ("notes.md", nil))
    }

    @Test func commandNWritesANewMessageOnlyWithTheInboxInFront() async throws {
        let model = AppModel(testHosts: [])
        // Without the inbox it starts a new chat, as before.
        model.destination = .inbox
        #expect(model.newItemAction == .newChat)

        let plugin = FakeInboxPlugin(["list": Self.listJSON([("w-1", "waiting_on_you")])])
        await model.inbox.refresh(target: "winbox", client: InboxClient(transport: plugin))
        #expect(model.newItemAction == .newMessage)
        model.inbox.selection = .conversation("w-1")
        model.performNewItem()
        #expect(model.destination == .inbox)
        #expect(model.inbox.selection == .write)
        #expect(model.inbox.newMessageRequests == 1)
        // A second press while the form is shown asks for its first field again.
        model.performNewItem()
        #expect(model.inbox.newMessageRequests == 2)

        // Anywhere else it starts a new chat and leaves the inbox alone.
        model.destination = .history
        #expect(model.newItemAction == .newChat)
        model.performNewItem()
        #expect(model.destination == .newChat)
        #expect(model.inbox.newMessageRequests == 2)
    }

    @Test func tabWalksTheNewMessageFormInVisualOrder() {
        let all = InboxTabOrder.write(canSend: true, canDiscuss: true)
        #expect(all == [.to, .subject, .text, .send, .delivery, .closeAfterSending, .discuss])
        // Disabled buttons are skipped; the pop-ups, the checkbox and text are always reachable.
        #expect(InboxTabOrder.write(canSend: false, canDiscuss: false) == [.to, .subject, .text, .delivery, .closeAfterSending])

        var focus: InboxFocus? = nil
        var walked: [InboxFocus] = []
        for _ in 0..<8 {
            focus = InboxTabOrder.next(after: focus, in: all, backward: false)
            walked.append(focus!)
        }
        // Tab goes round and back to To.
        #expect(walked == [.to, .subject, .text, .send, .delivery, .closeAfterSending, .discuss, .to])
        #expect(InboxTabOrder.next(after: .to, in: all, backward: true) == .discuss)
        #expect(InboxTabOrder.next(after: .text, in: all, backward: true) == .subject)
        // From outside the order, Tab starts at the first control and Shift+Tab at the last.
        #expect(InboxTabOrder.next(after: nil, in: all, backward: true) == .discuss)
        #expect(InboxTabOrder.next(after: .done, in: all, backward: false) == .to)
    }

    @Test func tabWalksAConversationAndACardInVisualOrder() {
        #expect(InboxTabOrder.conversation(options: [], canAnswer: true, canSend: true, canClose: true)
                == [.text, .send, .delivery, .closeAfterSending, .discuss, .done])
        // A closed conversation has no Done; an empty reply cannot be sent.
        #expect(InboxTabOrder.conversation(options: [], canAnswer: true, canSend: false, canClose: false)
                == [.text, .delivery, .closeAfterSending, .discuss])
        let card = InboxTabOrder.conversation(options: [1, 2, 3], canAnswer: true, canSend: true, canClose: true)
        #expect(card == [.option(1), .option(2), .option(3), .text, .send, .delivery, .closeAfterSending, .discuss, .done])
        // From nothing focused, Tab goes to the first option.
        #expect(InboxTabOrder.next(after: nil, in: card, backward: false) == .option(1))
        #expect(InboxTabOrder.next(after: .done, in: card, backward: false) == .option(1))
        #expect(InboxTabOrder.next(after: .option(1), in: card, backward: true) == .done)
        // While a call is in flight the answer buttons are disabled and skipped.
        #expect(InboxTabOrder.conversation(options: [1, 2], canAnswer: false, canSend: false, canClose: false)
                == [.text, .delivery, .closeAfterSending, .discuss])
    }

    @Test func arrowsAndSpaceCycleAFocusedPopUp() {
        let seats = ["", "Engine", "App"]
        #expect(cycledChoice(seats, from: "", by: 1) == "Engine")
        #expect(cycledChoice(seats, from: "App", by: 1) == "")
        #expect(cycledChoice(seats, from: "", by: -1) == "App")
        #expect(cycledChoice(InboxDelivery.allCases, from: .steer, by: 1) == .queue)
        #expect(cycledChoice(InboxDelivery.allCases, from: .steer, by: -1) == .interrupt)
        // A seat that left the list starts again at the first choice.
        #expect(cycledChoice(seats, from: "Gone", by: 1) == "")
    }
}
