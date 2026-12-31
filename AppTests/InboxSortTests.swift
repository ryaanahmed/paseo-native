import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The index's three orders, made in the derivation: newest first (the order it always had), oldest first, and by
/// project, in the inbox, Archive and search; the keys walking them; and the choice kept on the device.
@MainActor @Suite(.serialized) struct InboxSortTests {
    /// Four active projects, one named in lower case and two that differ only by a number, each with mail; John's
    /// mail in two of them; Archive with a project of its own that has no seat any more.
    static let listJSON = """
    {"seats":[
      {"assignmentId":"z","name":"zulu","state":"active","agentId":"zulu-seat"},
      {"assignmentId":"a","name":"Alpha","state":"active","agentId":"alpha-seat"},
      {"assignmentId":"b","name":"Bravo 10","state":"active"},
      {"assignmentId":"c","name":"Bravo 9","state":"active"}],
     "conversations":[
      {"id":"z1","assignmentId":"z","state":"waiting_on_you","subject":"Needle z","updatedAt":"2026-12-05T10:00:00Z"},
      {"id":"z2","assignmentId":"z","state":"waiting_on_you","updatedAt":"2026-12-05T12:00:00Z"},
      {"id":"a1","assignmentId":"a","state":"waiting_on_you","subject":"Needle a","updatedAt":"2026-12-05T11:00:00Z"},
      {"id":"b10","assignmentId":"b","state":"waiting_on_you","updatedAt":"2026-12-05T09:00:00Z"},
      {"id":"b9","assignmentId":"c","state":"waiting_on_you","updatedAt":"2026-12-05T08:00:00Z"},
      {"id":"j1","assignmentId":"z","state":"waiting_on_you","to":"hanley","subject":"Needle j","updatedAt":"2026-12-05T13:00:00Z"},
      {"id":"j2","assignmentId":"a","state":"waiting_on_you","to":"hanley","updatedAt":"2026-12-05T07:00:00Z"},
      {"id":"x1","assignmentId":"z","state":"closed","subject":"Needle x1","updatedAt":"2026-12-05T06:00:00Z"},
      {"id":"x2","assignmentId":"a","state":"closed","subject":"Needle x2","updatedAt":"2026-12-05T14:00:00Z"},
      {"id":"x3","seat":"Gone","state":"closed","updatedAt":"2026-12-05T15:00:00Z"}]}
    """

    /// The inbox read from `json` on the launch fixture's host, whose sessions can carry questions.
    static func model(_ json: String = listJSON) async throws -> (AppModel, HostStore, FakeInboxPlugin) {
        let (model, host) = InboxFirstLaunchTests.launchModel()
        let plugin = FakeInboxPlugin(["list": try JSONValue.parse(json)])
        let client = InboxClient(transport: plugin)
        model.inboxClientForTests = client
        await model.inbox.refresh(target: host.id, client: client)
        model.destination = .inbox
        model.keyboard.pane = .main
        return (model, host, plugin)
    }

    static func ids(_ rows: [InboxIndexRow]) -> [String] { rows.compactMap(\.conversationId) }

    // MARK: The three orders

