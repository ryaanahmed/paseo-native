import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor @Suite(.serialized) struct InboxUnreadTests {
    private static func thread(_ marker: JSONValue, last: String = "m-1") -> JSONValue {
        ["id": "reply", "seat": "Tooling", "state": "waiting_on_you", "needsAnswer": false,
         "unreadMessageId": marker, "messages": [["id": .string(last), "from": "Tooling", "text": "Ready"]]]
    }

    private static func list(_ marker: JSONValue) -> JSONValue {
        ["conversations": [
            ["id": "old", "state": "closed"],
            ["id": "reply", "seat": "Tooling", "state": "waiting_on_you", "needsAnswer": false,
             "unreadMessageId": marker],
            ["id": "decision", "state": "waiting_on_you", "to": "both", "unreadMessageId": "m-1"],
            ["id": "reply", "state": "waiting_on_you", "unreadMessageId": "duplicate"]
        ]]
    }

    @Test func directoryShowsEachThreadOnceAndKeepsReaderOrderAfterReading() async throws {
        let plugin = FakeInboxPlugin(["list": Self.list("m-1"), "get": Self.thread("m-1"),
                                      "mark_read": ["unreadMessageId": .null]])
        let model = await InboxNavigationTests.model(plugin)
        model.destination = .seats
        let workshop = model.seats.workshop
        workshop.update(page: model.makeSeatsPage(), state: nil, conversations: model.inbox.list.conversations)
        workshop.search = "unrelated"
        #expect(workshop.needsYou.map(\.id) == ["decision"])
        #expect(workshop.needsYou.first?.unreadMessageId == "m-1")
        #expect(workshop.unread.map(\.id) == ["reply"])
        #expect(workshop.rowIDs == ["c:decision", "c:reply"])
        #expect(model.inbox.waitingCount == 1)

        model.openSeatConversation("reply")
        #expect(await InboxConversationTests.until { model.inbox.open?.id == "reply" })
        await model.inboxMessageVisible("reply", messageId: "m-1", foreground: true)
        await model.inboxMessageVisible("reply", messageId: "m-1", foreground: true)
        workshop.update(page: model.makeSeatsPage(), state: nil, conversations: model.inbox.list.conversations)
        #expect(workshop.unread.isEmpty)
        #expect(model.keyboard.readerOrder == ["decision", "reply"])
        #expect(model.inbox.selection == .conversation("reply"))
        #expect(model.inbox.list.conversations.map(\.id) == ["old", "reply", "decision"])
        #expect(model.inbox.open?.unreadMessageId == nil)
        #expect(model.inbox.waitingCount == 1)
        #expect(model.inbox.sends == 0)
        #expect(await plugin.calls.map(\.method) == ["list", "get", "mark_read"])
        #expect(await plugin.calls.last == FakeInboxPlugin.Call(method: "mark_read",
                                                              input: ["id": "reply", "messageId": "m-1"]))
    }

    @Test func loadingPollingAndBackgroundVisibilityNeverAcknowledge() async {
        let plugin = FakeInboxPlugin(["list": Self.list("m-1"), "get": Self.thread("m-1")])
        let model = await InboxNavigationTests.model(plugin)
        await model.inbox.select("reply", client: model.inboxClient())
        await model.inbox.refresh(target: "winbox", client: model.inboxClient())
        await model.inboxMessageVisible("reply", messageId: "m-1", foreground: false)
        await model.inboxMessageVisible("decision", messageId: "m-1", foreground: true)
        await model.inboxMessageVisible("reply", messageId: "m-2", foreground: true)
        model.destination = .history
        await model.inboxMessageVisible("reply", messageId: "m-1", foreground: true)
        #expect(model.inbox.open?.unreadMessageId == "m-1")

        // The phone clears the marker without changing message timestamps.
        await plugin.set("list", Self.list(.null))
        await model.inbox.refresh(target: "winbox", client: model.inboxClient())
        #expect(model.inbox.open?.unreadMessageId == nil)
        #expect(model.inbox.open?.messages.last?.id == "m-1")
        #expect(await plugin.calls.map(\.method) == ["list", "get", "list", "list"])
    }

    @Test func legacyAndOutgoingMessagesStayRead() async {
        let legacy: JSONValue = ["id": "reply", "state": "waiting_on_you",
                                 "messages": [["id": "m-1", "from": "Tooling"]]]
        let plugin = FakeInboxPlugin(["list": ["conversations": [legacy]], "get": legacy])
        let model = await InboxNavigationTests.model(plugin)
        await model.inbox.select("reply", client: model.inboxClient())
        await model.inboxMessageVisible("reply", messageId: "m-1", foreground: true)
        #expect(model.inbox.open?.unreadMessageId == nil)

        await plugin.set("get", ["id": "reply", "state": "waiting_on_seat", "unreadMessageId": "m-2",
                                 "messages": [["id": "m-2", "from": "ryaan"]]])
        await model.inbox.select("reply", client: model.inboxClient())
        await model.inboxMessageVisible("reply", messageId: "m-2", foreground: true)
        #expect(await plugin.calls.map(\.method) == ["list", "get", "get"])
    }

    @Test func onlyExplicitNullClearsTheMarkerAndANewerIdNeedsItsOwnVisibleRow() async {
        let plugin = FakeInboxPlugin(["list": Self.list("m-1"), "get": Self.thread("m-1"), "mark_read": [:]])
        let model = await InboxNavigationTests.model(plugin)
        await model.inbox.select("reply", client: model.inboxClient())
        await model.inboxMessageVisible("reply", messageId: "m-1", foreground: true)
        #expect(model.inbox.lastError != nil)
        #expect(model.inbox.open?.unreadMessageId == "m-1")
        await plugin.set("mark_read", ["unreadMessageId": "m-2"])
        await model.inboxMessageVisible("reply", messageId: "m-1", foreground: true)
        #expect(model.inbox.open?.unreadMessageId == "m-2")
        await model.inboxMessageVisible("reply", messageId: "m-2", foreground: true)
        #expect(await plugin.calls.filter { $0.method == "mark_read" }.count == 2)
    }

    private struct LateReceipt: InboxTransport {
        let beforeReply: @Sendable () async -> Void

        func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
            #expect(method == "mark_read")
            await beforeReply()
            return ["unreadMessageId": .null]
        }
    }

    @Test func newerMailSurvivesAnOlderAcknowledgement() async {
        let plugin = FakeInboxPlugin(["list": Self.list("m-1"), "get": Self.thread("m-1")])
        let model = await InboxNavigationTests.model(plugin)
        let inbox = model.inbox
        let client = model.inboxClient()
        await inbox.select("reply", client: client)

        // Deliver the list and detail before the first message's receipt reaches this device.
        await plugin.set("list", Self.list("m-2"))
        await plugin.set("get", Self.thread("m-2", last: "m-2"))
        let late = LateReceipt { await inbox.refresh(target: "winbox", client: client) }
        await inbox.markRead("reply", messageId: "m-1", client: InboxClient(transport: late))
        #expect(inbox.open?.messages.last?.id == "m-2")
        #expect(inbox.open?.unreadMessageId == "m-2")
        #expect(inbox.list.conversations.first { $0.id == "reply" }?.unreadMessageId == "m-2")
    }
}
