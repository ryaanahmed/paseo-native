import SwiftUI
import Testing
import UIKit
@testable import PaseoKit
@testable import PaseoUI

@Suite(.serialized) @MainActor struct MobileInboxTests {
    @Test func indexSectionsAndCountExcludeArchiveAndCardsForJohn() async throws {
        let (model, _) = try await fixture()
        let index = model.makeInboxGroups().index
        #expect(model.inbox.isShown)
        #expect(model.inbox.waitingCount == 2)
        #expect(index.waiting.map(\.conversationId) == ["mobile-card", "older"])
        #expect(index.withCoFounder.map(\.conversationId) == ["with-john"])
        try await withWindow(NavigationStack { MobileInboxView() }.environment(model)) { view in
            try await waitForLayout(view) { self.containsScrollView(view) }
        }

        // Archive holds what is closed and what waits on a seat; No response keeps the mail he wrote last.
        model.inbox.showDone = true
        let archive = model.makeInboxGroups().index
        #expect(archive.waiting.map(\.conversationId) == ["with-seat", "mobile-archived"])
        #expect(archive.withCoFounder.isEmpty)
        model.inbox.archiveFilter = .noResponse
        #expect(model.makeInboxGroups().index.waiting.map(\.conversationId) == ["with-seat"])
        #expect(model.inbox.waitingCount == 2)
    }

    @Test func theSortMenuOrdersTheListsAndOnlyAChangeOfSortRebuildsIt() async throws {
        let (model, _) = try await fixture()
        let probe = InboxBuildProbe(model.inbox)
        InboxBuildProbe.recording = probe
        defer {
            InboxBuildProbe.recording = nil
            model.inbox.sort = .newest
        }

        // Oldest first, and Project: each seat's conversations under its name, John's in his section.
        model.inbox.sort = .oldest
        #expect(model.makeInboxGroups().index.waiting.map(\.conversationId) == ["older", "mobile-card"])
        model.inbox.sort = .project
        let index = model.makeInboxGroups().index
        #expect(index.waiting.map(\.conversationId) == ["mobile-card", "older"])
        #expect(index.waitingGroups.map(\.heading) == [.project("Build")])
        #expect(index.withCoFounderGroups.map(\.heading) == [.project("Design")])
        model.showInboxList(archive: true)
        #expect(model.makeInboxGroups().index.waitingGroups.map(\.heading) == [.project("Build")])
        model.showInboxList(archive: false)

        model.destination = .inbox
        try await withWindow(NavigationStack { MobileInboxView() }.environment(model)) { view in
            try await waitForLayout(view) {
                model.inboxGroups.index.sort == .project && probe.sortMenus > 0 && self.containsScrollView(view)
            }
            let menus = probe.sortMenus
            // A poll and typing leave the menu alone.
            await model.inbox.refresh(target: "fixture", client: model.inboxClient())
            model.inbox.drafts.setReply("Typing", for: "older")
            defer { model.inbox.drafts.setReply("", for: "older") }
            try await Task.sleep(for: .milliseconds(300))
            view.layoutIfNeeded()
            #expect(probe.sortMenus == menus)

            model.inbox.sort = .oldest
            try await waitForLayout(view) {
                model.inboxGroups.index.sort == .oldest && probe.sortMenus > menus
            }
            #expect(model.inboxGroups.index.conversationIds == ["older", "mobile-card", "with-john"])
        }
    }

    @Test func searchShowsBothListsAndSurvivesOpeningAResult() async throws {
        let (model, _) = try await fixture()
        model.destination = .inbox
        try await withWindow(NavigationStack { MobileInboxView() }.environment(model)) { view in
            model.inbox.filter = "release"
            try await waitForLayout(view) {
                model.inboxGroups.index.rows.contains { $0.searchLocation == .inbox }
                    && model.inboxGroups.index.rows.contains { $0.searchLocation == .archive }
            }
            await MobileInboxView.openConversation(model, id: "mobile-archived")
            #expect(model.inbox.filter == "release")
            #expect(model.inbox.open?.id == "mobile-archived")
            model.inbox.showIndex()
            #expect(model.inbox.filter == "release")

            model.showInboxList(archive: true)
            #expect(model.inbox.filter.isEmpty)
            try await waitForLayout(view) {
                model.inboxGroups.index.conversationIds == ["with-seat", "mobile-archived"]
            }
        }
    }

