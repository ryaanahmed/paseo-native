import AppKit
import SwiftUI
import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor @Suite(.serialized) struct InboxProjectTests {
    private func fixture() async throws -> (AppModel, HostStore) {
        let (model, host) = InboxFirstLaunchTests.launchModel()
        let json = try JSONValue.parse("""
        {"seats":[
          {"assignmentId":"z","name":"Zulu","state":"active","agentId":"engine"},
          {"assignmentId":"a","name":"Alpha","state":"active"},
          {"assignmentId":"b","name":"Bravo","state":"active"},
          {"assignmentId":"c","name":"Charlie","state":"active"},
          {"assignmentId":"p","name":"Paused","state":"paused"},
          {"assignmentId":"q","name":"Quiet","state":"paused"}],
         "conversations":[
          {"id":"first","assignmentId":"z","state":"waiting_on_you","replyRoute":{"kind":"active","assignmentId":"a","generation":1,"name":"Alpha"}},
          {"id":"route","state":"waiting_on_you","replyRoute":{"kind":"active","assignmentId":"z","generation":1,"name":"Zulu"}},
          {"id":"other","assignmentId":"b","state":"waiting_on_you","subject":"needle"},
          {"id":"alpha","assignmentId":"a","state":"waiting_on_you"},
          {"id":"john","assignmentId":"z","state":"waiting_on_you","to":"hanley"},
          {"id":"john2","assignmentId":"a","state":"waiting_on_you","to":"hanley"},
          {"id":"closed","assignmentId":"z","state":"closed"},
          {"id":"sent","assignmentId":"z","state":"waiting_on_seat"},
          {"id":"sent2","assignmentId":"p","state":"waiting_on_seat","subject":"needle"},
          {"id":"old","assignmentId":"d","seat":"Old","state":"closed","updatedAt":"2026-01-01T00:00:00Z"},
          {"id":"legacy","seat":"Legacy","state":"closed","updatedAt":"2026-02-01T00:00:00Z",
           "replyRoute":{"kind":"paused","assignmentId":"p","generation":1,"name":"Paused"}},
          {"id":"new","assignmentId":"d","seat":"New","state":"closed","updatedAt":"2026-03-01T00:00:00Z"}]}
        """)
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: FakeInboxPlugin(["list": json])))
        return (model, host)
    }

    @Test func menuAndLists() async throws {
        let (model, _) = try await fixture()
        let inbox = model.inbox
        let entries = inbox.projects
        #expect(inbox.project == nil)
        #expect(entries.active.map(\.title) == ["Zulu (2)", "Alpha (1)", "Bravo (1)", "Charlie"])
        #expect(entries.paused.map(\.name) == ["Paused"])
        #expect(entries.finished.map(\.name) == ["New", "Legacy"])
        #expect(entries.finished.last?.id == .formerSeat("Legacy"))
        inbox.project = .assignment("z")
        let index = model.makeInboxGroups().index
        #expect(index.waiting.map(\.conversationId) == ["first", "route"])
        #expect(index.withCoFounder.map(\.conversationId) == ["john"])
        #expect(inbox.waitingCount == 4)
        model.showInboxList(archive: true)
        #expect(model.makeInboxGroups().index.conversationIds == ["closed", "sent"])
        inbox.archiveFilter = .noResponse
        #expect(model.makeInboxGroups().index.conversationIds == ["sent"])
        inbox.filter = "needle"
        #expect(model.makeInboxGroups().index.conversationIds == ["other", "sent2"])
        await inbox.select("other", client: nil)
        #expect(inbox.project == .assignment("z"))
    }

    // Showing the list also starts a poll, which can overtake a read made here. This model shows no list.
    @Test func aProjectMissingFromTheNextReadIsCleared() async throws {
        let (model, host) = try await fixture()
        let inbox = model.inbox
        inbox.project = .assignment("z")
        await inbox.refresh(target: host.id, client: InboxClient(transport: InboxFirstLaunchTests.listPlugin()))
        #expect(inbox.project == nil)
    }

    @Test func withdrawnQuestionStaysOutOfJohnsListsAfterAReply() async throws {
        let response: JSONValue = [
            "seats": [["name": "Engine"]],
            "conversations": [
                ["id":"closed", "kind":"card", "seat":"Engine", "to":"hanley", "state":"closed",
                 "needsAnswer":false, "progress":"Withdrawn"],
                ["id":"reply", "kind":"card", "seat":"Engine", "to":"hanley", "state":"waiting_on_you",
                 "needsAnswer":false, "progress":"Withdrawn"]
            ]
        ]
        let model = await InboxNavigationTests.model(FakeInboxPlugin(["list": response]))
        let threads = model.inbox.list.conversations
        let label = try #require(threads.first?.progressLabel)
        #expect(["Withdrawn", "已撤回"].contains(label))
        #expect(model.inbox.waitingCount == 0)
        #expect(model.makeInboxGroups().index.withCoFounder.isEmpty)
        #expect(model.makeInboxGroups().index.conversationIds == ["reply"])
        let workshop = model.seats.workshop
        workshop.update(page: model.makeSeatsPage(), state: nil, conversations: threads)
        workshop.select("Engine")
        #expect(workshop.detail?.withJohn.isEmpty == true)
        #expect(workshop.detail?.history.map(\.id) == ["closed"])
        #expect(workshop.detail?.followUps.map(\.id) == ["reply"])
        #expect(workshop.projects.first?.waiting == false)
    }

    @Test func permissionsFollowTheSeat() async throws {
        let (model, host) = try await fixture()
        let prompts: JSONValue = [["id":"p", "kind":"tool", "title":"Allow"]]
        for id in ["engine", "child", "other", "remote"] {
            host.agents[id] = InboxModelTests.session(id, [
                "pendingPermissions": prompts,
                "labels": ["paseo.parent-agent-id": .string(id == "other" ? "gone" : "engine"),
                           "paseo.parent-server-id": .string(id == "remote" ? "other" : host.id)]
            ])
        }
        model.inbox.project = .assignment("z")
        #expect(model.makeInboxGroups().prompts.map(\.ref.agentId) == ["child", "engine"])
    }

    @Test func narrowArchiveKeepsSearchAndWrite() async throws {
        let (model, _) = try await fixture()
        model.inbox.project = .assignment("z")
        model.inbox.showDone = true
        let rect = NSRect(x: 0, y: 0, width: 900 - 420 - 1, height: 600)
        let window = offscreenWindow(contentRect: rect, styleMask: [.borderless])
        window.isReleasedWhenClosed = false
        InboxColumnProbe.recording = true
        defer {
            window.contentView = nil
            window.close()
            InboxColumnProbe.recording = false
            InboxColumnProbe.frames.removeAll()
        }
        let view = NSHostingView(rootView: InboxView(model: model).environment(model))
        view.sizingOptions = []
        window.contentView = view
        view.frame = rect
        let targets: [InboxColumnProbe.Target] = [.project, .search, .write]
        try #require(await InboxConversationTests.until {
            view.layoutSubtreeIfNeeded()
            return targets.allSatisfy { InboxColumnProbe.frames[$0] != nil }
        })
        for target in targets {
            let frame = try #require(InboxColumnProbe.frames[target])
            #expect(rect.contains(frame))
            #expect(frame.width >= (target == .write ? 24 : 90))
        }
    }
}
