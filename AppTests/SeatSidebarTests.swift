import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// Both tabs share the same live directory, including chats whose parents have left it.
@MainActor @Suite struct SeatSidebarTests {
    static func workspace(_ id: String, project: String, name: String) -> Workspace {
        Workspace(["id": .string(id), "projectId": .string(project), "projectDisplayName": .string(name),
                   "projectRootPath": .string("/w/" + name), "workspaceDirectory": .string("/w/" + name + "/" + id)])!
    }

    static func session(_ id: String, workspace: String, parent: String? = nil, title: String? = nil, minute: Int = 0) -> Agent {
        var extra: [String: JSONValue] = ["workspaceId": .string(workspace), "cwd": .string("/w/" + workspace),
                                          "updatedAt": .string("2026-12-04T09:\(String(format: "%02d", minute)):00Z")]
        if let parent { extra["labels"] = ["paseo.parent-agent-id": .string(parent)] }
        if let title { extra["title"] = .string(title) }
        return InboxModelTests.session(id, extra)
    }

    /// One host with the seat Engine, his own session and a discussion in the seats' root workspace, a session with
    /// a parent in a lane of the same project, and another project with a parented session of its own.
    static func model(adHoc: Bool = true, otherHosts: [HostStore] = []) async -> (AppModel, HostStore) {
        let host = InboxConversationTests.host()
        host.workspaces["root"] = workspace("root", project: "sa", name: "strengtharchitect")
        host.workspaces["lane"] = workspace("lane", project: "sa", name: "strengtharchitect")
        host.workspaces["calc"] = workspace("calc", project: "rpe", name: "rpecalculator")
        host.agents["engine"] = session("engine", workspace: "root", minute: 50)
        if adHoc {
            host.agents["mine"] = session("mine", workspace: "root", minute: 10)
            host.agents["discuss"] = session("discuss", workspace: "root", title: "Discuss: the plan check", minute: 11)
        }
        // Its parent is gone from the directory, so the chat gets a row of its own.
        host.agents["started-by-seat"] = session("started-by-seat", workspace: "lane", parent: "gone", minute: 55)
        host.agents["calc"] = session("calc", workspace: "calc", minute: 30)
        host.agents["calc-child"] = session("calc-child", workspace: "calc", parent: "gone", minute: 31)
        host.projects["sa"] = Project(["projectId": "sa", "projectDisplayName": "strengtharchitect"])!
        let model = AppModel(testHosts: [host] + otherHosts)
        model.hostFilter = nil
        model.grouping = .project
        model.sort = .updated
        model.projectAliases = [:]
        model.search = ""
        model.labelFilter = []
        let plugin = FakeInboxPlugin(["list": InboxModelTests.listJSON([])])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        return (model, host)
    }

    @Test func eachWorkshopChatHasItsOwnRow() async {
        let (model, host) = await Self.model()
        let groups = model.sidebar.groups
        #expect(groups.map(\.id) == ["discussions", "seats"])
        #expect(groups[0].rows.map(\.agent.id) == ["started-by-seat", "discuss", "mine"])
        #expect(groups[1].rows.map(\.agent.id) == ["engine"])
        #expect(model.groups.map(\.name) == ["rpecalculator"])
        let kids = model.sidebarSessionIndex()
        #expect(kids[host.id + "|root"] == nil)
        #expect(kids[host.id + "|lane"] == nil)
        // Other projects are unchanged: a parented session there still shows.
        #expect(Set((kids[host.id + "|calc"] ?? []).map(\.id)) == ["calc", "calc-child"])
        #expect(model.sidebarListsSession("engine", on: host))
        #expect(model.sidebarListsSession("mine", on: host))
        #expect(model.sidebarListsSession("calc-child", on: host))
    }

