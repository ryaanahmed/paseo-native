import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// The Strength Architect part of the sidebar: the Inbox and Seats, then only the sessions he started.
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
    static func model(adHoc: Bool = true) async -> (AppModel, HostStore) {
        let host = InboxConversationTests.host()
        host.workspaces["root"] = workspace("root", project: "sa", name: "strengtharchitect")
        host.workspaces["lane"] = workspace("lane", project: "sa", name: "strengtharchitect")
        host.workspaces["calc"] = workspace("calc", project: "rpe", name: "rpecalculator")
        host.agents["engine"] = session("engine", workspace: "root", minute: 50)
        if adHoc {
            host.agents["mine"] = session("mine", workspace: "root", minute: 10)
            host.agents["discuss"] = session("discuss", workspace: "root", title: "Discuss: the plan check", minute: 11)
        }
        // Its parent is gone from the directory, so only the new rule leaves it out.
        host.agents["started-by-seat"] = session("started-by-seat", workspace: "lane", parent: "gone", minute: 55)
        host.agents["calc"] = session("calc", workspace: "calc", minute: 30)
        host.agents["calc-child"] = session("calc-child", workspace: "calc", parent: "gone", minute: 31)
        host.projects["sa"] = Project(["projectId": "sa", "projectDisplayName": "strengtharchitect"])!
        let model = AppModel(testHosts: [host])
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

    @Test func theSeatsProjectListsOnlyHisSessionsAndLeads() async {
        let (model, host) = await Self.model()
        let groups = model.groups
        // The seats' project leads although its seat and the session in the lane were the latest to change.
        #expect(groups.map(\.name) == ["strengtharchitect", "rpecalculator"])
        #expect(groups.map(\.holdsSeats) == [true, false])
        #expect(groups[0].rows.map(\.agent.workspaceId) == ["root"])
        let kids = model.sidebarSessionIndex()
        #expect(Set((kids[host.id + "|root"] ?? []).map(\.id)) == ["mine", "discuss"])
        #expect(kids[host.id + "|lane"] == nil)
        // Other projects are unchanged: a parented session there still shows.
        #expect(Set((kids[host.id + "|calc"] ?? []).map(\.id)) == ["calc", "calc-child"])
        // A seat opens from the Seats page, so its composer keeps its worker pill.
        #expect(!model.sidebarListsSession("engine", on: host))
        #expect(model.sidebarListsSession("mine", on: host))
        #expect(model.sidebarListsSession("calc-child", on: host))
    }

    @Test func anInboxCoordinatorAndItsWorkerAreHidden() async throws {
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
        #expect(index[host.id + "|root"]?.contains { $0.id == coordinator.id } == false)
        #expect(index[host.id + "|lane"] == nil)
        #expect(index[host.id + "|root"]?.contains { $0.id == unrelated.id } == true)

        await plugin.set("list", InboxModelTests.listJSON([]))
        await model.inbox.refresh(target: host.id, client: InboxClient(transport: plugin))
        #expect(model.seatSidebarFilter()?.seatIds == ["engine"])
    }

    @Test func withNoSessionsOfHisTheProjectStillCarriesTheSeats() async {
        let (model, _) = await Self.model(adHoc: false)
        let groups = model.groups
        #expect(groups.first?.name == "strengtharchitect")
        #expect(groups.first?.holdsSeats == true)
        #expect(groups.first?.rows.isEmpty == true)
    }

    @Test func withoutTheInboxNothingChanges() {
        let host = InboxConversationTests.host()
        host.workspaces["root"] = Self.workspace("root", project: "sa", name: "strengtharchitect")
        host.agents["engine"] = Self.session("engine", workspace: "root")
        let model = AppModel(testHosts: [host])
        model.hostFilter = nil
        model.grouping = .project
        #expect(model.seatSidebarFilter() == nil)
        #expect(model.groups.map(\.holdsSeats) == [false])
        #expect(model.sidebarListsSession("engine", on: host))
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
