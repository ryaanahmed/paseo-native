import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor @Suite struct MobileWorkshopTests {
    @Test func backAndSendKeepTheSelectedProjectAndFilter() async throws {
        let model = try SidebarTestFixture.model(projects: 0)
        let client = InboxClient(transport: WorkshopTransport())
        model.inboxClientForTests = client
        await model.inbox.refresh(target: "fixture", client: client)
        model.destination = .seats
        let workshop = model.seats.workshop
        workshop.update(page: model.makeSeatsPage(), state: nil, conversations: model.inbox.list.conversations)
        workshop.filter = .waiting
        workshop.select("Build")
        let thread = try #require(workshop.detail?.card.conversations.first)
        await MobileInboxView.openConversation(model, id: thread.id)
        let previous = model.inbox.drafts.reply(thread.id)
        defer { model.inbox.drafts.setReply(previous, for: thread.id) }
        model.inbox.drafts.setReply("Proceed", for: thread.id)
        model.inbox.showIndex()
        #expect(model.navMainPage == .seats)
        #expect(workshop.detail?.card.id == "Build")

        await MobileInboxView.openConversation(model, id: thread.id)
        #expect(await MobileInboxConversationView.sendReply(model, id: thread.id))
        workshop.update(page: model.makeSeatsPage(), state: nil, conversations: model.inbox.list.conversations)
        #expect(model.inbox.waitingCount == 0)
        #expect(model.navMainPage == .seats)
        #expect(workshop.detail?.card.id == "Build")
        workshop.select(nil)
        #expect(workshop.detail == nil)
        #expect(workshop.filter == .waiting)
        #expect(workshop.projects.isEmpty)
    }
}

private struct WorkshopTransport: InboxTransport {
    func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
        let thread: JSONValue = ["id": "workshop-phone", "seat": "Build", "state": "waiting_on_you",
                                 "messages": [["id": "q", "from": "Build", "text": "Proceed?"]]]
        switch method {
        case "list": return ["seats": [["name": "Build"]], "conversations": [thread]]
        case "get": return thread
        case "send" where input["id"] == "workshop-phone" && input["text"] == "Proceed":
            return ["id": "workshop-phone", "seat": "Build", "state": "waiting_on_seat"]
        default: throw InboxError.invalidResponse(method)
        }
    }
}