    @Test func openingACardShowsItsReaderAndAnAnswerSendsTheDetailAndShowsTheList() async throws {
        let (model, plugin) = try await fixture()
        try await withWindow(NavigationStack { MobileInboxView() }.environment(model)) { view in
            await MobileInboxView.openConversation(model, id: "mobile-card")
            try await waitForLayout(view) { self.navigationTitle(in: view) == "Choose a release" }
            let question = try #require(model.inbox.openQuestion)
            let recommendation = try #require(question.options.last)
            #expect(MobileInboxMessageView.isRecommended(recommendation, in: question))
            model.inbox.drafts.setReply("Ship when green", for: "mobile-card")
            defer { model.inbox.drafts.setReply("", for: "mobile-card") }
            await MobileInboxMessageView.answer(model, message: question, option: recommendation.n)
            #expect(await plugin.lastInput("answer") == [
                "id": "mobile-card", "option": 2, "text": "Ship when green", "delivery": "steer",
            ])
            // The plugin closes the card with the answer; the client asks nothing more and the list shows again.
            #expect(await plugin.lastInput("close") == nil)
            #expect(await plugin.state("mobile-card") == "closed")
            #expect(model.inbox.selection == nil)
            #expect(model.inbox.open == nil)
            #expect(model.inbox.drafts.reply("mobile-card").isEmpty)
        }
    }

    @Test func offlineCardKeepsTheDraftAndRejectsActionsUntilTryAgain() async throws {
        let (model, plugin) = try await fixture()
        let id = "mobile-card"
        await MobileInboxView.openConversation(model, id: id)
        model.inbox.showIndex()
        await model.inbox.select(id, client: nil)
        let question = try #require(model.inbox.openQuestion)
        #expect(model.inbox.detailFailure != nil)
        #expect(!model.inbox.canActOnConversation)
        model.inbox.drafts.setReply("Leave this here", for: id)
        defer { model.inbox.drafts.setReply("", for: id) }

        // Even with a client available again, a held card cannot send.
        await MobileInboxMessageView.answer(model, message: question, option: 1)
        #expect(!(await MobileInboxConversationView.sendReply(model, id: id)))
        await MobileInboxView.openConversation(model, id: id)
        #expect(model.inbox.canActOnConversation)
        #expect(model.inbox.detailFailure == nil)
        #expect(model.inbox.drafts.reply(id) == "Leave this here")
        #expect(await plugin.lastInput("answer") == nil)
        #expect(await plugin.lastInput("send") == nil)
    }

    @Test func draftEditsUpdateOnlyThePhoneComposer() async throws {
        let (model, _) = try await fixture()
        let id = "mobile-card"
        let probe = InboxBuildProbe(model.inbox)
        InboxBuildProbe.recording = probe
        model.inbox.drafts.setReply("", for: id)
        defer {
            InboxBuildProbe.recording = nil
            model.inbox.drafts.setReply("", for: id)
        }

        await MobileInboxView.openConversation(model, id: id)
        try await withWindow(NavigationStack { MobileInboxView() }.environment(model)) { view in
            try await waitForLayout(view) {
                probe.reader > 0 && probe.composer > 0 && self.navigationTitle(in: view) == "Choose a release"
            }
            let reader = probe.reader
            let composer = probe.composer
            model.inbox.drafts.setReply("First", for: id)
            try await waitForLayout(view) { probe.composer > composer }
            let edited = probe.composer
            model.inbox.drafts.setReply("", for: id)
            try await waitForLayout(view) { probe.composer > edited }
            #expect(probe.reader == reader)
        }
    }

    @Test func sendingAMultilineReplyLeavesItWaitingOnTheSeatAndShowsTheList() async throws {
        let (model, plugin) = try await fixture()
        await MobileInboxView.openConversation(model, id: "mobile-archived")
        #expect(model.inbox.open?.state == .closed)
        let reply = "First line\nSecond line"
        model.inbox.drafts.setReply(reply, for: "mobile-archived")
        defer { model.inbox.drafts.setReply("", for: "mobile-archived") }
        let sent = await MobileInboxConversationView.sendReply(model, id: "mobile-archived")
        #expect(sent)
        #expect(await plugin.lastInput("send") == ["id": "mobile-archived", "text": .string(reply), "delivery": "steer"])
        #expect(await plugin.lastInput("close") == nil)
        #expect(await plugin.state("mobile-archived") == "waiting_on_seat")
        #expect(model.inbox.selection == nil)
        #expect(model.inbox.open == nil)
        #expect(model.inbox.drafts.reply("mobile-archived").isEmpty)
    }

    @Test func seatsListRendersSingleAndSplitSeatsInReadoutOrder() async throws {
        let (model, _) = try await fixture()
        let host = try #require(model.hosts.first)
        host.agents["design"] = try #require(Agent(["id": "design", "status": "idle"]))
        host.agents["build"] = try #require(Agent(["id": "build", "status": "running", "model": "decision-model"]))
        host.agents["dispatch"] = try #require(Agent(["id": "dispatch", "status": "idle", "model": "dispatch-model"]))
        host.childSummaries["worker"] = ChildSessionSummary(id: "worker", parentAgentId: "build", status: .running, bucket: .running)
        host.childSummaries["other-worker"] = ChildSessionSummary(id: "other-worker", parentAgentId: "dispatch",
                                                                  status: .running, bucket: .running)
        await model.seats.refresh(client: model.inboxClient())
        let page = model.makeSeatsPage()
        #expect(page.cards.map(\.name) == ["Design", "Build"])
        let design = try #require(page.cards.first)
        #expect(design.primarySession.session?.agentId == "design")
        #expect(design.coordinatorSession == nil)
        let build = try #require(page.cards.last)
        #expect(build.primarySession.session?.agentId == "build")
        #expect(build.coordinatorSession?.session?.agentId == "dispatch")
        #expect(model.inbox.seatAgentIds == ["build", "dispatch"])
        #expect(build.conversations.map(\.id) == ["older", "mobile-card", "with-seat"])
        #expect(build.runningWorkers == 2)
        let plan = try #require(build.plans.first)
        #expect(plan.name == "release.md")
        #expect((plan.progress?.total.bar.onMain ?? 0) > 0)
        #expect((plan.progress?.total.bar.built ?? 0) > 0)
        #expect((plan.progress?.total.bar.running ?? 0) > 0)
        #expect(plan.progress?.total.text == SeatsPage.progressText(SeatProgressCounts(onMain: 1, built: 4, running: 2, notStarted: 3)))
        #expect(plan.progress?.total.text.contains(String(localized: "\(4) built", bundle: AppBuild.resources)) == true)
        try await withWindow(NavigationStack { MobileSeatsView() }.environment(model)) { view in
            try await waitForLayout(view) { model.seatsPage == page && self.containsScrollView(view) }
        }
    }

    @Test func workshopChatsAndAuxiliaryWorkersAreAvailableInKarkhana() async throws {
        let (model, plugin) = try await fixture()
        let host = try #require(model.hosts.first)
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        host.workspaces["main"] = Workspace(["id":"main", "projectId":"sa", "projectDisplayName":"SA",
                                             "projectRootPath":"/strengtharchitect", "workspaceDirectory":"/strengtharchitect/main"])
        for id in ["build", "dispatch", "mine", "worker", "orphan"] {
            var fields: [String: JSONValue] = ["id": .string(id), "workspaceId":"main", "status":"idle"]
            if id == "worker" || id == "orphan" {
                fields["labels"] = ["paseo.parent-agent-id": .string(id == "worker" ? "dispatch" : "gone")]
            }
            host.agents[id] = Agent(.object(fields))
        }
        let filter = try #require(model.seatSidebarFilter())
        let hidden = Set(host.agents.values.filter { filter.hides($0, on: host.id, workspaces: host.workspaces) }.map(\.id))
        #expect(hidden == ["build", "dispatch", "worker", "orphan"])
        #expect(model.groups.isEmpty)
        #expect(Set(model.sidebar.groups[0].agents.map(\.id)) == ["mine", "orphan"])
        #expect(Set(model.sidebar.groups[1].agents.map(\.id)) == ["build", "dispatch"])
        let sessions = ProjectSessions()
        await sessions.load(model)
        #expect(Set(sessions.rows.map(\.id.agentId)) == hidden)
        for row in sessions.rows {
            model.openSeatSession(row.id)
            #expect(model.destination == .agent(row.id))
        }
    }

    @Test func rendersBothAccessoryPoolMatchesOnThePhone() async throws {
        let (model, _) = try await fixture()
        let host = try #require(model.hosts.first)
        let plugin = try MobileInboxPlugin(projectName: "Accessory pool redesign")
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        host.workspaces["main"] = Workspace(["id": "main", "projectRootPath": "/strengtharchitect"])
        host.agents["build"] = Agent(["id": "build", "workspaceId": "main", "title": "Project planning"])
        host.agents["chat"] = Agent(["id": "chat", "workspaceId": "main", "title": "Accessory pool design"])
        model.search = "Accessory pool"
        #expect(model.sidebar.groups.map { $0.rows.count } == [1, 1])
        try await withWindow(SidebarView(showSettings: .constant(false), showAddHost: .constant(false)).environment(model)) { view in
            try await waitForLayout(view) { model.sidebarContent != nil && self.containsScrollView(view) }
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
            }
            let png = try #require(image.pngData())
            if #available(iOS 26.0, *) { Attachment.record(png, named: "phone-karkhana.png") }
        }
    }

    private func fixture() async throws -> (AppModel, MobileInboxPlugin) {
        let model = try SidebarTestFixture.model(projects: 0)
        // Keep the fixture transport for checking the payload at the same boundary as the real daemon.
        let plugin = try MobileInboxPlugin()
        let fixtureClient = InboxClient(transport: plugin)
        model.inboxClientForTests = fixtureClient
        await model.inbox.refresh(target: "fixture", client: fixtureClient)
        return (model, plugin)
    }

    private func withWindow<V: View>(_ content: V, run: (UIView) async throws -> Void) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        let controller = UIHostingController(rootView: content)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        await Task.yield()
        try await run(controller.view)
    }

    private func waitForLayout(_ view: UIView, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            view.layoutIfNeeded()
        }
        try #require(ready())
    }

    private func navigationTitle(in view: UIView) -> String? {
        if let bar = view as? UINavigationBar { return bar.topItem?.title }
        return view.subviews.lazy.compactMap { self.navigationTitle(in: $0) }.first
    }

    private func containsScrollView(_ view: UIView) -> Bool {
        view is UIScrollView || view.subviews.contains(where: containsScrollView)
    }
}

