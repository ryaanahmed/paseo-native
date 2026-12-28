import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

@MainActor @Suite(.serialized) struct WorkshopTests {
    @Test func badgeAndDirectoryShareOneDecisionPerThreadAcrossFilters() async throws {
        let response: JSONValue = [
            "seats": [["name": "Engine"], ["name": "Tooling"]],
            "conversations": [
                ["id": "both", "seat": "Engine", "state": "waiting_on_you", "to": "both",
                 "subject": "Choose", "snippet": "Release today?"],
                ["id": "mine", "seat": "Engine", "state": "waiting_on_you"],
                ["id": "other", "seat": "Unlisted", "state": "waiting_on_you"],
                ["id": "john", "seat": "Engine", "state": "waiting_on_you", "to": "hanley"],
                ["id": "reply", "seat": "Engine", "state": "waiting_on_you", "needsAnswer": false],
                ["id": "done", "seat": "Engine", "state": "closed", "progress": "Answered"],
                ["id": "sent", "seat": "Engine", "state": "waiting_on_seat"]
            ]
        ]
        let model = await InboxNavigationTests.model(FakeInboxPlugin(["list": response]))
        let workshop = model.seats.workshop
        let served = model.inbox.list.conversations
        #expect(served.count == 7)

        // The list reader refuses a repeated thread, so repeat one here to prove the badge counts it once.
        workshop.update(page: model.makeSeatsPage(), state: nil, conversations: served + served.prefix(1))
        workshop.select("Engine")
        #expect(workshop.detail?.withJohn.map(\.id) == ["john"])
        #expect(workshop.detail?.history.map(\.id) == ["done"])
        #expect(workshop.detail?.followUps.map(\.id) == ["reply"])
        #expect(workshop.detail?.card.conversations.map(\.id) == ["both", "mine", "sent"])
        workshop.search = "tool"
        #expect(workshop.projects.map(\.id) == ["Tooling"])
        workshop.filter = .working
        #expect(workshop.projects.isEmpty)
        #expect(workshop.needsYou.map(\.id) == ["both", "mine", "other"])
        #expect(workshop.needsYou.first?.snippet == "Release today?")
        #expect(workshop.needsYou.count == model.inbox.waitingCount)
        #expect(workshop.rowIDs == ["c:both", "c:mine", "c:other"])
    }

    @Test func keyboardOpensTheFullReaderAndReturnsToWorkshopAfterBackAndAnswer() async throws {
        let plugin = InboxNavigationTests.plugin()
        let model = await InboxNavigationTests.model(plugin)
        model.destination = .seats
        let workshop = model.seats.workshop
        let follow = Task { await model.followSeatsPage() }
        defer { follow.cancel() }
        #expect(await InboxConversationTests.until { workshop.needsYou.count == 2 })
        workshop.search = "eng"
        model.performNav(.first)
        model.performNav(.activate)
        #expect(await InboxConversationTests.until { model.inbox.openQuestion != nil })
        #expect(model.navMainPage == .inboxReader)
        #expect(model.inbox.open?.messages.count == 3)
        #expect(model.inbox.openQuestion?.files == ["/calendar.md"])
        #expect(model.inbox.openQuestion?.options.last?.files == ["/schedule.md"])

        // A note begun in Needs you is still there from the project's thread.
        let previous = model.inbox.drafts.reply("b")
        defer { model.inbox.drafts.setReply(previous, for: "b") }
        model.inbox.drafts.setReply("Use next week", for: "b")
        InboxNavigationTests.press(model, "u")
        #expect(model.navMainPage == .seats)
        #expect(workshop.search == "eng")
        let project = try #require(workshop.detail?.card)
        model.openSeatConversation("b", project: project.id)
        #expect(await InboxConversationTests.until { model.inbox.openQuestion != nil })
        #expect(model.inbox.drafts.reply("b") == "Use next week")
        InboxNavigationTests.press(model, "2")
        #expect(await InboxConversationTests.until { workshop.needsYou.map(\.id) == ["a"] })
        #expect(model.inbox.waitingCount == 1)
        #expect(model.navMainPage == .seats)
        #expect(workshop.detail?.history.first?.id == "b")
        let answers = await plugin.calls.filter { $0.method == "answer" }
        #expect(answers.count == 1)
        #expect(answers.first?.input["text"] == "Use next week")
        #expect(answers.first?.input["id"] == "b")

        // A late message reopens a different archived thread without losing the answered card.
        await plugin.seatWrites("x", text: "One more thing", at: "2026-12-05T17:00:00Z")
        await model.inbox.refresh(target: "winbox", client: model.inboxClient())
        #expect(await InboxConversationTests.until { workshop.needsYou.first?.id == "x" })
        #expect(workshop.detail?.history.map(\.id) == ["b"])
    }