    @Test func workshopCollapseKeepsTheViewedChatAndSearchResultsInKeyboardOrder() async {
        let (model, host) = await Self.model()
        let original = model.collapsedGroups
        defer { model.setCollapsedGroups(original) }
        model.setCollapsedGroups([])
        let visited = AgentRef(serverId: host.id, agentId: "discuss")
        let engine = AgentRef(serverId: host.id, agentId: "engine")
        host.agents[engine.agentId] = InboxModelTests.session(engine.agentId, [
            "workspaceId": "root", "attentionReason": "permission"
        ])
        #expect(model.sidebarPresentation.collapsedWorkshopGroups.isEmpty)
        #expect(model.navSidebarRows.map(\.ref.agentId) == ["started-by-seat", "discuss", "mine", "engine"])

        model.destination = .agent(visited)
        model.toggleGroupCollapsed("discussions")
        #expect(model.navSidebarRows.map(\.ref) == [visited, engine])
        model.performNav(.focus(.sidebar))
        model.performNav(.move(1))
        #expect(model.keyboard.sidebarRow?.ref == engine)
        model.performNav(.move(-1))
        #expect(model.keyboard.sidebarRow?.ref == visited)

        model.toggleGroupCollapsed("seats")
        let collapsed = model.sidebarPresentation.collapsedWorkshopGroups
        #expect(collapsed["discussions"]?.viewedChat?.ref == visited)
        #expect(collapsed["seats"]?.viewedChat == nil)
        #expect(collapsed["seats"]?.waitingCount == 1)
        #expect(collapsed["seats"]?.firstWaitingChat == engine)
        #expect(model.navSidebarRows.map(\.ref) == [visited])
        #expect(AppModel(testHosts: [host]).collapsedGroups == ["discussions", "seats"])

        model.destination = .agent(engine)
        #expect(model.sidebarPresentation.collapsedWorkshopGroups["seats"]?.viewedChat?.ref == engine)
        #expect(model.navSidebarRows.map(\.ref) == [engine])

        model.search = "s"
        #expect(model.sidebarPresentation.collapsedWorkshopGroups.isEmpty)
        #expect(model.navSidebarRows.map(\.ref.agentId) == ["started-by-seat", "discuss", "mine", "engine"])
        model.search = ""
        #expect(model.navSidebarRows.map(\.ref) == [engine])
        model.toggleGroupCollapsed("seats")
        model.toggleGroupCollapsed("discussions")
        #expect(model.sidebarPresentation.collapsedWorkshopGroups.isEmpty)
        #expect(model.navSidebarRows.map(\.ref.agentId) == ["started-by-seat", "discuss", "mine", "engine"])
    }

    private func refreshSeats(_ seats: [JSONValue], in model: AppModel, on host: HostStore) async {
        let plugin = FakeInboxPlugin(["list": ["conversations": [], "seats": .array(seats)]])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
    }

    @Test func aParkedProjectUsesItsLastChatEvenAfterItIsRenamed() async {
        let (model, host) = await Self.model()
        host.agents["earlier"] = Self.session("earlier", workspace: "lane", title: "Support route", minute: 35)
        host.agents["renamed"] = Self.session("renamed", workspace: "outside-workshop", title: "Printer repair", minute: 10)
        await refreshSeats([
            ["name": "Support route", "state": "paused", "previousAgentIds": ["earlier", "renamed"]]
        ], in: model, on: host)

        let renamed = AgentRef(serverId: host.id, agentId: "renamed")
        #expect(model.sidebar.groups.last?.rows.map(\.ref) == [renamed])
        #expect(model.sidebar.groups.first?.agents.contains { $0.id == "earlier" } == false)
        let paused = String(localized: "Paused", bundle: AppBuild.resources)
        #expect(model.sidebarLists.seatLabels[renamed] == "Support route · " + paused)
        model.search = "Printer repair"
        #expect(model.sidebar.groups.last?.rows.map(\.ref) == [renamed])

        model.sidebarTab = .sessions
        model.search = "Printer repair"
        #expect(model.orderedSessions.contains(renamed))
        #expect(model.sidebarSessionIndex()[host.id + "|lane"]?.contains { $0.id == "earlier" } == true)
        model.openSidebarLink(renamed)
        #expect(model.sidebarTab == .karkhana)
        #expect(model.destination == .agent(renamed))
    }