private actor MobileInboxPlugin: InboxTransport {
    private let list: JSONValue
    private let seatState: JSONValue
    private var conversations: [String: [String: JSONValue]]
    private var inputs: [String: [String: JSONValue]] = [:]

    init(projectName: String = "Build") throws {
        list = try JSONValue.parse("""
        { "conversations": [
            { "id": "older", "subject": "Earlier question", "seat": "Build", "state": "waiting_on_you",
              "updatedAt": "2026-01-01T08:00:00Z" },
            { "id": "mobile-card", "kind": "card", "subject": "Choose a release", "seat": "Build",
              "state": "waiting_on_you", "updatedAt": "2026-01-01T09:00:00Z", "snippet": "Which release?" },
            { "id": "with-seat", "subject": "Next round", "seat": "Build", "state": "waiting_on_seat" },
            { "id": "with-john", "subject": "Review the release", "seat": "Design", "state": "waiting_on_you",
              "to": "hanley" },
            { "id": "mobile-archived", "subject": "Past release", "seat": "Build", "state": "closed" }
          ], "seats": [{ "name": "Design" },
                       { "name": "\(projectName)", "agentId": "build", "coordinatorAgentId": "dispatch" }] }
        """)
        seatState = try JSONValue.parse("""
        { "schema": "seat.state.v1", "seats": [
            { "seat": "Design", "agentId": "design", "plans": [] },
            { "seat": "Build", "agentId": "build", "coordinator": {"agentId": "dispatch"}, "plans": [{
                "root": "docs/release.md", "kind": "file", "progress": [
                  { "file": "docs/release.md", "onMain": 1, "atGate": 0, "built": 4, "running": 2, "notStarted": 3 }
                ]
            }] }
        ] }
        """)
        let card = try JSONValue.parse("""
        { "id": "mobile-card", "kind": "card", "subject": "Choose a release", "seat": "Build", "state": "waiting_on_you",
          "updatedAt": "2026-01-01T09:00:00Z",
          "messages": [{ "id": "question", "from": "Build", "text": "**Which release?**",
                         "options": [{ "n": 1, "text": "Today" }, { "n": 2, "text": "Tomorrow" }],
                         "recommendation": "2: wait for results." }] }
        """)
        let archived = try JSONValue.parse("""
        { "id": "mobile-archived", "subject": "Past release", "seat": "Build", "state": "closed",
          "messages": [{ "id": "initial", "from": "Build", "text": "The previous release passed." }] }
        """)
        conversations = ["mobile-card": card.objectValue ?? [:], "mobile-archived": archived.objectValue ?? [:]]
    }

    func lastInput(_ method: String) -> [String: JSONValue]? { inputs[method] }

    func state(_ id: String) -> String? { conversations[id]?["state"]?.stringValue }

    func invoke(_ method: String, _ input: [String: JSONValue]) async throws -> JSONValue {
        inputs[method] = input
        if method == "list" { return list }
        if method == "seat_state" { return seatState }
        guard let id = input["id"]?.stringValue, var record = conversations[id] else {
            throw InboxError.invalidResponse(method)
        }
        switch method {
        case "get":
            return .object(record)
        case "answer", "send":
            var message: [String: JSONValue] = ["id": "sent", "from": .string(SAInbox.ownerSender)]
            message["text"] = input["text"]
            message["answer"] = input["option"]
            record["state"] = method == "answer" ? "closed" : "waiting_on_seat"
            record["messages"] = .array((record["messages"]?.arrayValue ?? []) + [.object(message)])
            conversations[id] = record
            return .object(record)
        default:
            throw InboxError.invalidResponse(method)
        }
    }
}