    @Test func anAnswerFromJohnClosesTheSameQuestionEvenAfterAPlainFollowUp() async throws {
        let plugin = InboxNavigationTests.plugin()
        let model = await InboxNavigationTests.model(plugin)
        let client = try #require(model.inboxClient())
        await model.inbox.select("b", client: client)
        _ = try await client.answer("b", option: 1, note: nil, delivery: .steer)
        await model.inbox.refresh(target: "winbox", client: client)
        #expect(!(await model.inbox.answer(2, client: client)))
        #expect(await plugin.calls.filter { $0.method == "answer" }.count == 1)

        let reopened = InboxModelTests.card([
            InboxModelTests.message("q", from: "Engine", options: 2),
            InboxModelTests.message("answer", from: "hanley", answer: 1),
            InboxModelTests.message("note", from: "Engine")
        ])
        #expect(openCardQuestion(reopened) == nil)
    }

    @Test func replacingTheSessionKeepsTheProjectAndItsDraftWhileOtherWorkRuns() throws {
        let workshop = Workshop()
        let inbox = InboxModelTests.makeInbox()
        let questions = [InboxModelTests.conversation("card", "waiting_on_you")]
        inbox.drafts.setReply("More context", for: "card")
        for id in ["original", "replacement"] {
            let state = try #require(SeatState([
                "schema": "seat.state.v1", "seats": [
                    ["seat": "Engine", "agentId": .string(id),
                     "openRuns": [["agentId": "worker", "row": "A", "outcome": "Compare totals"]]],
                    ["seat": "Tooling"]
                ]
            ]))
            let page = SeatCardTests.page(state: state, sessions: [id: InboxModelTests.session(id)],
                                          running: [id: 1], conversations: questions)
            workshop.update(page: page, state: state, conversations: questions)
            if id == "original" { workshop.select("Engine") }
            #expect(workshop.projects.map(\.id) == ["Engine", "Tooling"])
            #expect(workshop.projects.first?.working == true)
            #expect(workshop.projects.first?.waiting == false)
            #expect(workshop.projects.first?.decisions == 1)
            #expect(workshop.projects.first?.step == "Compare totals")
            #expect(workshop.detail?.card.agentId == id)
            #expect(workshop.detail?.attempts.first?.row == "A")
            let thread = try #require(workshop.detail?.card.conversations.first)
            #expect(inbox.drafts.reply(thread.id) == "More context")
        }
        workshop.search = "replacement"
        #expect(workshop.projects.map(\.id) == ["Engine"])
    }

    @Test func onlyActiveProjectsReceiveNewMailAndParkingPreservesDraftText() async {
        let live: JSONValue = ["name": "Pilot", "assignmentId": "pilot", "agentId": "p", "state": "active"]
        let paused: JSONValue = ["name": "Pilot", "assignmentId": "pilot", "agentId": "p", "state": "paused"]
        let closed: JSONValue = ["name": "Older", "assignmentId": "older", "agentId": "o", "state": "closed"]
        let parked: JSONValue = ["name": "Future", "assignmentId": "future", "state": "paused"]
        let plugin = FakeInboxPlugin(["list": ["conversations": [], "seats": [live, closed, parked]]])
        let model = await InboxNavigationTests.model(plugin)
        let inbox = model.inbox
        let previous = inbox.drafts.newMessage
        defer { inbox.drafts.setNewMessage(previous) }
        inbox.drafts.setNewMessage(InboxNewMessageDraft())
        model.prepareWorkshopMessage(project: "Future")
        #expect(inbox.drafts.newMessage.isEmpty)
        #expect(inbox.recipientNames == ["", "Pilot"])
        let draft = InboxNewMessageDraft(seat: "Pilot", subject: "Update", text: "What changed?")
        inbox.drafts.setNewMessage(draft)
        #expect(inbox.canWrite)

        await plugin.set("list", ["conversations": [], "seats": [paused, closed, parked]])
        let client = InboxClient(transport: plugin)
        await inbox.refresh(target: "host", client: client)
        #expect(inbox.list.seats.count == 3)
        #expect(inbox.recipients.isEmpty)
        #expect(inbox.selectedRecipient.isEmpty)
        #expect(!inbox.canWrite)
        #expect(!(await inbox.write(.archiving, client: client)))
        #expect(inbox.drafts.newMessage == draft)
        #expect(await plugin.calls.allSatisfy { $0.method != "send" })
    }

    @Test func writePreselectsOnlyAnEmptyDraft() async {
        let model = await InboxNavigationTests.model(InboxNavigationTests.plugin())
        let drafts = model.inbox.drafts
        let previous = drafts.newMessage
        defer { drafts.setNewMessage(previous) }
        drafts.setNewMessage(InboxNewMessageDraft())
        model.prepareWorkshopMessage(project: "Engine")
        #expect(drafts.newMessage.seat == "Engine")

        let pending = InboxNewMessageDraft(seat: "Tooling", subject: "Release", text: "Check the build")
        drafts.setNewMessage(pending)
        model.prepareWorkshopMessage(project: "Engine")
        #expect(drafts.newMessage == pending)
    }

    @Test func largeDirectoryFetchesNoThreadUntilOpened() async {
        let seats: [JSONValue] = (0..<500).map { ["name": .string("Project \($0)")] }
        let plugin = FakeInboxPlugin(["list": ["seats": .array(seats), "conversations": []]])
        let model = await InboxNavigationTests.model(plugin)
        let workshop = model.seats.workshop
        workshop.update(page: model.makeSeatsPage(), state: nil, conversations: [])
        #expect(workshop.projects.count == 500)
        workshop.search = "Project 498"
        #expect(workshop.projects.map(\.id) == ["Project 498"])
        #expect(await plugin.calls.map(\.method) == ["list"])
    }

    @Test func pausedProjectKeepsItsOwnThreadAndOwedAnswers() throws {
        let state = try #require(SeatState([
            "schema": "seat.state.v1", "seats": [
                ["seat":"Migration", "assignmentId":"move", "assignmentState":"paused",
                 "owedAnswers":[["id":"answered"]], "plans":[["root":"plan", "blocked":2]]]
            ]
        ]))
        let mail = try #require(InboxList(["conversations":[
            ["id":"keep","seat":"Previous","assignmentId":"move","state":"waiting_on_you"],
            ["id":"other","seat":"Migration","assignmentId":"other","state":"waiting_on_you"]
        ],"seats":[]]))
        let page = SeatCardTests.page(state: state, sessions: [:], running: [:], conversations: mail.conversations)
        let workshop = Workshop()
        workshop.update(page: page, state: state, conversations: mail.conversations)
        #expect(workshop.needsYou.count == 2)
        #expect(workshop.projects.isEmpty)
        workshop.filter = .parked
        workshop.select("Migration")
        #expect(workshop.detail?.card.conversations.map(\.id) == ["keep"])
        #expect(workshop.detail?.record?.pendingAnswers == 1)
        #expect(workshop.detail?.record?.blockedRows == 2)
        #expect(workshop.projects.first?.decisions == 1)
    }

    @Test func aStartingChatIsVisibleWithoutGrantingAuthority() throws {
        let state = try #require(SeatState(["schema": "seat.state.v1", "seats": [
            ["seat":"Pilot", "assignmentId":"pilot", "assignmentState":"paused",
             "generation":1, "plans":[["root":"plan"]]]
        ]]))
        let seats = SeatsModel()
        let workshop = seats.workshop
        let record = try #require(state.seats.first)
        let start = try #require(WorkshopStart(record))
        let chat = AgentRef(serverId: "host", agentId: "chat")
        let now = Date()
        workshop.update(page: SeatCardTests.page(state: state, sessions: [:], running: [:], conversations: []),
                        state: state, conversations: [])
        workshop.filter = .parked
        #expect(workshop.reserve(start))
        #expect(!workshop.reserve(start))
        workshop.starting(start, session: chat, now: now)
        workshop.release(start)
        workshop.reconcileStarts(state, now: now)
        #expect(workshop.filter == .current)
        #expect(workshop.projects.first?.parked == false)
        #expect(workshop.openingSession(for: record) == chat)
        #expect(workshop.detail?.record?.hasHolder == false)
        #expect(!workshop.reserve(start))
        workshop.reconcileStarts(nil, now: now.addingTimeInterval(120))
        #expect(workshop.projects.isEmpty)
        workshop.starting(start, session: chat, now: now)
        let claimed = try #require(SeatState(["schema": "seat.state.v1", "seats": [
            ["seat":"Pilot", "assignmentId":"pilot", "assignmentState":"active", "agentId":"other", "generation":2]
        ]]))
        workshop.reconcileStarts(claimed, now: now)
        #expect(!workshop.hasStarts)
        #expect(workshop.openingSession(for: record) == nil)
    }

    @Test func parkedFilesUseTheWorkspaceAndExposeSourceProse() {
        let folder = "StrengthArchitect-/docs/plans/example"
        let root = "/dev/strengtharchitect"
        for path in [folder + "/README.md", folder + "/STATUS.md", "docs/plans/task.md"] {
            #expect(seatFilePath(path, session: nil, workspace: root).path == root + "/" + path)
        }
        #expect(seatFilePath("a.md:8", session: "/lane", workspace: root).path == "/lane/a.md")
        let plan = "---\ntype: plan\n---\n# Title\nOwner: App\n\nPurpose across\ntwo lines.\n\n## Status\nFix pending."
        #expect(ParkedPlanPreview.paragraph(plan, current: false) == "Purpose across two lines.")
        #expect(ParkedPlanPreview.paragraph(plan, current: true) == "Fix pending.")
        #expect(ParkedPlanPreview.paragraph("# State\n## Resume here\nOne hold.", current: true) == "One hold.")
    }

    @Test func onlyAnUnclaimedMatchingGenerationCanStart() throws {
        func project(_ state: String = "paused", generation: Int = 1, owner: JSONValue = .null,
                     id: String = "pilot", root: String = "docs/plans/pilot") throws -> SeatRecord {
            try #require(SeatRecord(["seat": "Pilot", "agentId": owner, "assignmentId": .string(id),
                                     "provider": "codex", "model": "gpt-6.3-astra", "thinking": "high",
                                     "generation": .number(Double(generation)), "assignmentState": .string(state),
                                     "plans": [["root": .string(root)]]]))
        }
        let original = try project()
        let start = try #require(WorkshopStart(original))
        let picker = WorkshopDiscussionModel(target: original)
        #expect(picker.start == start)
        #expect(picker.choice == .initial)
        #expect(picker.openingRequest?.contains("start --id pilot") == true)
        #expect(picker.openingRequest?.contains("--generation 1") == true)
        #expect(picker.openingRequest?.contains("planning only") == true)
        #expect(picker.openingRequest?.contains("workspace-inbox") == true)
        picker.resumeImplementation = true
        let resume = try #require(picker.openingRequest)
        #expect(resume.contains("Resume implementation"))
        #expect(resume.contains("--generation 1"))
        #expect(resume.contains("independent holds"))
        #expect(resume.contains("verified closure"))
        #expect(!resume.contains("register --"))
        #expect(!resume.contains("planning only"))
        #expect(WorkshopDiscussionModel(target: original).resumeImplementation == false)
        #expect(try WorkshopStart(project()) == start)
        #expect(try WorkshopStart(project(root: "other")) != start)
        #expect(try WorkshopStart(project(id: "another")) != start)
        #expect(try WorkshopStart(project(id: "bad id")) == nil)
        #expect(try WorkshopStart(project("closed")) == nil)
        #expect(try WorkshopStart(project("active")) == nil)
        #expect(try WorkshopStart(project(owner: "holder")) == nil)
        let later = try #require(WorkshopStart(project(generation: 4)))
        #expect(later != start)
        #expect(later.request(resumeImplementation: false).contains("--generation 4"))
    }

    @Test func modelRequestRequiresTheSameActiveGeneration() throws {
        func project(_ generation: Int, _ state: String) throws -> SeatRecord {
            try #require(SeatRecord(["seat":"A", "agentId":"owner", "assignmentId":"first",
                                     "generation":.number(Double(generation)), "assignmentState":.string(state),
                                     "provider":"custom", "model":"simple"]))
        }
        let original = try project(1, "active")
        let picker = WorkshopDiscussionModel(target: original)
        #expect(picker.choice.provider == "custom")
        #expect(picker.choice.model == "simple")
        #expect(picker.choice.thinking == nil)
        #expect(WorkshopDiscussionModel.sameHolder(original, original))
        #expect(try !WorkshopDiscussionModel.sameHolder(original, project(2, "active")))
        #expect(try !WorkshopDiscussionModel.sameHolder(original, project(1, "paused")))
    }
}