    @Test func aDiscussionCanHaveTheSameTitleAsAParkedProject() async {
        let (model, host) = await Self.model()
        host.agents["same-title"] = Self.session("same-title", workspace: "root", title: "Support route", minute: 35)
        host.agents["project-chat"] = Self.session("project-chat", workspace: "lane", title: "Notes from Tuesday")
        await refreshSeats([
            ["name": "Support route", "state": "paused", "previousAgentIds": ["project-chat"]]
        ], in: model, on: host)

        #expect(model.sidebar.groups.first?.agents.contains { $0.id == "same-title" } == true)
        #expect(model.sidebar.groups.last?.agents.map(\.id) == ["project-chat"])
    }

    @Test func aParkedProjectChatStaysIsolatedAndClosesLocallyWithoutTheSidebar() async {
        let (model, host) = await Self.model()
        let workspace = WorkspaceRef(serverId: host.id, workspaceId: "shared")
        host.workspaces[workspace.workspaceId] = Self.workspace(workspace.workspaceId, project: "other", name: "other")
        host.agents["earlier"] = Self.session("earlier", workspace: workspace.workspaceId, title: "Support route")
        host.agents["renamed"] = Self.session("renamed", workspace: workspace.workspaceId, title: "Printer repair")
        await refreshSeats([
            ["name": "Support route", "state": "paused", "previousAgentIds": ["earlier", "renamed"]]
        ], in: model, on: host)

        let parked = WorkspaceTab.agent("renamed")
        let earlier = WorkspaceTab.agent("earlier")
        let original = host.agents
        #expect(model.sidebarContent == nil)
        model.openSeatSession(AgentRef(serverId: host.id, agentId: "renamed"))
        #expect(model.isKarkhanaTab(parked, in: workspace))
        #expect(model.tabs(workspace) == [parked])

        model.closeKarkhanaTabs([parked], in: workspace)
        #expect(model.destination == .seats)
        #expect(model.closingTabs.isEmpty)
        #expect(host.agents == original)
        #expect(model.tabs(workspace) == [earlier])
    }

    @Test func anActiveProjectsCurrentChatWinsAndItsReplacedChatStaysInSessions() async {
        let (model, host) = await Self.model()
        host.agents["replaced"] = Self.session("replaced", workspace: "lane", title: "Previous holder")
        await refreshSeats([
            ["name": "Engine", "state": "active", "agentId": "engine", "previousAgentIds": ["replaced"]],
            ["name": "Parked", "state": "paused", "previousAgentIds": ["engine"]]
        ], in: model, on: host)

        let engine = AgentRef(serverId: host.id, agentId: "engine")
        #expect(model.sidebar.groups.last?.rows.map(\.ref) == [engine])
        #expect(model.sidebarLists.seatLabels[engine] == "Engine")
        #expect(model.sidebar.groups.first?.agents.contains { $0.id == "replaced" } == false)

        model.sidebarTab = .sessions
        model.search = "Previous holder"
        #expect(model.orderedSessions == [AgentRef(serverId: host.id, agentId: "replaced")])
    }

    @Test func aParkedProjectSkipsArchivedChatsAndChatsOnOtherMachines() async {
        let other = HostStore(offer: .direct(serverId: "other-host", endpoint: "localhost:1", useTls: false, password: nil),
                              label: "Other host", clientId: "test", appVersion: "test")
        let (model, host) = await Self.model(otherHosts: [other])
        host.agents["available"] = Self.session("available", workspace: "lane")
        host.agents["archived"] = InboxModelTests.session("archived", [
            "workspaceId": "lane", "archivedAt": "2026-12-04T09:00:00Z"
        ])
        other.agents["other-chat"] = InboxModelTests.session("other-chat", ["cwd": "/w/strengtharchitect"])
        await refreshSeats([
            ["name": "Engine", "state": "paused", "previousAgentIds": ["available", "archived", "other-chat"]]
        ], in: model, on: host)

        #expect(model.sidebar.groups.last?.rows.map(\.ref) == [AgentRef(serverId: host.id, agentId: "available")])
        #expect(model.sidebar.groups.first?.rows.contains { $0.ref == AgentRef(serverId: other.id, agentId: "other-chat") } == true)
        #expect(model.sidebarSessionIndex()[host.id + "|lane"]?.map(\.id) == ["available"])
    }