    @Test func newestFirstIsTheDefaultAndKeepsTodaysOrder() async throws {
        let (model, _, _) = try await Self.model()
        #expect(model.inbox.sort == .newest)
        let index = model.makeInboxGroups().index
        #expect(Self.ids(index.waiting) == ["z2", "a1", "z1", "b10", "b9"])
        #expect(Self.ids(index.withCoFounder) == ["j1", "j2"])
        // One run without a heading over each section: the list draws as it did.
        #expect(index.waitingGroups == [InboxIndexGroup(heading: .untitled, rows: 0..<5)])
        #expect(index.withCoFounderGroups == [InboxIndexGroup(heading: .untitled, rows: 0..<2)])

        // The default and an explicit newest first make the same index as before the choice existed.
        let groups = model.makeInboxGroups()
        #expect(InboxIndex.make(groups, done: false, filter: "", sort: .newest) == InboxIndex.make(groups, done: false, filter: ""))
        #expect(InboxIndex.make(groups, done: false, filter: "").waiting.map(\.id)
                    == InboxIndex.newestFirst(groups.waitingOnYou).map { "c:" + $0.id })
    }

    @Test func theInboxInEachOrder() async throws {
        let (model, _, _) = try await Self.model()
        defer { model.inbox.sort = .newest }

        model.inbox.sort = .oldest
        var index = model.makeInboxGroups().index
        #expect(index.sort == .oldest)
        #expect(Self.ids(index.waiting) == ["b9", "b10", "z1", "a1", "z2"])
        #expect(Self.ids(index.withCoFounder) == ["j2", "j1"])
        #expect(index.waitingGroups.map(\.heading) == [.untitled])

        // Titles as a person reads them: case aside, and 9 before 10. Newest first inside each; John's mail stays
        // in its own section, grouped the same way.
        model.inbox.sort = .project
        index = model.makeInboxGroups().index
        #expect(Self.ids(index.waiting) == ["a1", "b9", "b10", "z2", "z1"])
        #expect(index.waitingGroups == [
            InboxIndexGroup(heading: .project("Alpha"), rows: 0..<1),
            InboxIndexGroup(heading: .project("Bravo 9"), rows: 1..<2),
            InboxIndexGroup(heading: .project("Bravo 10"), rows: 2..<3),
            InboxIndexGroup(heading: .project("zulu"), rows: 3..<5),
        ])
        #expect(Self.ids(index.withCoFounder) == ["j2", "j1"])
        #expect(index.withCoFounderGroups == [
            InboxIndexGroup(heading: .project("Alpha"), rows: 0..<1),
            InboxIndexGroup(heading: .project("zulu"), rows: 1..<2),
        ])
        // What j and k walk is what the list shows, heading by heading.
        #expect(index.conversationIds == ["a1", "b9", "b10", "z2", "z1", "j2", "j1"])
    }

    @Test func archiveInEachOrder() async throws {
        let (model, _, _) = try await Self.model()
        defer { model.inbox.sort = .newest }
        model.showInboxList(archive: true)
        #expect(Self.ids(model.makeInboxGroups().index.waiting) == ["x3", "x2", "x1"])
        model.inbox.sort = .oldest
        #expect(Self.ids(model.makeInboxGroups().index.waiting) == ["x1", "x2", "x3"])
        model.inbox.sort = .project
        let index = model.makeInboxGroups().index
        // A project with no seat any more keeps the name its mail was sent under.
        #expect(Self.ids(index.waiting) == ["x2", "x3", "x1"])
        #expect(index.waitingGroups.map(\.heading) == [.project("Alpha"), .project("Gone"), .project("zulu")])
        #expect(index.withCoFounder.isEmpty)
        #expect(index.withCoFounderGroups.isEmpty)
    }

    @Test func searchInEachOrder() async throws {
        let (model, _, _) = try await Self.model()
        defer { model.inbox.sort = .newest }
        model.inbox.filter = "needle"
        // Newest first: the inbox's matches, John's, then Archive's, each list newest first, as before.
        #expect(Self.ids(model.makeInboxGroups().index.waiting) == ["a1", "z1", "j1", "x2", "x1"])
        model.inbox.sort = .oldest
        #expect(Self.ids(model.makeInboxGroups().index.waiting) == ["z1", "a1", "j1", "x1", "x2"])

        // Project: every match under its project, newest first inside each whichever list holds it, so Alpha's
        // 14:00 Archive mail leads its 11:00 inbox mail, and John's 13:00 mail leads zulu. Labelled as before.
        model.inbox.sort = .project
        for done in [false, true] {
            model.inbox.showDone = done
            model.inbox.filter = "needle"
            let index = model.makeInboxGroups().index
            #expect(Self.ids(index.waiting) == ["x2", "a1", "j1", "z1", "x1"])
            #expect(index.waiting.map(\.searchLocation) == [.archive, .inbox, .inbox, .inbox, .archive])
            #expect(index.waitingGroups == [InboxIndexGroup(heading: .project("Alpha"), rows: 0..<2),
                                            InboxIndexGroup(heading: .project("zulu"), rows: 2..<5)])
        }

        // One project picked: one heading.
        model.inbox.showDone = false
        model.inbox.filter = ""
        model.inbox.project = .assignment("z")
        let picked = model.makeInboxGroups().index
        #expect(picked.waitingGroups.map(\.heading) == [.project("zulu")])
        #expect(Self.ids(picked.waiting) == ["z2", "z1"])
        model.inbox.project = nil
    }

    // MARK: Sessions and Other

    @Test func aWaitingSessionGoesWithItsProjectWhenTheAppCanTellAndUnderOtherWhenNot() async throws {
        let (model, host, _) = try await Self.model()
        defer { model.inbox.sort = .newest }
        let question: [String: JSONValue] = ["pendingPermissions": [["id": "p", "name": "Bash"]]]
        // Alpha's seat asks, a worker Zulu's seat started asks, and a session no project knows asks.
        host.agents["alpha-seat"] = InboxModelTests.session("alpha-seat", question)
        var worker = question
        worker["labels"] = ["paseo.parent-agent-id": "zulu-seat"]
        host.agents["worker"] = InboxModelTests.session("worker", worker)
        host.agents["stray"] = InboxModelTests.session("stray", question)

        model.inbox.sort = .project
        let index = model.makeInboxGroups().index
        #expect(index.waiting.map(\.id) == [
            "c:a1", "p:\(host.id)|alpha-seat",
            "c:b9", "c:b10",
            "c:z2", "c:z1", "p:\(host.id)|worker",
            "p:\(host.id)|stray",
        ])
        #expect(index.waitingGroups.map(\.heading) == [
            .project("Alpha"), .project("Bravo 9"), .project("Bravo 10"), .project("zulu"), .other,
        ])
        #expect(index.waitingGroups.last?.rows == 7..<8)

        // Newest and oldest keep the sessions after the conversations, as the index always had them.
        model.inbox.sort = .oldest
        #expect(model.makeInboxGroups().index.waiting.suffix(3).allSatisfy { $0.conversationId == nil })
    }

    @Test func aConversationWhoseProjectIsNotKnownGoesUnderOtherLast() {
        let known = InboxConversation(.object(["id": "k", "assignmentId": "k", "seat": "Known", "state": "waiting_on_you",
                                               "updatedAt": "2026-12-05T08:00:00Z"]))!
        let unknown = InboxConversation(.object(["id": "u", "assignmentId": "u", "seat": "Unknown", "state": "waiting_on_you",
                                                 "updatedAt": "2026-12-05T09:00:00Z"]))!
        let groups = InboxGroups.make(conversations: [unknown, known], prompts: [])
        let titles = InboxProjectTitles(names: [.assignment("k"): "Known"])
        let index = InboxIndex.make(groups, done: false, filter: "", sort: .project, titles: titles)
        #expect(index.ids == ["c:k", "c:u"])
        #expect(index.waitingGroups == [InboxIndexGroup(heading: .project("Known"), rows: 0..<1),
                                        InboxIndexGroup(heading: .other, rows: 1..<2)])
    }

    /// Mail whose summary names no seat and no assignment: the plugin's decoder takes it with an empty seat, and the
    /// project directory makes an entry with that empty name.
    @Test func mailFromASeatWithNoNameGoesUnderOtherNeverABlankHeading() async throws {
        let json = """
        {"seats":[{"assignmentId":"a","name":"Alpha","state":"active","agentId":"alpha-seat"}],
         "conversations":[
          {"id":"a1","assignmentId":"a","state":"closed","subject":"Needle a","updatedAt":"2026-12-05T11:00:00Z"},
          {"id":"n1","state":"closed","subject":"Needle n","updatedAt":"2026-12-05T12:00:00Z"},
          {"id":"n2","seat":" ","state":"waiting_on_you","subject":"Needle w","updatedAt":"2026-12-05T10:00:00Z"}]}
        """
        let (model, _, _) = try await Self.model(json)
        defer { model.inbox.sort = .newest }
        #expect(model.inbox.projects.entry(.formerSeat(""))?.name == "")
        model.inbox.sort = .project

        model.showInboxList(archive: true)
        let archive = model.makeInboxGroups().index
        #expect(Self.ids(archive.waiting) == ["a1", "n1"])
        #expect(archive.waitingGroups == [InboxIndexGroup(heading: .project("Alpha"), rows: 0..<1),
                                          InboxIndexGroup(heading: .other, rows: 1..<2)])

        // A name of spaces is no name either, in the inbox and in search.
        model.showInboxList(archive: false)
        #expect(model.makeInboxGroups().index.waitingGroups == [InboxIndexGroup(heading: .other, rows: 0..<1)])
        model.inbox.filter = "needle"
        let found = model.makeInboxGroups().index
        #expect(Self.ids(found.waiting) == ["a1", "n1", "n2"])
        #expect(found.waitingGroups.map(\.heading) == [.project("Alpha"), .other])
    }

    @Test func oldestFirstBreaksTiesByThePluginsOrderAndKeepsUndatedMailLast() {
        let a = InboxModelTests.conversation("a", "waiting_on_you", updated: "2026-12-05T10:00:00Z")
        let b = InboxModelTests.conversation("b", "waiting_on_you", updated: "2026-12-05T12:00:00Z")
        let c = InboxModelTests.conversation("c", "waiting_on_you", updated: "2026-12-05T10:00:00Z")
        let none = InboxConversation(.object(["id": "n", "state": "waiting_on_you"]))!
        #expect(InboxIndex.oldestFirst([none, b, a, c]).map(\.id) == ["a", "c", "b", "n"])
    }

    // MARK: Pages

    @Test func aPageThatBeginsInsideAProjectRepeatsItsHeading() {
        let groups = [InboxIndexGroup(heading: .project("A"), rows: 0..<100),
                      InboxIndexGroup(heading: .project("B"), rows: 100..<300),
                      InboxIndexGroup(heading: .other, rows: 300..<310)]
        #expect(InboxIndex.groups(groups, within: 0..<240) == [InboxIndexGroup(heading: .project("A"), rows: 0..<100),
                                                               InboxIndexGroup(heading: .project("B"), rows: 100..<240)])
        #expect(InboxIndex.groups(groups, within: 240..<310) == [InboxIndexGroup(heading: .project("B"), rows: 240..<300),
                                                                 InboxIndexGroup(heading: .other, rows: 300..<310)])
        #expect(InboxIndex.groups([], within: 0..<240).isEmpty)
    }

    @Test func thePageButtonsAreNamedForWhatThePageHolds() {
        #expect(inboxPageTitle(later: false, sort: .newest) == String(localized: "Show newer", bundle: AppBuild.resources))
        #expect(inboxPageTitle(later: true, sort: .newest) == String(localized: "Show older", bundle: AppBuild.resources))
        #expect(inboxPageTitle(later: false, sort: .oldest) == String(localized: "Show older", bundle: AppBuild.resources))
        #expect(inboxPageTitle(later: true, sort: .oldest) == String(localized: "Show newer", bundle: AppBuild.resources))
        #expect(inboxPageTitle(later: false, sort: .project) == String(localized: "Show previous", bundle: AppBuild.resources))
        #expect(inboxPageTitle(later: true, sort: .project) == String(localized: "Show next", bundle: AppBuild.resources))
    }

    // MARK: The keys follow the order on screen

    /// Waiting on him: b (Zulu, 12:00), e (Zulu, 11:00), a (Alpha, 10:00). With John: d (Zulu, 13:00), c (Alpha,
    /// 11:00). Newest first walks b e a d c, oldest first a e b c d, Project a b e c d.
    static func keysPlugin() -> IndexInboxPlugin {
        func row(_ id: String, _ seat: String, _ at: String, to: String? = nil) -> IndexInboxPlugin.Conversation {
            var c = InboxNavigationTests.conversation(id, "waiting_on_you", at, to: to)
            c.seat = seat
            return c
        }
        let john = InboxRecordTests.coFounderRecipient
        return IndexInboxPlugin([
            row("a", "Alpha", "10:00"), row("b", "Zulu", "12:00"), row("e", "Zulu", "11:00"),
            row("c", "Alpha", "11:00", to: john), row("d", "Zulu", "13:00", to: john),
        ])
    }

    @Test func jAndKWalkTheRowsAsEachOrderShowsThem() async {
        let model = await InboxNavigationTests.model(Self.keysPlugin())
        defer { model.inbox.sort = .newest }
        let orders: [(InboxSort, [String])] = [(.newest, ["b", "e", "a", "d", "c"]), (.oldest, ["a", "e", "b", "c", "d"]),
                                               (.project, ["a", "b", "e", "c", "d"])]
        for (sort, expected) in orders {
            model.inbox.sort = sort
            model.inboxGroups = model.makeInboxGroups()
            model.keyboard.inboxRow = nil
            var walked: [String] = []
            for _ in expected {
                InboxNavigationTests.press(model, "j")
                walked.append(model.keyboard.inboxRow ?? "none")
            }
            #expect(walked == expected.map { "c:" + $0 }, "\(sort)")
            InboxNavigationTests.press(model, "k")
            #expect(model.keyboard.inboxRow == "c:" + expected[expected.count - 2], "\(sort)")
        }
    }

    @Test func theReadersNextAndPreviousFollowTheOrderOnScreen() async {
        let model = await InboxNavigationTests.model(Self.keysPlugin())
        defer { model.inbox.sort = .newest }
        model.inbox.sort = .project
        model.inboxGroups = model.makeInboxGroups()
        await InboxNavigationTests.open(model, "a")
        InboxNavigationTests.press(model, "j")
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "b" })
        InboxNavigationTests.press(model, "j")
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "e" })
        // From the last of the inbox's own rows into John's, past the headings.
        InboxNavigationTests.press(model, "j")
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "c" })
        InboxNavigationTests.press(model, "k")
        #expect(await InboxKeyboardTests.until { model.inbox.open?.id == "e" })
    }

    @Test func archivingHighlightsTheNextRowInTheOrderOnScreen() async {
        let expected: [(InboxSort, String)] = [(.newest, "c:a"), (.oldest, "c:b"), (.project, "c:c")]
        for (sort, next) in expected {
            let model = await InboxNavigationTests.model(Self.keysPlugin())
            model.inbox.sort = sort
            model.inboxGroups = model.makeInboxGroups()
            await InboxNavigationTests.open(model, "e")
            InboxNavigationTests.press(model, "e")
            #expect(await InboxKeyboardTests.until { model.inbox.selection == nil })
            #expect(model.keyboard.inboxRow == next, "\(sort)")
            model.inbox.sort = .newest
        }
    }

    @Test func changingTheSortKeepsTheHighlightAndCallsNothing() async {
        let plugin = Self.keysPlugin()
        let model = await InboxNavigationTests.model(plugin)
        defer { model.inbox.sort = .newest }
        model.keyboard.inboxRow = "c:e"
        let calls = await plugin.calls.count
        for sort in [InboxSort.project, .oldest, .newest] {
            model.inbox.sort = sort
            model.inboxGroups = model.makeInboxGroups()
            #expect(model.keyboard.inboxRow == "c:e")
            #expect(model.navInboxRows.contains("c:e"))
        }
        // j from the kept highlight goes to the row after it in the new order.
        model.inbox.sort = .project
        model.inboxGroups = model.makeInboxGroups()
        InboxNavigationTests.press(model, "j")
        #expect(model.keyboard.inboxRow == "c:c")
        #expect(await plugin.calls.count == calls)
    }

    // MARK: Kept on the device

    @Test func theSortIsRememberedOnThisDeviceBetweenLaunches() {
        let previous = AppDefaults.store.string(forKey: InboxModel.sortKey)
        defer { AppDefaults.store.set(previous, forKey: InboxModel.sortKey) }
        AppDefaults.store.removeObject(forKey: InboxModel.sortKey)
        #expect(AppModel().inbox.sort == .newest)

        let model = AppModel(testHosts: [])
        model.inbox.sort = .project
        #expect(AppDefaults.store.string(forKey: InboxModel.sortKey) == "project")
        #expect(AppModel().inbox.sort == .project)
        model.inbox.sort = .oldest
        #expect(AppModel().inbox.sort == .oldest)

        // A value this build does not know falls back to newest first.
        AppDefaults.store.set("someday", forKey: InboxModel.sortKey)
        #expect(AppModel().inbox.sort == .newest)
    }
}
