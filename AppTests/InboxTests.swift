import AppKit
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

    @Test func keepsEvidenceWithItsOptionAndNumbersPlainChoicesByPosition() throws {
        let message = try #require(InboxMessage([
            "id": "q", "from": "Design", "files": ["/overview.md"],
            "options": ["Wait", ["n": 2, "text": "Ship", "note": "Less time to test.",
                                 "files": ["/preview.PNG", "/report.md"]]]
        ]))
        #expect(message.files == ["/overview.md"])
        #expect(message.options == [
            InboxOption(n: 1, text: "Wait"),
            InboxOption(n: 2, text: "Ship", note: "Less time to test.", files: ["/preview.PNG", "/report.md"])
        ])
    }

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
        #expect(c.progressLabel == nil)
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

    @Test(arguments: [
        ("Answered", "已回答"),
        ("Landed · planned", "已落实 · 已安排"),
        ("Landed · no change needed", "已落实 · 无需改动"),
        ("Built", "已实现"),
    ])
    func decodesProgressLabels(english: String, chinese: String) throws {
        let summary: JSONValue = ["id": "card", "kind": "card", "state": "closed", "progress": .string(english)]
        let list = try #require(InboxList(["conversations": .array([summary])]))
        let label = try #require(list.conversations.first?.progressLabel)
        #expect([english, chinese].contains(label))
    }

    @Test func decodesTheAddresseeAndDefaultsOlderConversationsToTheOwner() throws {
        let card = try #require(JSONValue.parse(Self.card).objectValue)
        for recipient in [nil, SAInbox.ownerSender, "both", Self.coFounderRecipient] {
            var raw = card
            raw["to"] = recipient.map(JSONValue.string)
            let conversation = try #require(InboxConversation(.object(raw)))
            #expect(conversation.to == (recipient ?? SAInbox.ownerSender))
            #expect(conversation.isForCoFounderOnly == (recipient == Self.coFounderRecipient))
            #expect(conversation.needsAnswer == (recipient != Self.coFounderRecipient))
        }
    }

    @Test func anExplicitNeedsAnswerFlagOverridesTheInboxStateInConversationDetails() throws {
        var raw = try #require(JSONValue.parse(Self.card).objectValue)
        raw["needsAnswer"] = false
        let conversation = try #require(InboxConversation(.object(raw)))
        #expect(conversation.isWaitingOnOwner)
        #expect(!conversation.needsAnswer)
        #expect(!conversation.messages.isEmpty)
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
            #expect(c.needsAnswer == (state == .waitingOnYou))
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
          "seats": [ { "name": "Engine", "agentId": "e", "coordinatorAgentId": "dispatch" },
                     { "name": "App", "agentId": "a" }, { "name": "Ustad", "agentId": "u" } ] }
        """)))
        #expect(list.conversations.map(\.id) == ["w-2", "w-1"])
        #expect(list.seats == [InboxSeat(name: "Engine", agentId: "e", coordinatorAgentId: "dispatch"),
                               InboxSeat(name: "App", agentId: "a"), InboxSeat(name: "Ustad", agentId: "u")])
        #expect(InboxList(try JSONValue.parse(#"{"seats":[]}"#)) == nil)
    }

    @Test func replacementsAreWholeRawRowsInServerOrder() throws {
        let full: JSONValue = ["kind": "full", "token": "a", "seats": [["name": "App"]],
            "conversations": [["id": "x", "state": "closed", "unreadMessageId": "m"],
                              ["id": "gone"], ["id": "future", "state": "unknown"]]]
        let a = try #require(InboxServed.merge(full, after: nil))
        #expect(InboxServed.merge(["kind": "unchanged", "token": "a"], after: a) === a)
        let b = try #require(InboxServed.merge(["kind": "changed", "token": "b", "order": ["future", "x"],
            "changed": [["id": "x", "state": "closed"]]], after: a))
        #expect(b.rows == [a.rows[2], ["id": "x", "state": "closed"]])
        #expect(b.list.conversations.first?.unreadMessageId == nil)
        #expect(b.seats == a.seats)
        let c = try #require(InboxServed.merge(["kind": "changed", "token": "c", "order": ["x"],
            "changed": [], "seats": []], after: b))
        #expect(c.seats.isEmpty)
        #expect(a.list.conversations.first?.unreadMessageId == "m")
    }

    @Test func malformedRepliesRetryOnceWithoutABase() async throws {
        let base = try #require(InboxServed(token: "a", rows: [["id": "x", "state": "closed"]], seats: []))
        let invalid: [JSONValue] = [
            ["kind": "other", "token": "b", "conversations": [], "seats": []],
            ["kind": "unchanged", "token": "b"],
            ["kind": "full", "token": "b", "conversations": [["id": "x"], ["id": "x"]], "seats": []],
            ["kind": "changed", "token": "b", "order": ["x", "x"], "changed": []],
            ["kind": "changed", "token": "b", "order": ["y"], "changed": []],
            ["kind": "changed", "token": "b", "order": [], "changed": [["id": "x"]]],
            ["kind": "changed", "token": "b", "order": ["x"], "changed": [["id": "x"], ["id": "x"]]]
        ]
        for output in invalid {
            let plugin = FakeInboxPlugin(["list": output])
            let client = InboxClient(transport: plugin)
            await #expect(throws: InboxError.invalidResponse("list")) {
                try await client.list(all: true, after: base, timeout: .seconds(60))
            }
            #expect(await plugin.calls.map(\.input) == [["all": true, "since": "a"], ["all": true, "since": ""]])
        }
    }

    @Test func callsThePluginMethodsWithTheirInputs() async throws {
        let conversation = try JSONValue.parse(Self.card)
        let plugin = FakeInboxPlugin([
            "list": try JSONValue.parse(#"{"conversations":[],"seats":[]}"#),
            "get": conversation, "send": conversation, "answer": conversation, "close": conversation,
        ])
        let client = InboxClient(transport: plugin)
        _ = try await client.list(all: false, after: nil, timeout: .seconds(15))
        _ = try await client.get("w-7")
        _ = try await client.send("w-7", text: "hi", delivery: .steer)
        _ = try await client.write(seat: "Engine", subject: "Latency", text: "where are we?", delivery: .queue)
        _ = try await client.answer("w-7", option: 2, note: "and tell Engine", delivery: .queue)
        _ = try await client.answer("w-7", option: 1, note: nil, delivery: .interrupt)
        _ = try await client.close("w-7")
        let calls = await plugin.calls
        #expect(calls == [
            .init(method: "list", input: ["all": false, "since": ""]),
            .init(method: "get", input: ["id": "w-7"]),
            .init(method: "send", input: ["id": "w-7", "text": "hi", "delivery": "steer"]),
            .init(method: "send", input: ["seat": "Engine", "subject": "Latency", "text": "where are we?", "delivery": "queue"]),
            .init(method: "answer", input: ["id": "w-7", "option": 2, "text": "and tell Engine", "delivery": "queue"]),
            .init(method: "answer", input: ["id": "w-7", "option": 1, "delivery": "interrupt"]),
            .init(method: "close", input: ["id": "w-7"]),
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

    private func loadRecipient(_ inbox: InboxModel) async {
        let plugin = FakeInboxPlugin(["list": ["conversations": [], "seats": [
            ["name": "Engine", "agentId": "engine", "assignmentId": "engine", "state": "active"]
        ]]])
        await inbox.refresh(target: "host", client: InboxClient(transport: plugin))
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
        ], prompts: [])
        #expect(groups.waitingOnYou.map(\.id) == ["w-4", "w-2"])
        // There is no waiting-on-seat group: those conversations are in Archive with the closed ones.
        #expect(groups.archive.map(\.id) == ["w-5", "w-3", "w-1"])
        #expect(groups.waitingCount == 2)
    }

    @Test func archiveListsClosedAndWaitingOnSeatNewestFirstAndNoResponseKeepsHisUnansweredMail() throws {
        func card(_ id: String, _ state: String, updated: String) throws -> InboxConversation {
            try #require(InboxConversation(.object(["id": .string(id), "kind": "card", "seat": "Engine", "state": .string(state),
                                                    "updatedAt": .string(updated)])))
        }
        let conversations = [
            Self.conversation("mail-closed", "closed", updated: "2026-12-03T10:00:00Z"),
            Self.conversation("mail-sent", "waiting_on_seat", updated: "2026-12-03T12:00:00Z"),
            try card("card-sent", "waiting_on_seat", updated: "2026-12-03T13:00:00Z"),
            Self.conversation("mail-older-sent", "waiting_on_seat", updated: "2026-12-03T09:00:00Z"),
            try card("card-closed", "closed", updated: "2026-12-03T11:00:00Z"),
            Self.conversation("mail-open", "waiting_on_you", updated: "2026-12-03T14:00:00Z"),
        ]
        let groups = InboxGroups.make(conversations: conversations, prompts: [])

        // The inbox holds only what waits on him.
        let inbox = InboxIndex.make(groups, done: false, filter: "")
        #expect(inbox.ids == ["c:mail-open"])

        // Archive: every closed conversation and every one waiting on a seat, newest first.
        let all = InboxIndex.make(groups, done: true, archiveFilter: .all, filter: "")
        #expect(all.ids == ["c:card-sent", "c:mail-sent", "c:card-closed", "c:mail-closed", "c:mail-older-sent"])
        #expect(all.withCoFounder.isEmpty)

        // No response: mail waiting on a seat, his message last. Cards are left out, and so is closed mail, whose last
        // writer the list does not say.
        let noResponse = InboxIndex.make(groups, done: true, archiveFilter: .noResponse, filter: "")
        #expect(noResponse.ids == ["c:mail-sent", "c:mail-older-sent"])
        // The text filter narrows it further.
        #expect(InboxIndex.make(groups, done: true, archiveFilter: .noResponse, filter: "older").ids == ["c:mail-older-sent"])
        // The filter has no effect on the inbox.
        #expect(InboxIndex.make(groups, done: false, archiveFilter: .noResponse, filter: "") == inbox)
    }

    @Test func theSidebarCountIsTheConversationsWaitingOnHim() async throws {
        let inbox = Self.makeInbox()
        let plugin = FakeInboxPlugin(["list": Self.listJSON([("w-3", "waiting_on_you"), ("w-2", "waiting_on_seat"),
                                                             ("w-1", "waiting_on_you"), ("w-0", "closed")])])
        await inbox.refresh(target: "winbox", client: InboxClient(transport: plugin))
        #expect(inbox.waitingCount == 2)
        let prompt = InboxPrompt(ref: AgentRef(serverId: "mac", agentId: "x"), sessionTitle: "t", hostLabel: "Mac", request: "Bash", count: 1)
        let groups = InboxGroups.make(conversations: inbox.list.conversations, prompts: [prompt])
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
        let groups = InboxGroups.make(conversations: conversations, prompts: [])
        #expect(inbox.waitingCount == 2)
        #expect(groups.waitingCount == 2)
        #expect(groups.waitingOnYou.map(\.id) == ["shared", "legacy"])
        #expect(SeatsPage.mail(seat: "Engine", conversations: conversations).waitingOnYou.map(\.id) == ["shared", "legacy"])
    }

    @Test func aSeatFollowUpStaysInTheInboxWithoutCountingAsAnUnansweredQuestion() async throws {
        let question: JSONValue = ["id": "question", "kind": "card", "seat": "Engine", "state": "waiting_on_you",
                                   "needsAnswer": true, "to": "both"]
        let sent: JSONValue = ["id": "sent", "seat": "Engine", "state": "waiting_on_seat",
                               "needsAnswer": false, "updatedAt": "2026-12-03T10:00:00Z"]
        let followUp: JSONValue = ["id": "sent", "seat": "Engine", "state": "waiting_on_you",
                                   "needsAnswer": false, "updatedAt": "2026-12-03T11:00:00Z"]
        let otherSent: JSONValue = ["id": "other-sent", "seat": "Engine", "state": "waiting_on_seat",
                                    "needsAnswer": false]
        let plugin = FakeInboxPlugin(["list": ["conversations": .array([sent, question, otherSent])]])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        await inbox.refresh(target: "host", client: client)
        let previous = inbox.list
        let sentAt = try #require(previous.conversations.first?.updatedAt)

        await plugin.set("list", ["conversations": .array([followUp, question, otherSent])])
        await inbox.refresh(target: "host", client: client)

        let groups = Self.groups(inbox)
        #expect(groups.waitingCount == 1)
        #expect(inbox.waitingCount == 1)
        #expect(groups.waitingOnYou.map(\.id) == ["sent", "question"])
        #expect(InboxIndex.make(groups, done: false, filter: "").rows.first { $0.id == "c:sent" }?.waitingOnYou == true)
        #expect(InboxModel.newlyWaiting(inbox.list, since: previous).map(\.id) == ["sent"])
        #expect(InboxModel.stillKept(["sent": sentAt], in: inbox.list).isEmpty)

        let mail = SeatsPage.mail(seat: "Engine", conversations: inbox.list.conversations)
        #expect(mail.waitingOnYou.map(\.id) == ["question"])
        #expect(mail.waitingOnSeat.map(\.id) == ["other-sent"])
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

    @Test func everySendJoinsTheTurn() async throws {
        let conversation = try JSONValue.parse(InboxRecordTests.card)
        let plugin = FakeInboxPlugin(["get": conversation, "send": conversation])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        await inbox.select("w-7", client: client)
        #expect(inbox.open?.id == "w-7")

        inbox.drafts.setReply("where are we?", for: "w-7")
        #expect(await inbox.reply(.archiving, client: client))
        await loadRecipient(inbox)
        inbox.drafts.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: " Latency ", text: "where?"))
        #expect(await inbox.write(.archiving, client: client))

        // A send the plugin refuses keeps his text for the retry and counts no send.
        await inbox.select("w-7", client: client)
        let sends = inbox.sends
        await plugin.setFailing(true)
        inbox.drafts.setReply("again", for: "w-7")
        #expect(!(await inbox.reply(.archiving, client: client)))
        #expect(inbox.drafts.reply("w-7") == "again")
        #expect(inbox.sends == sends)

        let sent = await plugin.calls.filter { $0.method == "send" }
        #expect(sent.map { $0.input["delivery"] } == ["steer", "steer", "steer"])
        #expect(sent[0].input == ["id": "w-7", "text": "where are we?", "delivery": "steer"])
        #expect(sent[1].input == ["seat": "Engine", "subject": "Latency", "text": "where?", "delivery": "steer"])
        #expect(await plugin.calls.allSatisfy { $0.method != "close" })
    }

    @Test func aSendLeavesTheConversationInArchiveUnderNoResponseUntilHeArchivesIt() async throws {
        let waiting = try JSONValue.parse(#"{"id":"w-7","kind":"mail","subject":"s","seat":"App","state":"waiting_on_seat"}"#)
        let closed = try JSONValue.parse(#"{"id":"w-7","kind":"mail","subject":"s","seat":"App","state":"closed"}"#)
        let plugin = FakeInboxPlugin(["get": waiting, "send": waiting, "close": closed])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        await inbox.select("w-7", client: client)
        inbox.drafts.setReply("Thanks, done.\n\n", for: "w-7")
        #expect(await inbox.reply(.archiving, client: client))

        // His text as typed and nothing else: the plugin's waiting_on_seat is what moves it to Archive.
        #expect(await plugin.calls.filter { $0.method != "get" } == [
            .init(method: "send", input: ["id": "w-7", "text": "Thanks, done.\n\n", "delivery": "steer"]),
        ])
        #expect(inbox.sends == 1)
        #expect(inbox.selection == nil)
        #expect(inbox.open == nil)
        #expect(inbox.lastError == nil)
        #expect(inbox.drafts.reply("w-7").isEmpty)
        let groups = InboxGroups.make(conversations: inbox.list.conversations, prompts: [])
        #expect(groups.archive.map(\.id) == ["w-7"])
        #expect(groups.waitingOnYou.isEmpty)
        #expect(InboxIndex.make(groups, done: true, archiveFilter: .noResponse, filter: "").ids == ["c:w-7"])

        // Archiving it closes it, which takes it off No response; All still lists it.
        await inbox.select("w-7", client: client)
        #expect(await inbox.close(client: client))
        let archived = InboxGroups.make(conversations: inbox.list.conversations, prompts: [])
        #expect(InboxIndex.make(archived, done: true, archiveFilter: .noResponse, filter: "").ids.isEmpty)
        #expect(InboxIndex.make(archived, done: true, archiveFilter: .all, filter: "").ids == ["c:w-7"])
    }

    @Test func aNewMessageIsSentToArchive() async throws {
        let started = try JSONValue.parse(#"{"id":"w-9","kind":"mail","subject":"Latency","seat":"Engine","state":"waiting_on_seat"}"#)
        let plugin = FakeInboxPlugin(["send": started])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        inbox.selection = .write
        await loadRecipient(inbox)
        inbox.drafts.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: "Latency", text: "FYI: fixed."))
        #expect(await inbox.write(.archiving, client: client))
        #expect(await plugin.calls == [
            .init(method: "send", input: ["seat": "Engine", "subject": "Latency", "text": "FYI: fixed.", "delivery": "steer"]),
        ])
        #expect(inbox.selection == nil)
        #expect(inbox.drafts.newMessage.isEmpty)
        #expect(inbox.list.conversations.first?.state == .waitingOnSeat)
        #expect(inbox.kept.isEmpty)
        #expect(inbox.replyFocusPending == nil)
    }

    // MARK: Command-Return: a send that keeps its conversation

    /// The store reading the index plugin's list, with `id` open in the reader.
    static func reading(_ id: String, _ plugin: IndexInboxPlugin) async -> (InboxModel, InboxClient) {
        let client = InboxClient(transport: plugin)
        let inbox = makeInbox()
        await inbox.refresh(target: "winbox", client: client)
        await inbox.select(id, client: client)
        return (inbox, client)
    }

    static func groups(_ inbox: InboxModel) -> InboxGroups {
        InboxGroups.make(conversations: inbox.list.conversations, prompts: [], kept: Set(inbox.kept.keys))
    }

    @Test func aKeepingReplyStaysInTheReaderAndTheInboxUntilAReturnSend() async throws {
        let plugin = InboxNavigationTests.plugin()
        let (inbox, client) = await Self.reading("a", plugin)
        #expect(Self.groups(inbox).waitingCount == 2)

        inbox.drafts.setReply("first", for: "a")
        #expect(await inbox.reply(.keeping, client: client))

        // The same call a Return send makes; the plugin files the mail as waiting on its seat.
        #expect(await plugin.calls.filter { $0.method == "send" }.map(\.input) == [["id": "a", "text": "first", "delivery": "steer"]])
        #expect(inbox.list.conversations.first { $0.id == "a" }?.state == .waitingOnSeat)
        // The reader stays on it with his message shown, the box is empty, and the conversation stays in the inbox,
        // where it does not count as waiting on him.
        #expect(inbox.sends == 1)
        #expect(inbox.lastSendKind == .keeping)
        #expect(inbox.selection == .conversation("a"))
        #expect(inbox.open?.messages.last?.text == "first")
        #expect(inbox.drafts.reply("a") == "")
        #expect(inbox.lastError == nil)
        #expect(inbox.kept.keys.sorted() == ["a"])
        #expect(inbox.replyFocusPending == nil)
        var groups = Self.groups(inbox)
        #expect(groups.waitingOnYou.map(\.id).sorted() == ["a", "b"])
        #expect(!groups.archive.map(\.id).contains("a"))
        #expect(groups.waitingCount == 1)
        #expect(inbox.waitingCount == 1)
        let index = InboxIndex.make(groups, done: false, filter: "")
        #expect(index.ids == ["c:b", "c:a", "c:d", "c:c"])
        #expect(index.rows.first { $0.id == "c:a" }?.waitingOnYou == false)
        #expect(InboxIndex.make(groups, done: true, archiveFilter: .noResponse, filter: "").ids.isEmpty)

        // A poll keeps it there, and a second Command-Return send goes from the same reader.
        await inbox.refresh(target: "winbox", client: client)
        #expect(inbox.kept.keys.sorted() == ["a"])
        inbox.drafts.setReply("second", for: "a")
        #expect(await inbox.reply(.keeping, client: client))
        #expect(inbox.sends == 2)
        #expect(inbox.selection == .conversation("a"))
        #expect(inbox.kept.keys.sorted() == ["a"])

        // A Return send archives it as before: the index shows and it is in Archive under No response.
        inbox.drafts.setReply("last", for: "a")
        #expect(await inbox.reply(.archiving, client: client))
        #expect(inbox.sends == 3)
        #expect(inbox.lastSendKind == .archiving)
        #expect(inbox.selection == nil)
        #expect(inbox.open == nil)
        #expect(inbox.kept.isEmpty)
        groups = Self.groups(inbox)
        #expect(groups.archive.map(\.id).contains("a"))
        #expect(InboxIndex.make(groups, done: true, archiveFilter: .noResponse, filter: "").ids == ["c:a"])
        #expect(await plugin.calls.filter { $0.method == "send" }.map { $0.input["text"] } == ["first", "second", "last"])
        #expect(await plugin.calls.allSatisfy { $0.method != "close" })
    }

    @Test func archivingAKeptConversationEndsTheKeep() async throws {
        let plugin = InboxNavigationTests.plugin()
        let (inbox, client) = await Self.reading("a", plugin)
        inbox.drafts.setReply("first", for: "a")
        #expect(await inbox.reply(.keeping, client: client))
        #expect(inbox.kept.keys.sorted() == ["a"])

        // e: the plugin closes it and it goes to Archive.
        #expect(await inbox.close(client: client))
        #expect(inbox.kept.isEmpty)
        #expect(Self.groups(inbox).archive.map(\.id).contains("a"))
    }

    @Test func aKeepingSendFromArchiveLeavesItInArchive() async throws {
        let plugin = InboxNavigationTests.plugin()
        let (inbox, client) = await Self.reading("x", plugin)
        #expect(inbox.open?.state == .closed)
        inbox.drafts.setReply("one more thing", for: "x")
        #expect(await inbox.reply(.keeping, client: client))

        // The reader stays on it, and the plugin's waiting on its seat keeps it in Archive, now under No response.
        #expect(inbox.selection == .conversation("x"))
        #expect(inbox.drafts.reply("x") == "")
        #expect(inbox.kept.isEmpty)
        let groups = Self.groups(inbox)
        #expect(groups.archive.map(\.id).contains("x"))
        #expect(InboxIndex.make(groups, done: true, archiveFilter: .noResponse, filter: "").ids == ["c:x"])
    }

    @Test func aSeatWritingAfterTheSendEndsTheKeepAndAnOlderListDoesNot() async throws {
        let plugin = InboxNavigationTests.plugin()
        let (inbox, client) = await Self.reading("a", plugin)
        inbox.drafts.setReply("first", for: "a")
        #expect(await inbox.reply(.keeping, client: client))

        // The seat answers: the plugin's rule makes it wait on him, in the inbox, with no keep left to end.
        await plugin.seatWrites("a", text: "Done", at: "2026-12-05T15:00:00Z")
        await inbox.refresh(target: "winbox", client: client)
        #expect(inbox.kept.isEmpty)
        #expect(Self.groups(inbox).waitingOnYou.map(\.id).sorted() == ["a", "b"])

        // The rule on its own. A list read before the send shows the old state with a time no later than the send's.
        let sentAt = Date(timeIntervalSince1970: 1_000)
        func list(_ state: String, _ updated: Double?) throws -> InboxList {
            var row: [String: JSONValue] = ["id": "k", "kind": "mail", "state": .string(state)]
            if let updated { row["updatedAt"] = .string(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: updated))) }
            return try #require(InboxList(.object(["conversations": .array([.object(row)])])))
        }
        let kept = ["k": sentAt]
        #expect(InboxModel.stillKept(kept, in: try list("waiting_on_you", 999)) == kept)
        #expect(InboxModel.stillKept(kept, in: try list("waiting_on_you", 1_000)) == kept)
        #expect(InboxModel.stillKept(kept, in: try list("waiting_on_you", nil)) == kept)
        #expect(InboxModel.stillKept(kept, in: try list("waiting_on_seat", 2_000)) == kept)
        #expect(InboxModel.stillKept(kept, in: InboxList()) == kept)
        #expect(InboxModel.stillKept(kept, in: try list("waiting_on_you", 1_001)).isEmpty)
        #expect(InboxModel.stillKept(kept, in: try list("closed", 999)).isEmpty)
    }

    @Test func aKeepingNewMessageOpensItsReaderInTheInbox() async throws {
        let started = try JSONValue.parse(#"{"id":"w-9","kind":"mail","subject":"Latency","seat":"Engine","state":"waiting_on_seat","updatedAt":"2026-12-03T14:16:00Z"}"#)
        let plugin = FakeInboxPlugin(["send": started])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        inbox.newMessage()
        await loadRecipient(inbox)
        inbox.drafts.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: "Latency", text: "FYI: fixed."))
        #expect(await inbox.write(.keeping, client: client))

        #expect(await plugin.calls == [
            .init(method: "send", input: ["seat": "Engine", "subject": "Latency", "text": "FYI: fixed.", "delivery": "steer"]),
        ])
        #expect(inbox.selection == .conversation("w-9"))
        #expect(inbox.open?.id == "w-9")
        #expect(inbox.drafts.newMessage.isEmpty)
        #expect(inbox.lastSendKind == .keeping)
        #expect(inbox.kept.keys.sorted() == ["w-9"])
        #expect(Self.groups(inbox).waitingOnYou.map(\.id) == ["w-9"])

        // Its reader takes the keys once, as it appears; no other reader does, and opening it again does not.
        #expect(!inbox.takeReplyFocus("w-8"))
        #expect(inbox.takeReplyFocus("w-9"))
        #expect(!inbox.takeReplyFocus("w-9"))
    }

    @Test func aFailedKeepingSendKeepsTheTextTheReaderAndTheForm() async throws {
        let plugin = InboxNavigationTests.plugin()
        await plugin.setFailingSends(true)
        let (inbox, client) = await Self.reading("a", plugin)
        inbox.drafts.setReply("ok", for: "a")
        #expect(!(await inbox.reply(.keeping, client: client)))
        #expect(inbox.lastError != nil)
        #expect(inbox.sends == 0)
        #expect(inbox.selection == .conversation("a"))
        #expect(inbox.open?.id == "a")
        #expect(inbox.drafts.reply("a") == "ok")
        #expect(inbox.kept.isEmpty)
        #expect(Self.groups(inbox).waitingOnYou.map(\.id).sorted() == ["a", "b"])

        // From the new message form: the form stays, with its draft, and no reader is waiting for the keys.
        let failing = FakeInboxPlugin([:])
        await failing.setFailing(true)
        inbox.newMessage()
        let draft = InboxNewMessageDraft(seat: "Engine", subject: "s", text: "t")
        inbox.drafts.setNewMessage(draft)
        #expect(!(await inbox.write(.keeping, client: InboxClient(transport: failing))))
        #expect(inbox.selection == .write)
        #expect(inbox.drafts.newMessage == draft)
        #expect(inbox.replyFocusPending == nil)
        #expect(inbox.kept.isEmpty)
        inbox.drafts.setNewMessage(InboxNewMessageDraft())
    }

    @Test func aSentReplyLeavesWhatWasTypedWhileItWasOut() {
        #expect(InboxModel.draftAfterSending("ok", from: "ok") == "")
        #expect(InboxModel.draftAfterSending("ok", from: "ok\nnext") == "\nnext")
        #expect(InboxModel.draftAfterSending("ok", from: "o") == "o")
        #expect(InboxModel.draftAfterSending("ok", from: "") == "")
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

        inbox.drafts.setReply("  and tell Engine \n", for: "w-7")
        #expect(await inbox.answer(2, client: client))
        #expect(inbox.drafts.reply("w-7").isEmpty)
        #expect(inbox.sends == 1)
        let calls = await plugin.calls.filter { $0.method != "get" }
        #expect(calls == [
            .init(method: "answer", input: ["id": "w-7", "option": 2, "text": "and tell Engine", "delivery": "steer"]),
        ])
        // The plugin settles the card with the answer; the client asks nothing more and the index shows.
        #expect(inbox.selection == nil)
        #expect(inbox.list.conversations.first?.id == "w-7")

        // Once answered, the question is closed and its numbers no longer answer it.
        let now = try #require(InboxConversation(answered))
        #expect(openCardQuestion(now) == nil)
        #expect(cardOption(1, in: now) == nil)
        #expect(answeredOptions(now)[now.messages[1].id]?.text == "Carry")
    }

    @Test func doneClosesAndCountsNoSend() async throws {
        let closed = try JSONValue.parse(#"{"id":"w-7","kind":"mail","subject":"s","seat":"App","state":"closed"}"#)
        let plugin = FakeInboxPlugin(["get": try JSONValue.parse(InboxRecordTests.card), "close": closed])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        await inbox.select("w-7", client: client)
        #expect(await inbox.close(client: client))
        #expect(inbox.open?.state == .closed)
        #expect(inbox.sends == 0)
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

    @Test func progressRefreshKeepsTheCardsMailTimesAndArchivePlacement() async throws {
        func summary(_ progress: String) -> [String: JSONValue] {
            ["id": "card", "kind": "card", "state": "closed", "progress": .string(progress),
             "createdAt": "2026-12-04T09:00:00Z", "updatedAt": "2026-12-04T09:01:00Z"]
        }

        let answered = summary("Answered")
        var detail = answered
        detail["messages"] = [["id": "answer", "from": .string(SAInbox.ownerSender), "answer": 1, "at": "2026-12-04T09:01:00Z"]]
        let plugin = FakeInboxPlugin(["list": ["conversations": [.object(answered)]], "get": .object(detail)])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox()
        await inbox.refresh(target: "host", client: client)
        await inbox.select("card", client: client)
        let before = try #require(inbox.open)
        let beforeList = inbox.list
        let updatedAt = try #require(before.updatedAt)
        let answeredLabel = try #require(before.progressLabel)

        await plugin.set("list", ["conversations": [.object(summary("Built"))]])
        await inbox.refresh(target: "host", client: client)

        let after = try #require(inbox.open)
        let listed = try #require(inbox.list.conversations.first)
        let builtLabel = try #require(listed.progressLabel)
        #expect(builtLabel != answeredLabel)
        #expect(after.progressLabel == builtLabel)
        #expect(after.createdAt == before.createdAt)
        #expect(after.updatedAt == updatedAt)
        #expect(listed.createdAt == before.createdAt)
        #expect(listed.updatedAt == updatedAt)
        #expect(after.messages == before.messages)
        #expect(Self.groups(inbox).archive.map(\.id) == ["card"])
        #expect(!inbox.isInInbox(after))
        #expect(InboxModel.newlyWaiting(inbox.list, since: beforeList).isEmpty)
        #expect(await plugin.calls.map(\.method) == ["list", "get", "list"])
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
        let plugin = FakeInboxPlugin(["get": card, "send": card, "close": card])
        let client = InboxClient(transport: plugin)
        let inbox = Self.makeInbox(defaults)
        await inbox.select("w-7", client: client)

        inbox.drafts.setReply("sent soon", for: "w-7")
        await plugin.setFailing(true)
        #expect(!(await inbox.reply(.archiving, client: client)))
        #expect(InboxDrafts(defaults: defaults).reply("w-7") == "sent soon")

        await plugin.setFailing(false)
        #expect(await inbox.reply(.archiving, client: client))
        #expect(inbox.drafts.reply("w-7").isEmpty)
        #expect(inbox.drafts.conversationsWithDrafts.isEmpty)
        #expect(InboxDrafts(defaults: defaults).reply("w-7").isEmpty)

        await loadRecipient(inbox)
        inbox.drafts.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: "s", text: "t"))
        #expect(await inbox.write(.archiving, client: client))
        #expect(InboxDrafts(defaults: defaults).newMessage.isEmpty)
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
        let all = InboxTabOrder.write(canSend: true)
        #expect(all == [.to, .subject, .text, .send])
        // A disabled Send is skipped; the pop-up and text are always reachable.
        #expect(InboxTabOrder.write(canSend: false) == [.to, .subject, .text])

        var focus: InboxFocus? = nil
        var walked: [InboxFocus] = []
        for _ in 0..<5 {
            focus = InboxTabOrder.next(after: focus, in: all, backward: false)
            walked.append(focus!)
        }
        // Tab goes round and back to To.
        #expect(walked == [.to, .subject, .text, .send, .to])
        #expect(InboxTabOrder.next(after: .to, in: all, backward: true) == .send)
        #expect(InboxTabOrder.next(after: .text, in: all, backward: true) == .subject)
        // From outside the order, Tab starts at the first control and Shift+Tab at the last.
        #expect(InboxTabOrder.next(after: nil, in: all, backward: true) == .send)
        #expect(InboxTabOrder.next(after: .done, in: all, backward: false) == .to)
    }

    @Test func tabWalksAConversationAndACardInVisualOrder() {
        #expect(InboxTabOrder.conversation(options: [], canAnswer: true, canSend: true, canClose: true)
                == [.text, .send, .done])
        // A closed conversation has no Done; an empty reply cannot be sent.
        #expect(InboxTabOrder.conversation(options: [], canAnswer: true, canSend: false, canClose: false)
                == [.text])
        let card = InboxTabOrder.conversation(options: [1, 2, 3], canAnswer: true, canSend: true, canClose: true)
        #expect(card == [.option(1), .option(2), .option(3), .text, .send, .done])
        // From nothing focused, Tab goes to the first option.
        #expect(InboxTabOrder.next(after: nil, in: card, backward: false) == .option(1))
        #expect(InboxTabOrder.next(after: .done, in: card, backward: false) == .option(1))
        #expect(InboxTabOrder.next(after: .option(1), in: card, backward: true) == .done)
        // While a call is in flight the answer buttons are disabled and skipped.
        #expect(InboxTabOrder.conversation(options: [1, 2], canAnswer: false, canSend: false, canClose: false)
                == [.text])
    }

    @Test func arrowsAndSpaceCycleAFocusedPopUp() {
        let seats = ["", "Engine", "App"]
        #expect(cycledChoice(seats, from: "", by: 1) == "Engine")
        #expect(cycledChoice(seats, from: "App", by: 1) == "")
        #expect(cycledChoice(seats, from: "", by: -1) == "App")
        // A seat that left the list starts again at the first choice.
        #expect(cycledChoice(seats, from: "Gone", by: 1) == "")
    }
}

@MainActor @Suite struct InboxRouteTests {
    static let paused: JSONValue = ["kind": "paused", "assignmentId": "plan", "name": "Plan", "generation": 3]
    static let active: JSONValue = ["kind": "active", "assignmentId": "plan", "name": "Plan", "generation": 4]
    static let intake: JSONValue = ["kind": "intake", "assignmentId": "ustad", "name": "Ustad", "generation": 2]

    static func thread(_ route: JSONValue) -> JSONValue {
        ["id": "w-7", "seat": "Plan", "kind": "card", "state": "waiting_on_you", "replyRoute": route,
         "messages": [["id": "m-1", "from": "Plan", "text": "Proceed?", "options": ["Yes", "No"]]]]
    }

    static func reading(_ plugin: FakeInboxPlugin) async -> (InboxModel, InboxClient) {
        let client = InboxClient(transport: plugin)
        let inbox = InboxModelTests.makeInbox()
        await inbox.select("w-7", client: client)
        inbox.drafts.setReply("Keep the hold", for: "w-7")
        return (inbox, client)
    }

    @Test func closedProjectPreservesTheSenderAndConfirmsIntake() async throws {
        let plugin = FakeInboxPlugin(["get": Self.thread(Self.intake), "answer": Self.thread(Self.intake)])
        let (inbox, client) = await Self.reading(plugin)
        #expect(inbox.open?.seat == "Plan")
        #expect(inbox.open?.replyRoute?.kind == .intake)
        #expect(await inbox.answer(1, client: client))
        let call = await plugin.calls.last
        #expect(call?.input["expectedRoute"] == Self.intake)
    }

    @Test func onlySendAfterTheProjectResumes() async throws {
        let plugin = FakeInboxPlugin(["get": Self.thread(Self.paused), "send": Self.thread(Self.active)])
        let (inbox, client) = await Self.reading(plugin)
        let sent = await inbox.reply(.keeping, client: client) { _, _ in
            #expect(await plugin.calls.allSatisfy { $0.method == "get" })
            await plugin.set("get", Self.thread(Self.active))
        }
        #expect(sent)
        let sends = await plugin.calls.filter { $0.method == "send" }
        #expect(sends.count == 1)
        #expect(sends.first?.input["expectedRoute"] == Self.active)
    }

    @Test func aFailedWakeKeepsBothTheAnswerAndDraftUnsent() async {
        let plugin = FakeInboxPlugin(["get": Self.thread(Self.paused)])
        let (inbox, client) = await Self.reading(plugin)
        let sent = await inbox.answer(1, client: client) { _, _ in throw InboxModel.RouteError.paused }
        #expect(!sent)
        #expect(inbox.replyFailure != nil)
        #expect(inbox.drafts.reply("w-7") == "Keep the hold")
        #expect(await plugin.calls.allSatisfy { $0.method == "get" })
    }

    @Test func aHandoffBeforeActivationNeedsAnotherLook() async {
        let plugin = FakeInboxPlugin(["get": Self.thread(Self.paused)])
        let (inbox, client) = await Self.reading(plugin)
        await plugin.set("get", Self.thread(Self.intake))
        let sent = await inbox.reply(.keeping, client: client) { _, _ in Issue.record("Unexpected start") }
        #expect(!sent)
        #expect(inbox.drafts.reply("w-7") == "Keep the hold")
        #expect(await plugin.calls.allSatisfy { $0.method == "get" })
    }
}

/// Suspend a specific RPC while the other host or poll finishes.
private actor InboxGate: InboxTransport {
    private var continuation: CheckedContinuation<JSONValue, Error>?
    private(set) var attempts = 0
    private var started: CheckedContinuation<Void, Never>?
    private let method: String
    private let other: JSONValue

    init(_ method: String, other: JSONValue = [:]) {
        self.method = method
        self.other = other
    }

    func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
        let request = method == "list" && input["all"]?.boolValue == true ? "history" : method
        guard request == self.method else { return other }
        attempts += 1
        guard attempts == 1 else { throw InboxError.plugin("duplicate call") }
        return try await withCheckedThrowingContinuation {
            continuation = $0
            started?.resume()
            started = nil
        }
    }

    func wait() async {
        if continuation == nil { await withCheckedContinuation { started = $0 } }
    }

    func finish(_ output: JSONValue) {
        continuation?.resume(returning: output)
        continuation = nil
    }

    func fail() {
        continuation?.resume(throwing: InboxError.plugin("delivery refused"))
        continuation = nil
    }
}

actor InboxScopePlugin: InboxTransport {
    var recent: JSONValue
    var history: JSONValue?
    private(set) var reads: [(Bool, String, Duration)] = []

    init(recent: JSONValue, history: JSONValue?) {
        self.recent = recent
        self.history = history
    }

    func setRecent(_ value: JSONValue) { recent = value }
    func setHistory(_ value: JSONValue?) { history = value }

    func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
        throw InboxError.invalidResponse(method)
    }

    func invoke(_ method: String, _ input: [String: JSONValue], timeout: Duration) async throws -> JSONValue {
        let all = input["all"] == true
        reads.append((all, input["since"]?.stringValue ?? "missing", timeout))
        guard let result = (all ? history : recent) else { throw InboxError.plugin("offline") }
        return result
    }
}

@MainActor @Suite struct InboxConditionalTests {
    private let quiet: JSONValue = ["kind": "unchanged", "token": "a"]
    private let empty: JSONValue = ["kind": "full", "token": "a", "seats": [], "conversations": []]
    private let waiting: JSONValue = ["id": "x", "state": "waiting_on_you", "unreadMessageId": "m"]

    @Test func skewAndFailedConfirmationCannotPublishHistoryOrHideMail() async {
        let history: JSONValue = ["kind": "full", "token": "h", "seats": [["name": "obsolete"]],
            "conversations": [["id": "old", "state": "closed", "seat": "Finished"],
                              ["id": "x", "state": "closed"], ["id": "skip", "state": "closed"],
                              ["id": "waiting", "state": "waiting_on_you"],
                              ["id": "unread", "state": "closed", "unreadMessageId": "m"]]]
        let plugin = InboxScopePlugin(recent: empty, history: history)
        let client = InboxClient(transport: plugin)
        let inbox = InboxModelTests.makeInbox()
        inbox.showDone = true
        await inbox.refresh(target: "a", client: client)
        await inbox.waitForHistory()
        #expect(inbox.archive.conversations.isEmpty)
        #expect(inbox.historyNote != nil)
        await inbox.refresh(target: "a", client: InboxClient(transport: FakeInboxPlugin([:])))
        #expect(inbox.lastError != nil)
        #expect(inbox.archive.conversations.isEmpty)

        await plugin.setRecent(["kind": "changed", "token": "b", "order": ["new", "x", "skip"],
                                "changed": [["id": "new", "state": "closed"], waiting, ["id": "skip", "state": "future"]]])
        await plugin.setHistory(["kind": "unchanged", "token": "h"])
        var alerts: [String] = []
        await inbox.refresh(target: "a", client: client) { alerts += $0.map(\.id) }
        await inbox.waitForHistory()
        #expect(alerts == ["x"])
        #expect(inbox.list.conversations.map(\.id) == ["new", "x"])
        #expect(inbox.archive.conversations.map(\.id) == ["new", "old", "x"])
        #expect(inbox.archive.seats.isEmpty)
        #expect(inbox.projects.finished.contains { $0.name == "Finished" })
        #expect(inbox.waitingCount == 1)
        #expect(inbox.historyNote == nil)
        let reads = await plugin.reads
        #expect(reads.map { $0.1 } == ["", "", "a", "h"])
        #expect(reads.map { $0.2 } == [.seconds(15), .seconds(60), .seconds(15), .seconds(15)])
    }

    @Test func failedAndLegacyHistoryWaitForDemand() async {
        let plugin = InboxScopePlugin(recent: empty, history: nil)
        let client = InboxClient(transport: plugin)
        let inbox = InboxModelTests.makeInbox()
        inbox.filter = "needle"
        await inbox.refresh(target: "a", client: client)
        await inbox.waitForHistory()
        await plugin.setRecent(quiet)
        await plugin.setHistory(["conversations": [["id": "old", "state": "closed"]]])
        await inbox.refresh(target: "a", client: client)
        #expect(await plugin.reads.count == 3)
        inbox.filter = "edited"
        await inbox.refresh(target: "a", client: client)
        await inbox.waitForHistory()
        await inbox.refresh(target: "a", client: client)
        await inbox.refresh(target: "a", client: client)
        let reads = await plugin.reads
        #expect(reads.filter { $0.0 }.map { $0.2 } == [.seconds(60), .seconds(60)])
        #expect(inbox.archive.conversations.first?.id == "old")
        #expect(inbox.historyNote != nil)
        #expect(inbox.lastError == nil)
    }

    @Test func failedDetailRetriesOnceAndStaleOrAbsentSummariesStayQuiet() async {
        let plugin = FakeInboxPlugin(["list": empty])
        let client = InboxClient(transport: plugin)
        let inbox = InboxModelTests.makeInbox()
        await inbox.refresh(target: "a", client: client)
        await inbox.select("old", client: client)
        #expect(inbox.lastError != nil)
        await plugin.set("get", ["id": "old", "state": "closed", "updatedAt": "2026-01-02T00:00:00Z"])
        await plugin.set("list", quiet)
        await inbox.refresh(target: "a", client: client)
        await inbox.refresh(target: "a", client: client)
        await plugin.set("list", ["conversations": [["id": "old", "state": "waiting_on_you",
                                                      "updatedAt": "2026-01-01T00:00:00Z"]]])
        await inbox.refresh(target: "a", client: client)
        await inbox.refresh(target: "a", client: client)
        #expect(inbox.open?.state == .closed)
        #expect(await plugin.calls.filter { $0.method == "get" }.count == 2)
    }

    @Test func olderSelectionAndOfflineHistorySurviveQuietPolls() async {
        let inbox = InboxModelTests.makeInbox()
        let old: JSONValue = ["id": "old", "state": "closed", "updatedAt": "2026-01-01T00:00:00Z"]
        let plugin = InboxScopePlugin(recent: empty, history: ["kind": "full", "token": "h",
                                                             "conversations": .array([old]), "seats": []])
        let client = InboxClient(transport: plugin)
        inbox.showDone = true
        await inbox.refresh(target: "a", client: client)
        await inbox.waitForHistory()
        await plugin.setRecent(quiet)
        await plugin.setHistory(nil)
        await inbox.refresh(target: "a", client: client)
        await inbox.waitForHistory()
        #expect(inbox.historyNote != nil)
        let detail: JSONValue = ["id": "old", "state": "closed", "updatedAt": "2026-01-02T00:00:00Z"]
        let reader = FakeInboxPlugin(["get": detail, "list": quiet])
        let reading = InboxClient(transport: reader)
        await inbox.select("old", client: reading)
        await inbox.refresh(target: "a", client: reading)
        await inbox.refresh(target: "a", client: reading)
        #expect(await reader.calls.map(\.method) == ["get", "list", "list"])
        #expect(inbox.open?.updatedAt == detail["updatedAt"]?.dateValue)
        inbox.disconnected()
        #expect(inbox.showingSavedList)
        #expect(inbox.archive.conversations.map(\.id) == ["old"])
        #expect(inbox.historyNote != nil)
    }

    @Test func aLocalMarkerNeverBecomesTheNamedBase() async {
        let full: JSONValue = ["kind": "full", "token": "a", "seats": [], "conversations": .array([waiting])]
        let detail: JSONValue = ["id": "x", "state": "waiting_on_you", "unreadMessageId": "m",
                                 "messages": [["id": "m", "from": "App"]]]
        let plugin = FakeInboxPlugin(["list": full, "get": detail, "mark_read": ["unreadMessageId": "m"]])
        let client = InboxClient(transport: plugin)
        let inbox = InboxModelTests.makeInbox()
        await inbox.refresh(target: "a", client: client)
        await inbox.select("x", client: client)
        await plugin.set("list", quiet)
        await inbox.markRead("x", messageId: "m", client: client)
        await inbox.refresh(target: "a", client: client)
        #expect(inbox.open?.unreadMessageId == "m")

        let gate = InboxGate("list")
        let old = Task { await inbox.refresh(target: "a", client: InboxClient(transport: gate)) }
        await gate.wait()
        await plugin.set("mark_read", ["unreadMessageId": .null])
        await inbox.markRead("x", messageId: "m", client: client)
        await gate.finish(quiet)
        await old.value
        #expect(inbox.list.conversations.first?.unreadMessageId == nil)
        await inbox.refresh(target: "a", client: client)
        #expect(inbox.list.conversations.first?.unreadMessageId == "m")
        #expect(inbox.open?.unreadMessageId == "m")
        #expect(await plugin.calls.last?.input["since"] == "a")
    }

    @Test func publicationPrecedesSuspendedDetailAndSurvivesOverlappingPolls() async throws {
        for mixed in [true, false] {
            let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let cache = InboxListCache(directory: directory)
            let saved = try #require(InboxServed(token: "a", rows: [], seats: []))
            await cache.receive(saved, host: "a")
            let inbox = InboxModel(cache: cache)
            inbox.remember(hostId: "a")
            await inbox.restoreSavedList()
            var alerts: [String] = []
            @MainActor func notify(_ rows: [InboxConversation]) { alerts += rows.map(\.id) }
            let plugin = FakeInboxPlugin(["list": mixed ? quiet : empty])
            let client = InboxClient(transport: plugin)
            await inbox.refresh(target: "a", client: client, notify: notify)
            #expect(alerts.isEmpty)
            await inbox.select("x", client: nil)

            let late = InboxGate("list")
            let first = Task { await inbox.refresh(target: "a", client: InboxClient(transport: late), notify: notify) }
            await late.wait()
            let full: JSONValue = ["kind": "full", "token": "b", "seats": [], "conversations": .array([waiting])]
            let delta: JSONValue = ["kind": "changed", "token": "b", "order": ["x"], "changed": .array([waiting])]
            let gate = InboxGate("get", other: mixed ? delta : full)
            let second = Task { await inbox.refresh(target: "a", client: InboxClient(transport: gate), notify: notify) }
            await gate.wait()
            #expect(alerts == ["x"])
            #expect(inbox.waitingCount == 1)
            #expect(inbox.list.conversations.first?.unreadMessageId == "m")
            await plugin.set("list", mixed ? ["kind": "unchanged", "token": "b"] : full)
            await inbox.refresh(target: "a", client: client, notify: notify)
            await plugin.set("list", empty)
            await inbox.refresh(target: "b", client: client, notify: notify)
            await late.finish(full)
            await gate.finish(waiting)
            await first.value
            await second.value
            #expect(alerts == ["x"])
            #expect(inbox.hostId == "b")
            #expect(inbox.open == nil)
            #expect(inbox.list.conversations.isEmpty)
            #expect(await plugin.calls.last?.input["since"] == "")
        }
    }

    @Test func markdownFromThePreviousHostCannotReplaceTheSameSelection() async {
        let gate = InboxGate("parse")
        let inbox = InboxModel(parse: { messages in
            if !messages.isEmpty { _ = try? await gate.invoke("parse", [:]) }
            return inboxMessageText(messages)
        })
        let plugin = FakeInboxPlugin(["list": empty, "get": ["id": "x", "state": "closed",
            "messages": [["id": "m", "from": "Engine", "text": "**old**"]]]])
        let client = InboxClient(transport: plugin)
        await inbox.refresh(target: "a", client: client)
        let old = Task { await inbox.select("x", client: client) }
        await gate.wait()
        await inbox.refresh(target: "b", client: client)
        await plugin.set("get", waiting)
        await inbox.select("x", client: client)
        await gate.finish([:])
        await old.value
        #expect(inbox.open?.state == .waitingOnYou)
        #expect(inbox.openText.isEmpty)
    }

    @Test func aSendCannotReopenItsThreadOnAnotherHost() async {
        let plugin = FakeInboxPlugin(["list": empty, "get": waiting])
        let client = InboxClient(transport: plugin)
        let inbox = InboxModelTests.makeInbox()
        await inbox.refresh(target: "a", client: client)
        await inbox.select("x", client: client)
        let gate = InboxGate("send")
        let sending = Task { await inbox.reply(.keeping, client: InboxClient(transport: gate)) }
        await gate.wait()
        await inbox.refresh(target: "b", client: client)
        await gate.finish(["id": "x", "state": "waiting_on_seat"])
        #expect(await sending.value == false)
        #expect(inbox.selection == nil)
        #expect(inbox.list.conversations.isEmpty)
    }
}

@MainActor @Suite struct InboxWriteRaceTests {
    private let incoming: JSONValue = [
        "id": "a", "state": "waiting_on_you", "updatedAt": "2026-12-26T10:00:00Z", "unreadMessageId": "m1",
        "messages": [["id": "m1", "from": "Engine", "text": "Ready?"]]
    ]
    private let sent: JSONValue = [
        "id": "a", "state": "waiting_on_seat", "updatedAt": "2026-12-26T10:01:00Z",
        "messages": [["id": "m1", "from": "Engine", "text": "Ready?"],
                     ["id": "m2", "from": "ryaan", "text": "Yes"]]
    ]
    private let later: JSONValue = [
        "id": "a", "state": "waiting_on_you", "updatedAt": "2026-12-26T10:02:00Z", "unreadMessageId": "m3",
        "messages": [["id": "m3", "from": "Engine", "text": "Done"]]
    ]
    private let other: JSONValue = ["id": "b", "state": "waiting_on_you",
                                   "messages": [["id": "b1", "from": "App", "text": "Other"]]]

    // List replies carry no messages. Only a detail read can show a later seat reply.
    private func poll(_ inbox: InboxModel, _ detail: JSONValue) async {
        var summary = detail.objectValue ?? [:]
        summary["messages"] = nil
        let list: JSONValue = ["conversations": [.object(summary)], "seats": [["name": "Engine", "agentId": "engine"]]]
        let client = InboxClient(transport: FakeInboxPlugin(["list": list]))
        await inbox.refresh(target: "host", client: client)
    }

    private func reading(_ detail: JSONValue) async -> InboxModel {
        let inbox = InboxModelTests.makeInbox()
        await poll(inbox, detail)
        await inbox.select("a", client: InboxClient(transport: FakeInboxPlugin(["get": detail])))
        inbox.drafts.setReply("Yes", for: "a")
        return inbox
    }

    private let question: JSONValue = [
        "id": "a", "kind": "card", "state": "waiting_on_you", "updatedAt": "2026-12-26T10:00:00Z",
        "replyRoute": InboxRouteTests.active, "unreadMessageId": "q",
        "messages": [["id": "q", "from": "Engine", "text": "Ready?", "options": ["Yes", "No"]]]
    ]

    @Test func unchangedListCannotAuthorizeActionsOnAHeldQuestion() async {
        let model = AppModel(testHosts: [])
        let inbox = model.inbox
        await poll(inbox, question)
        model.destination = .inbox
        model.keyboard.pane = .main
        await inbox.select("a", client: InboxClient(transport: FakeInboxPlugin(["get": question])))
        inbox.showIndex()
        let gate = InboxGate("get")
        let opening = Task { await inbox.select("a", client: InboxClient(transport: gate)) }
        await gate.wait()
        await poll(inbox, question)
        #expect(inbox.openQuestion?.id == "q")
        #expect(!inbox.canActOnConversation)
        inbox.drafts.setReply("Still typing", for: "a")
        defer { inbox.drafts.setReply("", for: "a") }

        // The window must still receive the keys. No action may wait for the get to finish.
        let plugin = FakeInboxPlugin([:])
        let client = InboxClient(transport: plugin)
        model.inboxClientForTests = client
        let window = offscreenWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless])
        let monitor = NavKeyMonitor()
        monitor.register(window, model: model)
        for (key, code) in [("1", UInt16(18)), ("e", UInt16(14))] {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: key,
                                         charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
            #expect(monitor.handle(event) === event)
        }
        #expect(!(await inbox.answer(1, client: client)))
        #expect(!(await inbox.reply(.archiving, client: client)))
        #expect(!(await inbox.close(client: client)))
        await inbox.markRead("a", messageId: "q", client: client)
        #expect(await plugin.calls.isEmpty)

        await gate.finish(question)
        await opening.value
        #expect(inbox.canActOnConversation)
        #expect(inbox.drafts.reply("a") == "Still typing")
        #expect(await plugin.calls.isEmpty)
        #expect(await gate.attempts == 1)
    }

    /// The other device reads the card, so a poll changes only its marker while this read is out.
    @Test(arguments: [true, false]) func aMarkerClearedDuringTheReadLeavesNoReaderWaiting(succeeds: Bool) async {
        var unmarked = question.objectValue ?? [:]
        unmarked["unreadMessageId"] = nil
        let read = JSONValue.object(unmarked)
        let inbox = await reading(question)
        inbox.showIndex()
        let gate = InboxGate("get")
        let opening = Task { await inbox.select("a", client: InboxClient(transport: gate)) }
        await gate.wait()
        await poll(inbox, read)
        #expect(!inbox.canActOnConversation)
        if succeeds { await gate.finish(read) } else { await gate.fail() }
        await opening.value
        #expect(inbox.canActOnConversation == succeeds)
        #expect((inbox.detailFailure == nil) == succeeds)
        #expect(inbox.openQuestion?.id == "q")
        #expect(await gate.attempts == 1)
    }

    /// Later mail listed during the read must not be hidden by the older reply.
    @Test func aReplyOlderThanTheListIsReadAgainAtOnce() async {
        let inbox = await reading(question)
        inbox.showIndex()
        let gate = InboxGate("get")
        let opening = Task { await inbox.select("a", client: InboxClient(transport: gate)) }
        await gate.wait()
        await poll(inbox, ["id": "a", "kind": "card", "state": "closed", "updatedAt": "2026-12-26T10:01:00Z"])
        await gate.finish(question)
        await opening.value
        // The gate refuses the second read, so the failure shows with the held copy still closed.
        #expect(await gate.attempts == 2)
        #expect(inbox.openIsClosed)
        #expect(!inbox.canActOnConversation)
        #expect(inbox.detailFailure != nil)
    }

    @Test func closedSummarySuppressesTheOlderQuestionEvenIfDetailFails() async {
        let inbox = await reading(question)
        inbox.showIndex()
        await poll(inbox, ["id": "a", "kind": "card", "state": "closed", "updatedAt": "2026-12-26T10:01:00Z"])
        let gate = InboxGate("get")
        let opening = Task { await inbox.select("a", client: InboxClient(transport: gate)) }
        await gate.wait()
        #expect(inbox.openIsClosed)
        #expect(inbox.openQuestion == nil)
        #expect(inbox.open?.messages.last?.text == "Ready?")
        await gate.fail()
        await opening.value
        #expect(inbox.openIsClosed)
        #expect(inbox.openQuestion == nil)
        #expect(inbox.detailFailure?.contains("delivery refused") == true)
        #expect(!inbox.canActOnConversation)

        // A get older than the closed summary cannot restore the answer buttons.
        await inbox.select("a", client: InboxClient(transport: FakeInboxPlugin(["get": question])))
        #expect(inbox.openIsClosed)
        #expect(inbox.openQuestion == nil)
        #expect(!inbox.canActOnConversation)
    }

    @Test func tryAgainKeepsTheDraftAndUnlocksOnlyAfterSuccessfulDetail() async {
        let model = AppModel(testHosts: [])
        let inbox = model.inbox
        await poll(inbox, incoming)
        let plugin = FakeInboxPlugin(["get": incoming])
        let client = InboxClient(transport: plugin)
        await inbox.select("a", client: client)
        inbox.showIndex()
        await plugin.setFailing(true)
        await inbox.select("a", client: client)
        #expect(inbox.open?.messages.last?.id == "m1")
        #expect(inbox.detailFailure != nil)
        #expect(!inbox.canActOnConversation)
        inbox.drafts.setReply("Try later", for: "a")
        defer { inbox.drafts.setReply("", for: "a") }

        // Use the Mac's Try Again action, with a newer message waiting on the server.
        let gate = InboxGate("get")
        model.inboxClientForTests = InboxClient(transport: gate)
        model.openInboxConversation("a", order: ["a"])
        await gate.wait()
        #expect(!inbox.canActOnConversation)
        #expect(inbox.open?.messages.last?.id == "m1")
        await gate.finish(later)
        #expect(await InboxConversationTests.until { inbox.canActOnConversation })
        #expect(inbox.open?.messages.last?.id == "m3")
        #expect(inbox.detailFailure == nil)
        #expect(inbox.drafts.reply("a") == "Try later")
    }

    @Test func reopeningPublishesTheLocalReaderThenOneFreshCopy() async {
        let inbox = await reading(incoming)
        let text = inbox.openText
        inbox.showIndex()
        let gate = InboxGate("get")
        nonisolated(unsafe) var updates = 0
        withObservationTracking { _ = inbox.open } onChange: { updates += 1 }
        let opening = Task { await inbox.select("a", client: InboxClient(transport: gate)) }
        await gate.wait()
        #expect(updates == 1)
        #expect(inbox.open?.messages.last?.id == "m1")
        #expect(inbox.openText == text)

        withObservationTracking { _ = inbox.open } onChange: { updates += 1 }
        await gate.finish(later)
        await opening.value
        #expect(updates == 2)
        #expect(inbox.open?.messages.last?.id == "m3")
        #expect(inbox.openText["m3"].map { String($0.characters) } == "Done")
        #expect(await gate.attempts == 1)
    }

    @Test func aLateReopenCannotReplaceAnotherReaderOrANewerReadOfTheSameThread() async {
        let inbox = await reading(incoming)
        inbox.showIndex()
        let gate = InboxGate("get")
        let opening = Task { await inbox.select("a", client: InboxClient(transport: gate)) }
        await gate.wait()
        #expect(inbox.open?.id == "a")

        // The new selection has no messages here. It must not inherit the old reader while it waits.
        let cold = InboxGate("get")
        let switching = Task { await inbox.select("b", client: InboxClient(transport: cold)) }
        await cold.wait()
        #expect(inbox.open == nil)
        #expect(inbox.openText.isEmpty)
        #expect(inbox.openQuestion == nil)
        #expect(inbox.openAnswers.isEmpty)

        await inbox.select("a", client: InboxClient(transport: FakeInboxPlugin(["get": later])))
        nonisolated(unsafe) var updates = 0
        withObservationTracking { _ = inbox.open } onChange: { updates += 1 }
        await cold.finish(other)
        await switching.value
        // Even an identical timestamp cannot make the older request current again.
        var stale = sent.objectValue ?? [:]
        stale["updatedAt"] = later["updatedAt"]
        await gate.finish(.object(stale))
        await opening.value
        #expect(updates == 0)
        #expect(inbox.open?.id == "a")
        #expect(inbox.open?.messages.last?.id == "m3")
        #expect(inbox.openText["b1"] == nil)
    }

    @Test func aFullRowIsUsableBeforeGetAndAHostChangeDropsIt() async {
        let inbox = InboxModelTests.makeInbox()
        let full: JSONValue = ["conversations": .array([incoming])]
        let client = InboxClient(transport: FakeInboxPlugin(["list": full]))
        await inbox.refresh(target: "host", client: client)
        let gate = InboxGate("get")
        let opening = Task { await inbox.select("a", client: InboxClient(transport: gate)) }
        await gate.wait()
        #expect(inbox.open?.messages.first?.text == "Ready?")
        await gate.finish(incoming)
        await opening.value
        #expect(inbox.openText["m1"].map { String($0.characters) } == "Ready?")

        let summary: JSONValue = ["conversations": [["id": "a", "state": "closed"]]]
        await inbox.refresh(target: "other", client: InboxClient(transport: FakeInboxPlugin(["list": summary])))
        await inbox.select("a", client: nil)
        #expect(inbox.open == nil)
        #expect(inbox.openText.isEmpty)
    }

    @Test func archivingKeepsTheSentCopyAcrossASummaryPoll() async {
        let inbox = await reading(incoming)
        let client = InboxClient(transport: FakeInboxPlugin(["send": sent]))
        #expect(await inbox.reply(.archiving, client: client))
        await poll(inbox, sent)
        await inbox.select("a", client: nil)
        #expect(inbox.open?.messages.last?.id == "m2")
        #expect(inbox.openQuestion == nil)
    }

    @Test func theNinthReaderEvictsTheLeastRecentlyOpenedConversation() async {
        let inbox = InboxModelTests.makeInbox()
        for number in 0..<9 {
            let id = String(number)
            let row: JSONValue = ["id": .string(id), "state": "waiting_on_you",
                                  "messages": [["id": "shared", "from": "Engine", "text": .string(id)]]]
            await inbox.select(id, client: InboxClient(transport: FakeInboxPlugin(["get": row])))
        }
        await inbox.select("0", client: nil)
        #expect(inbox.open == nil)
        await inbox.select("1", client: nil)
        #expect(inbox.open?.id == "1")
        #expect(inbox.openText["shared"].map { String($0.characters) } == "1")
    }

    @Test func pollingTheSentMessageBeforeAcknowledgementClearsItsDraftOnce() async {
        let inbox = await reading(incoming)
        let gate = InboxGate("send")
        let sending = Task { await inbox.reply(.keeping, client: InboxClient(transport: gate)) }
        await gate.wait()
        await poll(inbox, sent)
        #expect(inbox.list.conversations.first?.state == .waitingOnSeat)
        inbox.report("earlier failure")
        await gate.finish(sent)
        #expect(await sending.value)
        #expect(await gate.attempts == 1)
        #expect(inbox.drafts.reply("a").isEmpty)
        #expect(inbox.open?.messages.last?.id == "m2")
        #expect(inbox.sends == 1)
        #expect(inbox.lastError == nil)
        #expect(inbox.replyFailure == nil)
    }

    @Test func aPollCanPublishTheAnsweredCardFirst() async {
        let card: JSONValue = ["id": "a", "state": "waiting_on_you", "kind": "card",
                               "messages": [["id": "q", "from": "Engine", "options": ["Yes", "No"]]]]
        let closed: JSONValue = ["id": "a", "state": "closed", "kind": "card", "progress": "Answered"]
        let inbox = await reading(card)
        let gate = InboxGate("answer")
        let answering = Task { await inbox.answer(1, client: InboxClient(transport: gate)) }
        await gate.wait()
        await poll(inbox, closed)
        await gate.finish(closed)
        #expect(await answering.value)
        #expect(inbox.drafts.reply("a").isEmpty)
        #expect(inbox.list.conversations.first?.state == .closed)
        #expect(inbox.selection == nil)
        #expect(inbox.sends == 1)
    }

    @Test func aPollCanPublishTheCloseFirstWithoutSendingTheDraft() async {
        let inbox = await reading(incoming)
        let closed: JSONValue = ["id": "a", "state": "closed", "updatedAt": "2026-12-26T10:01:00Z"]
        let gate = InboxGate("close")
        let closing = Task { await inbox.close(client: InboxClient(transport: gate)) }
        await gate.wait()
        await poll(inbox, closed)
        await gate.finish(closed)
        #expect(await closing.value)
        #expect(inbox.open?.state == .closed)
        #expect(inbox.drafts.reply("a") == "Yes")
        #expect(inbox.sends == 0)
    }

    @Test func theArchiveCallerLeavesTheNewReaderAndHighlightAlone() async {
        let model = AppModel(testHosts: [])
        await poll(model.inbox, incoming)
        await model.inbox.select("a", client: InboxClient(transport: FakeInboxPlugin(["get": incoming])))
        let gate = InboxGate("close")
        model.inboxClientForTests = InboxClient(transport: gate)
        model.archiveInboxConversation()
        await gate.wait()
        await model.inbox.select("b", client: InboxClient(transport: FakeInboxPlugin(["get": other])))
        model.keyboard.inboxRow = "c:b"
        await gate.finish(["id": "a", "state": "closed", "updatedAt": "2026-12-26T10:01:00Z"])
        #expect(await InboxConversationTests.until { !model.inbox.busy })
        #expect(model.inbox.list.conversations.first?.state == .closed)
        #expect(model.inbox.selection == .conversation("b"))
        #expect(model.inbox.open?.id == "b")
        #expect(model.keyboard.inboxRow == "c:b")
    }

    @Test func readingTheIncomingMessageDuringAReplyDoesNotRejectTheSend() async {
        let inbox = await reading(incoming)
        let gate = InboxGate("send")
        let sending = Task { await inbox.reply(.keeping, client: InboxClient(transport: gate)) }
        await gate.wait()
        let plugin = FakeInboxPlugin(["mark_read": ["unreadMessageId": .null]])
        await inbox.markRead("a", messageId: "m1", client: InboxClient(transport: plugin))
        #expect(inbox.open?.unreadMessageId == nil)
        await gate.finish(sent)
        #expect(await sending.value)
        #expect(inbox.open?.messages.last?.id == "m2")
        #expect(inbox.drafts.reply("a").isEmpty)
    }

    @Test(arguments: [InboxSendKind.archiving, .keeping])
    func switchingThreadsLeavesTheNewReaderAndDraftAlone(kind: InboxSendKind) async {
        let inbox = await reading(incoming)
        let gate = InboxGate("send")
        let sending = Task { await inbox.reply(kind, client: InboxClient(transport: gate)) }
        await gate.wait()
        await inbox.select("b", client: InboxClient(transport: FakeInboxPlugin(["get": other])))
        inbox.drafts.setReply("Still editing", for: "b")
        let text = inbox.openText
        let scroll = inbox.sends
        await gate.finish(sent)
        #expect(await sending.value)
        #expect(inbox.selection == .conversation("b"))
        #expect(inbox.open?.messages.last?.id == "b1")
        #expect(inbox.openText == text)
        #expect(inbox.sends == scroll)
        #expect(inbox.drafts.reply("b") == "Still editing")
        #expect(inbox.drafts.reply("a").isEmpty)
        #expect(inbox.list.conversations.first?.state == .waitingOnSeat)
        #expect((inbox.kept["a"] != nil) == (kind == .keeping))
    }

    @Test func leavingTheFormDoesNotReopenItOrTheNewConversation() async {
        let inbox = InboxModelTests.makeInbox()
        await poll(inbox, other)
        inbox.newMessage()
        inbox.drafts.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: "Question", text: "Yes"))
        let gate = InboxGate("send")
        let writing = Task { await inbox.write(.keeping, client: InboxClient(transport: gate)) }
        await gate.wait()
        inbox.showIndex()
        await gate.finish(sent)
        #expect(await writing.value)
        #expect(inbox.drafts.newMessage.isEmpty)
        #expect(inbox.selection == nil)
        #expect(inbox.open == nil)
        #expect(inbox.replyFocusPending == nil)
        #expect(inbox.kept["a"] != nil)
    }

    @Test func aLaterSeatMessageWinsOverTheDelayedSendResult() async {
        let inbox = await reading(incoming)
        let gate = InboxGate("send", other: later)
        let sending = Task { await inbox.reply(.keeping, client: InboxClient(transport: gate)) }
        await gate.wait()
        await poll(inbox, later)
        await gate.finish(sent)
        #expect(await sending.value)
        #expect(inbox.list.conversations.first?.unreadMessageId == "m3")
        #expect(inbox.open?.messages.last?.id == "m3")
        #expect(inbox.kept["a"] == nil)
        #expect(inbox.drafts.reply("a").isEmpty)
    }

    @Test func aLaterSeatMessageCanArriveDuringOutgoingMarkdownParsing() async {
        let parsing = InboxGate("parse")
        let inbox = InboxModel(drafts: InboxDrafts(defaults: InboxModelTests.freshDefaults()), parse: { messages in
            if messages.contains(where: { $0.id == "m2" }) { _ = try? await parsing.invoke("parse", [:]) }
            return inboxMessageText(messages)
        })
        await poll(inbox, incoming)
        await inbox.select("a", client: InboxClient(transport: FakeInboxPlugin(["get": incoming])))
        inbox.drafts.setReply("Yes", for: "a")
        let gate = InboxGate("send", other: later)
        let sending = Task { await inbox.reply(.keeping, client: InboxClient(transport: gate)) }
        await gate.wait()
        await gate.finish(sent)
        await parsing.wait()
        #expect(inbox.drafts.reply("a").isEmpty)
        await poll(inbox, later)
        await parsing.finish([:])
        #expect(await sending.value)
        #expect(inbox.open?.messages.last?.id == "m3")
        #expect(inbox.list.conversations.first?.unreadMessageId == "m3")
    }

    @Test func aLaterReaderWinsEvenWhenTheListHasNotCaughtUp() async {
        let inbox = await reading(incoming)
        let gate = InboxGate("send")
        let sending = Task { await inbox.reply(.keeping, client: InboxClient(transport: gate)) }
        await gate.wait()
        await inbox.select("a", client: InboxClient(transport: FakeInboxPlugin(["get": later])))
        await gate.finish(sent)
        #expect(await sending.value)
        #expect(inbox.list.conversations.first?.unreadMessageId == "m3")
        #expect(inbox.open?.messages.last?.id == "m3")
        #expect(inbox.drafts.reply("a").isEmpty)
    }

    @Test(arguments: [true, false])
    func aFailureBelongsOnlyToTheSendingThread(stayed: Bool) async {
        let inbox = await reading(incoming)
        let gate = InboxGate("send")
        let sending = Task { await inbox.reply(.archiving, client: InboxClient(transport: gate)) }
        await gate.wait()
        await poll(inbox, later)
        if !stayed { await inbox.select("b", client: InboxClient(transport: FakeInboxPlugin(["get": other]))) }
        await gate.fail()
        #expect(await sending.value == false)
        #expect(inbox.drafts.reply("a") == "Yes")
        #expect((inbox.lastError?.contains("delivery refused") == true) == stayed)
        #expect((inbox.replyFailure?.contains("delivery refused") == true) == stayed)
    }

    @Test func cancellationCannotUndoAnAcknowledgedReply() async {
        let inbox = await reading(incoming)
        let gate = InboxGate("send")
        let sending = Task { await inbox.reply(.keeping, client: InboxClient(transport: gate)) }
        await gate.wait()
        sending.cancel()
        await gate.finish(sent)
        #expect(await sending.value)
        #expect(inbox.drafts.reply("a").isEmpty)
        #expect(inbox.open?.messages.last?.id == "m2")
    }

    @Test func changingAnotherRowKeepsPendingHistoryAndDetail() async {
        let inbox = InboxModelTests.makeInbox()
        inbox.showDone = true
        let history = InboxGate("history", other: ["conversations": .array([incoming])])
        await inbox.refresh(target: "host", client: InboxClient(transport: history))
        await history.wait()
        let detail = InboxGate("get")
        let opening = Task { await inbox.select("a", client: InboxClient(transport: detail)) }
        await detail.wait()

        // The poll adds b while a and older history are in flight.
        let plugin = FakeInboxPlugin(["list": ["conversations": .array([incoming, other])]])
        let client = InboxClient(transport: plugin)
        await inbox.refresh(target: "host", client: client)
        await detail.finish(incoming)
        await opening.value
        #expect(inbox.open?.messages.last?.id == "m1")
        await history.finish(["conversations": [["id": "old", "state": "closed"]]])
        await inbox.waitForHistory()
        await inbox.refresh(target: "host", client: client)
        #expect(inbox.archive.conversations.map(\.id) == ["a", "b", "old"])
        #expect(await plugin.calls.map(\.method) == ["list", "list"])
    }

    @Test func changingAnotherRowKeepsThePendingReceipt() async {
        let inbox = await reading(incoming)
        let gate = InboxGate("mark_read")
        let receipt = Task { await inbox.markRead("a", messageId: "m1", client: InboxClient(transport: gate)) }
        await gate.wait()
        var summary = incoming.objectValue ?? [:]
        summary["messages"] = nil
        let plugin = FakeInboxPlugin(["list": ["conversations": .array([other, .object(summary)])]])
        await inbox.refresh(target: "host", client: InboxClient(transport: plugin))
        await gate.finish(["unreadMessageId": .null])
        await receipt.value
        #expect(inbox.open?.unreadMessageId == nil)
        #expect(inbox.list.conversations.last?.unreadMessageId == nil)
    }

    @Test func disconnectLeavesTheSendOutcomeUnknown() async {
        let inbox = await reading(incoming)
        let gate = InboxGate("send")
        let sending = Task { await inbox.reply(.archiving, client: InboxClient(transport: gate)) }
        await gate.wait()
        inbox.disconnected()
        await gate.finish(sent)
        #expect(await sending.value == false)
        #expect(inbox.drafts.reply("a") == "Yes")
        #expect(inbox.list.conversations.first?.state == .waitingOnYou)
    }
}