    @Test func aSeatListWithoutPreviousChatIdsStillLoadsWithoutMatchingTitles() async {
        let (model, host) = await Self.model()
        host.agents["same-title"] = Self.session("same-title", workspace: "root", title: "Parked project")
        await refreshSeats([
            ["name": "Engine", "agentId": "engine"],
            ["name": "Parked project", "state": "paused"]
        ], in: model, on: host)

        #expect(model.inbox.list.seats.map(\.name) == ["Engine", "Parked project"])
        #expect(model.inbox.list.seats.last?.previousAgentIds == nil)
        #expect(model.sidebar.groups.first?.agents.contains { $0.id == "same-title" } == true)
        #expect(model.sidebar.groups.last?.agents.map(\.id) == ["engine"])
    }

    @Test func maintenanceChatsAreAbsentFromBothWorkshopGroups() async {
        let (model, host) = await Self.model()
        host.agents["maintenance"] = Self.session("maintenance", workspace: "root", title: "maintenance: winbox")
        host.agents["registered"] = Self.session("registered", workspace: "root", title: "maintenance: mac")
        let plugin = FakeInboxPlugin(["list": ["conversations": [], "seats": [["name": "Host", "agentId": "registered"]]]])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        let groups = model.sidebar.groups
        #expect(groups[0].rows.map(\.ref.agentId) == ["started-by-seat", "engine", "discuss", "mine"])
        #expect(groups[1].rows.isEmpty)
    }

    @Test func aCoordinatorGetsARowAndItsWorkerStaysInTheAuxiliaryList() async throws {
        let (model, host) = await Self.model()
        let coordinator = Self.session("dispatch", workspace: "root")
        let worker = Self.session("worker", workspace: "lane", parent: coordinator.id)
        let unrelated = Self.session("reader", workspace: "root")
        host.agents[coordinator.id] = coordinator
        host.agents[worker.id] = worker
        host.agents[unrelated.id] = unrelated
        let plugin = FakeInboxPlugin(["list": [
            "conversations": [],
            "seats": [["name": "Engine", "agentId": "engine", "coordinatorAgentId": "dispatch"]],
        ]])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))

        let filter = try #require(model.seatSidebarFilter())
        #expect(filter.seatIds == ["engine", "dispatch"])
        #expect(filter.hides(coordinator, on: host.id, workspaces: host.workspaces))
        #expect(filter.hides(worker, on: host.id, workspaces: host.workspaces))
        #expect(!filter.hides(unrelated, on: host.id, workspaces: host.workspaces))

        let index = model.sidebarSessionIndex()
        #expect(index[host.id + "|root"] == nil)
        #expect(index[host.id + "|lane"] == nil)
        let chats = model.sidebar.groups.flatMap(\.rows).map(\.agent.id)
        #expect(chats.contains(coordinator.id))
        #expect(chats.contains(unrelated.id))
        #expect(!chats.contains(worker.id))

        await plugin.set("list", InboxModelTests.listJSON([]))
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        #expect(model.seatSidebarFilter()?.seatIds == ["engine"])
    }

    @Test func aSeatAndAnOrphanRemainVisibleWithoutPersonalChats() async {
        let (model, _) = await Self.model(adHoc: false)
        #expect(model.sidebar.groups.flatMap(\.rows).map(\.agent.id) == ["started-by-seat", "engine"])
        #expect(model.sidebar.projects.map(\.name) == ["rpecalculator"])
    }

    @Test func bothTabsWorkWithoutTheInbox() {
        let host = InboxConversationTests.host()
        host.workspaces["root"] = Self.workspace("root", project: "sa", name: "strengtharchitect")
        host.agents["engine"] = Self.session("engine", workspace: "root")
        let model = AppModel(testHosts: [host])
        model.hostFilter = nil
        model.grouping = .project
        #expect(model.seatSidebarFilter() == nil)
        #expect(model.sidebarTab == .sessions)
        #expect(model.groups.isEmpty)
        model.sidebarTab = .karkhana
        #expect(model.sidebar.groups.first?.agents.map(\.id) == ["engine"])
        #expect(model.sidebarListsSession("engine", on: host))
    }

    @Test func bothTabsCoverExactlyTheForegroundChats() async {
        let host = InboxConversationTests.host()
        let other = HostStore(offer: .direct(serverId: "mac", endpoint: "localhost:1", useTls: false, password: nil),
                              label: "Mac", clientId: "test", appVersion: "test")
        let model = AppModel(testHosts: [host, other])
        model.hostFilter = nil
        model.hiddenProjects = []
        model.setCollapsedGroups([])
        var seats: [JSONValue] = []
        var expected = Set<AgentRef>()
        for i in 0..<47 {
            let id = "chat-\(i)"
            let workspace = i < 27 ? "root" : "lane"
            if i < 35 { seats.append(["name": .string("Seat \(i)"), "agentId": .string(id)]) }
            if i < 41 {
                host.agents[id] = InboxModelTests.session(id, ["workspaceId": .string(workspace), "cwd": "/w/strengtharchitect/runs"])
            } else {
                host.agents[id] = InboxModelTests.session(id, ["workspaceId": "other", "cwd": "/w/strengtharchitect-copy"])
            }
            expected.insert(AgentRef(serverId: host.id, agentId: id))
        }
        host.agents["worker"] = Self.session("worker", workspace: "root", title: "sa-worker:x")
        host.agents["worker2"] = Self.session("worker2", workspace: "other", title: "bl-worker:y")
        host.agents["nested"] = Self.session("nested", workspace: "other", parent: "chat-1")
        let plugin = FakeInboxPlugin(["list": ["conversations": [], "seats": .array(seats)]])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        #expect(model.sidebar.groups.map { $0.rows.count } == [6, 35])
        let workshop = model.orderedSessions
        model.sidebarTab = .sessions
        model.expandedSessionRows = [host.id + ":other"]
        let sessions = model.navSidebarRows.filter(\.isChild).map(\.ref)
        #expect(workshop.count == 41)
        #expect(sessions.count == 6)
        #expect(Set(workshop).isDisjoint(with: sessions))
        #expect(Set(workshop + sessions) == expected)

        // The same agent id on another machine never joins the registered seat.
        other.agents["chat-1"] = InboxModelTests.session("chat-1")
        #expect(model.orderedSessions.contains(AgentRef(serverId: other.id, agentId: "chat-1")))
        other.agents["chat-1"] = InboxModelTests.session("chat-1", ["cwd": "/strengtharchitect"])
        model.sidebarTab = .karkhana
        #expect(model.sidebar.groups.map { $0.rows.count } == [7, 35])
    }

    @Test func searchesAndAttentionStayInTheirTab() async throws {
        let (model, host) = await Self.model()
        let plugin = FakeInboxPlugin(["list": ["conversations": [], "seats": [
            ["name": "Zulu", "agentId": "engine", "state": "paused"],
            ["name": "Alpha", "coordinatorAgentId": "engine"]
        ]]])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        let engine = AgentRef(serverId: host.id, agentId: "engine")
        let label = try #require(model.sidebarLists.seatLabels[engine])
        #expect(label.hasPrefix("Alpha, Zulu"))
        #expect(label.contains(String(localized: "Paused", bundle: AppBuild.resources)))
        model.search = "alpha"
        #expect(model.orderedSessions == [engine])
        model.activateSidebar(at: 0)
        model.sidebarTab = .sessions
        #expect(model.search.isEmpty)
        #expect(model.destination == .agent(engine))
        model.search = "calc-child"
        #expect(model.navSidebarRows.count == 3)
        #expect(model.sidebarLists.shortcuts.count == 3)
        model.activateSidebar(at: 0)
        model.step(1)
        #expect(model.keyboard.sidebarRow?.isChild == true)
        model.step(1)
        #expect(model.keyboard.sidebarRow?.id == model.navSidebarRows.last?.id)
        model.hostFilter = "missing"
        host.agents["a"] = InboxModelTests.session("a", ["requiresAttention": true])
        #expect(model.sidebarLists.sessionsBadge == "•")
        host.agents["b"] = InboxModelTests.session("b", ["attentionReason": "permission"])
        #expect(model.sidebarLists.sessionsBadge == "!")
        model.sidebarTab = .karkhana
        #expect(model.search == "alpha")
        #expect(model.orderedSessions == [engine])
        model.search = "calc-child"
        #expect(model.sidebarLists.noMatches)
        model.openSidebarLink(engine)
        #expect(model.search.isEmpty)
        #expect(model.destination == .agent(engine))
        model.openSidebarLink(AgentRef(serverId: host.id, agentId: "calc-child"))
        #expect(model.sidebarTab == .sessions)
        #expect(model.hostFilter == nil)
        #expect(model.sidebarReveal?.isChild == true)
    }

    @Test func unreadChatsInOneWorkspaceAreSeparateJumpTargets() async {
        let (model, host) = await Self.model()
        for id in ["mine", "engine"] {
            host.agents[id] = InboxModelTests.session(id, ["workspaceId": "root", "requiresAttention": true])
        }
        let first = AgentRef(serverId: host.id, agentId: "mine")
        let second = AgentRef(serverId: host.id, agentId: "engine")
        #expect(model.sidebar.unread.count == 2)
        #expect(model.sidebarLists.sessionsBadge.isEmpty)
        model.openSeatSession(first)
        model.performNav(.nextAttention(1))
        #expect(model.destination == .agent(second))
        model.performNav(.nextAttention(-1))
        #expect(model.destination == .agent(first))
        model.sidebarTab = .sessions
        #expect(model.sidebar.unread.isEmpty)
        model.showInboxList(archive: false)
        #expect(model.sidebarTab == .karkhana)
    }

    @Test func emptySeatsAndRefreshMoveAnOpenChatWithoutChangingDetail() async {
        let (model, host) = await Self.model()
        let ref = AgentRef(serverId: host.id, agentId: "engine")
        model.openSeatSession(ref)
        let plugin = FakeInboxPlugin(["list": ["conversations": [], "seats": []]])
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        #expect(model.sidebar.groups.first?.rows.contains { $0.ref == ref } == true)
        await plugin.set("list", InboxModelTests.listJSON([]))
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        #expect(model.sidebar.groups.last?.rows.map(\.ref) == [ref])
        #expect(model.destination == .agent(ref))
    }

    @Test func theFilterHidesSeatsAndParentedSessionsOnlyInTheSeatsProject() {
        let workspaces = ["root": Self.workspace("root", project: "sa", name: "sa"), "calc": Self.workspace("calc", project: "rpe", name: "rpe")]
        let agents = ["engine": Self.session("engine", workspace: "root")]
        let filter = SeatSidebarFilter.make(serverId: "h", seatIds: ["engine", "app-not-here"], agents: agents, workspaces: workspaces)
        #expect(filter == SeatSidebarFilter(serverId: "h", seatIds: ["engine", "app-not-here"], projectIds: ["sa"]))
        #expect(filter?.hides(Self.session("engine", workspace: "root"), on: "h", workspaces: workspaces) == true)
        #expect(filter?.hides(Self.session("w", workspace: "root", parent: "engine"), on: "h", workspaces: workspaces) == true)
        #expect(filter?.hides(Self.session("mine", workspace: "root"), on: "h", workspaces: workspaces) == false)
        #expect(filter?.hides(Self.session("w", workspace: "calc", parent: "x"), on: "h", workspaces: workspaces) == false)
        // The same ids on another host are another host's sessions.
        #expect(filter?.hides(Self.session("engine", workspace: "root"), on: "other", workspaces: workspaces) == false)
        // No seat with a session on the host: no filter.
        #expect(SeatSidebarFilter.make(serverId: "h", seatIds: ["gone"], agents: agents, workspaces: workspaces) == nil)
    }
}
